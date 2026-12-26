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

// The proved collector for sandboxed (and optionally all format-2) processes
// (verified/gc, src/sandbox_gc.cc):
// - TOIT_SANDBOX_GC=rust-inplace[-all]: compacting in-place full GC (0-page
//   working reservation; Kconfig default on devices with TOIT_SANDBOX_RUST_GC).
// - TOIT_SANDBOX_GC=rust-sweep[-all]: O(1) FreeListRegion sweeping full GC
//   with waste/quota/try-hard compaction fallback (CMake TOIT_SANDBOX_RUST_GC_SWEEP).
// - TOIT_SANDBOX_GC=rust-inplace-minor[-all] / rust-minor-sweep[-all]:
//   Verus-verified object-granular Cheney minor scavenger promoting survivors
//   into swept FreeRuns, open old tails, and pre-reserved spare pages, with
//   100% young reclamation and native generational finalizers
//   (CMake TOIT_SANDBOX_RUST_GC_GEN).

#pragma once

#include "top.h"

namespace toit {

class Process;
class TwoSpaceHeap;

// Whether the heap of [process] (being constructed) uses the proved collector.
bool sandbox_copying_gc_wanted(Process* process);

#ifdef TOIT_SANDBOX_RUST_GC
// Counters over all heaps collected by the proved collector (printed with the
// device heartbeat, Kconfig TOIT_HEARTBEAT_S).
struct SandboxRustGcCounters {
  uint32 collections, max_us, sum_us, last_kept, max_kept, table_failures;
  uint32 long_collections, migrated, max_pages, pages_at_max;
  uint32 by_limit, by_floor;
  uint32 spare_kept;
  uint32 spare_refused;
  uint32 sum_build_us, sum_call_us, sum_apply_us;
  uint32 by_soft;
  uint32 tails_reopened;
  uint32 cross_requests;
  uint32 max_build_us, max_call_us, max_apply_us;
  uint32 build_at_max, call_at_max, apply_at_max;
};
void sandbox_rust_gc_counters(SandboxRustGcCounters* counters);
void sandbox_rust_gc_print_tables();
bool sandbox_rust_gc_cross_idle_only();
#endif

}  // namespace toit
