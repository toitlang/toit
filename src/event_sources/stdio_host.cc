// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

#include "../top.h"

#if !defined(TOIT_EMBEDDED)

#ifndef TOIT_WINDOWS
#include <errno.h>
#include <poll.h>
#include <unistd.h>
#endif

#ifdef TOIT_WINDOWS
#include "stdin_win.h"
#endif
#include "stdio_host.h"

namespace toit {

static const word STDIN_READ_EVENT = 1 << 0;

StdinEventSource* StdinEventSource::instance_ = null;

StdinEventSource::StdinEventSource()
    : LazyEventSource("Stdin", 1)
    , Thread("Stdin")
    , changed_(OS::allocate_condition_variable(mutex())) {
  ASSERT(instance_ == null);
  instance_ = this;
}

StdinEventSource::~StdinEventSource() {
  OS::dispose(changed_);
  instance_ = null;
}

bool StdinEventSource::start() {
  stopping_ = false;
  reading_ = false;
  size_ = -1;
  error_ = 0;
#ifdef TOIT_WINDOWS
  input_event_ = CreateEvent(NULL, true, false, NULL);
  if (input_event_ == NULL) return false;
  HANDLE input = GetStdHandle(STD_INPUT_HANDLE);
  HANDLE copy = INVALID_HANDLE_VALUE;
  // Without a valid handle the first read reports the error.
  if (input != NULL && input != INVALID_HANDLE_VALUE &&
      !DuplicateHandle(GetCurrentProcess(), input, GetCurrentProcess(), &copy, 0, FALSE, DUPLICATE_SAME_ACCESS)) {
    copy = INVALID_HANDLE_VALUE;
  }
  StandardInputReader::instance()->attach(input_event_, copy);
#endif
  return spawn();
}

void StdinEventSource::stop() {
  {
    Locker locker(mutex());
    stopping_ = true;
    OS::signal_all(changed_);
#ifndef TOIT_WINDOWS
    // Only cancel a blocking read. Canceling the wait for a change ends the
    // thread while it owns the mutex.
    if (reading_) cancel();
#endif
  }
#ifdef TOIT_WINDOWS
  SetEvent(input_event_);
  join();
  StandardInputReader::instance()->detach(input_event_);
  CloseHandle(input_event_);
  input_event_ = NULL;
#else
  join();
#endif
}

void StdinEventSource::on_register_resource(Locker& locker, Resource* resource) {
  if (size_ >= 0 || error_ != 0) {
    dispatch(locker, resource, STDIN_READ_EVENT);
  } else {
    OS::signal(changed_);
  }
}

void StdinEventSource::on_unregister_resource(Locker& locker, Resource* resource) {
  OS::signal(changed_);
}

int StdinEventSource::data_size(int* error) {
  Locker locker(mutex());
  *error = error_;
  return size_;
}

int StdinEventSource::read(uint8* destination, int size, int* error) {
  Locker locker(mutex());
  *error = error_;
  if (error_ != 0 || size_ < 0) return -1;
  if (size_ == 0) return 0;

  int result = Utils::min(size, size_);
  memcpy(destination, buffer_, result);
  if (result < size_) {
    memmove(buffer_, buffer_ + result, size_ - result);
    size_ -= result;
  } else {
    size_ = -1;
    OS::signal(changed_);
  }
  return result;
}

void StdinEventSource::entry() {
  Locker locker(mutex());
  while (!stopping_) {
    while (!stopping_ && (resources().is_empty() || size_ >= 0 || error_ != 0)) {
      OS::wait(changed_);
    }
    if (stopping_) return;

    int read_count;
    int error = 0;
    reading_ = true;
    {
      Unlocker unlock(locker);
#ifdef TOIT_WINDOWS
      StandardInputReader* reader = StandardInputReader::instance();
      while (true) {
        ResetEvent(input_event_);
        read_count = 0;
        if (stopping_) break;
        DWORD last_error = 0;
        int available = reader->prepare_read(BUFFER_SIZE, &last_error);
        if (available > 0) {
          read_count = reader->consume(buffer_, BUFFER_SIZE);
          if (read_count > 0) break;
        } else if (available == 0) {
          break;
        } else if (available == -2) {
          error = last_error;
          read_count = -1;
          break;
        } else {
          WaitForSingleObject(input_event_, INFINITE);
        }
      }
#else
      while (true) {
        do {
          read_count = ::read(STDIN_FILENO, buffer_, BUFFER_SIZE);
        } while (read_count < 0 && errno == EINTR);
        if (read_count >= 0) break;
        if (errno != EAGAIN && errno != EWOULDBLOCK) {
          error = errno;
          break;
        }

        // The host package marks stdin non-blocking when it opens its own
        // standard stream. Wait here so both APIs can coexist; whichever one
        // completes a read first consumes the data.
        pollfd descriptor = { STDIN_FILENO, POLLIN, 0 };
        int poll_result;
        do {
          poll_result = poll(&descriptor, 1, -1);
        } while (poll_result < 0 && errno == EINTR);
        if (poll_result < 0) {
          error = errno;
          read_count = -1;
          break;
        }
      }
#endif
    }
    reading_ = false;

    if (stopping_) return;
    if (read_count < 0) {
      error_ = error;
    } else {
      size_ = read_count;
    }
    for (auto resource : resources()) {
      dispatch(locker, resource, STDIN_READ_EVENT);
    }
  }
}

}  // namespace toit

#endif  // !defined(TOIT_EMBEDDED)
