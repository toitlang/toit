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

// Some versions of LWIP convert pointers to bools in macros, and so are not
// compatible with this warning.
#pragma GCC diagnostic ignored "-Waddress"

#include "../top.h"

#if (defined(TOIT_FREERTOS) && defined(CONFIG_TOIT_ENABLE_IP)) || defined(TOIT_USE_LWIP)

#include <lwip/udp.h>
#include "lwip/ip_addr.h"
#include <lwip/igmp.h>
#include <lwip/timeouts.h>

#include "../linked.h"
#include "../resource.h"
#include "../objects_inline.h"
#include "../process.h"
#include "../process_group.h"
#include "../vm.h"

#include "../event_sources/lwip_esp32.h"

#include "udp.h"

namespace toit {

// The amount of memory that a socket may use for received packets.
const int MAX_QUEUE_SIZE = 1024 * 8;

// The maximal payload of a UDP packet over IPv4.
const int MAX_PAYLOAD_SIZE = 65535 - 20 - 8;

class Packet : public LinkedFifo<Packet>::Element {
 public:
  Packet(struct pbuf* pbuf, ip_addr_t addr, u16_t port)
      : pbuf_(pbuf)
      , addr_(addr)
      , port_(port) {}

  Packet()
      : pbuf_(null) {}

  ~Packet() {
    clear();
  }

  void clear() {
    if (pbuf_) pbuf_free(pbuf_);
    pbuf_ = null;
  }

  void set(struct pbuf* pbuf, ip_addr_t addr, u16_t port) {
    pbuf_ = pbuf;
    addr_ = addr;
    port_ = port;
  }

  struct pbuf* pbuf() const { return pbuf_; }
  ip_addr_t addr() const { return addr_; }
  u16_t port() const { return port_; }

 private:
  struct pbuf* pbuf_;
  ip_addr_t addr_;
  u16_t port_;
};

class MulticastMembership : public LinkedFifo<MulticastMembership>::Element {
 public:
  explicit MulticastMembership(ip4_addr_t group) : group_(group) {}
  const ip4_addr_t* group() const { return &group_; }

 private:
  ip4_addr_t group_;
};

class UdpSocket : public Resource {
 public:
  TAG(UdpSocket);
  UdpSocket(ResourceGroup* group, udp_pcb* upcb)
    : Resource(group)
    , upcb_(upcb)
    , send_blocked_(false)
    , buffered_bytes_(0) {
    // We can cope with this failing, just means we don't have
    // a spare packet object ready.
    spare_packet_ = _new Packet();
  }

  ~UdpSocket() {
    ASSERT(upcb_ == null);
    ASSERT(packets_.is_empty());
    ASSERT(memberships_.is_empty());
    ASSERT(spare_packet_ == null);
  }

  void tear_down() {
#ifdef TOIT_EC618
    tcpip_untimeout(on_send_unblock, this);
#else
    sys_untimeout(on_send_unblock, this);
#endif
#ifndef TOIT_EC618
    // LwIP doesn't know which socket joined a group.
    while (auto membership = memberships_.remove_first()) {
      igmp_leavegroup(ip_2_ip4(IP_ADDR_ANY), membership->group());
      delete membership;
    }
#endif
    if (upcb_) {
      udp_recv(upcb_, null, null);
      udp_remove(upcb_);
      upcb_ = null;
    }

    // We make sure to delete packets and consequently call pbuf_free() from
    // this tear_down() method that is called on the lwIP task.
    while (auto packet = packets_.remove_first()) {
      delete packet;
    }
    delete spare_packet_;
    spare_packet_ = null;
  }

#ifdef TOIT_EC618
  // EC618's lwIP udp_recv callback returns int instead of void.
  static int on_recv(void* arg, udp_pcb* upcb, pbuf* p, const ip_addr_t* addr, u16_t port) {
    unvoid_cast<UdpSocket*>(arg)->on_recv(p, addr, port);
    return 0;
  }
#else
  static void on_recv(void* arg, udp_pcb* upcb, pbuf* p, const ip_addr_t* addr, u16_t port) {
    unvoid_cast<UdpSocket*>(arg)->on_recv(p, addr, port);
  }
#endif
  void on_recv(pbuf* p, const ip_addr_t* addr, u16_t port);

