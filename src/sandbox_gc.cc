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

// C++ glue for the Verus-verified collector (verified/gc), which collects the
// heaps the mode selects (sandbox_gc_mode: on devices without the experimental
// option only the compacting collection, for sandboxed heaps or with
// TOIT_SANDBOX_RUST_GC_ALL for all; with it none, Kconfig help;
// on hosts TOIT_SANDBOX_GC picks the modes below):
// - Compacting in-place full collection (`toit_gc_collect_inplace`, no page
//   of overhead).
// - FreeListRegion sweeping full collection (`toit_gc_collect_sweep`, hosts,
//   TOIT_SANDBOX_RUST_GC_SWEEP), which also emits the free runs (>= 8 words)
//   that the next minor collection may fill (rust_gen_after_full keeps them;
//   copying_allocate_slow never allocates in them).
// - Object-granular minor collection (`toit_gc_collect_minor`, hosts,
//   TOIT_SANDBOX_RUST_GC_GEN): the collector refuses before its first write
//   when the spares might not hold the survivors (then a full collection runs
//   on the unchanged heap), stops the VM (FATAL) when it finds the heap
//   malformed, and otherwise promotes every young survivor into the free
//   runs, open old tails and the pre-reserved spare pages, leaving every
//   young page empty.
// Verify mode (TOIT_SANDBOX_GC_VERIFY=1, hosts) checks the heap around every
// collection (verify_pages, verify_minor_cards, RustVerifyCache).

#include "sandbox_gc.h"
#include "flags.h"
#include "heap.h"
#include "heap_roots.h"
#include "objects.h"
#include "objects_inline.h"
#include "os.h"
#include "primitive_policy.h"
#include "process.h"
#include "program.h"
#include "scheduler.h"
#include "third_party/dartino/object_memory.h"
#include "third_party/dartino/two_space_heap.h"
#include "utils.h"

#include <atomic>
#ifndef TOIT_FREERTOS
#include <mutex>
#endif
#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#ifdef TOIT_FREERTOS
#include "freertos/FreeRTOS.h"
#include "freertos/task.h"
#endif

