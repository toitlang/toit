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
#include <poll.h>
#include <sys/event.h>
#include <sys/ioctl.h>
#include <sys/socket.h>
#include <sys/time.h>
#include <sys/types.h>
#include <unistd.h>

#include "../objects_inline.h"

#include "kqueue_bsd.h"

namespace toit {

static bool is_writable_fd(int fd) {
  if (fd <= 0) return false;
  int flags = fcntl(fd, F_GETFL, 0);
  return flags == -1 || (flags & O_ACCMODE) != O_RDONLY;
}

KQueueEventSource* KQueueEventSource::instance_ = null;

KQueueEventSource::KQueueEventSource()
    : EventSource("KQueue")
    , Thread("KQueue") {
  ASSERT(instance_ == null);
  instance_ = this;

  kqueue_fd_ = kqueue();
  if (kqueue_fd_ < 0) {
    FATAL("failed allocating kqueue file descriptor: %d", errno);
  }
  fcntl(kqueue_fd_, F_SETFD, FD_CLOEXEC);

  int fds[2];
  if (pipe(fds) != 0) {
    FATAL("failed allocating pipe file descriptors: %d", errno);
  }
  fcntl(fds[0], F_SETFD, FD_CLOEXEC);
  fcntl(fds[1], F_SETFD, FD_CLOEXEC);

  // If a subprocess inherited the write end, then closing it here wouldn't stop
  // the event thread.
  for (int fd : fds) {
    if (fcntl(fd, F_SETFD, FD_CLOEXEC) == -1) {
      FATAL("failed configuring pipe file descriptors: %d", errno)
    }
  }

  control_read_ = fds[0];
  control_write_ = fds[1];

  spawn();
}

KQueueEventSource::~KQueueEventSource() {
  close(control_write_);
  join();
  close(kqueue_fd_);

  instance_ = null;
}

void KQueueEventSource::on_register_resource(Locker& locker, Resource* r) {
  int id = static_cast<IntResource*>(r)->id();
  struct kevent event;
  EV_SET(&event, id, EVFILT_READ, EV_ADD | EV_CLEAR, 0, 0, null);
  int ret = kevent(kqueue_fd_, &event, 1, null, 0, null);
  if (ret != 0) FATAL("failed adding event/read: %d for id %d (errno %d)", ret, id, errno);

  if (is_writable_fd(id)) {
    EV_SET(&event, id, EVFILT_WRITE, EV_ADD | EV_CLEAR, 0, 0, null);
    ret = kevent(kqueue_fd_, &event, 1, null, 0, null);
    if (ret != 0) FATAL("failed adding event/write: %d for id %d (errno %d)", ret, id, errno);
  }
}

void KQueueEventSource::on_unregister_resource(Locker& locker, Resource* r) {
  int id = static_cast<IntResource*>(r)->id();
  struct kevent event;
  EV_SET(&event, id, EVFILT_READ, EV_DELETE, 0, 0, null);
  int ret = kevent(kqueue_fd_, &event, 1, null, 0, null);
  // The system removes the events itself if it revokes the file descriptor, for
  // example when a terminal is closed.
  if (ret != 0 && errno != ENOENT) FATAL("failed removing event/read: %d for id %d (errno %d)", ret, id, errno);

  if (is_writable_fd(id)) {
    EV_SET(&event, id, EVFILT_WRITE, EV_DELETE, 0, 0, null);
    ret = kevent(kqueue_fd_, &event, 1, null, 0, null);
    if (ret != 0 && errno != ENOENT) FATAL("failed removing event/write: %d for id %d (errno %d)", ret, id, errno);
  }
  // Closing a serial port can block until its output has been sent.
  Unlocker unlock(locker);
  close(id);
}

void KQueueEventSource::entry() {
  while (true) {
    // Wait without fetching the event. The resource of an event that was fetched
    // without the lock could be gone by the time we get the lock, and its file
    // descriptor could already belong to a different resource.
    struct pollfd fds[] = {
      { kqueue_fd_, POLLIN, 0 },
      { control_read_, POLLIN, 0 },
    };
    if (poll(fds, 2, -1) == -1) {
      if (errno == EINTR) continue;
      FATAL("error waiting for kqueue events: %d", errno);
    }

    if (fds[1].revents != 0) {
      // The write end was closed. See `~KQueueEventSource`.
      close(control_read_);
      control_read_ = -1;
      return;
    }

    Locker locker(mutex());
    struct kevent event;
    struct timespec timeout = { 0, 0 };
    int ready = kevent(kqueue_fd_, null, 0, &event, 1, &timeout);
    if (ready == -1 && errno != EINTR) {
      FATAL("error fetching kqueue events: %d", errno);
    }
    if (ready != 1) continue;
    Resource* r = find_resource_by_id(locker, event.ident);
    if (r != null) dispatch(locker, r, reinterpret_cast<word>(&event));
  }
}

} // namespace toit

#endif // TOIT_BSD
