// Copyright (C) 2018 Toitware ApS.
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

#ifdef TOIT_ESP32
#include <esp_wifi.h>
#endif

#if defined(TOIT_FREERTOS) && defined(CONFIG_TOIT_ENABLE_IP) || defined(TOIT_USE_LWIP)
#include <lwip/ip_addr.h>

#include "../resource.h"
#include "../objects_inline.h"
#include "../process.h"
#include "../process_group.h"
#include "../vm.h"

#include "../event_sources/lwip_esp32.h"

#include "tcp.h"
#include "tcp_esp32.h"

namespace toit {

void LwipSocket::tear_down() {
  if (tpcb_ != null) {
    if (kind_ == LwipSocket::kConnection) {
      tcp_recv(tpcb_, null);
      tcp_sent(tpcb_, null);
    } else {
      tcp_accept(tpcb_, null);
    }
    tcp_arg(tpcb_, null);

    err_t err = tcp_close(tpcb_);
    if (err != ERR_OK) {
      FATAL("tcp_close failed with error %d\n", err);
    }

    tpcb_ = null;
  }

  // We make sure to call pbuf_free() from this tear_down() method that
  // is called on the lwIP task.
  if (read_buffer_ != null) {
    pbuf_free(read_buffer_);
    read_buffer_ = null;
  }

  // The unaccepted sockets are not registered in the resource group
  // yet, so we need to delete them here. We call their tear_down()
  // method directly since we're already on the lwIP task.
  while (LwipSocket* unaccepted_socket = backlog_.remove_first()) {
    unaccepted_socket->tear_down();
    delete unaccepted_socket;
  }
}

err_t LwipSocket::shutdown_write() {
  err_t err = tcp_shutdown(tpcb_, 0, 1);
  if (err != ERR_OK) return err;
  is_write_shut_down_ = true;
  release_closed_tpcb();
  return ERR_OK;
}

// Once both sides are closed, LwIP finishes the connection on its own, and frees
// the tpcb when it is done with it. It doesn't always tell us: there is no call
// to the error callback when the tpcb leaves the TIME_WAIT state, or when it is
// recycled in that state because there are too many connections. So we have to
// let go of it here.
void LwipSocket::release_closed_tpcb() {
  if (tpcb_ == null || !read_closed_ || !is_write_shut_down_) return;
  tcp_recv(tpcb_, null);
  tcp_sent(tpcb_, null);
  tcp_err(tpcb_, null);
  tcp_arg(tpcb_, null);
  tpcb_ = null;
}

void LwipSocket::remember_addresses() {
  local_ip_ = ip_addr_get_ip4_u32(&tpcb_->local_ip);
  peer_ip_ = ip_addr_get_ip4_u32(&tpcb_->remote_ip);
  local_port_ = tpcb_->local_port;
  peer_port_ = tpcb_->remote_port;
}

class SocketResourceGroup : public ResourceGroup {
 public:
  TAG(SocketResourceGroup);
  SocketResourceGroup(Process* process, LwipEventSource* event_source)
      : ResourceGroup(process, event_source)
      , event_source_(event_source) {}

  LwipEventSource* event_source() { return event_source_; }

 protected:
  virtual void on_unregister_resource(Resource* r) {
    // Tear down sockets on the lwip-thread.
    event_source()->call_on_thread([&]() -> Object* {
      r->as<LwipSocket*>()->tear_down();
      return Smi::from(0);
    });
  }

