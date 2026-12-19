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

#ifdef TOIT_BSD

#include <errno.h>
#include <fcntl.h>
#include <netdb.h>
#include <netinet/in.h>
#include <netinet/tcp.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/types.h>
#include <unistd.h>

#include "../resource.h"
#include "../objects.h"
#include "../objects_inline.h"
#include "../os.h"
#include "../primitive.h"
#include "../process_group.h"
#include "../process.h"
#include "../vm.h"

#include "../event_sources/kqueue_bsd.h"

#include "udp.h"

namespace toit {

static bool mark_non_blocking(int fd) {
  int flags = fcntl(fd, F_GETFL, 0);
  if (flags == -1) return false;
  return fcntl(fd, F_SETFL, flags | O_NONBLOCK) != -1;
}

static void close_keep_errno(int fd) {
  int err = errno;
  close(fd);
  errno = err;
}

class UdpResourceGroup : public ResourceGroup {
 public:
  TAG(UdpResourceGroup);
  UdpResourceGroup(Process* process, EventSource* event_source) : ResourceGroup(process, event_source) {}

  int create_socket() {
    // TODO: Get domain from address.
    int unix_domain = AF_INET;
    int unix_type = SOCK_DGRAM;

    int id = socket(unix_domain, unix_type, IPPROTO_UDP);
    if (id == -1) return -1;

    if (!mark_non_blocking(id)) {
      close_keep_errno(id);
      return -1;
    }

    int yes = 1;
    if (setsockopt(id, SOL_SOCKET, SO_REUSEADDR, &yes, sizeof(yes)) == -1) {
      close_keep_errno(id);
      return -1;
    }

    return id;
  }

  void close_socket(int id) {
    unregister_id(id);
  }

 private:
  uint32_t on_event(Resource* resource, word data, uint32_t state) {
    return static_on_event(data, state);
  }

  static uint32_t static_on_event(word data, uint32_t state) {
    struct kevent* event = reinterpret_cast<struct kevent*>(data);

    if (event->filter == EVFILT_READ) {
      state |= UDP_READ;
      if (event->fflags != 0) {
        state |= UDP_ERROR;
      }
    }

    if (event->filter == EVFILT_WRITE) {
      state |= UDP_WRITE;
      if (event->fflags != 0) {
        state |= UDP_ERROR;
      }
    }

    return state;
  }
};

MODULE_IMPLEMENTATION(udp, MODULE_UDP)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  UdpResourceGroup* resource_group = _new UdpResourceGroup(process, KQueueEventSource::instance());
  if (!resource_group) FAIL(MALLOC_FAILED);

  proxy->set_external_address(resource_group);
  return proxy;
}

PRIMITIVE(create_socket) {
  ARGS(UdpResourceGroup, resource_group);

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  // Allocate the resource first: the primitive is called again from the
  // start when it fails for want of memory, and the socket would leak.
  IntResource* resource = _new IntResource(resource_group, -1);
  if (resource == null) FAIL(MALLOC_FAILED);

  int id = resource_group->create_socket();
  if (id == -1) {
    int error = errno;
    delete resource;
    return Primitive::os_error(error, process);
  }

  resource->set_id(id);
  resource_group->register_resource(resource);
  resource_proxy->set_external_address(resource);
  return resource_proxy;
}

PRIMITIVE(bind_socket) {
  ARGS(ByteArray, proxy, IntResource, connection_resource, Blob, address, int, port);
  if (address.length() != 4) FAIL(OUT_OF_BOUNDS);
  USE(proxy);
  int fd = connection_resource->id();

  struct sockaddr_in addr;
  socklen_t size = sizeof(sockaddr);
  bzero((char*)&addr, size);
  addr.sin_family = AF_INET;
  memcpy(&addr.sin_addr.s_addr, address.address(), address.length());
  addr.sin_port = htons(port);
  if (bind(fd, reinterpret_cast<struct sockaddr*>(&addr), size) != 0) {
    return Primitive::os_error(errno, process);
  }

  return process->null_object();
}

