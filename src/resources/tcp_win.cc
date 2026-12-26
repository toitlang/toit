// Copyright (C) 2022 Toitware ApS.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

#include "../top.h"

#ifdef TOIT_WINDOWS

#include <winsock2.h>
#include <windows.h>

#include "posix_socket_address.h"

#include <sys/time.h>

#include "../objects_inline.h"
#include "../process_group.h"

#include "../event_sources/event_win.h"

#include "tcp.h"
#include "../error_win.h"

namespace toit {

class TcpResourceGroup : public ResourceGroup {
 public:
  TAG(TcpResourceGroup);
  TcpResourceGroup(Process* process, EventSource* event_source) : ResourceGroup(process, event_source) {}

  static SOCKET create_socket() {
    // A child process that inherited the socket would keep the connection open,
    // or the port in use, after we have closed it.
    return WSASocket(AF_INET, SOCK_STREAM, IPPROTO_TCP, NULL, 0,
                     WSA_FLAG_OVERLAPPED | WSA_FLAG_NO_HANDLE_INHERIT);
  }

 private:
  uint32_t on_event(Resource* resource, word data, uint32_t state) override {
    return reinterpret_cast<WindowsResource*>(resource)->on_event(
        reinterpret_cast<HANDLE>(data),
        state);
  }
};

class TcpSocketBaseResource : public WindowsResource {
 public:
  TcpSocketBaseResource(TcpResourceGroup* resource_group, SOCKET socket)
      : WindowsResource(resource_group)
      , socket_(socket) {}

  SOCKET socket() const { return socket_; }
  int error_code() const { return error_code_; }

  void do_close() override {
    closesocket(socket_);
  }

 protected:
   void set_error_code(int value) { error_code_ = value; }

 private:
  SOCKET socket_;
  int error_code_ = 0;
};

const int READ_BUFFER_SIZE = 1 << 16;

class TcpSocketResource : public TcpSocketBaseResource {
 public:
  TAG(TcpSocketResource);
  TcpSocketResource(TcpResourceGroup* resource_group, SOCKET socket,
                    HANDLE read_event, HANDLE auxiliary_event, bool is_connecting)
      : TcpSocketBaseResource(resource_group, socket)
      , auxiliary_event_(auxiliary_event) {
    read_buffer_.buf = read_data_;
    read_buffer_.len = READ_BUFFER_SIZE;
    read_overlapped_.set_event(read_event);
    // A socket that is still connecting gets its state in on_event.
    if (!is_connecting) set_state(start_reading());
  }

  DWORD read_count() const { return read_count_; }
  char* read_buffer() const { return read_buffer_.buf; }
  bool ready_for_read() const { return read_ready_; }
  bool closed() const { return closed_; }
  DWORD read_error() const { return read_error_; }
  void set_read_error(DWORD error) { read_error_ = error; }

  std::vector<HANDLE> events() override {
    return std::vector<HANDLE>({
        read_overlapped_.event(),
        auxiliary_event_
    });
  }

  uint32_t on_event(HANDLE event, uint32_t state) override {
    if (event == read_overlapped_.event()) {
      read_ready_ = true;
      state |= TCP_READ;
    } else if (event == auxiliary_event_) {
      WSANETWORKEVENTS network_events;
      if (WSAEnumNetworkEvents(socket(), NULL, &network_events) == SOCKET_ERROR) {
        set_error_code(WSAGetLastError());
        return state | TCP_ERROR;
      }
      if (network_events.lNetworkEvents & FD_CONNECT) {
        if (network_events.iErrorCode[FD_CONNECT_BIT] == 0) {
          // WSARecv fails on sockets that aren't connected yet, so this is the
          // first time we can ask for data.
          state |= start_reading();
        } else {
          set_error_code(network_events.iErrorCode[FD_CONNECT_BIT]);
          return state | TCP_ERROR;
        }
      }
      if (network_events.lNetworkEvents & FD_WRITE) {
        if (network_events.iErrorCode[FD_WRITE_BIT] == 0) {
          state |= TCP_WRITE;
        } else {
          set_error_code(network_events.iErrorCode[FD_WRITE_BIT]);
          state |= TCP_ERROR;
        }
      }
      if (network_events.lNetworkEvents & FD_CLOSE) {
        if (network_events.iErrorCode[FD_CLOSE_BIT] == 0) {
          state |= TCP_READ;
        } else {
          // The connection was reset or aborted. That's not the end of the
          // stream: the peer may not have sent everything.
          set_error_code(network_events.iErrorCode[FD_CLOSE_BIT]);
          state |= TCP_ERROR;
        }
      }
    } else if (event == INVALID_HANDLE_VALUE) {
      // The event source sends INVALID_HANDLE_VALUE when the socket is closed.
      set_error_code(WSAECONNRESET);
      closed_ = true;
      state |= TCP_CLOSE | TCP_READ;
    }
    return state;
  }

