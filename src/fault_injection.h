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

#pragma once

#include "top.h"

namespace toit {

// Makes chosen allocations fail, to test how the VM and the libraries deal
// with that. Only active in debug builds for Linux, and only when one of the
// 'fail_allocation_...' flags is set.
//
// Only allocations that are made on behalf of an application process are
// counted: running out of memory in the system process ends the VM.
class FaultInjection {
 public:
  enum Kind {
    MALLOC = 1,        // Calls to malloc, calloc, realloc and new.
    PAGES  = 2,        // Pages for the heaps of the processes.
    OBJECT = 4,        // Objects in the heap of a process.
  };

  // While an object of this class is alive, allocations of the current thread
  // are candidates for injected failures (or not).
  class Scope {
   public:
#if defined(TOIT_DEBUG) && defined(TOIT_LINUX)
    explicit Scope(bool enabled) : previous_(enabled_) { enabled_ = enabled; }
    ~Scope() { enabled_ = previous_; }
   private:
    bool previous_;
#else
    explicit Scope(bool enabled) {}
#endif
  };

#if defined(TOIT_DEBUG) && defined(TOIT_LINUX)
  static bool should_fail(Kind kind, uword size) {
    if (!enabled_) return false;
    return count(kind, size);
  }

  // Prints the number of allocations that were counted.
  static void report();

 private:
  static bool count(Kind kind, uword size);
  static __thread bool enabled_;
#else
  static bool should_fail(Kind kind, uword size) { return false; }
  static void report() {}
#endif
};

} // namespace toit