namespace toit {

#ifndef TOIT_SANDBOX_RUST_GC

bool sandbox_copying_gc_wanted(Process* process) {
  USE(process);
  return false;
}

#else  // TOIT_SANDBOX_RUST_GC

// --- Mode selection & environment helpers -----------------------------------

enum SandboxGcMode {
  SANDBOX_GC_GENERATIONAL = 0,
  SANDBOX_GC_RUST_INPLACE,
  SANDBOX_GC_RUST_INPLACE_ALL,
  SANDBOX_GC_RUST_SWEEP,
  SANDBOX_GC_RUST_SWEEP_ALL,
  SANDBOX_GC_RUST_INPLACE_MINOR,
  SANDBOX_GC_RUST_INPLACE_MINOR_ALL,
  SANDBOX_GC_RUST_MINOR_SWEEP,
  SANDBOX_GC_RUST_MINOR_SWEEP_ALL,
};

static const char* gc_getenv(const char* name) {
#ifdef TOIT_EMBEDDED
  USE(name);
  return null;
#else
  return getenv(name);
#endif
}

static SandboxGcMode sandbox_gc_mode() {
// FreeRTOS devices: the proved compacting collection, also with
// TOIT_SANDBOX_RUST_GC_EXPERIMENT (which only links the minor and sweeping
// collections: no device mode selects them; a device reads no environment,
// so the branch below would give every heap the C++ generational collector).
// A device mode for minor + sweep needs: a Kconfig-selected mode instead of
// the environment, the spare-page reservation and the rust_gen_* tables
// under the embedded RAM budget, device no-panic and size sign-off, and
// hardware tests.
#if defined(TOIT_FREERTOS)
#ifdef CONFIG_TOIT_SANDBOX_RUST_GC_ALL
  return SANDBOX_GC_RUST_INPLACE_ALL;
#else
  return SANDBOX_GC_RUST_INPLACE;
#endif
#else
  static int mode = -1;
  if (mode < 0) {
    const char* v = gc_getenv("TOIT_SANDBOX_GC");
    mode = SANDBOX_GC_GENERATIONAL;
    if (v == null || strcmp(v, "generational") == 0) {
      mode = SANDBOX_GC_GENERATIONAL;
    } else if (strcmp(v, "rust-inplace") == 0) {
      mode = SANDBOX_GC_RUST_INPLACE;
    } else if (strcmp(v, "rust-inplace-all") == 0) {
      mode = SANDBOX_GC_RUST_INPLACE_ALL;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
    } else if (strcmp(v, "rust-sweep") == 0) {
      mode = SANDBOX_GC_RUST_SWEEP;
    } else if (strcmp(v, "rust-sweep-all") == 0) {
      mode = SANDBOX_GC_RUST_SWEEP_ALL;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    } else if (strcmp(v, "rust-inplace-minor") == 0) {
      mode = SANDBOX_GC_RUST_INPLACE_MINOR;
    } else if (strcmp(v, "rust-inplace-minor-all") == 0) {
      mode = SANDBOX_GC_RUST_INPLACE_MINOR_ALL;
#endif
#if defined(TOIT_SANDBOX_RUST_GC_GEN) && defined(TOIT_SANDBOX_RUST_GC_SWEEP)
    } else if (strcmp(v, "rust-minor-sweep") == 0) {
      mode = SANDBOX_GC_RUST_MINOR_SWEEP;
    } else if (strcmp(v, "rust-minor-sweep-all") == 0) {
      mode = SANDBOX_GC_RUST_MINOR_SWEEP_ALL;
#endif
    } else {
      fprintf(stderr, "TOIT_SANDBOX_GC=%s: unsupported mode; using generational\n", v);
    }
  }
  return static_cast<SandboxGcMode>(mode);
#endif
}

static bool sandbox_rust_sweep_selected() {
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  SandboxGcMode m = sandbox_gc_mode();
  return m == SANDBOX_GC_RUST_SWEEP || m == SANDBOX_GC_RUST_SWEEP_ALL ||
         m == SANDBOX_GC_RUST_MINOR_SWEEP || m == SANDBOX_GC_RUST_MINOR_SWEEP_ALL;
#else
  return false;
#endif
}

static bool sandbox_rust_minor_selected() {
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  SandboxGcMode m = sandbox_gc_mode();
  return m == SANDBOX_GC_RUST_INPLACE_MINOR || m == SANDBOX_GC_RUST_INPLACE_MINOR_ALL ||
         m == SANDBOX_GC_RUST_MINOR_SWEEP || m == SANDBOX_GC_RUST_MINOR_SWEEP_ALL;
#else
  return false;
#endif
}

bool sandbox_copying_gc_wanted(Process* process) {
  if (process->program() == null || !process->program()->is_format2()) return false;
  switch (sandbox_gc_mode()) {
    case SANDBOX_GC_GENERATIONAL: return false;
    case SANDBOX_GC_RUST_INPLACE:
    case SANDBOX_GC_RUST_SWEEP:
    case SANDBOX_GC_RUST_INPLACE_MINOR:
    case SANDBOX_GC_RUST_MINOR_SWEEP:
      return process->policy()->is_untrusted();
    case SANDBOX_GC_RUST_INPLACE_ALL:
    case SANDBOX_GC_RUST_SWEEP_ALL:
    case SANDBOX_GC_RUST_INPLACE_MINOR_ALL:
    case SANDBOX_GC_RUST_MINOR_SWEEP_ALL:
      return true;
  }
  return false;
}

static bool gc_verify_enabled() {
#ifdef TOIT_EMBEDDED
  return false;
#else
  static int enabled = -1;
  if (enabled < 0) {
    const char* v = gc_getenv("TOIT_SANDBOX_GC_VERIFY");
    enabled = (v != null && v[0] != '0' && v[0] != '\0') ? 1 : 0;
  }
  return enabled == 1;
#endif
}

static int gc_env_int(const char* name, int def) {
  const char* v = gc_getenv(name);
  return (v != null && v[0] != '\0') ? atoi(v) : def;
}

// --- Rust FFI declarations (verified/gc/src/entry.rs) -----------------------

extern "C" uword toit_gc_collect_inplace(
    uword* base, uword* ftab, uword nf, uword pw, uint16* ctab, uword ncls,
    uword sw, uword null_obj, uword smin, uword map_cid, uword list_cid, uword tomb_cid, uword large_cid,
    uword* mtab, uint32* mbase, uword* ltab, uword* lbase,
    uword* roots, uword nroots, uword* nodes, uword ncb, uword nn, uword* tused);

#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
extern "C" uword toit_gc_collect_sweep(
    uword* base, uword* ftab, uword nf, uword pw, uint16* ctab, uword ncls,
    uword sw, uword null_obj, uword map_cid, uword list_cid, uword tomb_cid, uword large_cid,
    uword* mtab, uint32* mbase, uword* ltab, uword* lbase,
    uword* roots, uword nroots, uword* nodes, uword ncb, uword nn, uword* tused,
    uword* runs_out, uword runs_cap, uword* run_cnt_out);
#endif

#ifdef TOIT_SANDBOX_RUST_GC_GEN
extern "C" uword toit_gc_collect_minor(
    uword* base, uword* ftab, uword nf, uword pw, uint16* ctab, uword ncls,
    uword sw, uword null_obj, uword map_cid, uword list_cid, uword tomb_cid, uword large_cid,
    uword* roots, uword nroots, uword* nodes, uword ncb, uword nn,
    uword* otab, uword* oused, uword* cdtab, uword ocap, uword no, uint8* cbase,
    uword run_p, uword run_o,
    uword* runs_io, uword runs_cap, uword* nruns_io, uword* tail_pg_io,
    uword* sp_bases, uword* sp_cards, uword nspares);
static const uword RUST_MINOR_FULL = ~static_cast<uword>(0);
// entry::MINOR_RESULT_ABORT: the minor collection found an entry assumption
// violated after its first write; the heap is partly scavenged.
static const uword RUST_MINOR_ABORT = ~static_cast<uword>(0) - 1;
#endif

// --- Counters, knobs, and trusted page pool ---------------------------------

enum RustGcWhy {
  WHY_NONE = 0,
  WHY_LIMIT,
  WHY_FLOOR,
  WHY_SOFT,
  WHY_GROWTH,
  WHY_NOPAGE,
  WHY_HARD,
  WHY_OOM,
  WHY_EXT,
  WHY_OTHER,
};

enum RustSweepReason {
  SWEEP_SWEEP = 0,
  SWEEP_FORCE,
  SWEEP_HARD,
  SWEEP_OTHER,
  SWEEP_BOUND,
  SWEEP_QUOTA,
  SWEEP_SMALL,
  SWEEP_WASTE,
};

static std::atomic<uint32> rust_gc_collections{0};
static std::atomic<uint32> rust_gc_max_us{0};
static std::atomic<uint32> rust_gc_sum_us{0};
static std::atomic<uint32> rust_gc_last_kept{0};
static std::atomic<uint32> rust_gc_max_kept{0};
static std::atomic<uint32> rust_gc_table_failures{0};
static std::atomic<uint32> rust_gc_long{0};
static std::atomic<uint32> rust_gc_migrated{0};
static std::atomic<uint32> rust_gc_by_limit{0};
static std::atomic<uint32> rust_gc_by_floor{0};
static std::atomic<uint32> rust_gc_spare_kept{0};
static std::atomic<uint32> rust_gc_spare_refused{0};
static std::atomic<uint32> rust_gc_sum_build_us{0};
static std::atomic<uint32> rust_gc_sum_call_us{0};
static std::atomic<uint32> rust_gc_sum_apply_us{0};
static std::atomic<uint32> rust_gc_by_soft{0};
static std::atomic<uint32> rust_gc_tails_reopened{0};
static std::atomic<uint32> rust_gc_cross_requests{0};
static std::atomic<uint32> rust_gc_max_pages{0};
static std::atomic<uint32> rust_gc_pages_at_max{0};
static std::atomic<uint32> rust_gc_max_build_us{0};
static std::atomic<uint32> rust_gc_max_call_us{0};
static std::atomic<uint32> rust_gc_max_apply_us{0};
static std::atomic<uint32> rust_gc_build_at_max{0};
static std::atomic<uint32> rust_gc_call_at_max{0};
static std::atomic<uint32> rust_gc_apply_at_max{0};
static std::atomic<uint32> rust_gc_tab_growths[3]{};
static std::atomic<uint32> rust_gc_tab_failures[3]{};
static std::atomic<uint32> rust_gc_tab_soft[3]{};
static std::atomic<uint32> rust_gc_tab_skipped[3]{};
static std::atomic<uint32> rust_gc_tab_max_words[3]{};

static bool atomic_max(std::atomic<uint32>* cell, uint32 value) {
  uint32 old = cell->load(std::memory_order_relaxed);
  while (value > old) {
    if (cell->compare_exchange_weak(old, value, std::memory_order_relaxed)) return true;
  }
  return false;
}

static int rust_gc_kind(Process* process) {
  if (process == null) return PrimitivePolicy::TRUSTED;
  if (process->policy()->is_untrusted()) return PrimitivePolicy::UNTRUSTED;
  return process->is_privileged() ? PrimitivePolicy::SYSTEM : PrimitivePolicy::TRUSTED;
}

static int rust_gc_core() {
#ifdef TOIT_FREERTOS
  return static_cast<int>(xPortGetCoreID());
#else
  return 0;
#endif
}

void sandbox_rust_gc_counters(SandboxRustGcCounters* c) {
  auto get = [](std::atomic<uint32>& cell) { return cell.load(std::memory_order_relaxed); };
  c->collections = get(rust_gc_collections);
  c->max_us = get(rust_gc_max_us);
  c->sum_us = get(rust_gc_sum_us);
  c->last_kept = get(rust_gc_last_kept);
  c->max_kept = get(rust_gc_max_kept);
  c->table_failures = get(rust_gc_table_failures);
  c->long_collections = get(rust_gc_long);
  c->migrated = get(rust_gc_migrated);
  c->by_limit = get(rust_gc_by_limit);
  c->by_floor = get(rust_gc_by_floor);
  c->spare_kept = get(rust_gc_spare_kept);
  c->spare_refused = get(rust_gc_spare_refused);
  c->sum_build_us = get(rust_gc_sum_build_us);
  c->sum_call_us = get(rust_gc_sum_call_us);
  c->sum_apply_us = get(rust_gc_sum_apply_us);
  c->by_soft = get(rust_gc_by_soft);
  c->tails_reopened = get(rust_gc_tails_reopened);
  c->cross_requests = get(rust_gc_cross_requests);
  c->max_pages = get(rust_gc_max_pages);
  c->pages_at_max = get(rust_gc_pages_at_max);
  c->max_build_us = get(rust_gc_max_build_us);
  c->max_call_us = get(rust_gc_max_call_us);
  c->max_apply_us = get(rust_gc_max_apply_us);
  c->build_at_max = get(rust_gc_build_at_max);
  c->call_at_max = get(rust_gc_call_at_max);
  c->apply_at_max = get(rust_gc_apply_at_max);
}

void sandbox_rust_gc_print_tables() {
  static const char* const names[3] = { "system", "trusted", "untrusted" };
  auto get = [](std::atomic<uint32>& cell) { return static_cast<unsigned>(cell.load(std::memory_order_relaxed)); };
  for (int i = 0; i < 3; i++) {
    printf("[rust-gc-tables] %s growths=%u failed=%u soft=%u skipped=%u max_bytes=%u\n",
           names[i], get(rust_gc_tab_growths[i]), get(rust_gc_tab_failures[i]), get(rust_gc_tab_soft[i]),
           get(rust_gc_tab_skipped[i]), get(rust_gc_tab_max_words[i]) * static_cast<unsigned>(WORD_SIZE));
  }
}

bool sandbox_rust_gc_cross_idle_only() {
#ifdef CONFIG_TOIT_SANDBOX_RUST_GC_CROSS_IDLE
  return true;
#else
  return false;
#endif
}

// Forced table failures for tests (`table-oom-test`, `trusted-heaps-test`).
static int rust_gc_table_fail_mode() {
#ifdef TOIT_FREERTOS
#ifdef CONFIG_TOIT_SANDBOX_RUST_GC_TABLE_FAIL_TRUSTED
  return CONFIG_TOIT_SANDBOX_RUST_GC_TABLE_FAIL_TRUSTED;
#else
  return 0;
#endif
#else
  static int mode = -2;
  if (mode == -2) {
    const char* v = gc_getenv("TOIT_SANDBOX_GC_TABLE_FAIL");
    mode = 0;
    if (v != null && v[0] == '1') mode = -1;
    else if (v != null && strncmp(v, "trusted:", 8) == 0) mode = Utils::max<int>(atoi(v + 8), 0);
  }
  return mode;
#endif
}

static bool rust_gc_table_drop(int kind) {
  int m = rust_gc_table_fail_mode();
  return m < 0 || (m > 0 && kind != PrimitivePolicy::UNTRUSTED);
}

static bool rust_gc_table_fail_now(int kind) {
  int m = rust_gc_table_fail_mode();
  if (m < 0) return true;
  if (m == 0 || kind == PrimitivePolicy::UNTRUSTED) return false;
  static std::atomic<uint32> attempts{0};
  uint32 n = attempts.fetch_add(1, std::memory_order_relaxed);
  return (n % static_cast<uint32>(m + 1)) != static_cast<uint32>(m);
}

static bool rust_gc_tables_optional(Process* process) {
  return rust_gc_kind(process) != PrimitivePolicy::UNTRUSTED;
}

// Trusted page pool (honors TOIT_SANDBOX_GC_TRUSTED_RETAIN_PAGES / _MS).
#ifdef TOIT_FREERTOS
static portMUX_TYPE rust_pool_mux = portMUX_INITIALIZER_UNLOCKED;
#define RUST_POOL_LOCK() portENTER_CRITICAL(&rust_pool_mux)
#define RUST_POOL_UNLOCK() portEXIT_CRITICAL(&rust_pool_mux)
#else
static std::mutex rust_pool_mutex;
#define RUST_POOL_LOCK() rust_pool_mutex.lock()
#define RUST_POOL_UNLOCK() rust_pool_mutex.unlock()
#endif
static Chunk* rust_pool_chunks[32];
static int64 rust_pool_stamp[32];
static uword rust_pool_count = 0;
static std::atomic<uword> rust_pool_size{0};

static uword rust_pool_cap() {
  static int cap = -1;
  if (cap < 0) cap = Utils::min<int>(Utils::max<int>(gc_env_int("TOIT_SANDBOX_GC_TRUSTED_RETAIN_PAGES", 0), 0), 32);
  return static_cast<uword>(cap);
}

static int64 rust_pool_ttl_us() {
  static int ms = -1;
  if (ms < 0) ms = Utils::max<int>(gc_env_int("TOIT_SANDBOX_GC_TRUSTED_RETAIN_MS", 0), 0);
  return static_cast<int64>(ms) * 1000;
}

static void rust_pool_trim(bool all) {
  if (rust_pool_size.load(std::memory_order_relaxed) == 0) return;
  Chunk* to_free[32];
  uword nfree = 0;
  RUST_POOL_LOCK();
  int64 now = OS::get_monotonic_time();
  int64 ttl = rust_pool_ttl_us();
  uword dst = 0;
  for (uword i = 0; i < rust_pool_count; i++) {
    if (all || (ttl > 0 && now - rust_pool_stamp[i] >= ttl)) {
      to_free[nfree++] = rust_pool_chunks[i];
    } else {
      rust_pool_chunks[dst] = rust_pool_chunks[i];
      rust_pool_stamp[dst] = rust_pool_stamp[i];
      dst++;
    }
  }
  rust_pool_count = dst;
  rust_pool_size.store(dst, std::memory_order_relaxed);
  RUST_POOL_UNLOCK();
  for (uword i = 0; i < nfree; i++) ObjectMemory::free_chunk(to_free[i]);
}

static void rust_pool_put(Chunk* chunk) {
  uword cap = rust_pool_cap();
  if (cap == 0) {
    ObjectMemory::free_chunk(chunk);
    return;
  }
  bool kept = false;
  RUST_POOL_LOCK();
  if (rust_pool_count < cap) {
    chunk->set_owner(null);
    rust_pool_chunks[rust_pool_count] = chunk;
    rust_pool_stamp[rust_pool_count] = OS::get_monotonic_time();
    rust_pool_count++;
    rust_pool_size.store(rust_pool_count, std::memory_order_relaxed);
    kept = true;
  }
  RUST_POOL_UNLOCK();
  if (!kept) ObjectMemory::free_chunk(chunk);
}

static Chunk* rust_pool_take(Space* owner) {
  if (rust_pool_size.load(std::memory_order_relaxed) == 0) return null;
  Chunk* c = null;
  RUST_POOL_LOCK();
  if (rust_pool_count > 0) {
    c = rust_pool_chunks[--rust_pool_count];
    rust_pool_size.store(rust_pool_count, std::memory_order_relaxed);
  }
  RUST_POOL_UNLOCK();
  if (c != null) c->set_owner(owner);
  return c;
}

// Growth budget near sandbox floor (`growth-budget-test`, `trusted-heaps-test`).
static word rust_gc_soft_bytes() {
  static int kb = -1;
  if (kb < 0) kb = Utils::max<int>(gc_env_int("TOIT_SANDBOX_GC_SOFT_KB", 0), 0);
  return static_cast<word>(kb) * 1024;
}

static bool rust_gc_collect_first(uword pages_since_gc) {
  word soft = rust_gc_soft_bytes();
  if (soft <= 0 || pages_since_gc == 0) return false;
  word floor = Process::sandbox_heap_floor();
  if (floor <= 0) return false;
  word mark = floor + Process::sandbox_growth_headroom() + soft;
  return Process::system_free_bytes() < mark;
}

static int rust_gc_trusted_growth_pct() {
  static int pct = -1;
  if (pct < 0) pct = Utils::max<int>(gc_env_int("TOIT_SANDBOX_GC_TRUSTED_GROWTH_PCT", 25), 0);
  return pct;
}

static bool rust_gc_trusted_collect_first(int kind, uword heap_bytes, uword pages_since_gc) {
  if (kind == PrimitivePolicy::UNTRUSTED || pages_since_gc == 0) return false;
  int pct = rust_gc_trusted_growth_pct();
  if (pct <= 0) return false;
  uword pages = heap_bytes / TOIT_PAGE_SIZE;
  uword kept = pages > pages_since_gc ? pages - pages_since_gc : 0;
  uword allowed = Utils::max<uword>(2, (kept * static_cast<uword>(pct)) / 100);
  return pages_since_gc >= allowed;
}

static const uword RUST_GC_TABLE_SLACK = 256;

static uword rust_gc_words(uword pages, word roots, word nodes, word callbacks) {
  uword vm = static_cast<uword>(nodes - callbacks);
  uword base = 5 * pages + 2 * static_cast<uword>(roots) + 6 * static_cast<uword>(Utils::max<word>(nodes, 1)) + 2 * vm;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  base += 3 * 256 + pages;  // runs_out + kept_map
#endif
  return base;
}

bool TwoSpaceHeap::rust_gc_reserve(uword words) {
  if (words <= rust_gc_capacity_) return true;
  int kind = rust_gc_kind(process());
  uword* tables = rust_gc_table_fail_now(kind) ? null : static_cast<uword*>(malloc(words * WORD_SIZE));
  if (tables == null) {
    rust_gc_tab_failures[kind].fetch_add(1, std::memory_order_relaxed);
    return false;
  }
  free(rust_gc_tables_);
  rust_gc_tables_ = tables;
  rust_gc_capacity_ = words;
  rust_gc_tab_growths[kind].fetch_add(1, std::memory_order_relaxed);
  atomic_max(&rust_gc_tab_max_words[kind], static_cast<uint32>(words));
  return true;
}

uword TwoSpaceHeap::rust_gc_table_words(uword pages) {
  class Counter : public RootCallback {
   public:
    word count = 0;
    void do_roots(Object** roots, word length) override { USE(roots); count += length; }
  } counter;
  process_heap_->iterate_roots(&counter);
  word callbacks = 0;
  word nodes = process_heap_->rust_gc_node_count(&callbacks);
  return rust_gc_words(pages, counter.count, nodes, callbacks) + RUST_GC_TABLE_SLACK;
}

word TwoSpaceHeap::rust_gc_adjust_limit(word pending, uword reserved, word max) {
  USE(reserved);
  if (max > 0 && pending > max) return max;
  return pending;
}

// --- Sweep policy (TOIT_SANDBOX_RUST_GC_SWEEP) ------------------------------

#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
static uword rust_sweep_min_bytes() {
  static int kb = -1;
  if (kb < 0) kb = Utils::max<int>(gc_env_int("TOIT_SANDBOX_GC_SWEEP_MIN_KB", 128), 0);
  return static_cast<uword>(kb) * 1024;
}

static int rust_sweep_waste_div() {
  static int div = -1;
  if (div < 0) div = Utils::max<int>(gc_env_int("TOIT_SANDBOX_GC_SWEEP_WASTE_DIV", 8), 0);
  return div;
}

static int rust_sweep_force_mode() {
  static int mode = -1;
  if (mode < 0) {
    const char* v = gc_getenv("TOIT_SANDBOX_GC_SWEEP_FORCE");
    mode = 0;
    if (v != null) {
      if (strcmp(v, "sweep") == 0) mode = 1;
      else if (strcmp(v, "compact") == 0) mode = 2;
      else if (strcmp(v, "cycle") == 0) mode = 3;
    }
  }
  return mode;
}

static bool rust_sweep_trace_enabled() {
  static int on = -1;
  if (on < 0) {
    const char* v = gc_getenv("TOIT_SANDBOX_GC_SWEEP_TRACE");
    on = (v != null && v[0] != '0' && v[0] != '\0') ? 1 : 0;
  }
  return on == 1;
}

bool TwoSpaceHeap::rust_sweep_decide(bool try_hard, int why) {
  ObjectHeap* heap = process_heap_;
  Process* owner = process();
  word floor = Process::sandbox_heap_floor();
  bool below_mark = floor > 0 && Process::system_free_bytes() < floor + Process::sandbox_growth_headroom();
  if (try_hard) {
    rust_sweep_reason_ = SWEEP_HARD;
    return false;
  }
  if (owner != null && owner->is_suspended()) {
    rust_sweep_reason_ = SWEEP_OTHER;
    return false;
  }
  if (why == WHY_FLOOR || why == WHY_NOPAGE || why == WHY_OOM || heap->system_refused_memory() || below_mark) {
    rust_sweep_reason_ = SWEEP_BOUND;
    return false;
  }
  if (heap->has_max_heap_size() &&
      size() + heap->external_memory() + TOIT_PAGE_SIZE > static_cast<uword>(heap->max_heap_size())) {
    rust_sweep_reason_ = SWEEP_QUOTA;
    return false;
  }
  int force = rust_sweep_force_mode();
  if (force == 1) { rust_sweep_reason_ = SWEEP_SWEEP; return true; }
  if (force == 2) { rust_sweep_reason_ = SWEEP_FORCE; return false; }
  if (force == 3) {
    static std::atomic<uint32> cyc{0};
    bool sw = (cyc.fetch_add(1, std::memory_order_relaxed) & 1) == 0;
    rust_sweep_reason_ = sw ? SWEEP_SWEEP : SWEEP_FORCE;
    return sw;
  }
  if (size() < rust_sweep_min_bytes()) {
    rust_sweep_reason_ = SWEEP_SMALL;
    return false;
  }
  int div = rust_sweep_waste_div();
  if (div > 0) {
    uword bound = Utils::max<uword>(TOIT_PAGE_SIZE, rust_sweep_kept_ * TOIT_PAGE_SIZE / static_cast<uword>(div));
    if (copying_waste_ >= bound) {
      rust_sweep_reason_ = SWEEP_WASTE;
      return false;
    }
  }
  rust_sweep_reason_ = SWEEP_SWEEP;
  return true;
}

static const char* rust_sweep_reason_name(uint8 r) {
  switch (r) {
    case SWEEP_SWEEP: return "sweep";
    case SWEEP_FORCE: return "force";
    case SWEEP_HARD:  return "hard";
    case SWEEP_OTHER: return "other";
    case SWEEP_BOUND: return "bound";
    case SWEEP_QUOTA: return "quota";
    case SWEEP_SMALL: return "small";
    case SWEEP_WASTE: return "waste";
    default: return "other";
  }
}
#endif

// --- Generational state helpers (TOIT_SANDBOX_RUST_GC_GEN) ------------------

#ifdef TOIT_SANDBOX_RUST_GC_GEN
static uword rust_gen_min_old_bytes() {
  static int kb = -1;
  if (kb < 0) kb = Utils::max<int>(gc_env_int("TOIT_SANDBOX_GC_GEN_MIN_KB", 128), 0);
  return static_cast<uword>(kb) * 1024;
}

// TOIT_SANDBOX_GC_YOUNG_KB: a fixed young space; without it the young space
// is 64 KB or an eighth of the old space's used bytes, whichever is larger,
// up to RUST_GEN_MAX_YOUNG_PAGES (rust_gen_young_pages).
static bool rust_gen_young_fixed() {
  static int fixed = -1;
  if (fixed < 0) {
    const char* v = gc_getenv("TOIT_SANDBOX_GC_YOUNG_KB");
    fixed = (v != null && v[0] != '\0') ? 1 : 0;
  }
  return fixed == 1;
}

static uword rust_gen_young_bytes_limit() {
  static int kb = -1;
  if (kb < 0) kb = Utils::max<int>(gc_env_int("TOIT_SANDBOX_GC_YOUNG_KB", 64), 0);
  return static_cast<uword>(kb) * 1024;
}

// The most young pages collect_minor takes (its spare reservation, two pages
// per young page, is at most 64 pages).
static const uword RUST_GEN_MAX_YOUNG_PAGES = 32;

static bool rust_gen_tail_skip_mode() {
  static int on = -1;
  if (on < 0) {
    const char* v = gc_getenv("TOIT_SANDBOX_GC_GEN_TAIL_SKIP");
    on = (v != null && v[0] != '0' && v[0] != '\0') ? 1 : 0;
  }
  return on == 1;
}

static bool rust_gen_full_every_due() {
  static int every = -1;
  if (every < 0) every = Utils::max<int>(gc_env_int("TOIT_SANDBOX_GC_GEN_FULL_EVERY", 0), 0);
  if (every <= 0) return false;
  static std::atomic<uint32> cnt{0};
  return (cnt.fetch_add(1, std::memory_order_relaxed) + 1) % static_cast<uint32>(every) == 0;
}

bool TwoSpaceHeap::rust_gen_old_reserve(uword pages) {
  if (rust_gen_runs_ == null) {
    rust_gen_runs_ = static_cast<uword*>(calloc(3 * RUST_GEN_MAX_RUNS, WORD_SIZE));
    if (rust_gen_runs_ == null) return false;
  }
  if (pages <= rust_gen_old_capacity_) return true;
  uword cap = Utils::max<uword>(pages, rust_gen_old_capacity_ * 2);
  if (cap < 16) cap = 16;
  Chunk** nold = static_cast<Chunk**>(malloc(cap * sizeof(Chunk*)));
  uword* nused = static_cast<uword*>(malloc(cap * sizeof(uword)));
  if (nold == null || nused == null) {
    free(nold);
    free(nused);
    return false;
  }
  if (rust_gen_old_count_ > 0) {
    memcpy(nold, rust_gen_old_, rust_gen_old_count_ * sizeof(Chunk*));
    memcpy(nused, rust_gen_used_, rust_gen_old_count_ * sizeof(uword));
  }
  free(rust_gen_old_);
  free(rust_gen_used_);
  rust_gen_old_ = nold;
  rust_gen_used_ = nused;
  rust_gen_old_capacity_ = cap;
  return true;
}

bool TwoSpaceHeap::rust_gen_active() const {
  return rust_gen_ && rust_gen_old_count_ > 0 && rust_gen_old_bytes_ >= rust_gen_min_old_bytes();
}

// A young space that grows with the old space (an eighth of it) makes the
// minor collections' costs that grow with the old space (the old-page
// tables handed over, the verify mode's checks: RustVerifyCache) amortized
// over at least that much allocation, up to RUST_GEN_MAX_YOUNG_PAGES.
uword TwoSpaceHeap::rust_gen_young_pages() const {
  uword bytes = rust_gen_young_bytes_limit();
  uword pages = Utils::max<uword>((bytes + TOIT_PAGE_SIZE - 1) / TOIT_PAGE_SIZE, 1);
  if (rust_gen_young_fixed()) return pages;
  uword grown = Utils::min<uword>((rust_gen_old_bytes_ / 8) / TOIT_PAGE_SIZE, RUST_GEN_MAX_YOUNG_PAGES);
  return Utils::max<uword>(pages, grown);
}

bool TwoSpaceHeap::rust_gen_minor_allowed() const {
  return !rust_gen_full_next_ && rust_gen_active();
}

bool TwoSpaceHeap::rust_gen_take_test_skip() {
  if (!rust_gen_test_skip_) return false;
  rust_gen_test_skip_ = false;
  return true;
}

bool TwoSpaceHeap::rust_gen_clear_cards(Chunk* chunk, bool only_if_dirty) {
  uword nc = (TOIT_PAGE_SIZE / WORD_SIZE) / (GcMetadata::CARD_SIZE / WORD_SIZE);
  uint8* cards = GcMetadata::remembered_set_for(chunk->start());
  if (only_if_dirty) {
    bool dirty = false;
    for (uword i = 0; i < nc; i++) {
      if (cards[i] != GcMetadata::NO_NEW_SPACE_POINTERS) { dirty = true; break; }
    }
    if (!dirty) return false;
  }
  memset(cards, GcMetadata::NO_NEW_SPACE_POINTERS, nc);
  return true;
}

void TwoSpaceHeap::rust_gen_fresh_page(Chunk* spare) {
  if (spare != null) {
    semi_space_.top_ = spare->start();
    semi_space_.limit_ = spare->end();
    write_sentinel_at(semi_space_.top_);
    copying_pages_since_gc_ = 1;
    copying_current_ = null;
    return;
  }
  // No spare page: close allocation window at last old page's top so next
  // allocation takes a fresh young page in copying_allocate_slow.
  uword last = rust_gen_old_count_ - 1;
  uword top = rust_gen_old_[last]->start() + (rust_gen_used_[last] << WORD_SHIFT);
  semi_space_.top_ = top;
  semi_space_.limit_ = top;
  copying_pages_since_gc_ = 0;
  copying_current_ = null;
}

void TwoSpaceHeap::rust_gen_after_full(bool ran, uword pages_since, uword pages_before,
                                       Chunk** chunks, const uword* tused, uword tn, bool kept_spare,
                                       const uword* runs_out, uword run_cnt, const uword* kept_map) {
  if (!ran) {
    copying_pages_since_gc_ = pages_since;
    return;
  }
  rust_gen_full_next_ = false;
  rust_gen_tail_pg_ = 0;
  rust_gen_nruns_ = 0;
  if (pages_before == 0 || tn == 0) {
    rust_gen_old_count_ = 0;
    rust_gen_old_bytes_ = 0;
    return;
  }
  if (!rust_gen_old_reserve(tn)) {
    rust_gen_old_count_ = 0;
    rust_gen_old_bytes_ = 0;
    rust_gen_full_next_ = true;
    return;
  }
  uword total_words = 0;
  for (uword i = 0; i < tn; i++) {
    rust_gen_old_[i] = chunks[i];
    rust_gen_used_[i] = tused[i];
    total_words += tused[i];
    rust_gen_clear_cards(chunks[i], false);
  }
  rust_gen_old_count_ = tn;
  rust_gen_old_bytes_ = total_words << WORD_SHIFT;
  // Record swept reusable FreeRuns (>= 8 words) remapped to kept old page indices.
  // entry::scav_runs_dead, link (2): a run is kept only if it lies strictly
  // after the previous kept run (the sweep's order, preserved by the
  // increasing map of kept pages) and its first three words are still the
  // FreeListRegion the sweep wrote (header, size, 0; the collector checks
  // the same words again, entry::load_runs, proved).
  if (runs_out != null && run_cnt > 0 && rust_gen_runs_ != null) {
    static const uword FREE_REGION_WORD = ~static_cast<uword>(45);  // freelist::free_region_word.
    uword out = 0;
    uword prev_pg = 0;
    uword prev_end = 0;
    for (uword i = 0; i < run_cnt && out < RUST_GEN_MAX_RUNS; i++) {
      uword orig_pg = runs_out[3 * i];
      uword off = runs_out[3 * i + 1];
      uword len = runs_out[3 * i + 2];
      uword mapped = kept_map != null ? kept_map[orig_pg] : orig_pg;
      if (mapped < tn && len >= 3 && off < rust_gen_used_[mapped] &&
          len <= rust_gen_used_[mapped] - off &&
          (out == 0 || mapped > prev_pg || (mapped == prev_pg && off >= prev_end)) &&
          reinterpret_cast<const uword*>(chunks[mapped]->start())[off] == FREE_REGION_WORD &&
          reinterpret_cast<const uword*>(chunks[mapped]->start())[off + 1] == (len << WORD_SHIFT) &&
          reinterpret_cast<const uword*>(chunks[mapped]->start())[off + 2] == 0) {
        prev_pg = mapped;
        prev_end = off + len;
        rust_gen_runs_[3 * out] = mapped;
        rust_gen_runs_[3 * out + 1] = off;
        rust_gen_runs_[3 * out + 2] = len;
        out++;
      }
    }
    rust_gen_nruns_ = out;
  }
  if (rust_gen_active()) {
    rust_tail_chunk_ = null;
    rust_gen_fresh_page(kept_spare ? semi_space_.chunk_list_.last() : null);
    // Keep copying_closed_used_ equal to all old pages when window is on fresh page.
    if (kept_spare) copying_closed_used_ = rust_gen_old_bytes_;
    else copying_closed_used_ = rust_gen_old_bytes_ - (rust_gen_used_[tn - 1] << WORD_SHIFT);
  }
}
#endif

// --- Verification helper (TOIT_SANDBOX_GC_VERIFY=1, hosts only) -------------

#ifndef TOIT_EMBEDDED
struct VerifyPageEntry {
  uword start;
  uword end;
  uword used;
};

#ifdef TOIT_SANDBOX_RUST_GC_GEN
// Verify mode's page cache (one per heap with generations; hosts only).
// Verify mode checks the whole old space at every minor collection: before
// it, that every old object holding a young reference lies on a dirty card
// (verify_minor_cards); after it, that every old page is tiled by objects
// and that every reference of the runtime and of every object points at an
// object (verify_pages). With a fixed young space the number of minor
// collections grows with the allocation, so walking every object of the
// old space at each made the run time quadratic in the heap
// (cli/large-array-chain-snapshot: 1,000,000 objects, about 1500 s).
//
// The cache keeps, per old page, a copy of its used words and of its object
// starts as the last check after a minor collection found them, and the
// checks walk only the pages whose words changed since (an exact
// comparison, no hash): the results of a page's walk depend only on its
// words, its top and the pages its references point into. The checks stay
// the same, by these arguments:
// - Tiling: a page with the same words and top is tiled as before.
// - References (verify_pages): an unchanged page's references pointed at
//   object starts of the pages of the last check (or at the program heap).
//   They still do if every page of the last check is still an old page at
//   the same index with the same start, and every object start it had is
//   still one (checked for every changed page). Otherwise every page is
//   walked. The roots are always checked.
// - Cards (verify_minor_cards): an unchanged page held no young reference
//   at the last check (its references pointed into old pages, which stay
//   old pages until a full collection; checked as above), so it holds none
//   now.
// A full collection moves objects: the pages differ (other words, starts or
// indices) and are walked. The cache costs a copy of the old space (verify
// mode only); the comparison is a memcmp of the old space per check.
struct RustVerifyPage {
  uword start;
  uword size;
  uword used;      // Words.
  uword* words;    // Copy of the used words (size bytes allocated).
  uint8* starts;   // Copy of the page's mark bits (size >> MARK_BITS_SHIFT bytes).
};

struct RustVerifyCache {
  uword count;
  uword capacity;
  RustVerifyPage* pages;
};

void rust_verify_cache_free(void* raw) {
  RustVerifyCache* cache = static_cast<RustVerifyCache*>(raw);
  if (cache == null) return;
  for (uword i = 0; i < cache->capacity; i++) {
    free(cache->pages[i].words);
    free(cache->pages[i].starts);
  }
  free(cache->pages);
  free(cache);
}

static uword rust_verify_mark_bytes(const Chunk* chunk) {
  return chunk->size() >> GcMetadata::MARK_BITS_SHIFT;
}

static uint8* rust_verify_mark_base(const Chunk* chunk) {
  return reinterpret_cast<uint8*>(GcMetadata::mark_bits_for(chunk->start()));
}

// Whether the cache describes every one of its pages as an old page at the
// same index and start now (no page of the last check has left).
static bool rust_verify_cache_pages_kept(const RustVerifyCache* cache, Chunk** chunks, uword n) {
  if (cache == null || cache->count == 0 || cache->count > n) return false;
  for (uword p = 0; p < cache->count; p++) {
    if (cache->pages[p].start != chunks[p]->start() || cache->pages[p].size != chunks[p]->size()) return false;
  }
  return true;
}

// Whether page p's words and top are those of the cache's copy.
static bool rust_verify_cache_same(const RustVerifyCache* cache, uword p, Chunk* chunk, uword used) {
  if (p >= cache->count) return false;
  const RustVerifyPage* e = &cache->pages[p];
  return e->start == chunk->start() && e->size == chunk->size() && e->used == used &&
         memcmp(e->words, reinterpret_cast<void*>(chunk->start()), used << WORD_SHIFT) == 0;
}

// Records page p's words and mark bits (the object starts) in the cache.
static void rust_verify_cache_store(RustVerifyCache* cache, uword p, Chunk* chunk, uword used) {
  if (p >= cache->capacity) {
    uword capacity = Utils::max<uword>(2 * cache->capacity, Utils::max<uword>(p + 1, 16));
    RustVerifyPage* grown = static_cast<RustVerifyPage*>(realloc(cache->pages, capacity * sizeof(RustVerifyPage)));
    if (grown == null) FATAL("sandbox Rust GC verify: out of memory");
    for (uword i = cache->capacity; i < capacity; i++) grown[i] = { 0, 0, 0, null, null };
    cache->pages = grown;
    cache->capacity = capacity;
  }
  RustVerifyPage* e = &cache->pages[p];
  if (e->words == null || e->size != chunk->size()) {
    free(e->words);
    free(e->starts);
    e->words = static_cast<uword*>(malloc(chunk->size()));
    e->starts = static_cast<uint8*>(malloc(rust_verify_mark_bytes(chunk)));
    if (e->words == null || e->starts == null) FATAL("sandbox Rust GC verify: out of memory");
  }
  e->start = chunk->start();
  e->size = chunk->size();
  e->used = used;
  memcpy(e->words, reinterpret_cast<void*>(chunk->start()), used << WORD_SHIFT);
  memcpy(e->starts, rust_verify_mark_base(chunk), rust_verify_mark_bytes(chunk));
}
#endif

static int verify_page_compare(const void* a, const void* b) {
  uword x = static_cast<const VerifyPageEntry*>(a)->start;
  uword y = static_cast<const VerifyPageEntry*>(b)->start;
  return x < y ? -1 : (x > y ? 1 : 0);
}

class RustHeapVerifier : public RootCallback {
 public:
  RustHeapVerifier(Process* owner, const VerifyPageEntry* sorted, uword n)
      : owner_(owner), sorted_(sorted), n_(n) {}

  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) {
      Object* v = roots[i];
      if (!is_heap_object(v)) continue;
      if (owner_ != null && HeapObject::cast(v)->on_program_heap(owner_)) continue;
      uword addr = reinterpret_cast<uword>(v) - Object::HEAP_TAG;
      if (n_ == 0 || addr < sorted_[0].start || addr >= sorted_[n_ - 1].end) {
        FATAL("sandbox Rust GC verify: slot %p holds dangling ref %p outside kept pages", roots + i, v);
      }
      uword lo = 0, hi = n_;
      bool found = false;
      while (lo < hi) {
        uword mid = lo + ((hi - lo) >> 1);
        if (addr < sorted_[mid].start) hi = mid;
        else if (addr >= sorted_[mid].end) lo = mid + 1;
        else {
          uword off_w = (addr - sorted_[mid].start) >> WORD_SHIFT;
          bool ok = off_w < sorted_[mid].used &&
                    (*GcMetadata::mark_bits_for(addr) & (1u << ((addr >> WORD_SHIFT) & 31))) != 0;
          if (!ok) FATAL("sandbox Rust GC verify: slot %p holds invalid ref %p (page %zu)", roots + i, v, static_cast<size_t>(mid));
          found = true;
          break;
        }
      }
      if (!found) {
        FATAL("sandbox Rust GC verify: slot %p holds dangling ref %p between pages", roots + i, v);
      }
    }
  }

 private:
  Process* owner_;
  const VerifyPageEntry* sorted_;
  uword n_;
};