  void do_close() override {
    // Reaping the outstanding read also matters for the peer: closing a socket
    // that has a pending overlapped WSARecv is an abortive close, so the peer
    // gets an RST and loses the data it has not read yet.
    read_overlapped_.cancel_and_wait(reinterpret_cast<HANDLE>(socket()));
    TcpSocketBaseResource::do_close();
    CloseHandle(read_overlapped_.event());
    CloseHandle(auxiliary_event_);
  }

  bool issue_read_request() {
    read_ready_ = false;
    read_count_ = 0;
    DWORD flags = 0;
    int receive_result = WSARecv(socket(), &read_buffer_, 1, NULL, &flags, read_overlapped_.get(), NULL);
    return read_overlapped_.issued(receive_result == 0, WSAGetLastError());
  }

  bool receive_read_response() {
    DWORD flags;
    bool overlapped_result = WSAGetOverlappedResult(socket(), read_overlapped_.get(), &read_count_, false, &flags);
    if (overlapped_result && read_count_ == 0) closed_ = true;
    return overlapped_result;
  }

  int send(const uint8* buffer, int length) {
    // WSAEventSelect puts the socket in nonblocking mode. Only report bytes
    // accepted by the transport, so close cannot cancel a queued WSASend.
    // FD_WRITE wakes the writer once a full send buffer has room again.
    // Always retry the nonblocking send. Caching readiness here can lose an
    // FD_WRITE handled between send returning WSAEWOULDBLOCK and clearing the
    // cached flag, leaving the writer asleep on a writable socket.
    return ::send(socket(), reinterpret_cast<const char*>(buffer), length, 0);
  }

 private:
  // Issues the first read request of a connected socket. Returns the state bits
  // for the result.
  uint32_t start_reading() {
    if (issue_read_request()) return TCP_WRITE;
    set_error_code(WSAGetLastError());
    return TCP_ERROR;
  }

  WSABUF read_buffer_{};
  char read_data_[READ_BUFFER_SIZE]{};
  WindowsOverlapped read_overlapped_;
  DWORD read_count_ = 0;
  bool read_ready_ = false;
  DWORD read_error_ = ERROR_SUCCESS;

  HANDLE auxiliary_event_;
  bool closed_ = false;
};

class TcpServerSocketResource : public TcpSocketBaseResource {
 public:
  TAG(TcpServerSocketResource);
  TcpServerSocketResource(TcpResourceGroup* resource_group, SOCKET socket, HANDLE event)
      : TcpSocketBaseResource(resource_group, socket)
      , event_(event) {}

  std::vector<HANDLE> events() override {
    return std::vector<HANDLE>({event_ });
  }

  uint32_t on_event(HANDLE event, uint32_t state) override {
    return state | TCP_READ;
  }

  void do_close() override {
    TcpSocketBaseResource::do_close();
    CloseHandle(event_);
  }

 private:
  HANDLE event_;
};

MODULE_IMPLEMENTATION(tcp, MODULE_TCP)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  auto resource_group = _new TcpResourceGroup(process, WindowsEventSource::instance());
  if (!resource_group) FAIL(MALLOC_FAILED);