  void send_state();
  void block_send();
  void unblock_send();

  void set_recv();

  udp_pcb* upcb() { return upcb_; }

#ifndef TOIT_EC618
  err_t join_group(ip4_addr_t group) {
    MulticastMembership* membership = _new MulticastMembership(group);
    if (membership == null) return ERR_MEM;
    err_t err = igmp_joingroup(ip_2_ip4(IP_ADDR_ANY), &group);
    if (err != ERR_OK) {
      delete membership;
      return err;
    }
    memberships_.append(membership);
    return ERR_OK;
  }

  err_t leave_group(ip4_addr_t group) {
    MulticastMembership* membership = memberships_.remove_where([&](MulticastMembership* m) -> bool {
      return ip4_addr_cmp(m->group(), &group);
    });
    if (membership == null) return ERR_VAL;
    delete membership;
    return igmp_leavegroup(ip_2_ip4(IP_ADDR_ANY), &group);
  }
#endif

  // Small packets need much more memory than their payload.
  static int memory_usage(Packet* packet) {
    const int MALLOC_OVERHEAD = 8;
    return packet->pbuf()->tot_len + sizeof(struct pbuf) + sizeof(Packet) + 2 * MALLOC_OVERHEAD;
  }

  void queue_packet(Packet* packet) {
    buffered_bytes_ += memory_usage(packet);
    packets_.append(packet);
  }

  void take_packet() {
    Packet* packet = packets_.remove_first();
    if (packet != null) {
      buffered_bytes_ -= memory_usage(packet);
      if (spare_packet_ == null) {
        packet->clear();
        spare_packet_ = packet;
      } else {
        delete packet;
      }
    }
  }

  Packet* next_packet() {
    return packets_.first();
  }

 private:
  static void on_send_unblock(void* arg) {
    unvoid_cast<UdpSocket*>(arg)->unblock_send();
  }

  udp_pcb* upcb_;
  LinkedFifo<Packet> packets_;
  LinkedFifo<MulticastMembership> memberships_;
  // This often contains a spare packet object, which reduces the frequency of
  // the unfortunate case where we have to drop a packet because we can't
  // allocate this little management struct.
  Packet* spare_packet_;
  bool send_blocked_;
  int buffered_bytes_;
};

class UdpResourceGroup : public ResourceGroup {
 public:
  TAG(UdpResourceGroup);
  UdpResourceGroup(Process* process, LwipEventSource* event_source)
      : ResourceGroup(process, event_source)
      , event_source_(event_source) {}

  LwipEventSource* event_source() { return event_source_; }

 protected:
  virtual void on_unregister_resource(Resource* r) {
    event_source()->call_on_thread([&]() -> Object* {
      r->as<UdpSocket*>()->tear_down();
      return null;
    });
  }

 private:
  LwipEventSource* event_source_;
};

void UdpSocket::on_recv(pbuf* p, const ip_addr_t* addr, u16_t port) {
  // The packet stays here until it is read or the socket is closed, which
  // can be after the network interface that received it is gone.
  pbuf* detached = lwip_detach_pbuf(p);
  if (detached == null) {
    // Drop the packet and trigger a GC.
    pbuf_free(p);
    needs_gc = true;
    send_state();
    return;
  }
  p = detached;

  Packet* packet = spare_packet_;
  spare_packet_ = null;
  if (packet != null) {
    packet->set(p, *addr, port);
  } else {
    packet = _new Packet(p, *addr, port);
  }
  if (packet == null) {
    // The packet object itself is very small, so the allocation will
    // rarely fail.  If it still fails we trigger a GC and drop the
    // UDP packet.
    pbuf_free(p);
    needs_gc = true;
    send_state();
    return;
  }

  queue_packet(packet);
  set_recv();
  send_state();
}

void UdpSocket::set_recv() {
  if (buffered_bytes_ < MAX_QUEUE_SIZE) {
    udp_recv(upcb(), UdpSocket::on_recv, this);
  } else {
    // When too many packets have been received and not picked up by the Toit
    // program, we set the udp_recv to null so that packets are dropped for a
    // while.
    udp_recv(upcb(), null, null);
  }
}

void UdpSocket::send_state() {
  uint32_t state = 0;

  if (!send_blocked_) state |= UDP_WRITE;
  if (!packets_.is_empty()) state |= UDP_READ;
  if (needs_gc) state |= UDP_NEEDS_GC;

  // TODO: Avoid instance usage.
  LwipEventSource::instance()->set_state(this, state);
}

void UdpSocket::block_send() {
  send_blocked_ = true;
#ifdef TOIT_EC618
  if (tcpip_timeout(50, on_send_unblock, this) != ERR_OK) send_blocked_ = false;
#else
  sys_timeout(50, on_send_unblock, this);
#endif
  send_state();
}

void UdpSocket::unblock_send() {
  send_blocked_ = false;
  send_state();
}

MODULE_IMPLEMENTATION(udp, MODULE_UDP)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  UdpResourceGroup* resource_group = _new UdpResourceGroup(process, LwipEventSource::instance());
  if (!resource_group) FAIL(MALLOC_FAILED);

