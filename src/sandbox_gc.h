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

// A copying collector for sandboxed (untrusted) processes: a prototype
// (gc/stage1, /home/flo/work/opentoit-sandbox-artifacts/gc-stage1/README.md).
//
// The heap of such a process is one space of pages (TOIT_PAGE_SIZE each;
// every object of a process heap is smaller than a page, larger data lives
// off-heap: ObjectHeap::max_allocation_size). Allocation bumps in the last
// page and takes a new page while the heap is below its limit. A
// collection is a Cheney copy of everything reachable from the roots into
// fresh pages taken one at a time; the old pages are freed afterwards.
// There is no old space, no promotion, no remembered set and no mark bits,
// so the core's write barrier has nothing to record for these processes.
//
// Opt-in, off by default: on hosts the environment variable
// TOIT_SANDBOX_GC=copying selects it for untrusted processes;
// TOIT_SANDBOX_GC=copying-all for every process (a test of the collector,
// not a configuration). Trusted processes keep the generational collector.
// TOIT_SANDBOX_GC=inplace (inplace-all) keeps this heap shape but collects
// without taking pages: mark, compute places, update, slide (a prototype
// for small devices, hosts only; src/sandbox_gc.cc).
// TOIT_SANDBOX_GC=rust-inplace (rust-inplace-all: every format-2 process)
// runs the same algorithm proved in Verus (verified/gc, entry.rs) in a VM
// built with TOIT_SANDBOX_RUST_GC (CMake, default off); on devices Kconfig
// TOIT_SANDBOX_RUST_GC selects it for every untrusted process, and with
// Kconfig TOIT_SANDBOX_RUST_GC_ALL (default n) for every process.
//
// Build options: the copying and in-place prototypes, the heap dumps and the
// statistics are compiled only with the host CMake option
// TOIT_SANDBOX_GC_PROTOTYPES (default off); the copying-mode heap
// (TOIT_SANDBOX_COPYING_HEAP) with it or with TOIT_SANDBOX_RUST_GC. A default
// build has none of this: its generational collector is the code the C++
// proofs (verified/cxx) check, text for text.
//
// Statistics: TOIT_GC_STATS=1 prints one GCSTATS line per process heap when
// it is destroyed (both collectors).

#pragma once

#include "top.h"

// The tail-nursery prototype (src/sandbox_gc_tail.cc; gc-tail-nursery,
// stage 2 of the full-gc study): TOIT_SANDBOX_GC=rust-inplace-gen (untrusted
// processes) or rust-inplace-gen-all (every format-2 process). Unproved C++,
// hosts only, in a VM built with both TOIT_SANDBOX_RUST_GC and
// TOIT_SANDBOX_GC_PROTOTYPES; never in a device or default build.
#if defined(TOIT_SANDBOX_GC_PROTOTYPES) && defined(TOIT_SANDBOX_RUST_GC) && !defined(TOIT_FREERTOS)
#define TOIT_SANDBOX_GC_TAIL 1
#endif