PRIMITIVE(bind) {
  ARGS(UdpResourceGroup, resource_group, Blob, address, int, port);
  if (address.length() != 4) FAIL(OUT_OF_BOUNDS);

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);

  // Allocate the resource first: the primitive is called again from the
  // start when it fails for want of memory, and the socket would leak.
  IntResource* resource = _new IntResource(resource_group, -1);
  if (resource == null) FAIL(MALLOC_FAILED);

  int id = resource_group->create_socket();
  if (id == -1) {
    int error = errno;
    delete resource;
    return Primitive::os_error(error, process);
  }

  struct sockaddr_in addr;
  socklen_t size = sizeof(sockaddr);
  bzero((char*)&addr, size);
  addr.sin_family = AF_INET;
  memcpy(&addr.sin_addr.s_addr, address.address(), address.length());
  addr.sin_port = htons(port);
  if (bind(id, reinterpret_cast<struct sockaddr*>(&addr), size) != 0) {
    // Not registered yet: closed here, once.
    int error = errno;
    close(id);
    delete resource;
    return Primitive::os_error(error, process);
  }

  resource->set_id(id);
  resource_group->register_resource(resource);
  resource_proxy->set_external_address(resource);
  return resource_proxy;
}

PRIMITIVE(connect) {
  ARGS(ByteArray, proxy, IntResource, connection, Blob, address, int, port);
  if (address.length() != 4) FAIL(OUT_OF_BOUNDS);
  USE(proxy);
  int fd = connection->id();

  struct sockaddr_in addr;
  socklen_t size = sizeof(sockaddr);
  bzero((char*)&addr, size);
  addr.sin_family = AF_INET;
  memcpy(&addr.sin_addr.s_addr, address.address(), address.length());
  addr.sin_port = htons(port);
  if (connect(fd, reinterpret_cast<struct sockaddr*>(&addr), size) != 0) {
    return Primitive::os_error(errno, process);
  }

  return connection_proxy;
}

PRIMITIVE(receive) {
  ARGS(ByteArray, proxy, IntResource, connection, Object, output);
  USE(proxy);
  int fd = connection->id();

  // TODO: Support IPv6.
  ByteArray* address = null;
  if (is_array(output)) {
    address = process->allocate_byte_array(4);
    if (address == null) FAIL(ALLOCATION_FAILED);
  }

  uint8_t peek[64 * 1024];
  int available = recv(fd, peek, sizeof(peek), MSG_PEEK);
  if (available == -1) {
    if (errno == EWOULDBLOCK) return Smi::from(-1);
    return Primitive::os_error(errno, process);
  }

  ByteArray* array = process->allocate_byte_array(available);
  if (array == null) FAIL(ALLOCATION_FAILED);

  char buffer[available];

  struct sockaddr_in addr;
  bzero(&addr, sizeof(addr));
  socklen_t addr_len = sizeof(addr);
  int read = recvfrom(fd, buffer, available, 0, reinterpret_cast<sockaddr*>(&addr), &addr_len);
  if (read == -1) {
    if (errno == EWOULDBLOCK) return Smi::from(-1);
    return Primitive::os_error(errno, process);
  }
  if (read == 0) return process->null_object();

  ASSERT(read == available);
  memcpy(ByteArray::Bytes(array).address(), buffer, read);

  if (is_array(output)) {
    Array* out = Array::cast(output);
    if (out->length() < 3) FAIL(INVALID_ARGUMENT);
    out->at_put(0, array);
    memcpy(ByteArray::Bytes(address).address(), &addr.sin_addr.s_addr, 4);
    out->at_put(1, address);
    out->at_put(2, Smi::from(ntohs(addr.sin_port)));
    return out;
  }

  return array;
}

