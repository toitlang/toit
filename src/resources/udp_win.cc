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

#if defined(TOIT_WINDOWS)
#include "posix_socket_address.h"
#include "../error_win.h"

#include <windows.h>
#include <winsock2.h>
#include <ws2tcpip.h>

#include <sys/types.h>

#include "../objects_inline.h"
#include "../process_group.h"
#include "../vm.h"

#include "../event_sources/event_win.h"

#include "udp.h"

#ifndef SIO_UDP_CONNRESET
#define SIO_UDP_CONNRESET _WSAIOW(IOC_VENDOR, 12)
#endif


namespace toit {

class UdpResourceGroup : public ResourceGroup {
 public:
  TAG(UdpResourceGroup);
  UdpResourceGroup(Process* process, EventSource* event_source) : ResourceGroup(process, event_source) {}

 private:
  uint32_t on_event(Resource* resource, word data, uint32_t state) override {
    return reinterpret_cast<WindowsResource*>(resource)->on_event(
        reinterpret_cast<HANDLE>(data),
        state);
  }
};

const int READ_BUFFER_SIZE = 1 << 16;

class UdpSocketResource : public WindowsResource {
 public:
  TAG(UdpSocketResource);
  UdpSocketResource(UdpResourceGroup* resource_group, SOCKET socket, HANDLE read_event, HANDLE write_event)
    : WindowsResource(resource_group)
    , socket_(socket) {
    read_buffer_.buf = read_data_;
    read_buffer_.len = READ_BUFFER_SIZE;
    read_overlapped_.set_event(read_event);
    write_overlapped_.set_event(write_event);
    set_state(UDP_WRITE);
  }

  void start_reading() {
    if (started_reading_) return;

    started_reading_ = true;
    if (!issue_read_request()) {
      set_state(UDP_WRITE | UDP_ERROR);
      error_code_ = GetLastError();
    }
  }

  ~UdpSocketResource() override {
    if (write_buffer_.buf) free(write_buffer_.buf);
  }

  SOCKET socket() const { return socket_; }
  DWORD read_count() const { return read_count_; }
  char* read_buffer() const { return read_buffer_.buf; }
  ToitSocketAddress& read_peer_address() { return read_peer_address_; }
  DWORD error_code() const { return error_code_; }
  bool ready_for_read() const { return read_ready_; }
  bool ready_for_write() const { return write_ready_; }

  std::vector<HANDLE> events() override {
    return std::vector<HANDLE>({read_overlapped_.event(), write_overlapped_.event() });
  }

  uint32_t on_event(HANDLE event, uint32_t state) override {
    if (event == read_overlapped_.event()) {
      read_ready_ = true;
      state |= UDP_READ;
    } else if (event == write_overlapped_.event()) {
      write_ready_ = true;
      state |= UDP_WRITE;
    }

    return state;
  }

  void do_close() override {
    read_overlapped_.cancel_and_wait(reinterpret_cast<HANDLE>(socket_));
    write_overlapped_.cancel_and_wait(reinterpret_cast<HANDLE>(socket_));
    closesocket(socket_);
    CloseHandle(read_overlapped_.event());
    CloseHandle(write_overlapped_.event());
  }

  bool issue_read_request() {
    read_ready_ = false;
    read_count_ = 0;
    DWORD flags = 0;
    int receive_result = WSARecvFrom(socket_, &read_buffer_, 1, NULL, &flags,
                                     read_peer_address_.as_socket_address(),
                                     read_peer_address_.size_pointer(),
                                     read_overlapped_.get(), NULL);
    needs_read_request_ = !read_overlapped_.issued(receive_result == 0, WSAGetLastError());
    return !needs_read_request_;
  }

  // Tries again if the last read request couldn't be issued. Otherwise nobody
  // would wait for the next datagram.
  bool ensure_read_request() {
    return !needs_read_request_ || issue_read_request();
  }

  bool receive_read_response() {
    DWORD flags;
    bool overlapped_result = WSAGetOverlappedResult(socket_, read_overlapped_.get(), &read_count_, false, &flags);
    return overlapped_result;
  }