// The check after a collection: every page tiled, every reference of the
// runtime and of every object an object start below its page's top (or on
// the program heap). With `cache_slot` (minor collections, see
// RustVerifyCache) the pages unchanged since the last check are not walked.
static void verify_pages(Program* program, ObjectHeap* roots, Chunk** chunks, const uword* used_words, uword n,
                         void** cache_slot = null) {
  if (!gc_verify_enabled() || n == 0) return;
  VerifyPageEntry* sorted = static_cast<VerifyPageEntry*>(malloc(n * sizeof(VerifyPageEntry)));
  bool* same = static_cast<bool*>(malloc(n * sizeof(bool)));
  if (sorted == null || same == null) FATAL("sandbox Rust GC verify: out of memory");
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  RustVerifyCache* cache = null;
  if (cache_slot != null) {
    if (*cache_slot == null) {
      // All zero: no page.
      *cache_slot = calloc(1, sizeof(RustVerifyCache));
      if (*cache_slot == null) FATAL("sandbox Rust GC verify: out of memory");
    }
    cache = static_cast<RustVerifyCache*>(*cache_slot);
  }
  // Every page is walked unless every page of the last check is still here.
  bool walk_all = !rust_verify_cache_pages_kept(cache, chunks, n);
#else
  USE(cache_slot);
  bool walk_all = true;
#endif
  for (uword p = 0; p < n; p++) sorted[p] = { chunks[p]->start(), chunks[p]->end(), used_words[p] };
  qsort(sorted, n, sizeof(VerifyPageEntry), verify_page_compare);
  for (uword p = 0; p < n; p++) {
    same[p] = false;
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    if (!walk_all) same[p] = rust_verify_cache_same(cache, p, chunks[p], used_words[p]);
#endif
    GcMetadata::clear_mark_bits_for_chunk(chunks[p]);
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    if (same[p]) {
      memcpy(rust_verify_mark_base(chunks[p]), cache->pages[p].starts, rust_verify_mark_bytes(chunks[p]));
      continue;
    }
#endif
    uword cur = chunks[p]->start();
    uword end = cur + (used_words[p] << WORD_SHIFT);
    while (cur < end) {
      HeapObject* obj = HeapObject::from_address(cur);
      word sz = obj->size(program);
      if (sz <= 0 || cur + static_cast<uword>(sz) > end) {
        FATAL("sandbox Rust GC verify: corrupt object at %p size=%zd end=%p",
              reinterpret_cast<void*>(cur), static_cast<ssize_t>(sz), reinterpret_cast<void*>(end));
      }
      if (!obj->is_a_free_object()) {
        *GcMetadata::mark_bits_for(cur) |= (1u << ((cur >> WORD_SHIFT) & 31));
      }
      cur += static_cast<uword>(sz);
    }
    if (cur != end) FATAL("sandbox Rust GC verify: page %zu did not end at top", static_cast<size_t>(p));
  }
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // A changed page of the last check must keep every object start it had:
  // the unchanged pages' references may point at them.
  for (uword p = 0; !walk_all && p < cache->count; p++) {
    if (same[p]) continue;
    const uint32* was = reinterpret_cast<const uint32*>(cache->pages[p].starts);
    const uint32* now = reinterpret_cast<const uint32*>(rust_verify_mark_base(chunks[p]));
    uword lines = rust_verify_mark_bytes(chunks[p]) / sizeof(uint32);
    for (uword i = 0; i < lines; i++) {
      if ((was[i] & ~now[i]) != 0) { walk_all = true; break; }
    }
  }
#endif
  RustHeapVerifier checker(roots->owner(), sorted, n);
  roots->iterate_roots(&checker);
  for (uword p = 0; p < n; p++) {
    if (same[p] && !walk_all) continue;
    uword cur = chunks[p]->start();
    uword end = cur + (used_words[p] << WORD_SHIFT);
    while (cur < end) {
      HeapObject* obj = HeapObject::from_address(cur);
      word sz = obj->size(program);
      if (!obj->is_a_free_object()) obj->roots_do(program, &checker);
      cur += static_cast<uword>(sz);
    }
  }
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  if (cache != null) {
    for (uword p = 0; p < n; p++) {
      if (!same[p]) rust_verify_cache_store(cache, p, chunks[p], used_words[p]);
    }
    cache->count = n;
  }
#endif
  for (uword p = 0; p < n; p++) GcMetadata::clear_mark_bits_for_chunk(chunks[p]);
  free(same);
  free(sorted);
}