 private:
  LwipEventSource* event_source_;
};

int LwipSocket::on_accept(tcp_pcb* tpcb, err_t err) {
  if (err != ERR_OK) {
    // Currently this only happens when a SYN is received and
    // there is not enough memory.  In this case err is ERR_MEM.
    // We do this to trigger a GC.  The counterpart will retransmit the
    // SYN.
    socket_error(err);

    // This return value is actually ignored in LwIP.  The socket is
    // not dead.
    return err;
  }

  // On failure new_backlog_socket has aborted the new connection and
  // requested a GC. The listening socket itself is fine, so don't flag an
  // error on it.
  int result = new_backlog_socket(tpcb);
  send_state();
  return result;
}

int LwipSocket::on_connected(err_t err) {
  // According to the documentation err is currently always ERR_OK, but trying
  // to be defensive here.
  if (err == ERR_OK) {
    remember_addresses();
    tcp_recv(tpcb_, on_read);
  } else {
    socket_error(err);
  }
  send_state();
  return err;
}

err_t LwipSocket::on_read(pbuf* p, err_t err) {
  if (err != ERR_OK) {
    socket_error(err);
    return ERR_OK;
  }

  if (p == null) {
    read_closed_ = true;
    release_closed_tpcb();
  } else {
    // The data stays here until it is read or the socket is closed, which
    // can be after the network interface that received it is gone.
    pbuf* detached = lwip_detach_pbuf(p);
    if (detached == null) {
      // LwIP keeps the refused data and delivers it again later.
      socket_error(ERR_MEM);
      return ERR_MEM;
    }
    p = detached;
    pbuf* e = read_buffer_;
    if (e != null) {
      pbuf_cat(e, p);
    } else {
      read_buffer_ = p;
    }
  }

  send_state();
  return ERR_OK;
}

void LwipSocket::on_wrote(word length) {
  send_pending_ -= length;

  if (send_closed_ && send_pending_ == 0) {
    err_t err = shutdown_write();
    if (err != ERR_OK) socket_error(err);
    return;
  }

  // All done, send event.
  send_state();
}

void LwipSocket::on_error(err_t err) {
  // The tpcb_ has already been deallocated when this is called.
  tpcb_ = null;
  if (err == ERR_CLSD) {
    read_closed_ = true;
  } else if (err == ERR_MEM) {
    // If we got an allocation error that caused the connection to close
    // then it's too late for a GC and we have to throw something that
    // actually results in an exception that is visible.  Hopefully rare.
    socket_error(ERR_MEM_NON_RECOVERABLE);
  } else {
    socket_error(err);
  }
}

void LwipSocket::send_state() {
  uint32_t state = 0;

  if (read_buffer_ != null) state |= TCP_READ;
  if (!backlog_.is_empty()) state |= TCP_READ;
  // The tpcb of a listening socket is a 'struct tcp_pcb_listen', which is
  // smaller than a 'struct tcp_pcb' and has no send buffer. Reading
  // 'snd_buf' from it would read past the end of the listen pcb.
  if (kind_ == kConnection &&
      !send_closed_ &&
      tpcb() != null &&
      tcp_sndbuf(tpcb()) > 0) {
    state |= TCP_WRITE;
  }
  if (read_closed_) state |= TCP_READ;
  if (error_ != ERR_OK) state |= TCP_ERROR;
  if (needs_gc) state |= TCP_NEEDS_GC;

  // TODO: Avoid instance usage.
  LwipEventSource::instance()->set_state(this, state);
}

void LwipSocket::socket_error(err_t err) {
  if (err == ERR_MEM) {
    needs_gc = true;
  } else {
    set_tpcb(null);
    error_ = err;
  }
  send_state();
}

int LwipSocket::new_backlog_socket(tcp_pcb* tpcb) {
  LwipSocket* socket = _new LwipSocket(resource_group(), kConnection);
  if (socket == null) {
    // We are not in a primitive, so we can't retry the operation.
    // We abort the connection and return ERR_ABRT to tell LwIP that it is
    // gone. LwIP assumes that a callback returning ERR_ABRT has already
    // aborted the pcb, so without the tcp_abort the pcb would leak.
    // We also trigger a GC so at least the next one will succeed.
    tcp_abort(tpcb);
    needs_gc = true;
    return ERR_ABRT;
  }
  socket->set_tpcb(tpcb);

  tcp_arg(tpcb, socket);
  tcp_err(tpcb, on_error);
  tcp_recv(tpcb, on_read);
  socket->remember_addresses();

  // Without this LwIP considers the connection as accepted when we return, and
  // the backlog would not limit the number of waiting connections.
  tcp_backlog_delayed(tpcb);
  backlog_.append(socket);
  return ERR_OK;
}

// May return null if there is nothing in the backlog.
LwipSocket* LwipSocket::accept() {
  LwipSocket* socket = backlog_.remove_first();
  if (socket != null && socket->tpcb() != null) tcp_backlog_accepted(socket->tpcb());
  return socket;
}

MODULE_IMPLEMENTATION(tcp, MODULE_TCP)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  SocketResourceGroup* resource_group = _new SocketResourceGroup(process, LwipEventSource::instance());
  if (!resource_group) FAIL(MALLOC_FAILED);

  proxy->set_external_address(resource_group);
  return proxy;
}