PRIMITIVE(send) {
  ARGS(ByteArray, proxy, IntResource, connection_resource, Blob, data, int, from, int, to, Object, address, int, port);
  USE(proxy);
  int fd = connection_resource->id();

  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_BOUNDS);

  struct sockaddr_in addr_in;
  struct sockaddr* addr = null;
  size_t size = 0;
  if (address != process->null_object()) {
    bzero((char*)&addr_in, sizeof(addr_in));
    addr_in.sin_family = AF_INET;
    Blob address_bytes;
    if (!address->byte_content(process->program(), &address_bytes, STRINGS_OR_BYTE_ARRAYS)) FAIL(WRONG_OBJECT_TYPE);
    if (address_bytes.length() != 4) FAIL(OUT_OF_BOUNDS);
    memcpy(&addr_in.sin_addr.s_addr, address_bytes.address(), address_bytes.length());
    addr_in.sin_port = htons(port);
    addr = reinterpret_cast<struct sockaddr*>(&addr_in);
    size = sizeof(addr_in);
  }

  int wrote = sendto(fd, data.address() + from, to - from, 0, addr, size);
  if (wrote == -1) {
    if (errno == EWOULDBLOCK) return Smi::from(0);
    return Primitive::os_error(errno, process);
  }

  return Smi::from(wrote);
}

static Object* get_address_or_error(int id, Process* process, bool peer) {
  struct sockaddr_in sin;
  socklen_t len = sizeof(sin);
  int result = peer ?
      getpeername(id, (struct sockaddr *)&sin, &len) :
      getsockname(id, (struct sockaddr *)&sin, &len);

  if (result != 0) return Primitive::os_error(errno, process);
  char buffer[16];
  uint32_t addr_word = ntohl(sin.sin_addr.s_addr);
  snprintf(buffer, sizeof(buffer), "%d.%d.%d.%d",
      (addr_word >> 24) & 0xff,
      (addr_word >> 16) & 0xff,
      (addr_word >> 8) & 0xff,
      (addr_word >> 0) & 0xff);
  buffer[sizeof(buffer) - 1] = '\0';
  return process->allocate_string_or_error(buffer, strlen(buffer));
}

static Object* get_port_or_error(int id, Process* process, bool peer) {
  struct sockaddr_in sin;
  socklen_t len = sizeof(sin);
  int result = peer ?
      getpeername(id, (struct sockaddr *)&sin, &len) :
      getsockname(id, (struct sockaddr *)&sin, &len);
  if (result != 0) return Primitive::os_error(errno, process);
  return Smi::from(ntohs(sin.sin_port));
}

static Object* get_bool_option(int fd, int level, int optname, Process* process) {
  int value = 0;
  socklen_t size = sizeof(value);
  if (getsockopt(fd, level, optname, &value, &size) == -1) {
    return Primitive::os_error(errno, process);
  }
  return BOOL(value != 0);
}

static Object* get_int_option(int fd, int level, int optname, Process* process) {
  int value = 0;
  socklen_t size = sizeof(value);
  if (getsockopt(fd, level, optname, &value, &size) == -1) {
    return Primitive::os_error(errno, process);
  }
  return Smi::from(value);
}

PRIMITIVE(get_option) {
  ARGS(ByteArray, proxy, IntResource, connection_resource, int, option);
  USE(proxy);
  int fd = connection_resource->id();

  switch (option) {
    case UDP_ADDRESS:
      return get_address_or_error(fd, process, false);

    case UDP_PORT:
      return get_port_or_error(fd, process, false);

    case UDP_BROADCAST:
      return get_bool_option(fd, SOL_SOCKET, SO_BROADCAST, process);

    case UDP_MULTICAST_LOOPBACK:
      return get_bool_option(fd, IPPROTO_IP, IP_MULTICAST_LOOP, process);

    case UDP_MULTICAST_TTL:
      return get_int_option(fd, IPPROTO_IP, IP_MULTICAST_TTL, process);

    case UDP_MULTICAST_IF: {
      struct in_addr addr;
      socklen_t len = sizeof(addr);
      if (getsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &addr, &len) == -1) {
        return Primitive::os_error(errno, process);
      }
      // Return the 4-byte address as a byte array.
      ByteArray* result = process->allocate_byte_array(4);
      if (result == null) FAIL(ALLOCATION_FAILED);
      ByteArray::Bytes bytes(result);
      memcpy(bytes.address(), &addr.s_addr, 4);
      return result;
    }

    case UDP_REUSE_ADDRESS:
      return get_bool_option(fd, SOL_SOCKET, SO_REUSEADDR, process);

    case UDP_REUSE_PORT:
      return get_bool_option(fd, SOL_SOCKET, SO_REUSEPORT, process);

    default:
      FAIL(UNIMPLEMENTED);
  }
}