#ifdef TOIT_SANDBOX_RUST_GC_GEN
// The check before a minor collection: every old object (but the running
// stack) that holds a young reference lies on a dirty card. The pages
// unchanged since the last check after a minor collection hold no young
// reference and are not walked (RustVerifyCache).
static void verify_minor_cards(Program* program, ObjectHeap* roots,
                               Chunk** old_chunks, const uword* old_used, uword no,
                               Chunk** young_chunks, uword nf, void* const* cache_slot) {
  if (!gc_verify_enabled()) return;
  const RustVerifyCache* cache = static_cast<const RustVerifyCache*>(*cache_slot);
  bool use_cache = rust_verify_cache_pages_kept(cache, old_chunks, no);
  HeapObject* run_stack = (roots->task() != null) ? roots->task()->stack() : null;
  class CardCheck : public RootCallback {
   public:
    CardCheck(Chunk** y, uword nf, uword obj_addr) : y_(y), nf_(nf), obj_(obj_addr) {}
    void do_roots(Object** slots, word len) override {
      for (word i = 0; i < len; i++) {
        Object* v = slots[i];
        if (!is_heap_object(v)) continue;
        uword a = reinterpret_cast<uword>(v) - Object::HEAP_TAG;
        for (uword k = 0; k < nf_; k++) {
          if (a >= y_[k]->start() && a < y_[k]->end()) {
            uint8 card = *GcMetadata::remembered_set_for(obj_);
            if (card == GcMetadata::NO_NEW_SPACE_POINTERS) {
              FATAL("sandbox Rust GC verify: old object %p holds young ref %p on clean card",
                    reinterpret_cast<void*>(obj_), v);
            }
            return;
          }
        }
      }
    }
   private:
    Chunk** y_;
    uword nf_;
    uword obj_;
  };
  for (uword p = 0; p < no; p++) {
    if (use_cache && rust_verify_cache_same(cache, p, old_chunks[p], old_used[p])) continue;
    uword cur = old_chunks[p]->start();
    uword end = cur + (old_used[p] << WORD_SHIFT);
    while (cur < end) {
      HeapObject* obj = HeapObject::from_address(cur);
      word sz = obj->size(program);
      if (sz <= 0 || cur + static_cast<uword>(sz) > end) {
        FATAL("sandbox Rust GC verify: corrupt old object at %p size=%zd", reinterpret_cast<void*>(cur), static_cast<ssize_t>(sz));
      }
      if (obj != run_stack && !obj->is_a_free_object()) {
        CardCheck cc(young_chunks, nf, cur);
        obj->roots_do(program, &cc);
      }
      cur += static_cast<uword>(sz);
    }
  }
}
#endif
#endif  // !TOIT_EMBEDDED

