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

#include <windows.h>

#include "../event_sources/event_win.h"
#include "../error_win.h"
#include "../objects_inline.h"
#include "../process_group.h"
#include "subprocess.h"
#include "../vm.h"

namespace toit {

static const int PROCESS_EXITED = 1;
static const int PROCESS_SIGNALLED = 2;
static const int PROCESS_EXIT_CODE_SHIFT = 2;
static const int PROCESS_EXIT_CODE_MASK = 0xff;
static const int PROCESS_SIGNAL_SHIFT = 10;

uint32_t SubprocessResourceGroup::on_event(Resource* resource, word data, uint32_t state) {
  return reinterpret_cast<WindowsResource*>(resource)->on_event(
      reinterpret_cast<HANDLE>(data),
      state);
}

void SubprocessResource::do_close() {
  if (handle_ == null) return;
  CloseHandle(handle_);
  handle_ = null;
}

uint32_t SubprocessResource::on_event(HANDLE event, uint32_t state) {
  if (stopped_state_ != 0) return stopped_state_; // This is a one off event.
  if (handle_ == null) return state;  // Closed before the process has ended.

  DWORD exit_code;
  GetExitCodeProcess(handle_, &exit_code);
  // Exit codes have 32 bits here, but the state only has space for 8. Don't let
  // a failure look like a success if the lower bits are 0.
  if (exit_code != 0 && (exit_code & PROCESS_EXIT_CODE_MASK) == 0) {
    exit_code = PROCESS_EXIT_CODE_MASK;
  }

  if (killed()) state |= PROCESS_SIGNALLED | (9 << PROCESS_SIGNAL_SHIFT);
  else state |= PROCESS_EXITED | ((exit_code & PROCESS_EXIT_CODE_MASK) << PROCESS_EXIT_CODE_SHIFT);

  stopped_state_ = state;
  return state;
}

std::vector<HANDLE> SubprocessResource::events() {
  return std::vector<HANDLE>( { handle_ } );
}

MODULE_IMPLEMENTATION(subprocess, MODULE_SUBPROCESS)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  auto resource_group = _new SubprocessResourceGroup(process, WindowsEventSource::instance());
  if (!resource_group) FAIL(MALLOC_FAILED);

  if (!WindowsEventSource::instance()->use()) {
    resource_group->tear_down();
    WINDOWS_ERROR;
  }

  proxy->set_external_address(resource_group);
  return proxy;
}

PRIMITIVE(wait_for) {
  // On Windows we always add an event to get notified when a subprocess ends. So this primitive is intentionally just
  // returning null.
  return process->null_object();
}

PRIMITIVE(dont_wait_for) {
  // On Windows we always add an event to get notified when a subprocess ends. So this primitive is intentionally just
  // returning null.
  return process->null_object();
}

PRIMITIVE(kill) {
  ARGS(SubprocessResource, subprocess, int, signal);
  if (signal != 9) FAIL(INVALID_ARGUMENT);

  // The event thread must not cache the exit status before killed_ is set.
  Locker locker(WindowsEventSource::instance()->mutex());
  // Windows doesn't allow to terminate a process that has already ended.
  if (subprocess->handle() == null) FAIL(PERMISSION_DENIED);
  if (!TerminateProcess(subprocess->handle(), signal)) WINDOWS_ERROR;
  subprocess->set_killed();
  return process->null_object();
}

PRIMITIVE(strsignal) {
  ARGS(int, signal);
  if (signal == 9) return process->allocate_string_or_error("SIGKILL");
  FAIL(INVALID_ARGUMENT);
}

} // namespace toit

#endif // TOIT_WINDOWS