static Object* set_bool_option(int fd, int level, int optname, Object* raw, Process* process) {
  int value = 0;
  if (raw == process->true_object()) {
    value = 1;
  } else if (raw != process->false_object()) {
    FAIL(WRONG_OBJECT_TYPE);
  }
  if (setsockopt(fd, level, optname, &value, sizeof(value)) == -1) {
    return Primitive::os_error(errno, process);
  }
  return null;
}

static Object* set_int_option(int fd, int level, int optname, Object* raw, Process* process) {
  if (!is_smi(raw)) FAIL(WRONG_OBJECT_TYPE);
  int value = Smi::value(Smi::cast(raw));
  if (setsockopt(fd, level, optname, &value, sizeof(value)) == -1) {
    return Primitive::os_error(errno, process);
  }
  return null;
}

PRIMITIVE(set_option) {
  ARGS(ByteArray, proxy, IntResource, connection_resource, int, option, Object, raw);
  USE(proxy);
  int fd = connection_resource->id();
  Object* result = null;

  switch (option) {
    case UDP_BROADCAST:
      result = set_bool_option(fd, SOL_SOCKET, SO_BROADCAST, raw, process);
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
      if (setsockopt(fd, IPPROTO_IP, IP_ADD_MEMBERSHIP, &mreq, sizeof(mreq)) == -1) {
        return Primitive::os_error(errno, process);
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
      if (setsockopt(fd, IPPROTO_IP, IP_DROP_MEMBERSHIP, &mreq, sizeof(mreq)) == -1) {
        return Primitive::os_error(errno, process);
      }
      break;
    }

    case UDP_MULTICAST_LOOPBACK:
      result = set_bool_option(fd, IPPROTO_IP, IP_MULTICAST_LOOP, raw, process);
      break;

    case UDP_MULTICAST_TTL:
      result = set_int_option(fd, IPPROTO_IP, IP_MULTICAST_TTL, raw, process);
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
      if (setsockopt(fd, IPPROTO_IP, IP_MULTICAST_IF, &addr, sizeof(addr)) == -1) {
        return Primitive::os_error(errno, process);
      }
      break;
    }

    case UDP_REUSE_ADDRESS:
      result = set_bool_option(fd, SOL_SOCKET, SO_REUSEADDR, raw, process);
      break;

    case UDP_REUSE_PORT:
      result = set_bool_option(fd, SOL_SOCKET, SO_REUSEPORT, raw, process);
      break;

    default:
      FAIL(UNIMPLEMENTED);
  }

  if (result != null) return result;

  return process->null_object();
}

PRIMITIVE(error_number) {
  ARGS(IntResource, connection);
  int fd = connection->id();

  int error = 0;
  socklen_t errlen = sizeof(error);
  if (getsockopt(fd, SOL_SOCKET, SO_ERROR, &error, &errlen) != 0) {
    error = errno;
  }
  return Smi::from(error);
}

PRIMITIVE(close) {
  ARGS(UdpResourceGroup, resource_group, IntResource, connection_resource);
  int fd = connection_resource->id();

  resource_group->close_socket(fd);

  connection_resource_proxy->clear_external_address();

  return process->null_object();
}

PRIMITIVE(gc) {
  // Malloc never fails on Mac so we should never try to trigger a GC.
  UNREACHABLE();
}

} // namespace toit

#endif // TOIT_BSD