// --- Collector driver (full compact, full FreeListRegion sweep, minor scav) --

class RootSlots : public RootCallback {
 public:
  Object*** slots = null;
  word count = 0;
  void do_roots(Object** roots, word length) override {
    if (slots != null) {
      for (word i = 0; i < length; i++) slots[count + i] = &roots[i];
    }
    count += length;
  }
};

class SandboxRustCollector {
 public:
  explicit SandboxRustCollector(TwoSpaceHeap* heap)
      : program_(heap->program_), heap_(heap), space_(heap->new_space()) {}

  void collect();
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  bool collect_minor();
#endif

  uword pages_before() const { return nf_; }
  uword pages_after() const { return tn_; }
  uword live_bytes() const { return live_bytes_; }
  bool skipped() const { return skipped_; }
  bool kept_spare() const { return kept_spare_; }
  Chunk* tail_chunk() const { return tail_chunk_; }
  uword tail_top() const { return tail_top_; }
  void set_retain(bool v) { retain_ = v; }
  uint32 build_us() const { return static_cast<uint32>(t_call_ - t_start_); }
  uint32 call_us() const { return static_cast<uint32>(t_return_ - t_call_); }
  uint32 apply_us() const { return static_cast<uint32>(t_end_ - t_return_); }
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  void set_sweep(bool v) { sweep_ = v; }
  bool swept() const { return sweep_ && !skipped_ && nf_ > 0; }
  uword waste_bytes() const { return waste_bytes_; }
  uword kept_pages() const { return kept_pages_; }
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  Chunk** chunks() const { return chunks_; }
  const uword* tused() const { return tused_; }
  uword gen_kept() const { return kept_pages_; }
  const uword* runs_out() const { return runs_out_; }
  uword run_cnt() const { return run_cnt_; }
  const uword* kept_map() const { return kept_map_; }
#endif

 private:
  bool keep_spare_page(ObjectHeap* roots, uword last_used_words) {
    if (last_used_words == 0) return false;
    Process* owner = roots->owner();
    if (owner != null && owner->policy()->is_untrusted()) {
      word floor = Process::sandbox_heap_floor();
      if (floor > 0 && Process::system_free_bytes() < floor) return false;
    }
    return true;
  }

  void release_chunk(Chunk* c) {
    if (retain_) rust_pool_put(c);
    else ObjectMemory::free_chunk(c);
  }

  Program* program_;
  TwoSpaceHeap* heap_;
  SemiSpace* space_;
  uword nf_ = 0;
  uword tn_ = 0;
  uword kept_pages_ = 0;
  uword live_bytes_ = 0;
  bool skipped_ = false;
  bool kept_spare_ = false;
  bool retain_ = false;
  Chunk* tail_chunk_ = null;
  uword tail_top_ = 0;
  int64 t_start_ = 0;
  int64 t_call_ = 0;
  int64 t_return_ = 0;
  int64 t_end_ = 0;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  bool sweep_ = false;
  uword waste_bytes_ = 0;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  Chunk** chunks_ = null;
  uword* tused_ = null;
  uword* runs_out_ = null;
  uword run_cnt_ = 0;
  uword* kept_map_ = null;
#endif
};