PRIMITIVE(listen) {
  ARGS(SocketResourceGroup, resource_group, String, address, int, port, int, backlog);

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  ip_addr_t bind_address;
  if (address->is_empty() || address->slow_equals("0.0.0.0")) {
    bind_address = *IP_ADDR_ANY;
  } else if (address->slow_equals("localhost") || address->slow_equals("127.0.0.1")) {
    IP_ADDR4(&bind_address, 127, 0, 0, 1);
  } else {
    // We currently only implement binding to localhost or IN_ADDR_ANY.
    FAIL(UNIMPLEMENTED);
  }

  LwipSocket* socket = _new LwipSocket(resource_group, LwipSocket::kListening);
  if (socket == null) FAIL(MALLOC_FAILED);

  CAPTURE6(
      SocketResourceGroup*, resource_group,
      LwipSocket*, socket,
      int, port,
      int, backlog,
      ip_addr_t&, bind_address,
      Process*, process);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    Process* process = capture.process;
    tcp_pcb* tpcb = tcp_new();
    if (tpcb == null) {
      delete capture.socket;
      FAIL(MALLOC_FAILED);
    }

    tpcb->so_options |= SOF_REUSEADDR;

    err_t err = tcp_bind(tpcb, &capture.bind_address, capture.port);
    if (err != ERR_OK) {
      delete capture.socket;
      tcp_close(tpcb);
      return lwip_error(process, err);
    }

    // On success, tcp_listen_with_backlog_and_err frees the tpcb we pass to
    // it. On failure (ERR_MEM, or ERR_USE when another socket already listens
    // on the port) the tpcb is untouched and must be closed.
    tcp_pcb* listen_tpcb = tcp_listen_with_backlog_and_err(tpcb, capture.backlog, &err);
    if (listen_tpcb == null) {
      delete capture.socket;
      tcp_close(tpcb);
      return lwip_error(process, err);
    }
    tpcb = listen_tpcb;

    capture.socket->set_tpcb(tpcb);
    tcp_arg(tpcb, capture.socket);

    tcp_accept(tpcb, LwipSocket::on_accept);

    capture.resource_group->register_resource(capture.socket);

    resource_proxy->set_external_address(capture.socket);
    return resource_proxy;
  });
}

PRIMITIVE(connect) {
  ARGS(SocketResourceGroup, resource_group, Blob, address, int, port, int, window_size);

  // Validate the IP address before we start allocating any
  // memory to trivially avoid leaks.
  ip_addr_t addr;
  if (address.length() == 4) {
    const uint8* a = address.address();
    IP_ADDR4(&addr, a[0], a[1], a[2], a[3]);
  } else {
    FAIL(OUT_OF_BOUNDS);
  }

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  LwipSocket* socket = _new LwipSocket(resource_group, LwipSocket::kConnection);
  if (socket == null) FAIL(MALLOC_FAILED);

  CAPTURE5(
      SocketResourceGroup*, resource_group,
      int, port,
      LwipSocket*, socket,
      ip_addr_t&, addr,
      Process*, process);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    Process* process = capture.process;

    tcp_pcb* tpcb = tcp_new();
    if (tpcb == null) {
      delete capture.socket;
      FAIL(MALLOC_FAILED);
    }

    capture.socket->set_tpcb(tpcb);
    tcp_arg(tpcb, capture.socket);
    tcp_err(tpcb, LwipSocket::on_error);

    err_t err = tcp_connect(tpcb, &capture.addr, capture.port, LwipSocket::on_connected);
    if (err != ERR_OK) {
      capture.socket->tear_down();
      delete capture.socket;
      return lwip_error(process, err);
    }

    capture.resource_group->register_resource(capture.socket);

    resource_proxy->set_external_address(capture.socket);
    return resource_proxy;
  });
}

PRIMITIVE(accept) {
  ARGS(SocketResourceGroup, resource_group, LwipSocket, listen_socket);

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  CAPTURE4(
    SocketResourceGroup*, resource_group,
    LwipSocket*, listen_socket,
    ByteArray*, resource_proxy,
    Process*, process);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    LwipSocket* accepted = capture.listen_socket->accept();
    if (accepted == null) {
      return capture.process->null_object();
    }

    capture.resource_group->register_resource(accepted);
    accepted->send_state();

    capture.resource_proxy->set_external_address(accepted);
    return capture.resource_proxy;
  });
}

