// Copyright (C) 2019 Toitware ApS.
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

#if defined(TOIT_LINUX) || defined(TOIT_DARWIN)

#include <errno.h>
#include <pthread.h>
#include <signal.h>
#include <sys/types.h>
#include <sys/wait.h>
#include <unistd.h>

#include "../objects_inline.h"

#include "subprocess.h"

namespace toit {

SubprocessEventSource* SubprocessEventSource::instance_ = null;

SubprocessEventSource::SubprocessEventSource()
      : EventSource("ProcessWait")
      , Thread("ProcessWait")
      , subprocess_waits_changed_(OS::allocate_condition_variable(mutex()))
      , running_(false)
      , stop_(false)
      , stopped_(false) {
  ASSERT(instance_ == null);
  instance_ = this;

  Locker locker(mutex());
  spawn();

  // Wait for the thread to be running, to ensure we don't miss signals.
  while (!running_) {
    OS::wait(subprocess_waits_changed_);
  }
}

// Does nothing, but interrupts the system call of the thread that gets the signal.
static void interrupt_handler(int signal) {}

SubprocessEventSource::~SubprocessEventSource() {
  // The thread may be blocked in waitpid until a subprocess ends, which could
  // take forever. A signal with a handler makes waitpid return. SIGURG is
  // ignored by default, so nothing goes wrong if it's delivered late.
  struct sigaction act{};
  struct sigaction previous_action;
  sigemptyset(&act.sa_mask);
  act.sa_handler = interrupt_handler;
  act.sa_flags = 0;  // No SA_RESTART.
  if (sigaction(SIGURG, &act, &previous_action) != 0) {
    FATAL("unable to install signal handler during shutdown");
  }

  { Locker locker(mutex());
    stop_ = true;

    // In case it is waiting for work in the condition variable.
    OS::signal(subprocess_waits_changed_);

    // The signal is lost if the thread is just about to call waitpid, so repeat
    // it until the thread has noticed.
    while (!stopped_) {
      pthread_kill(thread_, SIGURG);
      OS::wait_us(subprocess_waits_changed_, 5000);
    }
  }

  // Wait for SubprocessEventSource thread to exit.
  join();

  if (sigaction(SIGURG, &previous_action, null) != 0) {
    FATAL("unable to restore signal handler after shutdown");
  }

  while (ProcessWaitResult* r = ignores_.remove_first()) {
    delete r;
  }
  while (ProcessWaitResult* r = results_.remove_first()) {
    delete r;
  }
  ASSERT(resources().is_empty());

  OS::dispose(subprocess_waits_changed_);
  instance_ = null;
}

static const int PROCESS_EXITED = 1;
static const int PROCESS_SIGNALLED = 2;
static const int PROCESS_EXIT_CODE_SHIFT = 2;
static const int PROCESS_EXIT_CODE_MASK = 0xff;
static const int PROCESS_SIGNAL_SHIFT = 10;
static const int PROCESS_SIGNAL_MASK = 0xff;

static int status_from(int wstatus) {
  int status = 0;
  if (WIFEXITED(wstatus)) {
    status |= PROCESS_EXITED;
    status |= (WEXITSTATUS(wstatus) & PROCESS_EXIT_CODE_MASK) << PROCESS_EXIT_CODE_SHIFT;
  }
  if (WIFSIGNALED(wstatus)) {
    status |= PROCESS_SIGNALLED;
    status |= (WTERMSIG(wstatus) & PROCESS_SIGNAL_MASK) << PROCESS_SIGNAL_SHIFT;
  }
  return status;
}

void SubprocessEventSource::on_register_resource(Locker& locker, Resource* r) {
  OS::signal(subprocess_waits_changed_);
  auto resource = static_cast<IntResource*>(r);
  pid_t pid = resource->id();
  ProcessWaitResult* already_exited = results_.remove_where([&](ProcessWaitResult* result) {
    return result->pid() == pid;
  });
  // TODO: Remove any results from the same process that were not waited for.
  if (already_exited) {
    // The process already terminated before its resource was registered.
    // We are calling dispatch from the Toit process thread, which is a little
    // unusual, but should work fine.
    dispatch(locker, r, status_from(already_exited->wstatus()));
  }
}

bool SubprocessEventSource::ignore_result(IntResource* resource) {
  // TODO(anders): Event sources should not be communicated with outside of register/unregister.
  Locker locker(mutex());
  OS::signal(subprocess_waits_changed_);
  pid_t pid = resource->id();
  // We do this twice to be sure that the second time is harmless.  This
  // happens rarely when the primitive is restarted due to allocation failure,
  // and we want to make sure it's not going to cause rare problems.
  unregister_resource(locker, resource);
#ifdef TOIT_DEBUG
  unregister_resource(locker, resource);
#endif
  ProcessWaitResult* already_exited = results_.remove_where([&](ProcessWaitResult* result) {
    return result->pid() == pid;
  });
  if (!already_exited) {
    ProcessWaitResult* waiter = _new ProcessWaitResult(pid, 0);
    if (waiter == null) return false;
    ignores_.prepend(waiter);
  }
  return true;
}

void SubprocessEventSource::on_unregister_resource(Locker& locker, Resource* r) {
  OS::signal(subprocess_waits_changed_);
  auto resource = static_cast<IntResource*>(r);
  pid_t pid = resource->id();
  ProcessWaitResult* already_exited = results_.remove_where([&](ProcessWaitResult* result) {
    return result->pid() == pid;
  });
  // TODO: Remove any results from the same process that were not waited for.
  if (already_exited) {
    // The process already terminated before its resource was registered.
    // We are calling dispatch from the Toit process thread, which is a little
    // unusual, but should work fine.
    dispatch(locker, r, status_from(already_exited->wstatus()));
  }
}

// The loop running on the dedicated thread.
void SubprocessEventSource::entry() {
  // The destructor uses SIGURG to interrupt this thread.
  sigset_t signals;
  sigemptyset(&signals);
  sigaddset(&signals, SIGURG);
  pthread_sigmask(SIG_UNBLOCK, &signals, null);

  Locker locker(mutex());
  thread_ = pthread_self();
  // If we issue a signal before this lock is taken, we can lose a signal
  // and be stuck in OS::wait.
  running_ = true;
  OS::signal(subprocess_waits_changed_);

  while (!stop_) {
    // Wait for subprocesses to start.
    OS::wait(subprocess_waits_changed_);  // Releases and reacquires the mutex.

    // Loop over waitpid until waitpid returns -1, indicating no more
    // child processes are running.
    while (!stop_) {
      int wstatus;
      pid_t pid;
      int waitpid_errno;
      // Block here waiting for subprocesses to exit.
      { Unlocker unlock(locker);
        pid = waitpid(-1, &wstatus, 0);
        waitpid_errno = errno;  // Save it while we do other syscalls.
      }
      if (pid == -1) {
        if (waitpid_errno == EINTR) continue;
        if (waitpid_errno == ECHILD) {
          // There was no subprocess to wait for, but perhaps a subprocess terminated
          // after the waitpid, but before we grabbed the lock.  Do a non-blocking
          // waitpid under the lock to see if we need to sleep and wait for a pid
          // to wait for.
          pid = waitpid(-1, &wstatus, WNOHANG);
          waitpid_errno = errno;
        }
      }
      if (pid == -1) {
        ASSERT(waitpid_errno == ECHILD);  // There were no subprocesses to wait for.
        break;
      }
      Resource* r = find_resource_by_id(locker, pid);
      // If someone wanted to ignore the exit code from this pid then remove that
      // entry from the list now it exited.
      auto ignore = ignores_.remove_where([&](ProcessWaitResult* ignore) {
        return ignore->pid() == pid;
      });
      if (r != null) {
        // Someone was waiting on this pid, so wake them.
        dispatch(locker, r, status_from(wstatus));
      } else if (!ignore) {
        // Nobody was waiting on this result, so store it up for later.
        // We don't check for an allocation failure here, but this code is never
        // run on the device, and on large machines we can assume that
        // allocations do not fail in normal running.  Currently EventSource
        // threads have no way to trigger a GC, so there's not much we can do if
        // allocation fails here.
  #ifdef TOIT_FREERTOS
        UNREACHABLE();
  #endif
        results_.prepend(_new ProcessWaitResult(pid, wstatus));
      }
    }
  }

  stopped_ = true;
  OS::signal(subprocess_waits_changed_);
}


} // namespace toit

#endif // defined(TOIT_LINUX) || defined(TOIT_DARWIN)