  if (!WindowsEventSource::instance()->use()) {
    resource_group->tear_down();
    WINDOWS_ERROR;
  }

  proxy->set_external_address(resource_group);
  return proxy;
}

// Also makes the socket nonblocking.
static Object* create_events(Process* process, SOCKET socket, WSAEVENT& read_event,
                             WSAEVENT& auxiliary_event) {
  auxiliary_event = WSACreateEvent();
  if (auxiliary_event == WSA_INVALID_EVENT) {
    WINDOWS_ERROR;
  }

  if (WSAEventSelect(socket, auxiliary_event, FD_CONNECT | FD_WRITE | FD_CLOSE) == SOCKET_ERROR) {
    close_handle_keep_errno(auxiliary_event);
    WINDOWS_ERROR;
  }

  read_event = WSACreateEvent();
  if (read_event == WSA_INVALID_EVENT) {
    close_handle_keep_errno(auxiliary_event);
    WINDOWS_ERROR;
  }

  return null;
}

PRIMITIVE(connect) {
  ARGS(TcpResourceGroup, resource_group, Blob, address, int, port, int, window_size);
  if (address.length() != 4) FAIL(OUT_OF_BOUNDS);

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  SOCKET socket = TcpResourceGroup::create_socket();
  if (socket == INVALID_SOCKET) WINDOWS_ERROR;

  if (window_size != 0 && setsockopt(socket, SOL_SOCKET, SO_RCVBUF,
                                     reinterpret_cast<char*>(&window_size), sizeof(window_size)) == -1) {
    close_keep_errno(socket);
    WINDOWS_ERROR;
  }

  WSAEVENT read_event, auxiliary_event;
  auto error = create_events(process, socket, read_event, auxiliary_event);

  if (error) {
    close_keep_errno(socket);
    return error;
  }

  // The socket is nonblocking. A blocking connect would stop the whole VM until
  // an unreachable host has timed out. The FD_CONNECT event has the result, even
  // if the connection is established immediately.
  ToitSocketAddress socket_address(address.address(), address.length(), port);
  int result = connect(socket, socket_address.as_socket_address(), socket_address.size());
  if (result == SOCKET_ERROR && WSAGetLastError() != WSAEWOULDBLOCK) {
    close_keep_errno(socket);
    close_handle_keep_errno(read_event);
    close_handle_keep_errno(auxiliary_event);
    WINDOWS_ERROR;
  }

  auto tcp_resource = _new TcpSocketResource(resource_group, socket, read_event, auxiliary_event, true);
  if (!tcp_resource) {
    close_keep_errno(socket);
    close_handle_keep_errno(read_event);
    close_handle_keep_errno(auxiliary_event);
    FAIL(MALLOC_FAILED);
  }

  resource_group->register_resource(tcp_resource);

  resource_proxy->set_external_address(tcp_resource);

  return resource_proxy;
}

PRIMITIVE(accept) {
  ARGS(TcpResourceGroup, resource_group, TcpServerSocketResource, server_socket_resource);

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  SOCKET socket = accept(server_socket_resource->socket(), NULL, NULL);
  if (socket == INVALID_SOCKET) {
    if (WSAGetLastError() == WSAEWOULDBLOCK)
      return process->null_object();
    WINDOWS_ERROR;
  }

  // Sockets that are returned by accept are always inheritable. See create_socket.
  SetHandleInformation(reinterpret_cast<HANDLE>(socket), HANDLE_FLAG_INHERIT, 0);

  WSAEVENT read_event, auxiliary_event;
  auto error = create_events(process, socket, read_event, auxiliary_event);
  if (error) {
    close_keep_errno(socket);
    return error;
  }

  auto tcp_resource = _new TcpSocketResource(resource_group, socket, read_event, auxiliary_event, false);

  if (!tcp_resource) {
    close_keep_errno(socket);
    close_handle_keep_errno(read_event);
    close_handle_keep_errno(auxiliary_event);
    FAIL(MALLOC_FAILED);
  }

  resource_group->register_resource(tcp_resource);

  resource_proxy->set_external_address(tcp_resource);

  return resource_proxy;
}