  proxy->set_external_address(resource_group);
  return proxy;
}

PRIMITIVE(create_socket) {
  ARGS(UdpResourceGroup, resource_group);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  CAPTURE2(UdpResourceGroup*, resource_group, Process*, process);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    udp_pcb* upcb = udp_new();
    if (upcb == null) FAIL(MALLOC_FAILED);
    // Match BSD default: IP_MULTICAST_LOOP is ON by default.
#ifndef TOIT_EC618
    udp_set_flags(upcb, UDP_FLAGS_MULTICAST_LOOP);
#endif

    UdpSocket* socket = _new UdpSocket(capture.resource_group, upcb);
    if (socket == null) {
      udp_remove(upcb);
      FAIL(MALLOC_FAILED);
    }

    udp_recv(upcb, UdpSocket::on_recv, socket);

    proxy->set_external_address(socket);

    capture.resource_group->register_resource(socket);
    socket->send_state();

    return proxy;
  });
}

PRIMITIVE(bind_socket) {
  ARGS(UdpResourceGroup, resource_group, UdpSocket, socket, Blob, address, int, port);

  ip_addr_t addr;
  if (address.length() == 4) {
    const uint8_t* a = address.address();
    IP_ADDR4(&addr, a[0], a[1], a[2], a[3]);
  } else {
    FAIL(OUT_OF_BOUNDS);
  }

  CAPTURE4(UdpSocket*, socket, ip_addr_t &, addr, int, port, Process*, process);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    err_t err = udp_bind(capture.socket->upcb(), &capture.addr, capture.port);
    if (err != ERR_OK) return lwip_error(capture.process, err);

    return capture.process->null_object();
  });
}

PRIMITIVE(bind) {
  ARGS(UdpResourceGroup, resource_group, Blob, address, int, port);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  ip_addr_t addr;
  if (address.length() == 4) {
    const uint8_t* a = address.address();
    IP_ADDR4(&addr, a[0], a[1], a[2], a[3]);
  } else {
    FAIL(OUT_OF_BOUNDS);
  }

  CAPTURE4(
      UdpResourceGroup*, resource_group,
      ip_addr_t&, addr,
      int, port,
      Process*, process);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    udp_pcb* upcb = udp_new();
    if (upcb == null) FAIL(MALLOC_FAILED);
    // Match BSD default: IP_MULTICAST_LOOP is ON by default.
#ifndef TOIT_EC618
    udp_set_flags(upcb, UDP_FLAGS_MULTICAST_LOOP);
#endif

    err_t err = udp_bind(upcb, &capture.addr, capture.port);
    if (err != ERR_OK) {
      udp_remove(upcb);
      return lwip_error(capture.process, err);
    }

    UdpSocket* socket = _new UdpSocket(capture.resource_group, upcb);
    if (socket == null) {
      udp_remove(upcb);
      FAIL(MALLOC_FAILED);
    }
    udp_recv(upcb, UdpSocket::on_recv, socket);
    proxy->set_external_address(socket);

    capture.resource_group->register_resource(socket);
    socket->send_state();

    return proxy;
  });
}