void SandboxRustCollector::collect() {
  t_start_ = OS::get_monotonic_time();
  ObjectHeap* roots = heap_->process_heap_;
  space_->flush();
  for (auto chunk : space_->chunk_list_) { USE(chunk); nf_++; }
  if (nf_ == 0) {
    Chunk* chunk = ObjectMemory::allocate_chunk(space_, TOIT_PAGE_SIZE);
    if (chunk == null) {
      heap_->report_malloc_failed();
      skipped_ = true;
      return;
    }
    space_->chunk_list_.append(chunk);
    space_->top_ = chunk->start();
    space_->limit_ = chunk->end();
    write_sentinel_at(space_->top_);
    tn_ = 1;
    kept_pages_ = 1;
    t_call_ = t_return_ = t_end_ = OS::get_monotonic_time();
    return;
  }

  RootSlots counter;
  roots->iterate_roots(&counter);
  word nroots = counter.count;
  word ncb = 0;
  word nn = roots->rust_gc_node_count(&ncb);
  int kind = rust_gc_kind(heap_->process());
  if (rust_gc_table_drop(kind)) {
    free(heap_->rust_gc_tables_);
    heap_->rust_gc_tables_ = null;
    heap_->rust_gc_capacity_ = 0;
  }
  uword words = rust_gc_words(nf_, nroots, nn, ncb);
  if (!heap_->rust_gc_reserve(words)
#ifdef TOIT_SANDBOX_RUST_GC_GEN
      || heap_->rust_gen_take_test_skip()
#endif
      ) {
    rust_gc_table_failures.fetch_add(1, std::memory_order_relaxed);
    rust_gc_tab_skipped[kind].fetch_add(1, std::memory_order_relaxed);
    heap_->report_malloc_failed();
    skipped_ = true;
    return;
  }

  uword* next = heap_->rust_gc_tables_;
  auto take = [&](uword n) { uword* r = next; next += n; return r; };
  Chunk** chunks = reinterpret_cast<Chunk**>(take(nf_));
  uword* ftab = take(nf_);
  uword* mtab = take(nf_);
  uword* ltab = take(nf_);
  uword* tused = take(nf_);
  Object*** slots = reinterpret_cast<Object***>(take(nroots));
  uword* values = take(nroots);
  uword* nodes = take(6 * Utils::max<word>(nn, 1));
  uword* external = take(2 * (nn - ncb));
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  uword* runs_buf = take(3 * 256);
  uword* kmap = take(nf_);
#endif

  // Sort pages by start address.
  uword count = 0;
  for (auto chunk : space_->chunk_list_) {
    if (chunk->size() != static_cast<uword>(TOIT_PAGE_SIZE)) {
      FATAL("sandbox Rust GC: unexpected page size %zu", static_cast<size_t>(chunk->size()));
    }
    uword j = count++;
    while (j > 0 && chunks[j - 1]->start() > chunk->start()) {
      chunks[j] = chunks[j - 1];
      j--;
    }
    chunks[j] = chunk;
  }
  for (uword i = 0; i < nf_; i++) {
    uword s = chunks[i]->start();
    ftab[i] = s;
    mtab[i] = reinterpret_cast<uword>(GcMetadata::mark_bits_for(s));
    ltab[i] = reinterpret_cast<uword>(GcMetadata::cumulative_mark_bits_for(s));
    tused[i] = 0;
  }

  RootSlots recorder;
  recorder.slots = slots;
  roots->iterate_roots(&recorder);
  for (word i = 0; i < nroots; i++) values[i] = reinterpret_cast<uword>(*slots[i]);
  roots->rust_gc_fill_nodes(nodes, external);

  uword pw = TOIT_PAGE_SIZE / WORD_SIZE;
  word height = program_->global_max_stack_height();
  uword smin = height >= 0
      ? static_cast<uword>(2 * height + RESERVED_STACK_FOR_CALLS + Stack::V2_FRAME_WORDS + Stack::V2_STACK_RESERVE)
      : ~static_cast<uword>(0);

#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  if (sweep_) {
    uword run_cnt = 0;
    t_call_ = OS::get_monotonic_time();
    uword res = toit_gc_collect_sweep(
        reinterpret_cast<uword*>(ftab[0]), ftab, nf_, pw,
        program_->class_bits.data(), program_->class_bits.length(),
        Stack::v2_array_word(), reinterpret_cast<uword>(program_->null_object()),
        Smi::value(program_->map_class_id()), Smi::value(program_->list_class_id()),
        Smi::value(program_->tombstone_class_id()), Smi::value(program_->large_array_class_id()),
        mtab, reinterpret_cast<uint32*>(mtab[0]), ltab, reinterpret_cast<uword*>(ltab[0]),
        values, nroots, nodes, ncb, nn, tused, runs_buf, 256, &run_cnt);
    t_return_ = OS::get_monotonic_time();
    if (res == 0) FATAL("sandbox Rust GC: page table refused (sweep)");
    uword live_words = res - 1;
    live_bytes_ = live_words << WORD_SHIFT;
    for (word i = 0; i < nroots; i++) *slots[i] = reinterpret_cast<Object*>(values[i]);
    roots->rust_gc_apply_verdicts(nodes, external);

    // Compact chunks/tused arrays in-place to kept pages (tused[i] > 0), freeing empty pages.
    Chunk* spare_chunk = null;
    uword kept = 0;
    uword sum_used_words = 0;
    while (space_->chunk_list_.remove_first() != null) {}
    for (uword i = 0; i < nf_; i++) {
      GcMetadata::clear_mark_bits_for_chunk(chunks[i]);
      if (tused[i] >= pw) FATAL("sandbox Rust GC: swept page %zu full", static_cast<size_t>(i));
      if (tused[i] > 0) {
        kmap[i] = kept;
        chunks[kept] = chunks[i];
        tused[kept] = tused[i];
        sum_used_words += tused[i];
        space_->chunk_list_.append(chunks[kept]);
        kept++;
      } else {
        kmap[i] = ~static_cast<uword>(0);
        if (spare_chunk == null) {
          spare_chunk = chunks[i];
        } else {
          release_chunk(chunks[i]);
        }
      }
    }
    if (kept == 0) {
      // Every object died: keep spare_chunk as the sole empty page.
      ASSERT(spare_chunk != null);
      chunks[0] = spare_chunk;
      tused[0] = 0;
      write_sentinel_at(spare_chunk->start());
      space_->chunk_list_.append(spare_chunk);
      spare_chunk = null;
      kept = 1;
    }
#ifndef TOIT_EMBEDDED
    verify_pages(program_, roots, chunks, tused, kept);
#endif
    bool use_spare = spare_chunk != null && keep_spare_page(roots, tused[kept - 1]);
    uword closed_words = sum_used_words;
    if (use_spare) {
      space_->chunk_list_.append(spare_chunk);
      space_->top_ = spare_chunk->start();
      space_->limit_ = spare_chunk->end();
      write_sentinel_at(space_->top_);
      kept_spare_ = true;
      tail_chunk_ = chunks[kept - 1];
      tail_top_ = tail_chunk_->start() + (tused[kept - 1] << WORD_SHIFT);
      rust_gc_spare_kept.fetch_add(1, std::memory_order_relaxed);
    } else {
      if (spare_chunk != null) {
        release_chunk(spare_chunk);
        rust_gc_spare_refused.fetch_add(1, std::memory_order_relaxed);
      }
      closed_words -= tused[kept - 1];
      space_->top_ = chunks[kept - 1]->start() + (tused[kept - 1] << WORD_SHIFT);
      space_->limit_ = chunks[kept - 1]->end();
    }
    waste_bytes_ = (sum_used_words > live_words) ? ((sum_used_words - live_words) << WORD_SHIFT) : 0;
    heap_->copying_waste_ = waste_bytes_;
    heap_->copying_closed_used_ = closed_words << WORD_SHIFT;
    kept_pages_ = kept;
    tn_ = kept + (use_spare ? 1 : 0);
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    chunks_ = chunks;
    tused_ = tused;
    runs_out_ = runs_buf;
    run_cnt_ = run_cnt;
    kept_map_ = kmap;
#endif
    t_end_ = OS::get_monotonic_time();
    if (rust_sweep_trace_enabled()) {
      printf("[rust-sweep] sweep reason=%s pages=%zu->%zu live_kb=%zu waste_kb=%zu runs=%zu\n",
             rust_sweep_reason_name(heap_->rust_sweep_reason_),
             static_cast<size_t>(nf_), static_cast<size_t>(kept),
             static_cast<size_t>(live_bytes_ / 1024),
             static_cast<size_t>(waste_bytes_ / 1024),
             static_cast<size_t>(run_cnt));
    }
    return;
  }
#endif

  // Compacting in-place full collection (`toit_gc_collect_inplace`).
  t_call_ = OS::get_monotonic_time();
  tn_ = toit_gc_collect_inplace(
      reinterpret_cast<uword*>(ftab[0]), ftab, nf_, pw,
      program_->class_bits.data(), program_->class_bits.length(),
      Stack::v2_array_word(), reinterpret_cast<uword>(program_->null_object()), smin,
      Smi::value(program_->map_class_id()), Smi::value(program_->list_class_id()),
      Smi::value(program_->tombstone_class_id()), Smi::value(program_->large_array_class_id()),
      mtab, reinterpret_cast<uint32*>(mtab[0]), ltab, reinterpret_cast<uword*>(ltab[0]),
      values, nroots, nodes, ncb, nn, tused);
  t_return_ = OS::get_monotonic_time();
  if (tn_ == 0 || tn_ > nf_) FATAL("sandbox Rust GC: page table refused (%zu)", static_cast<size_t>(tn_));

  for (word i = 0; i < nroots; i++) *slots[i] = reinterpret_cast<Object*>(values[i]);
  roots->rust_gc_apply_verdicts(nodes, external);

  uword closed = 0;
  for (uword i = 0; i < tn_; i++) {
    if (tused[i] >= pw) FATAL("sandbox Rust GC: compacted page %zu full", static_cast<size_t>(i));
    write_sentinel_at(chunks[i]->start() + (tused[i] << WORD_SHIFT));
    live_bytes_ += tused[i] << WORD_SHIFT;
    if (i + 1 < tn_) closed += tused[i] << WORD_SHIFT;
  }
#ifndef TOIT_EMBEDDED
  verify_pages(program_, roots, chunks, tused, tn_);
#endif
  bool spare = tn_ < nf_ && keep_spare_page(roots, tused[tn_ - 1]);
  while (space_->chunk_list_.remove_first() != null) {}
  for (uword i = 0; i < nf_; i++) {
    GcMetadata::clear_mark_bits_for_chunk(chunks[i]);
    if (i < tn_ || (spare && i == tn_)) {
      space_->chunk_list_.append(chunks[i]);
    } else {
      release_chunk(chunks[i]);
    }
  }
  if (spare) {
    closed += tused[tn_ - 1] << WORD_SHIFT;
    space_->top_ = chunks[tn_]->start();
    space_->limit_ = chunks[tn_]->end();
    write_sentinel_at(space_->top_);
    kept_spare_ = true;
    tail_chunk_ = chunks[tn_ - 1];
    tail_top_ = tail_chunk_->start() + (tused[tn_ - 1] << WORD_SHIFT);
    rust_gc_spare_kept.fetch_add(1, std::memory_order_relaxed);
  } else {
    if (tn_ < nf_) rust_gc_spare_refused.fetch_add(1, std::memory_order_relaxed);
    space_->top_ = chunks[tn_ - 1]->start() + (tused[tn_ - 1] << WORD_SHIFT);
    space_->limit_ = chunks[tn_ - 1]->end();
  }
  heap_->copying_closed_used_ = closed;
  kept_pages_ = tn_;
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  chunks_ = chunks;
  tused_ = tused;
  runs_out_ = null;
  run_cnt_ = 0;
  kept_map_ = null;
#endif
  t_end_ = OS::get_monotonic_time();
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  if (heap_->rust_sweep_ && rust_sweep_trace_enabled()) {
    printf("[rust-sweep] compact reason=%s pages=%zu->%zu live_kb=%zu\n",
           rust_sweep_reason_name(heap_->rust_sweep_reason_),
           static_cast<size_t>(nf_), static_cast<size_t>(tn_),
           static_cast<size_t>(live_bytes_ / 1024));
  }
#endif
}