namespace toit {

class Process;
class TwoSpaceHeap;

// Whether the heap of [process] (being constructed) uses the copying
// collector.
bool sandbox_copying_gc_wanted(Process* process);

#ifdef TOIT_SANDBOX_RUST_GC
// The proved collector's counters over all heaps: collections, longest and
// total time in microseconds, pages kept by the last collection and the
// most kept, collections skipped for want of memory for the tables (printed
// with the device heartbeat, Kconfig TOIT_HEARTBEAT_S).
// The phases (wall clock, OS::get_monotonic_time): building the tables, the
// Rust call, acting on the results; their maxima, the parts of the longest
// collection, its heap size, the collections over 20 ms and those that ended
// on another core than they started on (devices: a preemption).
struct SandboxRustGcCounters {
  uint32 collections, max_us, sum_us, last_kept, max_kept, table_failures;
  uint32 long_collections, migrated, max_pages, pages_at_max;
  // Page additions refused by the heap's limit or by the sandbox heap floor
  // (each asks for a collection; the other collections are cross-process).
  uint32 by_limit, by_floor;
  // Collections that kept a spare page (SandboxRustCollector::keep_spare_page).
  uint32 spare_kept;
  // Collections that freed pages but kept no spare page (the system below
  // the sandbox heap floor), and the phases summed (microseconds).
  uint32 spare_refused;
  uint32 sum_build_us, sum_call_us, sum_apply_us;
  // Page additions the heap's growth budget near the growth mark turned into
  // collections (rust_gc_collect_first).
  uint32 by_soft;
  // Closed tails reopened after the spare page filled (rust_gc_reuse_tail).
  uint32 tails_reopened;
  // Collections of every process asked for at the floor (rust_gc_cross_due).
  uint32 cross_requests;
  uint32 max_build_us, max_call_us, max_apply_us;
  uint32 build_at_max, call_at_max, apply_at_max;
};
void sandbox_rust_gc_counters(SandboxRustGcCounters* counters);

// Prints the "[rust-gc-tables]" lines of the device heartbeat: the
// collector's tables by the class of the heap's process (system, trusted,
// untrusted): growths, failed growths, page additions that went on without
// them (trusted heaps), collections skipped for want of them, the
// largest table; and the system process's tables and what its last
// collection needed.
void sandbox_rust_gc_print_tables();

// Whether a collection asked for at the floor (TwoSpaceHeap::
// take_rust_cross_request) collects only the idle and waiting processes
// (Kconfig TOIT_SANDBOX_RUST_GC_CROSS_IDLE) rather than every process.
bool sandbox_rust_gc_cross_idle_only();
#endif

#ifdef TOIT_SANDBOX_GC_PROTOTYPES
// Per-heap collection statistics (only printed with TOIT_GC_STATS; the host
// prototypes' build option TOIT_SANDBOX_GC_PROTOTYPES).
struct GcStats {
  static bool enabled();

  int pid = -1;
  bool untrusted = false;
  bool copying = false;
  uword collections = 0;     // Calls of TwoSpaceHeap::collect.
  uword scavenges = 0;
  uword full_gcs = 0;        // Mark-sweep or mark-compact of old space.
  uword compacting_gcs = 0;
  uword copying_gcs = 0;
  uint64 survivor_bytes = 0;      // Scavenges: bytes left in new space.
  uword max_survivor_bytes = 0;
  uint64 promoted_bytes = 0;      // Scavenges: bytes promoted to old space.
  uint64 copied_bytes = 0;        // Copying: bytes copied (all survivors).
  uword max_copied_bytes = 0;
  uint64 gc_instructions = 0;     // User-space instructions in collections.
  uint64 max_gc_instructions = 0;
  uint64 gc_us = 0;
  uint64 max_gc_us = 0;
  uword peak_pages = 0;           // Heap pages, including transient to-space.
  uword max_to_pages = 0;         // Copying: largest to-space (pages).
  uword max_from_pages = 0;       // Copying: largest from-space (pages).
  int max_to_over_from = 0;       // Copying: largest to/from page ratio (per mille).
  uint64 to_space_waste = 0;      // Copying: unused bytes at the end of to-space pages.
  // In-place collector (TOIT_SANDBOX_GC=inplace, hosts).
  bool inplace = false;
  bool rust_inplace = false;     // The proved in-place collector (TOIT_SANDBOX_GC=rust-inplace).
  uword inplace_gcs = 0;
  uint64 live_bytes = 0;          // In place: bytes marked.
  uword max_live_bytes = 0;
  uint64 moved_bytes = 0;         // In place: bytes slid.
  uword mark_rescans = 0;         // In place: heap rescans after a mark-stack overflow.
  uword max_mark_depth = 0;       // In place: deepest mark stack.
  uword max_kept_pages = 0;
  uint64 phase_instructions[4] = {0, 0, 0, 0};  // In place: mark, places, update, slide.
  uint64 line_loss_bytes = 0;     // In place: bytes the line rule left unused at page breaks.
  uword max_line_loss_bytes = 0;