  bool send(const uint8* buffer, word length, ToitSocketAddress* socket_address) {
    // We need to copy the buffer out to a long-lived heap object
    if (write_buffer_.buf != null) {
      free(write_buffer_.buf);
      write_buffer_.buf = null;
    }

    write_ready_ = false;

    write_buffer_.buf = static_cast<char*>(malloc(length));
    if (write_buffer_.buf == null) {
      write_ready_ = true;
      SetLastError(ERROR_NOT_ENOUGH_MEMORY);
      return false;
    }
    memcpy(write_buffer_.buf, buffer, length);
    write_buffer_.len = length;

    int send_result;
    DWORD tmp;
    if (socket_address) {
      send_result = WSASendTo(socket_, &write_buffer_, 1, &tmp, 0,
                              socket_address->as_socket_address(),
                              socket_address->size(),
                              write_overlapped_.get(), NULL);
    } else {
      send_result = WSASend(socket_, &write_buffer_, 1, &tmp, 0, write_overlapped_.get(), NULL);
    }

    if (!write_overlapped_.issued(send_result == 0, WSAGetLastError())) {
      // Nothing was started, so no event will tell us that we can write again.
      write_ready_ = true;
      return false;
    }

    return true;
  }

 private:
  SOCKET socket_;

  WSABUF read_buffer_{};
  char read_data_[READ_BUFFER_SIZE]{};
  WindowsOverlapped read_overlapped_;
  DWORD read_count_ = 0;
  ToitSocketAddress read_peer_address_;
  bool read_ready_ = false;
  bool needs_read_request_ = false;

  WSABUF write_buffer_{};
  WindowsOverlapped write_overlapped_;
  bool write_ready_ = true;

  DWORD error_code_ = ERROR_SUCCESS;
  bool started_reading_ = false;
};

MODULE_IMPLEMENTATION(udp, MODULE_UDP)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  auto resource_group = _new UdpResourceGroup(process, WindowsEventSource::instance());
  if (!resource_group) FAIL(MALLOC_FAILED);

  if (!WindowsEventSource::instance()->use()) {
    resource_group->tear_down();
    WINDOWS_ERROR;
  }

  proxy->set_external_address(resource_group);
  return proxy;
}

PRIMITIVE(create_socket) {
  ARGS(UdpResourceGroup, resource_group);

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  SOCKET socket = WSASocket(AF_INET, SOCK_DGRAM, IPPROTO_UDP, NULL, 0, WSA_FLAG_OVERLAPPED);
  if (socket == INVALID_SOCKET) WINDOWS_ERROR;

  // Disable WSAECONNRESET when ICMP unreachable is received on connected UDP socket.
  // This makes Windows behave like Linux where ICMP errors don't crash the socket.
  DWORD dwBytesReturned = 0;
  BOOL bNewBehavior = FALSE;
  WSAIoctl(socket, SIO_UDP_CONNRESET, &bNewBehavior, sizeof(bNewBehavior),
           NULL, 0, &dwBytesReturned, NULL, NULL);

  WSAEVENT read_event = WSACreateEvent();
  if (read_event == WSA_INVALID_EVENT) {
    close_keep_errno(socket);
    WINDOWS_ERROR;
  }

  WSAEVENT write_event = WSACreateEvent();
  if (write_event == WSA_INVALID_EVENT) {
    close_keep_errno(socket);
    close_handle_keep_errno(read_event);
    WINDOWS_ERROR;
  }

  auto resource = _new UdpSocketResource(resource_group, socket, read_event, write_event);
  if (!resource) {
    close_keep_errno(socket);
    close_handle_keep_errno(read_event);
    close_handle_keep_errno(write_event);
    FAIL(MALLOC_FAILED);
  }

  resource_group->register_resource(resource);

  resource_proxy->set_external_address(resource);

  return resource_proxy;
}

PRIMITIVE(bind_socket) {
  ARGS(ByteArray, proxy, UdpSocketResource, resource, Blob, address, int, port);
  if (address.length() != 4) FAIL(OUT_OF_BOUNDS);
  USE(proxy);

  SOCKET socket = resource->socket();
  ToitSocketAddress socket_address(address.address(), address.length(), port);
  if (::bind(socket, socket_address.as_socket_address(), socket_address.size()) != 0) {
    WINDOWS_ERROR;
  }

  resource->start_reading();

  return process->null_object();
}