#ifdef TOIT_SANDBOX_RUST_GC_GEN
// Object-granular minor collection (`toit_gc_collect_minor`): hands over the
// old pages, the young pages, the free runs and 2 * nf pre-reserved spare
// pages; the collector refuses before its first write when they might not
// hold the survivors (RUST_MINOR_FULL: nothing changed; the spares are
// freed and a full collection runs), stops the VM on a malformed heap
// (RUST_MINOR_ABORT), and otherwise leaves every young page empty.
bool SandboxRustCollector::collect_minor() {
  if (!heap_->rust_gen_minor_allowed()) return false;
  t_start_ = OS::get_monotonic_time();
  ObjectHeap* roots = heap_->process_heap_;
  space_->flush();

  uword no = heap_->rust_gen_old_count_;
  uword nf = 0;
  uword idx = 0;
  // entry::scav_runs_dead, link (3): allocation writes only into the window
  // (top_ .. limit_), which never starts below an old page's recorded top,
  // so no run (all lie below their page's top) was written since the full
  // collection that recorded it. Checked here only for the CURRENT
  // allocation top on the window's page (the glue does not record where a
  // window started: one that started below the top and has since passed it
  // is not detected); the collector checks each run's three region words
  // (entry::load_runs, proved).
  Chunk* window = space_->chunk_list_.is_empty() ? null : heap_->copying_current_chunk();
  for (auto chunk : space_->chunk_list_) {
    if (idx < no) {
      if (chunk != heap_->rust_gen_old_[idx]) FATAL("sandbox Rust GC: page list lost old prefix");
      if (chunk == window && space_->top() < chunk->start() + (heap_->rust_gen_used_[idx] << WORD_SHIFT)) {
        FATAL("sandbox Rust GC: allocation top below an old page's recorded top");
      }
    } else {
      nf++;
    }
    idx++;
  }
  if (idx < no || nf == 0) return false;

#ifndef TOIT_EMBEDDED
  static const uword MAX_OLD = 4096;
#else
  static const uword MAX_OLD = 128;
#endif
  static const uword MAX_SP = 64;
  // 2 * nf spares pass the collector's capacity pre-check
  // (scav_run::minor_capacity_ok: spares * pw > 2 * nf * (pw - 1)), so a
  // collection that starts cannot run out of room; nf <= 32 keeps them <= 64.
  uword nspares = Utils::min<uword>(2 * nf, MAX_SP);
  if (nf > RUST_GEN_MAX_YOUNG_PAGES || no + nspares > MAX_OLD) return false;
  if (heap_->max_external_allocation() < static_cast<word>(nspares * TOIT_PAGE_SIZE)) return false;

  RootSlots counter;
  roots->iterate_roots(&counter);
  word nroots = counter.count;
  word ncb = 0;
  word nn = roots->rust_gc_node_count(&ncb);
  uword ocap = no + nspares;

  uword words = 2 * nf + 3 * ocap + 3 * nspares + 2 * static_cast<uword>(nroots) +
                6 * static_cast<uword>(Utils::max<word>(nn, 1)) + 2 * static_cast<uword>(nn - ncb) + 64;
  if (!heap_->rust_gen_old_reserve(ocap) || !heap_->rust_gc_reserve(words)) return false;

  uword* next = heap_->rust_gc_tables_;
  auto take = [&](uword n) { uword* r = next; next += n; return r; };
  Chunk** young = reinterpret_cast<Chunk**>(take(nf));
  uword* ftab = take(nf);
  uword* otab = take(ocap);
  uword* oused = take(ocap);
  uword* cdtab = take(ocap);
  Chunk** spares = reinterpret_cast<Chunk**>(take(nspares));
  uword* sp_bases = take(nspares);
  uword* sp_cards = take(nspares);
  Object*** slots = reinterpret_cast<Object***>(take(nroots));
  uword* values = take(nroots);
  uword* nodes = take(6 * Utils::max<word>(nn, 1));
  uword* external = take(2 * (nn - ncb));

  // Pre-reserve spare old pages (zero mid-GC OOM; unused spares freed immediately).
  uword alloced_spares = 0;
  for (uword k = 0; k < nspares; k++) {
    Chunk* sp = ObjectMemory::allocate_chunk(space_, TOIT_PAGE_SIZE);
    if (sp == null) {
      for (uword j = 0; j < alloced_spares; j++) ObjectMemory::free_chunk(spares[j]);
      return false;
    }
    spares[alloced_spares++] = sp;
    sp_bases[k] = sp->start();
    sp_cards[k] = reinterpret_cast<uword>(GcMetadata::remembered_set_for(sp->start()));
  }

  // Collect and sort young chunks by start address.
  uword yi = 0;
  uword ci = 0;
  for (auto chunk : space_->chunk_list_) {
    if (ci++ < no) continue;
    uword j = yi++;
    while (j > 0 && young[j - 1]->start() > chunk->start()) {
      young[j] = young[j - 1];
      j--;
    }
    young[j] = chunk;
  }
  for (uword i = 0; i < nf; i++) ftab[i] = young[i]->start();

  // Populate old tables and locate the running stack if on an old page.
  HeapObject* run_stack = (roots->task() != null) ? roots->task()->stack() : null;
  uword run_addr = run_stack != null ? (reinterpret_cast<uword>(run_stack) - Object::HEAP_TAG) : 0;
  uword run_p = no;
  uword run_o = 0;
  for (uword p = 0; p < no; p++) {
    uword s = heap_->rust_gen_old_[p]->start();
    otab[p] = s;
    oused[p] = heap_->rust_gen_used_[p];
    cdtab[p] = reinterpret_cast<uword>(GcMetadata::remembered_set_for(s));
    if (run_addr >= s && run_addr < s + TOIT_PAGE_SIZE) {
      run_p = p;
      run_o = (run_addr - s) >> WORD_SHIFT;
    }
  }

#ifndef TOIT_EMBEDDED
  verify_minor_cards(program_, roots, heap_->rust_gen_old_, heap_->rust_gen_used_, no, young, nf,
                     &heap_->rust_verify_cache_);
#endif

  RootSlots recorder;
  recorder.slots = slots;
  roots->iterate_roots(&recorder);
  for (word i = 0; i < nroots; i++) values[i] = reinterpret_cast<uword>(*slots[i]);
  // The finalizer nodes as for a full collection (scav_fin_pass gives the verdicts).
  roots->rust_gc_fill_nodes(nodes, external);

  uword pw = TOIT_PAGE_SIZE / WORD_SIZE;
  uword nruns = heap_->rust_gen_nruns_;
  uword tail_pg = heap_->rust_gen_tail_pg_;
  uint8* cbase = GcMetadata::remembered_set_for(otab[0]);

  t_call_ = OS::get_monotonic_time();
  uword r = toit_gc_collect_minor(
      reinterpret_cast<uword*>(ftab[0]), ftab, nf, pw,
      program_->class_bits.data(), program_->class_bits.length(),
      Stack::v2_array_word(), reinterpret_cast<uword>(program_->null_object()),
      Smi::value(program_->map_class_id()), Smi::value(program_->list_class_id()),
      Smi::value(program_->tombstone_class_id()), Smi::value(program_->large_array_class_id()),
      values, nroots, nodes, ncb, nn,
      otab, oused, cdtab, ocap, no, cbase, run_p, run_o,
      heap_->rust_gen_runs_, TwoSpaceHeap::RUST_GEN_MAX_RUNS, &nruns, &tail_pg,
      sp_bases, sp_cards, nspares);
  t_return_ = OS::get_monotonic_time();

  if (r == RUST_MINOR_ABORT) {
    // A malformed heap (a VM bug): neither this collection nor a full one
    // can continue from the partly scavenged heap, and the spares may hold
    // promoted objects. Stop.
    FATAL("sandbox Rust GC: minor collection found a malformed heap");
  }
  if (r == 0 || r == RUST_MINOR_FULL) {
    // Refused before the first write (scav_run::scavenge_minor proves that
    // nothing changed): the spares hold nothing, the tables still describe
    // the heap, and the full collection that follows sees it as it was.
    for (uword k = 0; k < nspares; k++) ObjectMemory::free_chunk(spares[k]);
    return false;
  }

  uword new_no = r - 1;
  uword taken = new_no - no;
  ASSERT(new_no >= no && taken <= nspares);

  for (word i = 0; i < nroots; i++) *slots[i] = reinterpret_cast<Object*>(values[i]);
  roots->rust_gc_apply_verdicts(nodes, external);

  // Update old-generation page table & byte accounting.
  uword total_old_words = 0;
  for (uword p = 0; p < no; p++) {
    heap_->rust_gen_used_[p] = oused[p];
    total_old_words += oused[p];
  }
  for (uword k = 0; k < taken; k++) {
    uword p = no + k;
    heap_->rust_gen_old_[p] = spares[k];
    heap_->rust_gen_used_[p] = oused[p];
    total_old_words += oused[p];
  }
  heap_->rust_gen_old_count_ = new_no;
  heap_->rust_gen_old_bytes_ = total_old_words << WORD_SHIFT;
  heap_->rust_gen_nruns_ = nruns;
  heap_->rust_gen_tail_pg_ = tail_pg;

  // Rebuild chunk list: old pages + 1 recycled empty young page (unless tail-skip).
  while (space_->chunk_list_.remove_first() != null) {}
  for (uword p = 0; p < new_no; p++) space_->chunk_list_.append(heap_->rust_gen_old_[p]);
  Chunk* fresh = null;
  if (!rust_gen_tail_skip_mode()) {
    fresh = young[0];
    GcMetadata::clear_mark_bits_for_chunk(fresh);
    TwoSpaceHeap::rust_gen_clear_cards(fresh, false);
    space_->chunk_list_.append(fresh);
  }
  for (uword i = (fresh != null ? 1 : 0); i < nf; i++) {
    GcMetadata::clear_mark_bits_for_chunk(young[i]);
    ObjectMemory::free_chunk(young[i]);
  }
  for (uword k = taken; k < nspares; k++) {
    ObjectMemory::free_chunk(spares[k]);
  }

  heap_->rust_gen_fresh_page(fresh);
  if (fresh == null && rust_gen_tail_skip_mode()) heap_->rust_gen_test_limit_ = true;
  heap_->copying_closed_used_ = fresh != null
      ? heap_->rust_gen_old_bytes_
      : heap_->rust_gen_old_bytes_ - (heap_->rust_gen_used_[new_no - 1] << WORD_SHIFT);
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  // Reused FreeRuns reduced waste; recomputed accurately at next sweep.
  heap_->copying_waste_ = 0;
#endif
#ifndef TOIT_EMBEDDED
  verify_pages(program_, roots, heap_->rust_gen_old_, heap_->rust_gen_used_, new_no, &heap_->rust_verify_cache_);
#endif
  nf_ = nf;
  tn_ = taken;
  t_end_ = OS::get_monotonic_time();
  return true;
}
#endif

// --- TwoSpaceHeap copying-mode entry points ---------------------------------

void TwoSpaceHeap::enable_copying_gc() {
  copying_ = true;
  rust_inplace_ = true;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  rust_sweep_ = sandbox_rust_sweep_selected();
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  rust_gen_ = sandbox_rust_minor_selected();
#endif
  copying_stress_window_ = static_cast<uword>(Utils::max<int>(gc_env_int("TOIT_SANDBOX_GC_STRESS", 0), 0));
  copying_page_budget_ = static_cast<uword>(Utils::max<int>(gc_env_int("TOIT_SANDBOX_GC_BUDGET", 0), 0));
  copying_cut_window();
}