PRIMITIVE(connect) {
  ARGS(UdpResourceGroup, resource_group, UdpSocket, socket, Blob, address, int, port);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  ip_addr_t addr;
  if (address.length() == 4) {
    const uint8_t* a = address.address();
    IP_ADDR4(&addr, a[0], a[1], a[2], a[3]);
  } else {
    FAIL(OUT_OF_BOUNDS);
  }

  CAPTURE4(
      UdpSocket*, socket,
      int, port,
      ip_addr_t&, addr,
      Process*, process);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    err_t err = udp_connect(capture.socket->upcb(), &capture.addr, capture.port);
    if (err != ERR_OK) {
      return lwip_error(capture.process, err);
    }

    return capture.process->null_object();
  });
}

PRIMITIVE(receive)  {
  ARGS(UdpResourceGroup, resource_group, UdpSocket, socket, Object, output);

  CAPTURE3(
      Process*, process,
      UdpSocket*, socket,
      Object*, output);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    Packet* packet = capture.socket->next_packet();
    if (packet == null) return Smi::from(-1);

    ByteArray* address = null;
    if (is_array(capture.output)) {
      // TODO: Support IPv6.
      address = capture.process->allocate_byte_array(4);
      if (address == null) {
        return Primitive::mark_as_error(capture.process->program()->allocation_failed());
      }
    }

    pbuf* p = packet->pbuf();
    ByteArray* array = capture.process->allocate_byte_array(p->len);
    if (array == null) {
      return Primitive::mark_as_error(capture.process->program()->allocation_failed());
    }

    memcpy(ByteArray::Bytes(array).address(), p->payload, p->len);

    if (is_array(capture.output)) {
      Array* out = Array::cast(capture.output);
      if (out->length() < 3) FAIL(INVALID_ARGUMENT);
      out->at_put(0, array);
      ip_addr_t addr = packet->addr();
      uint32_t ipv4_address = ip_addr_get_ip4_u32(&addr);
      memcpy(ByteArray::Bytes(address).address(), &ipv4_address, 4);
      out->at_put(1, address);
      out->at_put(2, Smi::from(packet->port()));
    } else {
      capture.output = array;
    }

    capture.socket->take_packet();
    capture.socket->set_recv();
    return capture.output;
  });
}

PRIMITIVE(send) {
  ARGS(UdpResourceGroup, resource_group, UdpSocket, socket, Blob, data, int, from, int, to, Object, address, int, port);

  const uint8* content = data.address();
  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_BOUNDS);

  content += from;
  to -= from;
  // The size of a pbuf has only 16 bits.
  if (to > MAX_PAYLOAD_SIZE) FAIL(OUT_OF_BOUNDS);

  ip_addr_t addr;
  if (address != process->null_object()) {
    Blob address_bytes;
    if (!address->byte_content(process->program(), &address_bytes, STRINGS_OR_BYTE_ARRAYS)) FAIL(WRONG_OBJECT_TYPE);
    if (address_bytes.length() == 4) {
      const uint8_t* a = address_bytes.address();
      IP_ADDR4(&addr, a[0], a[1], a[2], a[3]);
    } else {
      FAIL(OUT_OF_BOUNDS);
    }
  }

  CAPTURE6(
      UdpSocket*, socket,
      int, to,
      ip_addr_t&, addr,
      Process*, process,
      int, port,
      Object*, address);

  Object* result = resource_group->event_source()->call_on_thread([&]() -> Object* {
    pbuf* p = pbuf_alloc(PBUF_TRANSPORT, capture.to, PBUF_REF);
    if (p == NULL) {
      // The pbuf pool is exhausted, not the Toit heap. Don't signal OOM
      // (which would trigger futile GC). Instead, block sends briefly and
      // let the Toit side retry after the pool frees up.
      capture.socket->block_send();
      return Smi::from(-1);
    }
    p->payload = const_cast<uint8_t*>(content);

    err_t err;
    // Don't use is_byte_array() here: the address may be a CoW byte array
    // (class tag INSTANCE_TAG, not BYTE_ARRAY_TAG).  The null check is the
    // correct way to distinguish "has destination" from "use connected peer".
    if (capture.address != capture.process->null_object()) {
      err = udp_sendto(capture.socket->upcb(), p, &capture.addr, capture.port);
    } else {
      err = udp_send(capture.socket->upcb(), p);
    }
    pbuf_free(p);

    if (err == ERR_MEM) {
      // ERR_MEM from udp_sendto/udp_send means lwip's internal buffer pools
      // are exhausted, not the Toit heap. Retry after a short delay.
      capture.socket->block_send();
      return Smi::from(-1);
    }
    if (err != ERR_OK) {
      return lwip_error(capture.process, err);
    }

    return Smi::from(capture.to);
  });

  return result;
}