PRIMITIVE(bind) {
  ARGS(UdpResourceGroup, resource_group, Blob, address, int, port);
  if (address.length() != 4) FAIL(OUT_OF_BOUNDS);

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  SOCKET socket = WSASocket(AF_INET, SOCK_DGRAM, IPPROTO_UDP, NULL, 0, WSA_FLAG_OVERLAPPED);
  if (socket == INVALID_SOCKET) WINDOWS_ERROR;

  // Disable WSAECONNRESET when ICMP unreachable is received on connected UDP socket.
  DWORD dwBytesReturned = 0;
  BOOL bNewBehavior = FALSE;
  WSAIoctl(socket, SIO_UDP_CONNRESET, &bNewBehavior, sizeof(bNewBehavior),
           NULL, 0, &dwBytesReturned, NULL, NULL);

  int yes = 1;
  if (setsockopt(socket, SOL_SOCKET, SO_REUSEADDR, reinterpret_cast<const char*>(&yes), sizeof(yes)) == SOCKET_ERROR) {
    close_keep_errno(socket);
    WINDOWS_ERROR;
  }

  ToitSocketAddress socket_address(address.address(), address.length(), port);
  if (bind(socket, socket_address.as_socket_address(), socket_address.size()) != 0) {
    close_keep_errno(socket);
    WINDOWS_ERROR;
  }

  WSAEVENT read_event = WSACreateEvent();
  if (read_event == WSA_INVALID_EVENT) {
    close_keep_errno(socket);
    WINDOWS_ERROR;
  }

  WSAEVENT write_event = WSACreateEvent();
  if (write_event == WSA_INVALID_EVENT) {
    close_keep_errno(socket);
    close_handle_keep_errno(read_event);
    WINDOWS_ERROR;
  }

  auto resource = _new UdpSocketResource(resource_group, socket, read_event, write_event);
  if (!resource) {
    close_keep_errno(socket);
    close_handle_keep_errno(read_event);
    close_handle_keep_errno(write_event);
    FAIL(MALLOC_FAILED);
  }

  resource->start_reading();
  resource_group->register_resource(resource);

  resource_proxy->set_external_address(resource);

  return resource_proxy;
}

PRIMITIVE(connect) {
  ARGS(ByteArray, proxy, UdpSocketResource, udp_resource, Blob, address, int, port);
  if (address.length() != 4) FAIL(OUT_OF_BOUNDS);
  USE(proxy);

  ToitSocketAddress socket_address(address.address(), address.length(), port);

  if (connect(udp_resource->socket(), socket_address.as_socket_address(), socket_address.size()) != 0) {
    WINDOWS_ERROR;
  }

  udp_resource->start_reading();
  return udp_resource_proxy;
}

PRIMITIVE(send) {
  ARGS(ByteArray, proxy, UdpSocketResource, udp_resource, Blob, data, int, from, int, to, Object, address, int, port);
  USE(proxy);

  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_BOUNDS);

  if (!udp_resource->ready_for_write()) return Smi::from(-1);

  bool send_result;
  const uint8* send_buffer = data.address() + from;
  int send_size = to - from;

  if (address != process->null_object()) {
    Blob address_bytes;
    if (!address->byte_content(process->program(), &address_bytes, STRINGS_OR_BYTE_ARRAYS)) FAIL(WRONG_OBJECT_TYPE);
    if (address_bytes.length() != 4) FAIL(OUT_OF_BOUNDS);

    ToitSocketAddress socket_address(address_bytes.address(), address_bytes.length(), port);
    send_result = udp_resource->send(send_buffer, send_size, &socket_address);
  } else {
    send_result = udp_resource->send(send_buffer, send_size, null);
  }
  if (!send_result) WINDOWS_ERROR;

  return Smi::from(to-from);
}

PRIMITIVE(receive) {
  ARGS(ByteArray, proxy, UdpSocketResource, udp_resource, Object, output);
  USE(proxy);

  if (!udp_resource->ready_for_read()) {
    if (!udp_resource->ensure_read_request()) WINDOWS_ERROR;
    return Smi::from(-1);
  }

  // TODO: Support IPv6.
  ByteArray* address = null;
  if (is_array(output)) {
    address = process->allocate_byte_array(4);
    if (address == null) FAIL(ALLOCATION_FAILED);
  }

  if (!udp_resource->receive_read_response()) {
    DWORD error = WSAGetLastError();
    // If the socket received an ICMP unreachable (WSAECONNRESET), treat it as
    // "no data" and re-issue the read request. This matches Linux behavior.
    // Always ask for the next datagram: the socket is still usable after an error.
    bool issued = udp_resource->issue_read_request();
    if (error == WSAECONNRESET) {
      if (!issued) WINDOWS_ERROR;
      return Smi::from(-1);
    }
    return windows_error(process, error);
  }

  ByteArray* array = process->allocate_byte_array(static_cast<int>(udp_resource->read_count()));
  if (array == null) FAIL(ALLOCATION_FAILED);

  memcpy(ByteArray::Bytes(array).address(), udp_resource->read_buffer(), udp_resource->read_count());

  Object* result = array;
  if (is_array(output)) {
    Array* out = Array::cast(output);
    if (out->length() != 3) FAIL(INVALID_ARGUMENT);
    out->at_put(0, array);
    ToitSocketAddress& read_peer_address = udp_resource->read_peer_address();
    memcpy(ByteArray::Bytes(address).address(), read_peer_address.address(), read_peer_address.address_length());
    out->at_put(1, address);
    out->at_put(2, Smi::from(read_peer_address.port()));
    result = out;
  }

  // The next datagram replaces the data and the address of this one. It may
  // already have arrived, so everything must be copied before we ask for it.
  // The current one is valid even if that fails. The next call tries again and
  // reports the error.
  udp_resource->issue_read_request();

  return result;
}