PRIMITIVE(read)  {
  ARGS(SocketResourceGroup, resource_group, LwipSocket, socket);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    if (socket->error() != ERR_OK) return lwip_error(process, socket->error());

    int offset;
    pbuf* p = socket->get_read_buffer(&offset);

    if (p == null) {
      if (socket->read_closed()) return process->null_object();
      return Smi::from(-1);
    }

    int total_available = p->tot_len - offset;
    if (total_available < 0) return Smi::from(-1);

    // Wifi MTU is 1500 bytes, subtract a 20 byte TCP header and we have 1480.
    // A size of 496 gives three nicely-packable byte arrays per 1480 MTU.
    int allocation_size = Utils::min(496, total_available);
    ByteArray* array = process->allocate_byte_array(allocation_size, false);  // On-heap byte array.
    if (array == null) FAIL(ALLOCATION_FAILED);

    ByteArray::Bytes bytes(array);

    int bytes_to_ack = 0;
    int copied = 0;
    while (copied < allocation_size) {
      int to_copy = Utils::min(p->len - offset, allocation_size - copied);
      uint8* payload = unvoid_cast<uint8*>(p->payload);
      memcpy(bytes.address() + copied, payload + offset, to_copy);
      copied += to_copy;
      offset += to_copy;
      if (offset == p->len) {
        pbuf* n = p->next;
        bytes_to_ack += p->len;
        // Free the first part of the chain.  Increment the ref count of the
        // next packet in the chain first, so the whole chain doesn't get
        // freed.
        if (n != null) pbuf_ref(n);
        pbuf_free(p);
        // We don't have to check for null because tot_len won't extend past the last packet.
        p = n;
        offset = 0;
      }
    }

    socket->set_read_buffer(p, offset);

    // Notify peer that we finished processing some packets and they can send
    // more on the TCP socket.
    if (socket->tpcb() != null && bytes_to_ack != 0) {
      tcp_recved(socket->tpcb(), bytes_to_ack);
    }

    return array;
  });
}

PRIMITIVE(write) {
  ARGS(SocketResourceGroup, resource_group, LwipSocket, socket, Blob, data, int, from, int, to);

  const uint8* content = data.address();
  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_BOUNDS);

  content += from;
  to -= from;

  if (to == 0) return Smi::from(to);

  CAPTURE4(
      LwipSocket*, socket,
      const uint8_t*, content,
      int, to,
      Process*, process);

  Object* result = resource_group->event_source()->call_on_thread([&]() -> Object* {
    Process* process = capture.process;

    if (capture.socket->error() != ERR_OK) return lwip_error(process, capture.socket->error());
    if (capture.socket->tpcb() == null) return lwip_error(process, ERR_CLSD);

    int to = Utils::min<int>(tcp_sndbuf(capture.socket->tpcb()), capture.to);
    if (to == 0) return Smi::from(-1);

#ifdef TOIT_EC618
    // EC618's lwIP has extra parameters: RAI, exception data, sequence number.
    err_t err = tcp_write(capture.socket->tpcb(), capture.content, to, TCP_WRITE_FLAG_COPY, 0, 0, 0);
#else
    err_t err = tcp_write(capture.socket->tpcb(), capture.content, to, TCP_WRITE_FLAG_COPY);
#endif
    if (err == ERR_OK) {
      // tcp_write only queues data. tcp_output applies Nagle and sends
      // whatever the current window and algorithm permit.
      tcp_output(capture.socket->tpcb());

      capture.socket->set_send_pending(capture.socket->send_pending() + to);
      tcp_sent(capture.socket->tpcb(), LwipSocket::on_wrote);
    } else if (err == ERR_MEM) {
      // If send queue is empty, we know the internal allocation failed. Be sure to
      // trigger GC and retry, as there will be no tcp_sent event.
      if (tcp_sndqueuelen(capture.socket->tpcb()) == 0) FAIL(MALLOC_FAILED);
      // Wait for data being processed.
      return Smi::from(-1);
    } else {
      return lwip_error(process, err);
    }

    return Smi::from(to);
  });

  return result;
}

PRIMITIVE(close_write) {
  ARGS(SocketResourceGroup, resource_group, LwipSocket, socket);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    if (socket->error() != ERR_OK) return lwip_error(process, socket->error());
    socket->mark_send_closed();
    // Already closed in both directions.
    if (socket->tpcb() == null) return process->null_object();

    if (socket->send_pending() > 0) {
      // Write routine already running.
      err_t err = tcp_output(socket->tpcb());
      if (err != ERR_OK) return lwip_error(process, err);
      return process->null_object();
    }

    err_t err = socket->shutdown_write();
    if (err != ERR_OK) return lwip_error(process, err);
    return process->null_object();
  });
}

PRIMITIVE(close) {
  ARGS(SocketResourceGroup, resource_group, LwipSocket, socket);
  resource_group->unregister_resource(socket);
  socket_proxy->clear_external_address();
  return process->null_object();
}