PRIMITIVE(listen) {
  ARGS(TcpResourceGroup, resource_group, cstring, hostname, int, port, int, backlog);

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  ToitSocketAddress socket_address;
  if (!socket_address.lookup_address(hostname, port)) {
    WINDOWS_ERROR;
  };

  SOCKET socket = TcpResourceGroup::create_socket();
  if (socket == INVALID_SOCKET) WINDOWS_ERROR;
  if (bind(socket, socket_address.as_socket_address(), socket_address.size()) == SOCKET_ERROR) {
    close_keep_errno(socket);
    if (WSAGetLastError() == WSAEADDRINUSE) {
      String* error = process->allocate_string("Address already in use");
      if (error == null) FAIL(ALLOCATION_FAILED);
      return Error::from(error);
    }
    WINDOWS_ERROR;
  }

  if (listen(socket, backlog) == SOCKET_ERROR) {
    close_keep_errno(socket);
    WINDOWS_ERROR;
  }

  WSAEVENT event = WSACreateEvent();
  if (event == WSA_INVALID_EVENT) {
    close_keep_errno(socket);
    WINDOWS_ERROR;
  }

  if (WSAEventSelect(socket, event, FD_ACCEPT) == SOCKET_ERROR) {
    close_keep_errno(socket);
    close_handle_keep_errno(event);
    WINDOWS_ERROR;
  }

  auto resource = _new TcpServerSocketResource(resource_group, socket, event);
  if (!resource) {
    close_keep_errno(socket);
    close_handle_keep_errno(event);
    FAIL(MALLOC_FAILED);
  }

  resource_group->register_resource(resource);

  resource_proxy->set_external_address(resource);
  return resource_proxy;
}

PRIMITIVE(write) {
  ARGS(ByteArray, proxy, TcpSocketResource, tcp_resource, Blob, data, int, from, int, to);
  USE(proxy);

  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_BOUNDS);

  int written = tcp_resource->send(data.address() + from, to - from);
  if (written == SOCKET_ERROR) {
    if (WSAGetLastError() == WSAEWOULDBLOCK) return Smi::from(-1);
    WINDOWS_ERROR;
  }
  return Smi::from(written);
}

PRIMITIVE(read)  {
  ARGS(ByteArray, proxy, TcpSocketResource, tcp_resource);
  USE(proxy);

  if (tcp_resource->closed()) return process->null_object();

  if (tcp_resource->read_error() != ERROR_SUCCESS) return windows_error(process, tcp_resource->read_error());

  if (!tcp_resource->ready_for_read()) return Smi::from(-1);

  if (!tcp_resource->receive_read_response()) WINDOWS_ERROR;

  // With overlapped (async) reads a read_count of 0 indicates end of stream.
  if (tcp_resource->read_count() == 0) return process->null_object();

  ByteArray* array = process->allocate_byte_array(static_cast<int>(tcp_resource->read_count()));
  if (array == null) FAIL(ALLOCATION_FAILED);

  memcpy(ByteArray::Bytes(array).address(), tcp_resource->read_buffer(), tcp_resource->read_count());

  // The data we already have is valid. The next read reports the error.
  if (!tcp_resource->issue_read_request()) tcp_resource->set_read_error(WSAGetLastError());

  return array;
}

static Object* get_address(SOCKET socket, Process* process, bool peer) {
  ToitSocketAddress socket_address;

  int result = socket_address.retrieve_address(socket, peer);
  if (result == SOCKET_ERROR) WINDOWS_ERROR;

  return socket_address.as_toit_string(process);
}

static Object* get_port(SOCKET socket, Process* process, bool peer) {
  ToitSocketAddress socket_address;

  int result = socket_address.retrieve_address(socket, peer);
  if (result == SOCKET_ERROR) WINDOWS_ERROR;

  return Smi::from(socket_address.port());
}