static Object* get_address_or_error(SOCKET socket, Process* process) {
  ToitSocketAddress socket_address;

  int result = socket_address.retrieve_address(socket, false);
  if (result == SOCKET_ERROR) WINDOWS_ERROR;

  return socket_address.as_toit_string(process);
}

static Object* get_port_or_error(SOCKET socket, Process* process) {
  ToitSocketAddress socket_address;

  int result = socket_address.retrieve_address(socket, false);
  if (result == SOCKET_ERROR) WINDOWS_ERROR;

  return Smi::from(socket_address.port());
}


static Object* get_bool_option(SOCKET socket, int level, int optname, Process* process) {
  int value = 0;
  int size = sizeof(value);
  if (getsockopt(socket, level, optname, reinterpret_cast<char*>(&value), &size) == SOCKET_ERROR) {
    WINDOWS_ERROR;
  }
  return BOOL(value != 0);
}

static Object* get_int_option(SOCKET socket, int level, int optname, Process* process) {
  int value = 0;
  int size = sizeof(value);
  if (getsockopt(socket, level, optname, reinterpret_cast<char*>(&value), &size) == SOCKET_ERROR) {
    WINDOWS_ERROR;
  }
  return Smi::from(value);
}


PRIMITIVE(get_option) {
  ARGS(ByteArray, proxy, UdpSocketResource, udp_resource, int, option);
  USE(proxy);
  SOCKET socket = udp_resource->socket();

  switch (option) {
    case UDP_ADDRESS:
      return get_address_or_error(socket, process);

    case UDP_PORT:
      return get_port_or_error(socket, process);

    case UDP_BROADCAST:
      return get_bool_option(socket, SOL_SOCKET, SO_BROADCAST, process);

    case UDP_MULTICAST_LOOPBACK:
      return get_bool_option(socket, IPPROTO_IP, IP_MULTICAST_LOOP, process);

    case UDP_MULTICAST_TTL:
      return get_int_option(socket, IPPROTO_IP, IP_MULTICAST_TTL, process);

    case UDP_MULTICAST_IF: {
      struct in_addr addr;
      int len = sizeof(addr);
      if (getsockopt(socket, IPPROTO_IP, IP_MULTICAST_IF,
                     reinterpret_cast<char*>(&addr), &len) == SOCKET_ERROR) {
        WINDOWS_ERROR;
      }
      // Return the 4-byte address as a byte array.
      ByteArray* result = process->allocate_byte_array(4);
      if (result == null) FAIL(ALLOCATION_FAILED);
      ByteArray::Bytes bytes(result);
      memcpy(bytes.address(), &addr.s_addr, 4);
      return result;
    }

    case UDP_REUSE_ADDRESS:
      return get_bool_option(socket, SOL_SOCKET, SO_REUSEADDR, process);

    // Windows does not have SO_REUSEPORT. On Windows, SO_REUSEADDR already
    // provides the port-reuse semantics that SO_REUSEPORT gives on Linux/BSD.
    case UDP_REUSE_PORT:
      return get_bool_option(socket, SOL_SOCKET, SO_REUSEADDR, process);

    default:
      FAIL(UNIMPLEMENTED);
  }
}

static Object* set_bool_option(SOCKET socket, int level, int optname, Object* raw, Process* process) {
  int value = 0;
  if (raw == process->true_object()) {
    value = 1;
  } else if (raw != process->false_object()) {
    FAIL(WRONG_OBJECT_TYPE);
  }
  if (setsockopt(socket, level, optname, reinterpret_cast<char*>(&value),
                 sizeof(value)) == SOCKET_ERROR) {
    WINDOWS_ERROR;
  }
  return null;
}

static Object* set_int_option(SOCKET socket, int level, int optname, Object* raw, Process* process) {
  if (!is_smi(raw)) FAIL(WRONG_OBJECT_TYPE);
  int value = Smi::value(Smi::cast(raw));
  if (setsockopt(socket, level, optname, reinterpret_cast<char*>(&value),
                 sizeof(value)) == SOCKET_ERROR) {
    WINDOWS_ERROR;
  }
  return null;
}