PRIMITIVE(error_number) {
  ARGS(LwipSocket, socket);
  return Smi::from(socket->error());
}

PRIMITIVE(error) {
  ARGS(int, error);
  return lwip_error(process, error);
}

static Object* get_address(LwipSocket* socket, Process* process, bool peer) {
  tcp_pcb* tpcb = socket->tpcb();
  uint32 address = peer ? socket->peer_ip() : socket->local_ip();
  if (tpcb != null) {
    address = ip_addr_get_ip4_u32(peer ? &tpcb->remote_ip : &tpcb->local_ip);
  }
  char buffer[16];
  word length = sprintf(buffer,
                        "%" PRIu32 ".%" PRIu32 ".%" PRIu32 ".%" PRIu32,
                        (address >> 0) & 0xff,
                        (address >> 8) & 0xff,
                        (address >> 16) & 0xff,
                        (address >> 24) & 0xff);
  return  process->allocate_string_or_error(buffer, length);
}

PRIMITIVE(get_option) {
  ARGS(SocketResourceGroup, resource_group, LwipSocket, socket, int, option);
  CAPTURE3(LwipSocket*, socket, int, option, Process*, process);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    Process* process = capture.process;

    if (capture.socket->error() != ERR_OK) return lwip_error(process, capture.socket->error());

    tcp_pcb* tpcb = capture.socket->tpcb();
    switch (capture.option) {
      case TCP_KEEP_ALIVE:
        if (tpcb == null) return lwip_error(process, ERR_CLSD);
        return BOOL(capture.socket->tpcb()->so_options & SOF_KEEPALIVE);

      case TCP_NO_DELAY:
        if (tpcb == null) return lwip_error(process, ERR_CLSD);
        return BOOL(tcp_nagle_disabled(capture.socket->tpcb()));

      case TCP_WINDOW_SIZE:
        return Smi::from(TCP_WND);

      case TCP_SEND_BUFFER:
        return Smi::from(TCP_SND_BUF);

      case TCP_PORT:
        return Smi::from(tpcb != null ? tpcb->local_port : capture.socket->local_port());

      case TCP_PEER_PORT:
        return Smi::from(tpcb != null ? tpcb->remote_port : capture.socket->peer_port());

      case TCP_ADDRESS:
        return get_address(capture.socket, process, false);

      case TCP_PEER_ADDRESS:
        return get_address(capture.socket, process, true);

      default:
        FAIL(UNIMPLEMENTED);
    }
  });
}

PRIMITIVE(set_option) {
  ARGS(SocketResourceGroup, resource_group, LwipSocket, socket, int, option, Object, raw);
  CAPTURE4(LwipSocket*, socket, Object*, raw, int, option, Process*, process);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    Process* process = capture.process;

    if (capture.socket->error() != ERR_OK) return lwip_error(process, capture.socket->error());

    if (capture.socket->tpcb() == null) return lwip_error(process, ERR_CLSD);

    switch (capture.option) {
      case TCP_KEEP_ALIVE:
        if (capture.raw == process->true_object()) {
          capture.socket->tpcb()->so_options |= SOF_KEEPALIVE;
        } else if (capture.raw == process->false_object()) {
          capture.socket->tpcb()->so_options &= ~SOF_KEEPALIVE;
        } else {
          FAIL(WRONG_OBJECT_TYPE);
        }
        break;

      case TCP_NO_DELAY:
        if (capture.raw == process->true_object()) {
          tcp_nagle_disable(capture.socket->tpcb());
          tcp_output(capture.socket->tpcb());
        } else if (capture.raw == process->false_object()) {
          tcp_nagle_enable(capture.socket->tpcb());
        } else {
          FAIL(WRONG_OBJECT_TYPE);
        }
        break;

      case TCP_WINDOW_SIZE:
        if (!is_smi(capture.raw)) FAIL(WRONG_OBJECT_TYPE);
        FAIL(UNIMPLEMENTED);

      default:
        FAIL(UNIMPLEMENTED);
    }

    return process->null_object();
  });
}

PRIMITIVE(gc) {
  ARGS(SocketResourceGroup, group);
  Object* do_gc = group->event_source()->call_on_thread([&]() -> Object* {
    bool result = needs_gc;
    needs_gc = false;
    return BOOL(result);
  });
  if (do_gc == process->true_object()) FAIL(CROSS_PROCESS_GC);
  return process->null_object();
}

} // namespace toit

#endif // defined(TOIT_FREERTOS) && defined(CONFIG_TOIT_ENABLE_IP) || defined(TOIT_USE_LWIP)
