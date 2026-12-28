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

#ifdef TOIT_LINUX

#include <sys/epoll.h>
#include <fcntl.h>
#include <poll.h>
#include <unistd.h>
#include <sys/socket.h>
#include <signal.h>
#include <cerrno>

#include "../objects_inline.h"

#include "epoll_linux.h"

namespace toit {

bool EpollEventSourceBase::start() {
  if (epoll_fd_ != -1) FATAL("already started");
  if (control_write_ != -1) FATAL("already started");

  epoll_fd_ = epoll_create1(EPOLL_CLOEXEC);
  if (epoll_fd_ < 0) {
    FATAL("failed allocating epoll file descriptor: %d", errno)
  }

  int fds[2];
  if (pipe2(fds, O_CLOEXEC | O_NONBLOCK) != 0) {
    FATAL("failed allocating pipe file descriptors: %d", errno)
  }

  control_read_ = fds[0];
  control_write_ = fds[1];

  return spawn();
}

void EpollEventSourceBase::stop() {
  close(control_write_);
  join();
  close(epoll_fd_);
  control_write_ = -1;
  epoll_fd_ = -1;
}


void EpollEventSourceBase::on_register_resource(Locker& locker, Resource* resource) {
  int fd = fd_for_resource(resource);
  epoll_event event = {0, {0}};
  event.events = EPOLLIN | EPOLLOUT | EPOLLET;
  event.data.fd = fd;
  if (epoll_ctl(epoll_fd_, EPOLL_CTL_ADD, fd, &event) == -1) {
    FATAL("failed to add 0x%x to epoll: %d", fd, errno);
  }
}

void EpollEventSourceBase::on_unregister_resource(Locker& locker, Resource* resource) {
  int fd = fd_for_resource(resource);
  if (epoll_ctl(epoll_fd_, EPOLL_CTL_DEL, fd, null) == -1) {
    FATAL("failed to remove 0x%x from epoll: %d", fd, errno);
  }
  on_removed(locker, resource);
}

void EpollEventSourceBase::entry() {
  while (true) {
    // Wait without fetching the event. The resource of an event that was fetched
    // without the lock could be gone by the time we get the lock, and its file
    // descriptor could already belong to a different resource.
    struct pollfd fds[] = {
      { epoll_fd_, POLLIN, 0 },
      { control_read_, 0, 0 },
    };
    if (poll(fds, 2, -1) == -1) {
      if (errno == EINTR) continue;
      FATAL("error waiting for epoll events: %d", errno);
    }

    if (fds[1].revents != 0) {
      // The write end was closed. See `stop`.
      close(control_read_);
      control_read_ = -1;
      return;
    }

    Locker locker(mutex());
    epoll_event event;
    int ready = epoll_wait(epoll_fd_, &event, 1, 0);
    if (ready == -1 && errno != EINTR) {
      FATAL("error fetching epoll events: %d", errno);
    }
    if (ready != 1) continue;
    Resource* r = find_resource_for_fd(locker, event.data.fd);
    if (r != null) dispatch(locker, r, event.events);
  }
}

EpollEventSource* EpollEventSource::instance_ = null;

EpollEventSource::EpollEventSource() : EpollEventSourceBase("Epoll") {
  ASSERT(instance_ == null);
  instance_ = this;

  if (!start()) {
    FATAL("failed to start epoll event source");
  }
}

EpollEventSource::~EpollEventSource() {
  stop();
  instance_ = null;
}

void EpollEventSource::on_removed(Locker& locker, Resource* resource) {
  int fd = fd_for_resource(resource);
  // Closing a serial port can block until its output has been sent.
  Unlocker unlock(locker);
  close(fd);
}

Resource* EpollEventSource::find_resource_for_fd(Locker& locker, int fd) {
  return find_resource_by_id(locker, fd);
}

int EpollEventSource::fd_for_resource(Resource* r) {
  return static_cast<IntResource*>(r)->id();
}

} // namespace toit

#endif // TOIT_LINUX