PRIMITIVE(close) {
  ARGS(UdpResourceGroup, resource_group, UdpSocket, socket);

  resource_group->unregister_resource(socket);

  socket_proxy->clear_external_address();

  return process->null_object();
}

PRIMITIVE(error_number) {
  ARGS(ByteArray, socket_proxy);
  USE(socket_proxy);

  FAIL(WRONG_OBJECT_TYPE);
}

static Object* get_address_or_error(UdpSocket* socket, Process* process, bool peer) {
  uint32_t address = peer ?
    ip_addr_get_ip4_u32(&socket->upcb()->remote_ip) :
    ip_addr_get_ip4_u32(&socket->upcb()->local_ip);
  char buffer[16];
  word length = sprintf(buffer,
                        "%" PRIu32 ".%" PRIu32 ".%" PRIu32 ".%" PRIu32,
                        (address >> 0) & 0xff,
                        (address >> 8) & 0xff,
                        (address >> 16) & 0xff,
                        (address >> 24) & 0xff);
  return process->allocate_string_or_error(buffer, length);
}

PRIMITIVE(get_option) {
  ARGS(UdpResourceGroup, resource_group, UdpSocket, socket, int, option);
  CAPTURE3(UdpSocket*, socket, int, option, Process*, process);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    switch (capture.option) {
      case UDP_PORT:
        return Smi::from(capture.socket->upcb()->local_port);

      case UDP_ADDRESS:
        return get_address_or_error(capture.socket, capture.process, false);

      case UDP_BROADCAST:
        return BOOL(capture.socket->upcb()->so_options & SOF_BROADCAST);

      case UDP_MULTICAST_LOOPBACK:
        return BOOL(capture.socket->upcb()->flags & UDP_FLAGS_MULTICAST_LOOP);

      case UDP_MULTICAST_TTL:
#ifdef TOIT_EC618
        return Smi::from(0);  // Multicast is not supported on EC618.
#else
        return Smi::from(capture.socket->upcb()->mcast_ttl);
#endif

      case UDP_MULTICAST_IF: {
#ifdef TOIT_EC618
        FAIL(UNIMPLEMENTED);
#else
        ip4_addr_t addr4 = capture.socket->upcb()->mcast_ip4;
        ByteArray* result = capture.process->allocate_byte_array(4);
        if (result == null) FAIL(ALLOCATION_FAILED);
        ByteArray::Bytes bytes(result);
        uint32_t raw = ip4_addr_get_u32(&addr4);
        memcpy(bytes.address(), &raw, 4);
        return result;
#endif
      }

      case UDP_REUSE_ADDRESS:
        return BOOL(capture.socket->upcb()->so_options & SOF_REUSEADDR);

      default:
        FAIL(UNIMPLEMENTED);
    }
  });
}

static Object* set_bool_bit(Object* raw, Process* process, uint8_t& target, uint8_t mask) {
  if (raw == process->true_object()) {
    target |= mask;
  } else if (raw == process->false_object()) {
    target &= ~mask;
  } else {
    FAIL(WRONG_OBJECT_TYPE);
  }

  return null;
}