PRIMITIVE(get_option) {
  ARGS(ByteArray, proxy, Resource, resource, int, option);
  USE(proxy);
  SOCKET socket = reinterpret_cast<TcpSocketBaseResource*>(resource)->socket();

  switch (option) {
    case TCP_ADDRESS:
      return get_address(socket, process, false);

    case TCP_PEER_ADDRESS:
      return get_address(socket, process, true);

    case TCP_PORT:
      return get_port(socket, process, false);

    case TCP_PEER_PORT:
      return get_port(socket, process, true);

    case TCP_KEEP_ALIVE: {
      int value = 0;
      int size = sizeof(value);
      if (getsockopt(socket, SOL_SOCKET, SO_KEEPALIVE,
                     reinterpret_cast<char*>(&value), &size) == SOCKET_ERROR) {
        WINDOWS_ERROR;
      }
      return BOOL(value != 0);
    }

    case TCP_NO_DELAY: {
      int value = 0;
      int size = sizeof(value);
      if (getsockopt(socket, IPPROTO_TCP, TCP_NODELAY,
                     reinterpret_cast<char*>(&value), &size) == SOCKET_ERROR) {
        WINDOWS_ERROR;
      }
      return BOOL(value != 0);
    }

    case TCP_WINDOW_SIZE: {
      int value = 0;
      int size = sizeof(value);
      if (getsockopt(socket, SOL_SOCKET, SO_RCVBUF,
                     reinterpret_cast<char*>(&value), &size) == SOCKET_ERROR) {
        WINDOWS_ERROR;
      }
      return Smi::from(value);
    }

    default:
      FAIL(UNIMPLEMENTED);
  }
}

PRIMITIVE(set_option) {
  ARGS(ByteArray, proxy, Resource, resource, int, option, Object, raw);
  USE(proxy);
  SOCKET socket = reinterpret_cast<TcpSocketBaseResource*>(resource)->socket();

  switch (option) {
    case TCP_KEEP_ALIVE: {
      int value = 0;
      if (raw == process->true_object()) {
        value = 1;
      } else if (raw != process->false_object()) {
        FAIL(WRONG_OBJECT_TYPE);
      }
      if (setsockopt(socket, SOL_SOCKET, SO_KEEPALIVE,
                     reinterpret_cast<char*>(&value), sizeof(value)) == SOCKET_ERROR) {
        WINDOWS_ERROR;
      }
      break;
    }

    case TCP_NO_DELAY: {
      int value = 0;
      if (raw == process->true_object()) {
        value = 1;
      } else if (raw != process->false_object()) {
        FAIL(WRONG_OBJECT_TYPE);
      }
      if (setsockopt(socket, IPPROTO_TCP, TCP_NODELAY,
                     reinterpret_cast<char*>(&value), sizeof(value)) == SOCKET_ERROR) {
        WINDOWS_ERROR;
      }
      break;
    }

    default:
      FAIL(UNIMPLEMENTED);
  }

  return process->null_object();
}

PRIMITIVE(close_write) {
  ARGS(ByteArray, proxy, TcpSocketResource, tcp_resource);
  USE(proxy);

  int result = shutdown(tcp_resource->socket(), SD_SEND);
  if (result != 0) WINDOWS_ERROR;

  return process->null_object();
}

PRIMITIVE(close) {
  ARGS(TcpResourceGroup, resource_group, Resource, resource);

  // The event source will call do_close on the resource when it is safe to close the socket
  resource_group->unregister_resource(resource);

  resource_proxy->clear_external_address();

  return process->null_object();
}

PRIMITIVE(error_number) {
  ARGS(Resource, resource);
  return Smi::from(reinterpret_cast<TcpSocketBaseResource*>(resource)->error_code());
}

PRIMITIVE(error) {
  ARGS(int, error);
  return Primitive::unmark_from_error(process->program(), windows_error(process, error));
}

PRIMITIVE(gc) {
  // This implementation never sets the NEED_GC state
  UNREACHABLE();
}

} // namespace toit
#endif // TOIT_BSD
