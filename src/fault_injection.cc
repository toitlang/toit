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

#include "fault_injection.h"

#if defined(TOIT_DEBUG) && defined(TOIT_LINUX)

#include <atomic>
#include <execinfo.h>
#include <stdio.h>
#include <unistd.h>

#include "flags.h"

// Available if the VM is built with a sanitizer. Prints function names.
extern "C" void __sanitizer_print_stack_trace() __attribute__((weak));

namespace toit {

__thread bool FaultInjection::enabled_ = false;

static std::atomic<int> allocations(0);
static __thread int remaining_failures = 0;

bool FaultInjection::count(Kind kind, uword size) {
  int at = Flags::fail_allocation_at;
  int every = Flags::fail_allocation_every;
  if (at == 0 && every == 0) return false;
  if ((Flags::fail_allocation_kinds & kind) == 0) return false;
  int number = ++allocations;
  if (remaining_failures > 0) {
    remaining_failures--;
  } else if (number == at || (every > 0 && number % every == 0)) {
    remaining_failures = Flags::fail_allocation_count - 1;
  } else {
    return false;
  }
  if (Flags::trace_failed_allocations) {
    Scope scope(false);
    fprintf(stderr, "[failing allocation %d: kind %d, %zu bytes]\n",
        number, kind, static_cast<size_t>(size));
    if (__sanitizer_print_stack_trace != null) {
      __sanitizer_print_stack_trace();
    } else {
      void* frames[24];
      int length = backtrace(frames, 24);
      backtrace_symbols_fd(frames, length, STDERR_FILENO);
    }
  }
  return true;
}

void FaultInjection::report() {
  if (Flags::fail_allocation_at == 0 && Flags::fail_allocation_every == 0) return;
  fprintf(stderr, "[counted allocations: %d]\n", allocations.load());
}

} // namespace toit

#endif  // defined(TOIT_DEBUG) && defined(TOIT_LINUX)