PRIMITIVE(set_option) {
  ARGS(UdpResourceGroup, resource_group, UdpSocket, socket, int, option, Object, raw);
  CAPTURE4(
      UdpSocket*, socket,
      int, option,
      Object*, raw,
      Process*, process);

  return resource_group->event_source()->call_on_thread([&]() -> Object* {
    Object* result = null;
    switch (capture.option) {
      case UDP_BROADCAST:
        result = set_bool_bit(capture.raw, capture.process, capture.socket->upcb()->so_options, SOF_BROADCAST);
        break;

      case UDP_MULTICAST_MEMBERSHIP: {
        Blob bytes;
        if (!capture.raw->byte_content(capture.process->program(), &bytes, STRINGS_OR_BYTE_ARRAYS)) {
          FAIL(WRONG_OBJECT_TYPE);
        }
        if (bytes.length() != 4) {
          FAIL(OUT_OF_BOUNDS);
        }
        ip_addr_t group_addr;
        const uint8* a = bytes.address();
        IP_ADDR4(&group_addr, a[0], a[1], a[2], a[3]);
#ifdef TOIT_EC618
        err_t err = ERR_VAL;  // Multicast is not supported on EC618.
#else
        err_t err = capture.socket->join_group(*ip_2_ip4(&group_addr));
#endif
        if (err != ERR_OK) return lwip_error(capture.process, err);
        break;
      }

      case UDP_MULTICAST_LEAVE: {
        Blob bytes;
        if (!capture.raw->byte_content(capture.process->program(), &bytes, STRINGS_OR_BYTE_ARRAYS)) {
          FAIL(WRONG_OBJECT_TYPE);
        }
        if (bytes.length() != 4) {
          FAIL(OUT_OF_BOUNDS);
        }
        ip_addr_t group_addr;
        const uint8* a = bytes.address();
        IP_ADDR4(&group_addr, a[0], a[1], a[2], a[3]);
#ifdef TOIT_EC618
        err_t err = ERR_VAL;  // Multicast is not supported on EC618.
#else
        err_t err = capture.socket->leave_group(*ip_2_ip4(&group_addr));
#endif
        if (err != ERR_OK) return lwip_error(capture.process, err);
        break;
      }

      case UDP_MULTICAST_LOOPBACK: {
        // UDP_FLAGS_MULTICAST_LOOP matches the bit used by calls to udp_set_flags/udp_clear_flags.
        result = set_bool_bit(capture.raw, capture.process, capture.socket->upcb()->flags, UDP_FLAGS_MULTICAST_LOOP);
        break;
      }

      case UDP_MULTICAST_TTL: {
        if (!is_smi(capture.raw)) FAIL(WRONG_OBJECT_TYPE);
        int value = Smi::value(Smi::cast(capture.raw));
#ifndef TOIT_EC618
        capture.socket->upcb()->mcast_ttl = value;
#else
        USE(value);
#endif
        break;
      }

      case UDP_MULTICAST_IF: {
#ifdef TOIT_EC618
        FAIL(UNIMPLEMENTED);
#else
        Blob bytes;
        if (!capture.raw->byte_content(capture.process->program(), &bytes, STRINGS_OR_BYTE_ARRAYS)) {
          FAIL(WRONG_OBJECT_TYPE);
        }
        if (bytes.length() != 4) {
          FAIL(OUT_OF_BOUNDS);
        }
        ip4_addr_t addr4;
        IP4_ADDR(&addr4, bytes.address()[0], bytes.address()[1], bytes.address()[2], bytes.address()[3]);
        udp_set_multicast_netif_addr(capture.socket->upcb(), &addr4);
        break;
#endif
      }

      // LwIP might not support SO_REUSEPORT distinct from SO_REUSEADDR, or it
      // might be same bit. Often SOF_REUSEADDR is used for both. We'll map it
      // to REUSEADDR if REUSEPORT isn't defined, or just use REUSEADDR. But for
      // correctness, let's just do same as REUSEADDR if not explicitly
      // different. Actually checking LwIP source, often SOF_REUSEADDR is
      // enough.
      case UDP_REUSE_PORT:
      case UDP_REUSE_ADDRESS:
        result = set_bool_bit(capture.raw, capture.process, capture.socket->upcb()->so_options, SOF_REUSEADDR);
        break;

      default:
        FAIL(UNIMPLEMENTED);
    }

    if (result != null) return result;

    return capture.process->null_object();
  });
}

PRIMITIVE(gc) {
  ARGS(UdpResourceGroup, group);
  Object* do_gc = group->event_source()->call_on_thread([&]() -> Object* {
    bool result = needs_gc;
    needs_gc = false;
    return BOOL(result);
  });
  if (do_gc == process->true_object()) FAIL(CROSS_PROCESS_GC);
  return process->null_object();
}

} // namespace toit

#endif // (defined(TOIT_FREERTOS) && defined(CONFIG_TOIT_ENABLE_IP)) || defined(TOIT_USE_LWIP)