PRIMITIVE(set_option) {
  ARGS(ByteArray, proxy, UdpSocketResource, udp_resource, int, option, Object, raw);
  USE(proxy);
  SOCKET socket = udp_resource->socket();
  Object* result = null;

  switch (option) {
    case UDP_BROADCAST:
      result = set_bool_option(socket, SOL_SOCKET, SO_BROADCAST, raw, process);
      break;

    case UDP_MULTICAST_MEMBERSHIP: {
      Blob bytes;
      if (!raw->byte_content(process->program(), &bytes, STRINGS_OR_BYTE_ARRAYS)) {
        FAIL(WRONG_OBJECT_TYPE);
      }
      if (bytes.length() != 4) {
        FAIL(OUT_OF_BOUNDS);
      }
      struct ip_mreq mreq;
      memcpy(&mreq.imr_multiaddr.s_addr, bytes.address(), 4);
      mreq.imr_interface.s_addr = htonl(INADDR_ANY);
      if (setsockopt(socket, IPPROTO_IP, IP_ADD_MEMBERSHIP,
                     reinterpret_cast<char*>(&mreq),
                     sizeof(mreq)) == SOCKET_ERROR) {
        WINDOWS_ERROR;
      }
      break;
    }

    case UDP_MULTICAST_LEAVE: {
      Blob bytes;
      if (!raw->byte_content(process->program(), &bytes, STRINGS_OR_BYTE_ARRAYS)) {
        FAIL(WRONG_OBJECT_TYPE);
      }
      if (bytes.length() != 4) {
        FAIL(OUT_OF_BOUNDS);
      }
      struct ip_mreq mreq;
      memcpy(&mreq.imr_multiaddr.s_addr, bytes.address(), 4);
      mreq.imr_interface.s_addr = htonl(INADDR_ANY);
      if (setsockopt(socket, IPPROTO_IP, IP_DROP_MEMBERSHIP,
                     reinterpret_cast<char*>(&mreq),
                     sizeof(mreq)) == SOCKET_ERROR) {
        WINDOWS_ERROR;
      }
      break;
    }

    case UDP_MULTICAST_LOOPBACK:
      result = set_bool_option(socket, IPPROTO_IP, IP_MULTICAST_LOOP, raw, process);
      break;

    case UDP_MULTICAST_TTL:
      result = set_int_option(socket, IPPROTO_IP, IP_MULTICAST_TTL, raw, process);
      break;

    case UDP_MULTICAST_IF: {
      Blob bytes;
      if (!raw->byte_content(process->program(), &bytes, STRINGS_OR_BYTE_ARRAYS)) {
        FAIL(WRONG_OBJECT_TYPE);
      }
      if (bytes.length() != 4) {
        FAIL(OUT_OF_BOUNDS);
      }
      struct in_addr addr;
      memcpy(&addr.s_addr, bytes.address(), 4);
      if (setsockopt(socket, IPPROTO_IP, IP_MULTICAST_IF,
                     reinterpret_cast<const char*>(&addr),
                     sizeof(addr)) == SOCKET_ERROR) {
        WINDOWS_ERROR;
      }
      break;
    }

    case UDP_REUSE_ADDRESS:
      result = set_bool_option(socket, SOL_SOCKET, SO_REUSEADDR, raw, process);
      break;

    // Windows does not have SO_REUSEPORT. On Windows, SO_REUSEADDR already
    // provides the port-reuse semantics that SO_REUSEPORT gives on Linux/BSD.
    case UDP_REUSE_PORT:
      result = set_bool_option(socket, SOL_SOCKET, SO_REUSEADDR, raw, process);
      break;

    default:
      FAIL(UNIMPLEMENTED);
  }

  if (result != null) return result;

  return process->null_object();
}

PRIMITIVE(close) {
  ARGS(UdpResourceGroup, resource_group, UdpSocketResource, udp_resource);

  // The event source will call do_close on the resource when it is safe to close the socket
  resource_group->unregister_resource(udp_resource);

  udp_resource_proxy->clear_external_address();

  return process->null_object();
}

PRIMITIVE(error_number) {
  ARGS(UdpSocketResource, udp_resource);
  return Smi::from(udp_resource->error_code());
}

PRIMITIVE(gc) {
  // This implementation never sets the NEED_GC state
  UNREACHABLE();
}

} // namespace toit

#endif // TOIT_WINDOWS
