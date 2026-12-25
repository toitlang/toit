// Copyright (C) 2026 Toit contributors.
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

#ifdef TOIT_LINUX

#include <errno.h>
#include <fcntl.h>
// Older versions of linux/if.h need the types of sys/socket.h.
#include <sys/socket.h>
#include <linux/if.h>
#include <linux/if_tun.h>
#include <sys/epoll.h>
#include <sys/ioctl.h>
#include <unistd.h>

#include "../event_sources/epoll_linux.h"
#include "../objects.h"
#include "../objects_inline.h"
#include "../primitive.h"
#include "../process.h"
#include "../resource.h"

namespace toit {

enum {
  TAP_READ = 1 << 0,
  TAP_WRITE = 1 << 1,
  TAP_CLOSE = 1 << 2,
  TAP_ERROR = 1 << 3,
};

class TapResourceGroup : public ResourceGroup {
public:
  TAG(TapResourceGroup);

  explicit TapResourceGroup(Process *process)
      : ResourceGroup(process, EpollEventSource::instance()) {}

protected:
  uint32_t on_event(Resource *resource, word data, uint32_t state) override {
    USE(resource);
    if (data & EPOLLIN)
      state |= TAP_READ;
    if (data & EPOLLOUT)
      state |= TAP_WRITE;
    if (data & EPOLLHUP)
      state |= TAP_CLOSE;
    if (data & EPOLLERR)
      state |= TAP_ERROR;
    return state;
  }
};

static void close_keep_errno(int fd) {
  int error = errno;
  close(fd);
  errno = error;
}

MODULE_IMPLEMENTATION(tap, MODULE_TAP)

PRIMITIVE(init) {
  ByteArray *proxy = process->object_heap()->allocate_proxy();
  if (proxy == null)
    FAIL(ALLOCATION_FAILED);

  TapResourceGroup *group = _new TapResourceGroup(process);
  if (group == null)
    FAIL(MALLOC_FAILED);

  proxy->set_external_address(group);
  return proxy;
}

// Returns [resource, actual interface name, MTU].
PRIMITIVE(open) {
  ARGS(TapResourceGroup, group, cstring, interface_name);

  if (interface_name == null || interface_name[0] == '\0')
    FAIL(INVALID_ARGUMENT);
  if (strlen(interface_name) >= IFNAMSIZ)
    FAIL(INVALID_ARGUMENT);

  ByteArray *resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null)
    FAIL(ALLOCATION_FAILED);
  Array *result =
      process->object_heap()->allocate_array(3, process->null_object());
  if (result == null)
    FAIL(ALLOCATION_FAILED);

  int fd = ::open("/dev/net/tun", O_RDWR | O_NONBLOCK | O_CLOEXEC);
  if (fd < 0)
    return Primitive::os_error(errno, process);

  struct ifreq request = {};
  request.ifr_flags = IFF_TAP | IFF_NO_PI;
  strncpy(request.ifr_name, interface_name, IFNAMSIZ - 1);
  if (ioctl(fd, TUNSETIFF, &request) < 0) {
    close_keep_errno(fd);
    return Primitive::os_error(errno, process);
  }

  int control = socket(AF_INET, SOCK_DGRAM | SOCK_CLOEXEC, 0);
  if (control < 0) {
    close_keep_errno(fd);
    return Primitive::os_error(errno, process);
  }

  struct ifreq mtu_request = {};
  strncpy(mtu_request.ifr_name, request.ifr_name, IFNAMSIZ - 1);
  if (ioctl(control, SIOCGIFMTU, &mtu_request) < 0) {
    close_keep_errno(control);
    close_keep_errno(fd);
    return Primitive::os_error(errno, process);
  }
  close(control);

  String *actual_name = process->allocate_string(request.ifr_name);
  if (actual_name == null) {
    close(fd);
    FAIL(ALLOCATION_FAILED);
  }

  IntResource *resource = group->register_id(fd);
  if (resource == null) {
    close(fd);
    FAIL(MALLOC_FAILED);
  }
  resource_proxy->set_external_address(resource);

  result->at_put(0, resource_proxy);
  result->at_put(1, actual_name);
  result->at_put(2, Smi::from(mtu_request.ifr_mtu));
  return result;
}

PRIMITIVE(close) {
  ARGS(TapResourceGroup, group, IntResource, resource);

  group->unregister_resource(resource);
  resource_proxy->clear_external_address();
  return process->null_object();
}

PRIMITIVE(read) {
  ARGS(IntResource, resource, int, capacity);

  if (capacity < 14 || capacity > 0xffff)
    FAIL(INVALID_ARGUMENT);

  ByteArray *result =
      process->allocate_byte_array(capacity, /*force_external*/ true);
  if (result == null)
    FAIL(ALLOCATION_FAILED);

  int received;
  do {
    received =
        ::read(resource->id(), ByteArray::Bytes(result).borrowed_address(), capacity);
  } while (received < 0 && errno == EINTR);

  if (received < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK)
      return Smi::from(-1);
    return Primitive::os_error(errno, process);
  }
  if (received == 0)
    return process->null_object();

  result->resize_external(process, received);
  return result;
}

PRIMITIVE(write) {
  ARGS(IntResource, resource, Blob, data, int, from, int, to);

  if (from < 0 || from > to || to > data.length())
    FAIL(OUT_OF_BOUNDS);

  int written;
  do {
    written = ::write(resource->id(), data.borrowed_address() + from, to - from);
  } while (written < 0 && errno == EINTR);

  if (written < 0) {
    if (errno == EAGAIN || errno == EWOULDBLOCK)
      return Smi::from(0);
    return Primitive::os_error(errno, process);
  }
  return Smi::from(written);
}

} // namespace toit

#endif // TOIT_LINUX