  void record_scavenge(uword survivors, uword promoted) {
    scavenges++;
    survivor_bytes += survivors;
    if (survivors > max_survivor_bytes) max_survivor_bytes = survivors;
    promoted_bytes += promoted;
  }
  // User-space instructions of the calling thread (0 when not available).
  static uint64 instructions();

  uint64 full_instructions = 0;   // Instructions of the old-space collections.
  uint64 full_live_bytes = 0;     // Sum of old-space used after them.
  uint64 full_space_bytes = 0;    // Sum of old-space size after them.

  void record_full(bool compacted, uint64 spent, uword live, uword space) {
    full_gcs++;
    if (compacted) compacting_gcs++;
    full_instructions += spent;
    full_live_bytes += live;
    full_space_bytes += space;
  }
  void record_copying(uword from_pages, uword to_pages, uword copied, uword waste);
  void record_inplace(uword pages_before, uword pages_after, uword live, uword moved, uword rescans, uword depth);
  void note_pages(uword pages) {
    if (pages > peak_pages) peak_pages = pages;
  }
  void print(TwoSpaceHeap* heap);

#ifdef TOIT_SANDBOX_GC_TAIL
  // The tail-nursery prototype (TOIT_SANDBOX_GC=rust-inplace-gen): printed as
  // a GCGEN line next to GCSTATS. Times of TwoSpaceHeap::collect (us, as
  // gc_us) per kind; the minor collection's own parts in nanoseconds.
  bool gen = false;
  uword gen_nursery_pages = 0;
  uword gen_minors = 0;
  uword gen_fulls = 0;
  uint64 gen_minor_us = 0;
  uint64 gen_max_minor_us = 0;
  uint64 gen_full_us = 0;
  uint64 gen_max_full_us = 0;
  uint64 gen_minor_instr = 0;
  uint64 gen_full_instr = 0;
  uint64 gen_max_minor_instr = 0;
  uint64 gen_max_full_instr = 0;
  uint64 gen_young_bytes = 0;      // Minors: bytes allocated since the last collection.
  uint64 gen_survived_bytes = 0;   // Minors: young bytes marked (all promoted).
  uword gen_max_survived = 0;
  uint64 gen_old_bytes = 0;        // Minors: old bytes walked (once per walk kind).
  uword gen_max_old_bytes = 0;
  uint64 gen_old_objects = 0;
  uint64 gen_old_young_objects = 0;  // Old objects holding a young reference.
  uint64 gen_old_young_bytes = 0;    // Their bytes.
  uint64 gen_old_young_slots = 0;    // Old slots holding a young reference.
  uint64 gen_dirty_objects = 0;    // Old objects starting on a dirty card (TOIT_SANDBOX_GC_GEN_CARDS).
  uint64 gen_dirty_bytes = 0;
  uint64 gen_dirty_cards = 0;
  uint64 gen_old_cards = 0;        // Cards of the old pages walked.
  uint64 gen_minor_ns = 0;         // The minor collection itself.
  uint64 gen_max_minor_ns = 0;
  uint64 gen_old_scan_ns = 0;      // Its two walks over the old objects.
  uint64 gen_max_old_scan_ns = 0;
  uint64 gen_old_scan_ns_at_max = 0;  // Old walks of the longest minor.
  uint64 gen_phase_ns[5] = {0, 0, 0, 0, 0};  // Mark (young), places, update (young + roots), slide, rest.
  uint64 gen_full_used_before = 0; // Fulls: used bytes before.
  uint64 gen_full_old_before = 0;  // Fulls: of them old (below the boundary).
  uint64 gen_full_live_after = 0;  // Fulls: live bytes after.
  uword gen_max_heap_pages_full = 0;
  void print_gen();
#endif
};
#endif  // TOIT_SANDBOX_GC_PROTOTYPES

}  // namespace toit