void TwoSpaceHeap::copying_cut_window() {
  if (copying_stress_window_ == 0 || semi_space_.chunk_list_.is_empty()) return;
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  if (rust_gen_ && copying_pages_since_gc_ == 0 && rust_gen_active()) return;
#endif
  uword end = copying_current_chunk()->end();
  uword limit = semi_space_.top_ + copying_stress_window_;
  if (limit < end && limit > semi_space_.top_) semi_space_.limit_ = limit;
}

uword TwoSpaceHeap::copying_allocate_slow(uword size) {
  if (size >= static_cast<uword>(TOIT_PAGE_SIZE) - SENTINEL_SIZE) {
    large_allocation_failed_ = true;
    return 0;
  }
  // Stress window test knob: reopen within current page only on GC retry.
  if (copying_stress_window_ != 0 && !semi_space_.chunk_list_.is_empty()) {
    if (!process_heap_->retrying_primitive()) return 0;
    Chunk* current = copying_current_chunk();
    bool current_old = false;
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    current_old = rust_gen_ && copying_pages_since_gc_ == 0 && rust_gen_active();
#endif
    if (!current_old && current->end() - semi_space_.top_ > size) {
      semi_space_.limit_ = current->end();
      uword r = semi_space_.try_allocate(size);
      copying_cut_window();
      return r;
    }
  }
  // Reopen closed tail of last compacted/swept page before taking a new page.
  if (rust_tail_chunk_ != null && rust_tail_chunk_->end() - rust_tail_top_ > size) {
    semi_space_.flush();
    copying_closed_used_ += semi_space_.top_ - copying_current_chunk()->start();
    copying_current_ = rust_tail_chunk_;
    semi_space_.top_ = rust_tail_top_;
    semi_space_.limit_ = rust_tail_chunk_->end();
    copying_closed_used_ -= rust_tail_top_ - rust_tail_chunk_->start();
    rust_tail_chunk_ = null;
    rust_gc_tails_reopened.fetch_add(1, std::memory_order_relaxed);
    uword r = semi_space_.try_allocate(size);
    copying_cut_window();
    return r;
  }

  bool retrying = process_heap_->retrying_primitive();
  word room = max_external_allocation();
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  bool old_tail_fits = rust_gen_ && rust_gen_active() && copying_pages_since_gc_ == 0 &&
                       !semi_space_.chunk_list_.is_empty() &&
                       semi_space_.top_ == semi_space_.limit_ &&
                       copying_current_chunk()->end() - semi_space_.top_ > size;
  if ((room < TOIT_PAGE_SIZE || rust_gen_test_limit_) && old_tail_fits) {
    if (rust_gen_test_limit_) {
      rust_gen_test_limit_ = false;
      rust_gen_test_skip_ = true;
    }
    rust_gen_full_next_ = true;
    rust_gc_why_ = WHY_LIMIT;
    semi_space_.limit_ = copying_current_chunk()->end();
    uword r = semi_space_.try_allocate(size);
    copying_cut_window();
    return r;
  }
  if (!retrying && room >= TOIT_PAGE_SIZE && rust_gen_ && rust_gen_minor_allowed() &&
      copying_pages_since_gc_ >= rust_gen_young_pages()) {
    rust_gc_why_ = WHY_LIMIT;
    return 0;
  }
#endif

  if (!retrying && copying_page_budget_ > 0 && copying_pages_since_gc_ >= copying_page_budget_) {
    rust_gc_why_ = WHY_LIMIT;
    return 0;
  }

  if (room < TOIT_PAGE_SIZE) {
    Process* owner = process();
    if (owner != null && owner->policy()->is_untrusted() && owner->sandbox_heap_room() >= 0 &&
        owner->sandbox_heap_room() < TOIT_PAGE_SIZE) {
      rust_gc_by_floor.fetch_add(1, std::memory_order_relaxed);
      rust_gc_why_ = WHY_FLOOR;
      rust_cross_requested_ = true;
      rust_gc_cross_requests.fetch_add(1, std::memory_order_relaxed);
    } else {
      rust_gc_by_limit.fetch_add(1, std::memory_order_relaxed);
      rust_gc_why_ = WHY_LIMIT;
    }
    return 0;
  }

  int kind = rust_gc_kind(process());
  if (!retrying && kind == PrimitivePolicy::UNTRUSTED && rust_gc_collect_first(copying_pages_since_gc_)) {
    rust_gc_by_soft.fetch_add(1, std::memory_order_relaxed);
    rust_gc_why_ = WHY_SOFT;
    return 0;
  }
  if (!retrying && kind != PrimitivePolicy::UNTRUSTED &&
      rust_gc_trusted_collect_first(kind, this->size(), copying_pages_since_gc_)) {
    rust_gc_why_ = WHY_GROWTH;
    return 0;
  }

  // Pre-grow collector tables as heap grows (so GC allocates nothing).
  uword pages = 1;
  for (auto chunk : semi_space_.chunk_list_) { USE(chunk); pages++; }
  if (!rust_gc_reserve(rust_gc_table_words(pages))) {
    if (!rust_gc_tables_optional(process())) {
#ifdef TOIT_SANDBOX_RUST_GC_GEN
      if (old_tail_fits) {
        rust_gen_full_next_ = true;
        rust_gc_why_ = WHY_NOPAGE;
        semi_space_.limit_ = copying_current_chunk()->end();
        uword r = semi_space_.try_allocate(size);
        copying_cut_window();
        return r;
      }
#endif
      report_malloc_failed();
      rust_gc_why_ = WHY_NOPAGE;
      return 0;
    }
    rust_gc_tab_soft[kind].fetch_add(1, std::memory_order_relaxed);
  }

  if (!semi_space_.chunk_list_.is_empty()) {
    semi_space_.flush();
    copying_closed_used_ += semi_space_.top_ - copying_current_chunk()->start();
  }
  Chunk* chunk = null;
  if (kind != PrimitivePolicy::UNTRUSTED && rust_pool_size.load(std::memory_order_relaxed) > 0) {
    chunk = rust_pool_take(&semi_space_);
  }
  if (chunk == null) chunk = ObjectMemory::allocate_chunk(&semi_space_, TOIT_PAGE_SIZE);
  if (chunk == null) {
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    if (old_tail_fits) {
      copying_closed_used_ -= semi_space_.top_ - copying_current_chunk()->start();
      rust_gen_full_next_ = true;
      rust_gc_why_ = WHY_NOPAGE;
      semi_space_.limit_ = copying_current_chunk()->end();
      uword r = semi_space_.try_allocate(size);
      copying_cut_window();
      return r;
    }
    rust_gen_full_next_ = true;
#endif
    report_malloc_failed();
    // The current page stays the one allocated in: its bytes are not closed.
    if (!semi_space_.chunk_list_.is_empty()) copying_closed_used_ -= semi_space_.top_ - copying_current_chunk()->start();
    rust_gc_why_ = WHY_NOPAGE;
    return 0;
  }

  copying_pages_since_gc_++;
  semi_space_.chunk_list_.append(chunk);
  copying_current_ = null;
  semi_space_.top_ = chunk->start();
  semi_space_.limit_ = chunk->end();
  write_sentinel_at(semi_space_.top_);
  uword r = semi_space_.try_allocate(size);
  copying_cut_window();
  return r;
}

GcType TwoSpaceHeap::collect(bool try_hard) {
  if (!copying_) {
    return collect_new_space(try_hard);
  }
  malloc_failed_ = false;
  total_bytes_allocated_.fetch_add(new_space_used(), std::memory_order_relaxed);

#ifdef TOIT_SANDBOX_RUST_GC_GEN
  uword gen_pages_since = copying_pages_since_gc_;
  if (rust_gen_ && !try_hard && rust_gen_minor_allowed() && !rust_gen_full_every_due()) {
    SandboxRustCollector minor(this);
    if (minor.collect_minor()) {
      rust_gc_why_ = WHY_NONE;
      copying_cut_window();
      total_bytes_allocated_.fetch_sub(new_space_used(), std::memory_order_relaxed);
      return NEW_SPACE_GC;
    }
  }
#endif

  SandboxRustCollector collector(this);
  int kind = rust_gc_kind(process());
  int why = rust_gc_why_;
  rust_gc_why_ = WHY_NONE;
  if (try_hard) why = WHY_HARD;
  if (kind != PrimitivePolicy::UNTRUSTED) {
    if (try_hard) rust_pool_trim(true);
    else {
      rust_pool_trim(false);
      collector.set_retain(rust_pool_cap() > 0);
    }
  }
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  if (rust_sweep_) collector.set_sweep(rust_sweep_decide(try_hard, why));
#endif
  int core = rust_gc_core();
  int64 start = OS::get_monotonic_time();
  collector.collect();
  if (!collector.skipped() && collector.pages_before() > 0) {
    uint32 us = static_cast<uint32>(OS::get_monotonic_time() - start);
    uint32 pages = static_cast<uint32>(collector.pages_before());
    rust_gc_collections.fetch_add(1, std::memory_order_relaxed);
    rust_gc_sum_us.fetch_add(us, std::memory_order_relaxed);
    if (us > 20000) rust_gc_long.fetch_add(1, std::memory_order_relaxed);
    if (rust_gc_core() != core) rust_gc_migrated.fetch_add(1, std::memory_order_relaxed);
    atomic_max(&rust_gc_max_pages, pages);
    rust_gc_sum_build_us.fetch_add(collector.build_us(), std::memory_order_relaxed);
    rust_gc_sum_call_us.fetch_add(collector.call_us(), std::memory_order_relaxed);
    rust_gc_sum_apply_us.fetch_add(collector.apply_us(), std::memory_order_relaxed);
    atomic_max(&rust_gc_max_build_us, collector.build_us());
    atomic_max(&rust_gc_max_call_us, collector.call_us());
    atomic_max(&rust_gc_max_apply_us, collector.apply_us());
    if (atomic_max(&rust_gc_max_us, us)) {
      rust_gc_pages_at_max.store(pages, std::memory_order_relaxed);
      rust_gc_build_at_max.store(collector.build_us(), std::memory_order_relaxed);
      rust_gc_call_at_max.store(collector.call_us(), std::memory_order_relaxed);
      rust_gc_apply_at_max.store(collector.apply_us(), std::memory_order_relaxed);
    }
    rust_gc_last_kept.store(static_cast<uint32>(collector.pages_after()), std::memory_order_relaxed);
    atomic_max(&rust_gc_max_kept, static_cast<uint32>(collector.pages_after()));
  }
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  if (rust_sweep_ && !collector.skipped() && collector.pages_before() > 0) {
    if (collector.swept()) {
      rust_sweep_kept_ = collector.kept_pages();
    } else {
      copying_waste_ = 0;
      rust_sweep_kept_ = 0;
    }
  }
#endif
  copying_pages_since_gc_ = collector.kept_spare() ? 1 : 0;
  if (!collector.skipped()) {
    copying_current_ = null;
    rust_tail_chunk_ = collector.tail_chunk();
    rust_tail_top_ = collector.tail_top();
  }
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  if (rust_gen_) {
    rust_gen_after_full(!collector.skipped(), gen_pages_since, collector.pages_before(),
                        collector.chunks(), collector.tused(), collector.gen_kept(),
                        collector.kept_spare(), collector.runs_out(), collector.run_cnt(),
                        collector.kept_map());
  }
#endif
  copying_cut_window();
  total_bytes_allocated_.fetch_sub(new_space_used(), std::memory_order_relaxed);
  return COMPACTING_GC;
}

#endif  // TOIT_SANDBOX_RUST_GC

}  // namespace toit
