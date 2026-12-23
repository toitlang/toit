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

#include "sandbox_gc.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "flags.h"
#include "heap.h"
#include "interpreter.h"
#include "objects_inline.h"
#include "os.h"
#include "primitive_policy.h"
#include "process.h"
#include "rust_pool_knobs.h"
#include "utils.h"
#include "third_party/dartino/two_space_heap.h"

#ifdef TOIT_FREERTOS
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <sdkconfig.h>
#else
#include <mutex>
#endif

#if defined(TOIT_LINUX)
#include <linux/perf_event.h>
#include <sys/syscall.h>
#include <unistd.h>
#endif

namespace toit {

#ifdef TOIT_SANDBOX_COPYING_HEAP

#if defined(TOIT_FREERTOS) && defined(TOIT_SANDBOX_RUST_GC_EXPERIMENT)
// EXPERIMENTAL measurement builds of devices (Kconfig
// TOIT_SANDBOX_RUST_GC_EXPERIMENT, default off; verified/gc/DEVICE-GEN.md):
// the collector and the knobs that hosts take from the environment
// (TOIT_SANDBOX_GC, TOIT_SANDBOX_GC_AGE_PCT, ...) come from the build-time
// string TOIT_SANDBOX_RUST_GC_EXPERIMENT_ENV ("NAME=VALUE NAME=VALUE ...").
// Every getenv of this file reads it.
static const char* sandbox_gc_experiment_getenv(const char* name) {
  static char buffer[sizeof(CONFIG_TOIT_SANDBOX_RUST_GC_EXPERIMENT_ENV)];
  static bool parsed = false;
  if (!parsed) {
    // Words separated by NULs.
    memcpy(buffer, CONFIG_TOIT_SANDBOX_RUST_GC_EXPERIMENT_ENV, sizeof(buffer));
    for (char* p = buffer; *p != '\0'; p++) {
      if (*p == ' ') *p = '\0';
    }
    parsed = true;
  }
  size_t length = strlen(name);
  for (const char* p = buffer; p < buffer + sizeof(buffer) - 1; p += strlen(p) + 1) {
    if (*p == '\0') continue;
    if (strncmp(p, name, length) == 0 && p[length] == '=') return p + length + 1;
  }
  return null;
}
#define getenv sandbox_gc_experiment_getenv
#endif

// --- Selection ---------------------------------------------------------------

enum SandboxGcMode {
  SANDBOX_GC_GENERATIONAL,
  SANDBOX_GC_COPYING,      // Untrusted processes.
  SANDBOX_GC_COPYING_ALL,  // Every process (testing the collector).
  SANDBOX_GC_INPLACE,      // Untrusted processes, the in-place collector (hosts).
  SANDBOX_GC_INPLACE_ALL,  // Every process, the in-place collector (hosts).
  SANDBOX_GC_RUST_INPLACE,      // Untrusted processes, the proved in-place collector.
  SANDBOX_GC_RUST_INPLACE_ALL,  // Every format-2 process, the proved in-place collector.
  // The tail-nursery prototype (TOIT_SANDBOX_GC_TAIL, src/sandbox_gc_tail.cc):
  // minor collections of the young tail, full ones by the proved collector.
  SANDBOX_GC_RUST_INPLACE_GEN,      // Untrusted processes.
  SANDBOX_GC_RUST_INPLACE_GEN_ALL,  // Every format-2 process.
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  // The proved collector with sweeping full collections (CMake
  // TOIT_SANDBOX_RUST_GC_SWEEP, hosts; verified/gc/SWEEP.md, in force):
  // compaction by the policy of SandboxRustCollector's sweep mode.
  SANDBOX_GC_RUST_SWEEP,      // Untrusted processes.
  SANDBOX_GC_RUST_SWEEP_ALL,  // Every format-2 process.
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // The sweep modes whose waste trigger evacuates instead of compacting
  // (CMake TOIT_SANDBOX_RUST_GC_EVACUATE, hosts; verified/gc/EVACUATE.md,
  // in force).
  SANDBOX_GC_RUST_EVACUATE,     // Untrusted processes.
  SANDBOX_GC_RUST_EVACUATE_ALL,  // Every format-2 process.
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // The proved minor collection (CMake TOIT_SANDBOX_RUST_GC_GEN, hosts only;
  // verified/gc/GENERATIONAL.md section 15): minor collections of the young
  // pages by entry::collect_minor, full ones by the proved collector.
  SANDBOX_GC_RUST_INPLACE_MINOR,      // Untrusted processes.
  SANDBOX_GC_RUST_INPLACE_MINOR_ALL,  // Every format-2 process.
#endif
#if defined(TOIT_SANDBOX_RUST_GC_GEN) && defined(TOIT_SANDBOX_RUST_GC_SWEEP)
  // The proved minor collection with the sweep modes' full collections
  // (both CMake options, hosts only; verified/gc/GENSWEEP.md, in force):
  // minor collections as in the minor modes, full ones swept or compacted
  // by the sweep modes' policy.
  SANDBOX_GC_RUST_MINOR_SWEEP,      // Untrusted processes.
  SANDBOX_GC_RUST_MINOR_SWEEP_ALL,  // Every format-2 process.
#endif
#if defined(TOIT_SANDBOX_RUST_GC_GEN) && defined(TOIT_SANDBOX_RUST_GC_EVACUATE)
  // The same with the evacuate modes' full collections.
  SANDBOX_GC_RUST_MINOR_EVACUATE,      // Untrusted processes.
  SANDBOX_GC_RUST_MINOR_EVACUATE_ALL,  // Every format-2 process.
#endif
};

// Which heaps the proved collector collects: none (the generational
// collector for every heap, the default), the heaps of untrusted processes,
// or the heap of every process whose program is format 2 (every process on
// a device; a format-1 process on a host keeps the generational collector:
// the proved collector reads only format-2 stacks). The program heap is
// never collected. Hosts: TOIT_SANDBOX_GC unset or "generational",
// "rust-inplace", "rust-inplace-all". Devices: Kconfig TOIT_SANDBOX_RUST_GC
// (untrusted) and TOIT_SANDBOX_RUST_GC_ALL (every process), both default n.
// The "all" selection is a stage-1 experiment: the root completeness the
// glue assumes (verified/CONTRACTS.toml, sandbox_gc_roots) is argued for
// the heaps of untrusted processes only (verified/gc/TRUSTED.md section 5).
static SandboxGcMode sandbox_gc_mode() {
  // EXPERIMENTAL device builds (TOIT_SANDBOX_RUST_GC_EXPERIMENT) select as
  // hosts do, from TOIT_SANDBOX_RUST_GC_EXPERIMENT_ENV (getenv above).
#if defined(TOIT_FREERTOS) && !defined(TOIT_SANDBOX_RUST_GC_EXPERIMENT)
#if defined(TOIT_SANDBOX_RUST_GC) && defined(CONFIG_TOIT_SANDBOX_RUST_GC_ALL)
  // Kconfig TOIT_SANDBOX_RUST_GC_ALL: the proved collector for every process.
  return SANDBOX_GC_RUST_INPLACE_ALL;
#elif defined(TOIT_SANDBOX_RUST_GC)
  // Kconfig TOIT_SANDBOX_RUST_GC: the proved collector for untrusted processes.
  return SANDBOX_GC_RUST_INPLACE;
#else
  return SANDBOX_GC_GENERATIONAL;
#endif
#else
  static int mode = -1;
  if (mode < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC");
    mode = SANDBOX_GC_GENERATIONAL;
    if (value == null) {
      // The generational collector.
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
    } else if (strcmp(value, "copying") == 0) {
      mode = SANDBOX_GC_COPYING;
    } else if (strcmp(value, "copying-all") == 0) {
      mode = SANDBOX_GC_COPYING_ALL;
    } else if (strcmp(value, "inplace") == 0) {
      mode = SANDBOX_GC_INPLACE;
    } else if (strcmp(value, "inplace-all") == 0) {
      mode = SANDBOX_GC_INPLACE_ALL;
#endif
#ifdef TOIT_SANDBOX_RUST_GC
    } else if (strcmp(value, "rust-inplace") == 0) {
      mode = SANDBOX_GC_RUST_INPLACE;
    } else if (strcmp(value, "rust-inplace-all") == 0) {
      mode = SANDBOX_GC_RUST_INPLACE_ALL;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
    } else if (strcmp(value, "rust-sweep") == 0) {
      mode = SANDBOX_GC_RUST_SWEEP;
    } else if (strcmp(value, "rust-sweep-all") == 0) {
      mode = SANDBOX_GC_RUST_SWEEP_ALL;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
    } else if (strcmp(value, "rust-evacuate") == 0) {
      mode = SANDBOX_GC_RUST_EVACUATE;
    } else if (strcmp(value, "rust-evacuate-all") == 0) {
      mode = SANDBOX_GC_RUST_EVACUATE_ALL;
#endif
#ifdef TOIT_SANDBOX_GC_TAIL
    } else if (strcmp(value, "rust-inplace-gen") == 0) {
      mode = SANDBOX_GC_RUST_INPLACE_GEN;
    } else if (strcmp(value, "rust-inplace-gen-all") == 0) {
      mode = SANDBOX_GC_RUST_INPLACE_GEN_ALL;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    } else if (strcmp(value, "rust-inplace-minor") == 0) {
      mode = SANDBOX_GC_RUST_INPLACE_MINOR;
    } else if (strcmp(value, "rust-inplace-minor-all") == 0) {
      mode = SANDBOX_GC_RUST_INPLACE_MINOR_ALL;
#endif
#if defined(TOIT_SANDBOX_RUST_GC_GEN) && defined(TOIT_SANDBOX_RUST_GC_SWEEP)
    } else if (strcmp(value, "rust-minor-sweep") == 0) {
      mode = SANDBOX_GC_RUST_MINOR_SWEEP;
    } else if (strcmp(value, "rust-minor-sweep-all") == 0) {
      mode = SANDBOX_GC_RUST_MINOR_SWEEP_ALL;
#endif
#if defined(TOIT_SANDBOX_RUST_GC_GEN) && defined(TOIT_SANDBOX_RUST_GC_EVACUATE)
    } else if (strcmp(value, "rust-minor-evacuate") == 0) {
      mode = SANDBOX_GC_RUST_MINOR_EVACUATE;
    } else if (strcmp(value, "rust-minor-evacuate-all") == 0) {
      mode = SANDBOX_GC_RUST_MINOR_EVACUATE_ALL;
#endif
    } else if (strcmp(value, "generational") != 0) {
      fprintf(stderr, "TOIT_SANDBOX_GC=%s: not a collector this VM has (CMake TOIT_SANDBOX_RUST_GC,"
                      " TOIT_SANDBOX_GC_PROTOTYPES); using the generational collector\n", value);
    }
  }
  return static_cast<SandboxGcMode>(mode);
#endif
}

#if defined(TOIT_SANDBOX_GC_PROTOTYPES) && !defined(TOIT_EMBEDDED)
static bool sandbox_inplace_gc_selected() {
  SandboxGcMode mode = sandbox_gc_mode();
  return mode == SANDBOX_GC_INPLACE || mode == SANDBOX_GC_INPLACE_ALL;
}
#endif

#ifdef TOIT_SANDBOX_RUST_GC
static bool sandbox_rust_gc_selected() {
  SandboxGcMode mode = sandbox_gc_mode();
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  if (mode == SANDBOX_GC_RUST_SWEEP || mode == SANDBOX_GC_RUST_SWEEP_ALL) return true;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  if (mode == SANDBOX_GC_RUST_EVACUATE || mode == SANDBOX_GC_RUST_EVACUATE_ALL) return true;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  if (mode == SANDBOX_GC_RUST_INPLACE_MINOR || mode == SANDBOX_GC_RUST_INPLACE_MINOR_ALL) return true;
#endif
#if defined(TOIT_SANDBOX_RUST_GC_GEN) && defined(TOIT_SANDBOX_RUST_GC_SWEEP)
  if (mode == SANDBOX_GC_RUST_MINOR_SWEEP || mode == SANDBOX_GC_RUST_MINOR_SWEEP_ALL) return true;
#endif
#if defined(TOIT_SANDBOX_RUST_GC_GEN) && defined(TOIT_SANDBOX_RUST_GC_EVACUATE)
  if (mode == SANDBOX_GC_RUST_MINOR_EVACUATE || mode == SANDBOX_GC_RUST_MINOR_EVACUATE_ALL) return true;
#endif
  return mode == SANDBOX_GC_RUST_INPLACE || mode == SANDBOX_GC_RUST_INPLACE_ALL ||
         mode == SANDBOX_GC_RUST_INPLACE_GEN || mode == SANDBOX_GC_RUST_INPLACE_GEN_ALL;
}
#endif

#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
static bool sandbox_rust_sweep_selected() {
  SandboxGcMode mode = sandbox_gc_mode();
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // The evacuate modes are sweep modes (their waste trigger evacuates).
  if (mode == SANDBOX_GC_RUST_EVACUATE || mode == SANDBOX_GC_RUST_EVACUATE_ALL) return true;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // The combined modes' full collections are the sweep modes'.
  if (mode == SANDBOX_GC_RUST_MINOR_SWEEP || mode == SANDBOX_GC_RUST_MINOR_SWEEP_ALL) return true;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  if (mode == SANDBOX_GC_RUST_MINOR_EVACUATE || mode == SANDBOX_GC_RUST_MINOR_EVACUATE_ALL) return true;
#endif
#endif
  return mode == SANDBOX_GC_RUST_SWEEP || mode == SANDBOX_GC_RUST_SWEEP_ALL;
}
#endif

#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
static bool sandbox_rust_evacuate_selected() {
  SandboxGcMode mode = sandbox_gc_mode();
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  if (mode == SANDBOX_GC_RUST_MINOR_EVACUATE || mode == SANDBOX_GC_RUST_MINOR_EVACUATE_ALL) return true;
#endif
  return mode == SANDBOX_GC_RUST_EVACUATE || mode == SANDBOX_GC_RUST_EVACUATE_ALL;
}
#endif

#ifdef TOIT_SANDBOX_RUST_GC_GEN
static bool sandbox_rust_minor_selected() {
  SandboxGcMode mode = sandbox_gc_mode();
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  if (mode == SANDBOX_GC_RUST_MINOR_SWEEP || mode == SANDBOX_GC_RUST_MINOR_SWEEP_ALL) return true;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  if (mode == SANDBOX_GC_RUST_MINOR_EVACUATE || mode == SANDBOX_GC_RUST_MINOR_EVACUATE_ALL) return true;
#endif
  return mode == SANDBOX_GC_RUST_INPLACE_MINOR || mode == SANDBOX_GC_RUST_INPLACE_MINOR_ALL;
}
#endif

#if defined(TOIT_SANDBOX_RUST_GC_GEN) && defined(TOIT_SANDBOX_RUST_GC_SWEEP)
// The combined modes (rust-minor-sweep[-all], rust-minor-evacuate[-all];
// verified/gc/GENSWEEP.md section 8): the defaults of the size and waste
// knobs differ from the sweep, evacuate and minor modes' (rust_sweep_min_bytes,
// rust_evac_div, rust_gen_min_old_bytes).
static bool sandbox_rust_combined_selected() {
  SandboxGcMode mode = sandbox_gc_mode();
  if (mode == SANDBOX_GC_RUST_MINOR_SWEEP || mode == SANDBOX_GC_RUST_MINOR_SWEEP_ALL) return true;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  if (mode == SANDBOX_GC_RUST_MINOR_EVACUATE || mode == SANDBOX_GC_RUST_MINOR_EVACUATE_ALL) return true;
#endif
  return false;
}
#endif

bool sandbox_copying_gc_wanted(Process* process) {
  if (process->program() == null) return false;
  switch (sandbox_gc_mode()) {
    case SANDBOX_GC_GENERATIONAL: return false;
    case SANDBOX_GC_COPYING: return process->policy()->is_untrusted();
    case SANDBOX_GC_COPYING_ALL: return true;
    case SANDBOX_GC_INPLACE: return process->policy()->is_untrusted();
    case SANDBOX_GC_INPLACE_ALL: return true;
    // The proved collector knows format 2's stacks (untrusted programs are
    // always format 2).
    case SANDBOX_GC_RUST_INPLACE: return process->policy()->is_untrusted() && process->program()->is_format2();
    case SANDBOX_GC_RUST_INPLACE_ALL: return process->program()->is_format2();
    case SANDBOX_GC_RUST_INPLACE_GEN: return process->policy()->is_untrusted() && process->program()->is_format2();
    case SANDBOX_GC_RUST_INPLACE_GEN_ALL: return process->program()->is_format2();
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
    case SANDBOX_GC_RUST_SWEEP: return process->policy()->is_untrusted() && process->program()->is_format2();
    case SANDBOX_GC_RUST_SWEEP_ALL: return process->program()->is_format2();
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
    case SANDBOX_GC_RUST_EVACUATE: return process->policy()->is_untrusted() && process->program()->is_format2();
    case SANDBOX_GC_RUST_EVACUATE_ALL: return process->program()->is_format2();
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    case SANDBOX_GC_RUST_INPLACE_MINOR: return process->policy()->is_untrusted() && process->program()->is_format2();
    case SANDBOX_GC_RUST_INPLACE_MINOR_ALL: return process->program()->is_format2();
#endif
#if defined(TOIT_SANDBOX_RUST_GC_GEN) && defined(TOIT_SANDBOX_RUST_GC_SWEEP)
    case SANDBOX_GC_RUST_MINOR_SWEEP: return process->policy()->is_untrusted() && process->program()->is_format2();
    case SANDBOX_GC_RUST_MINOR_SWEEP_ALL: return process->program()->is_format2();
#endif
#if defined(TOIT_SANDBOX_RUST_GC_GEN) && defined(TOIT_SANDBOX_RUST_GC_EVACUATE)
    case SANDBOX_GC_RUST_MINOR_EVACUATE: return process->policy()->is_untrusted() && process->program()->is_format2();
    case SANDBOX_GC_RUST_MINOR_EVACUATE_ALL: return process->program()->is_format2();
#endif
  }
  return false;
}

#ifndef TOIT_EMBEDDED
// TOIT_SANDBOX_GC_VERIFY=1 (hosts): the collectors check and poison after
// every collection.
static bool gc_verify_enabled() {
  static int enabled = -1;
  if (enabled < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_VERIFY");
    enabled = (value != null && value[0] != '0') ? 1 : 0;
  }
  return enabled == 1;
}
#endif

#ifdef TOIT_SANDBOX_GC_PROTOTYPES
// --- The collector (C++ prototype, TOIT_SANDBOX_GC_PROTOTYPES) ---------------

// One collection. The interface it needs from the runtime is what a Rust
// port would get through its FFI: the space (its page list and allocation
// window), a page allocator (ObjectMemory), the roots (ObjectHeap::
// iterate_roots and the finalizer lists, which call back into do_roots and
// is_alive), and the object layout (HeapObject::size and roots_do).
class SandboxCopyingCollector : public RootCallback, public LivenessOracle {
 public:
  explicit SandboxCopyingCollector(TwoSpaceHeap* heap)
      : program_(heap->program_)
      , heap_(heap)
      , space_(heap->new_space()) {}

  ~SandboxCopyingCollector() {
    if (ranges_ != inline_ranges_) free(ranges_);
  }

  void collect();

  uword from_pages() const { return from_pages_; }
  uword to_pages() const { return to_pages_; }
  uword copied_bytes() const { return copied_bytes_; }
  uword waste() const { return waste_; }
  bool is_from_space(HeapObject* object) const { return in_from_space(object); }

  // RootCallback.
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) {
      scavenge_slot(&roots[i]);
      if (weak_phase_) forward_weak_container(&roots[i]);
    }
  }

  // Every collection is a full one: stacks shrink as in a mark-sweep.
  bool shrink_stacks() const override { return true; }

  // The fields of a weak map are not traced; the finalizer pass handles them
  // (WeakMapFinalizerNode::weak_processing), as in a mark-sweep.
  bool skip_marking(HeapObject* object) const override {
    if (!object->has_active_finalizer()) return false;
    if (!is_instance(object)) return false;
    return object->class_id() == program_->map_class_id();
  }

  // LivenessOracle: objects outside from-space (program heap, already
  // copied) are alive; a from-space object is alive once it is copied.
  bool is_alive(HeapObject* object) override {
    if (!in_from_space(object)) return true;
    return object->has_forwarding_address();
  }

  bool has_active_finalizer(HeapObject* object) override {
    return object->has_active_finalizer();
  }

 private:
  static const int INLINE_RANGES = 32;

  Program* program_;
  TwoSpaceHeap* heap_;
  SemiSpace* space_;
  ChunkList from_;
  // The from-space pages as sorted [start, end) pairs.
  uword* ranges_ = inline_ranges_;
  uword inline_ranges_[2 * INLINE_RANGES];
  word range_count_ = 0;
  // Cheney scan position: the next object to scan in to-space.
  ChunkListIterator scan_chunk_ = ChunkListIterator(null);  // Valid once scan_started_.
  bool scan_started_ = false;
  uword scan_ = 0;
  bool weak_phase_ = false;
  uword from_pages_ = 0;
  uword to_pages_ = 0;
  uword copied_bytes_ = 0;
  uword waste_ = 0;

  void detach_from_space();
  bool in_from_space(HeapObject* object) const;
  inline Object* forward(Object* value);
  inline void scavenge_slot(Object** slot);
  HeapObject* copy(HeapObject* object);
  uword allocate_in_to_space(uword size);
  void scan();
  void forward_weak_container(Object** slot);
  void forward_elements(Array* array);
  void free_from_space();
#ifndef TOIT_EMBEDDED
  void verify_and_poison();
#endif
};

void SandboxCopyingCollector::detach_from_space() {
  space_->flush();
  word count = 0;
  for (auto chunk : space_->chunk_list_) {
    USE(chunk);
    count++;
  }
  if (count > INLINE_RANGES) {
    ranges_ = static_cast<uword*>(malloc(2 * count * sizeof(uword)));
    if (ranges_ == null) FATAL("sandbox copying GC: no memory for the page table");
  }
  while (Chunk* chunk = space_->chunk_list_.remove_first()) {
    from_.append(chunk);
    // Insertion sort by start address (a few pages).
    word i = range_count_++;
    while (i > 0 && ranges_[2 * (i - 1)] > chunk->start()) {
      ranges_[2 * i] = ranges_[2 * (i - 1)];
      ranges_[2 * i + 1] = ranges_[2 * (i - 1) + 1];
      i--;
    }
    ranges_[2 * i] = chunk->start();
    ranges_[2 * i + 1] = chunk->end();
    from_pages_ += chunk->size() / TOIT_PAGE_SIZE;
  }
  space_->top_ = 0;
  space_->limit_ = 0;
  heap_->copying_closed_used_ = 0;
}

bool SandboxCopyingCollector::in_from_space(HeapObject* object) const {
  uword address = reinterpret_cast<uword>(object);
  word low = 0;
  word high = range_count_;
  while (low < high) {
    word mid = (low + high) >> 1;
    if (address < ranges_[2 * mid]) {
      high = mid;
    } else if (address >= ranges_[2 * mid + 1]) {
      low = mid + 1;
    } else {
      return true;
    }
  }
  return false;
}

inline Object* SandboxCopyingCollector::forward(Object* value) {
  if (is_smi(value)) return value;
  HeapObject* object = HeapObject::cast(value);
  if (!in_from_space(object)) return value;
  if (object->has_forwarding_address()) return object->forwarding_address();
  return copy(object);
}

inline void SandboxCopyingCollector::scavenge_slot(Object** slot) {
  Object* value = *slot;
  Object* forwarded = forward(value);
  if (forwarded != value) *slot = forwarded;
}

HeapObject* SandboxCopyingCollector::copy(HeapObject* object) {
  uword size = object->size(program_);
  uword destination = allocate_in_to_space(size);
  memcpy(reinterpret_cast<void*>(destination), reinterpret_cast<void*>(reinterpret_cast<uword>(object) - Object::HEAP_TAG), size);
  HeapObject* target = HeapObject::from_address(destination);
  object->set_forwarding_address(target);
  copied_bytes_ += size;
  return target;
}

uword SandboxCopyingCollector::allocate_in_to_space(uword size) {
  uword result = space_->try_allocate(size);
  if (result != 0) return result;
  if (!space_->chunk_list_.is_empty()) {
    Chunk* last = space_->chunk_list_.last();
    heap_->copying_closed_used_ += space_->top_ - last->start();
    waste_ += last->end() - space_->top_;
  }
  // To-space is taken a page at a time, outside the heap limit (it replaces
  // from-space when the collection ends). See the README for what a device
  // build must do instead of failing here.
  Chunk* chunk = ObjectMemory::allocate_chunk(space_, TOIT_PAGE_SIZE);
  if (chunk == null) FATAL("sandbox copying GC: no page for to-space");
  to_pages_++;
  space_->chunk_list_.append(chunk);
  space_->top_ = chunk->start();
  space_->limit_ = chunk->end();
  write_sentinel_at(space_->top_);
  result = space_->try_allocate(size);
  if (result == 0) FATAL("sandbox copying GC: object larger than a page");
  return result;
}

// Scans the copied objects in allocation order until the scan reaches the
// allocation top (the sentinel of the last page). Can be called again after
// more objects were copied.
void SandboxCopyingCollector::scan() {
  if (space_->chunk_list_.is_empty()) return;
  if (!scan_started_) {
    scan_chunk_ = space_->chunk_list_.begin();
    scan_ = scan_chunk_->start();
    scan_started_ = true;
  }
  while (true) {
    while (!has_sentinel_at(scan_)) {
      HeapObject* object = HeapObject::from_address(scan_);
      object->roots_do(program_, this);
      scan_ += object->size(program_);
    }
    if (*scan_chunk_ == space_->chunk_list_.last()) return;
    ++scan_chunk_;
    scan_ = scan_chunk_->start();
  }
}

// The weak-map pass (WeakMapFinalizerNode::weak_processing, zap_dead_values)
// reads the map's backing list, its array (or the large array's vector and
// arraylets) and the elements' liveness right after the shim visited the
// map's fields. In a moving collection those containers must already be
// in to-space and their elements must not be forwarding headers: copy the
// containers now and replace forwarded elements by their copies. Elements
// that are not copied yet stay in from-space and count as dead.
void SandboxCopyingCollector::forward_weak_container(Object** slot) {
  Object* value = *slot;
  if (!is_instance(value)) return;
  Instance* instance = Instance::cast(value);
  if (in_from_space(instance)) return;  // Not a copy (cannot happen after scavenge_slot).
  Smi* class_id = instance->class_id();
  if (class_id == program_->list_class_id()) {
    Object* array = forward(instance->at(Instance::LIST_ARRAY_INDEX));
    instance->at_put(Instance::LIST_ARRAY_INDEX, array);
    if (is_array(array)) {
      forward_elements(Array::cast(array));
    } else if (is_instance(array)) {
      Object* backing = array;
      forward_weak_container(&backing);  // A large array as the backing.
    }
  } else if (class_id == program_->large_array_class_id()) {
    Object* vector_object = forward(instance->at(Instance::LARGE_ARRAY_VECTOR_INDEX));
    instance->at_put(Instance::LARGE_ARRAY_VECTOR_INDEX, vector_object);
    if (!is_array(vector_object)) return;
    Array* vector = Array::cast(vector_object);
    for (word i = 0; i < vector->length(); i++) {
      Object* arraylet = forward(vector->at(i));
      vector->at_put(i, arraylet);
      if (is_array(arraylet)) forward_elements(Array::cast(arraylet));
    }
  }
}

void SandboxCopyingCollector::forward_elements(Array* array) {
  for (word i = 0; i < array->length(); i++) {
    Object* value = array->at(i);
    if (is_smi(value)) continue;
    HeapObject* object = HeapObject::cast(value);
    if (in_from_space(object) && object->has_forwarding_address()) {
      array->at_put(i, object->forwarding_address());
    }
  }
}

#ifndef TOIT_EMBEDDED
// TOIT_SANDBOX_GC_VERIFY=1 (hosts only, a test of the C++ root enumeration,
// verified/gc/TRUSTED.md section 5): after a collection, no root slot the
// runtime holds (iterate_roots, the finalizer nodes) and no reference slot
// of any object of the new heap may point into from-space; then the
// from-space pages are overwritten with a poison word before they are
// freed, so that a pointer the enumeration missed reads garbage.
class FromSpaceCheck : public RootCallback {
 public:
  FromSpaceCheck(SandboxCopyingCollector* collector, const char* where) : collector_(collector), where_(where) {}
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) {
      Object* value = roots[i];
      if (is_heap_object(value) && collector_->is_from_space(HeapObject::cast(value))) {
        FATAL("sandbox copying GC: %s slot %p still points into from-space (%p)", where_, roots + i, value);
      }
    }
  }
  bool shrink_stacks() const override { return false; }
  bool skip_marking(HeapObject* object) const override { return false; }

 private:
  SandboxCopyingCollector* collector_;
  const char* where_;
};

void SandboxCopyingCollector::verify_and_poison() {
  if (!gc_verify_enabled()) return;
  ObjectHeap* roots = heap_->process_heap_;
  FromSpaceCheck root_check(this, "root");
  roots->iterate_roots(&root_check);
  FromSpaceCheck finalizer_check(this, "finalizer");
  roots->iterate_finalization_roots(&finalizer_check);
  FromSpaceCheck heap_check(this, "heap");
  for (auto chunk : space_->chunk_list_) {
    uword top = chunk == space_->chunk_list_.last() ? space_->top_ : chunk->end();
    uword current = chunk->start();
    while (current < top && !has_sentinel_at(current)) {
      HeapObject* object = HeapObject::from_address(current);
      object->roots_do(program_, &heap_check);
      current += object->size(program_);
    }
  }
  for (auto chunk : from_) {
    for (uword p = chunk->start(); p < chunk->end(); p += WORD_SIZE) {
      *reinterpret_cast<uword*>(p) = static_cast<uword>(0xb1b1b1b1b1b1b1b1ULL);
    }
  }
}
#endif

void SandboxCopyingCollector::free_from_space() {
  while (Chunk* chunk = from_.remove_first()) {
    ObjectMemory::free_chunk(chunk);
  }
}

void SandboxCopyingCollector::collect() {
  ObjectHeap* roots = heap_->process_heap_;
  detach_from_space();

  roots->iterate_roots(this);
  scan();

  // Finalizers and weak maps, in the order of TwoSpaceHeap::do_scavenge and
  // perform_garbage_collection.
  weak_phase_ = true;
  roots->process_registered_callback_finalizers(this, this);
  roots->process_finalizer_queue(this, this);
  weak_phase_ = false;
  scan();
  roots->process_registered_vm_finalizers(this, this);
  scan();

#ifndef TOIT_EMBEDDED
  verify_and_poison();
#endif
  free_from_space();

  if (space_->chunk_list_.is_empty()) {
    // Nothing survived: keep one page for the allocation window.
    Chunk* chunk = ObjectMemory::allocate_chunk(space_, TOIT_PAGE_SIZE);
    if (chunk == null) FATAL("sandbox copying GC: no page for the heap");
    to_pages_++;
    space_->chunk_list_.append(chunk);
    space_->top_ = chunk->start();
    space_->limit_ = chunk->end();
    write_sentinel_at(space_->top_);
  }
}

#endif  // TOIT_SANDBOX_GC_PROTOTYPES

#if defined(TOIT_SANDBOX_GC_PROTOTYPES) && !defined(TOIT_EMBEDDED)
// --- The in-place collector (prototype, hosts only) ----------------------------
//
// TOIT_SANDBOX_GC=inplace (untrusted processes) or inplace-all: the heap
// has the copying mode's shape (one space of pages, bump allocation), but a
// collection takes no page. It marks, computes new places, updates every
// reference and slides the live objects down, within the heap's own pages.
// The side tables are the VM's GC metadata (GcMetadata), which covers every
// heap page from boot: one mark bit per heap word and one word per line of
// 32 heap words (the "cumulative mark bits", here the line's base).
//   1. Mark: a fixed mark stack (TOIT_SANDBOX_GC_MARK_STACK entries, default
//      64). A push onto a full stack only marks and sets a flag; when the
//      stack is empty and the flag set, every marked object is scanned again
//      (a parse of the pages), until a scan ends without overflow. Only the
//      start word's bit is set. Roots, then the finalizer and weak-map passes
//      (is_alive, do_roots) as in the copying collector; nothing moves yet.
//   2. Places: a parse of the pages in list order. A marked object gets all
//      its words' bits set and the next place in the pages (next fit), with
//      the objects that start in one line always placed in one page, so that
//      an object's place is its line's base plus its line's marked words
//      before it (GcMetadata::get_destination's formula).
//   3. Update: every root, finalizer slot and reference field of a marked
//      object that points into the heap gets the referent's place.
//   4. Slide: the marked objects move to their places, in page order (a place
//      is never later in the page order than the object); pages after the
//      last one used are freed.
static inline uword raw_address(HeapObject* object) {
  return reinterpret_cast<uword>(object) - Object::HEAP_TAG;
}

class SandboxInPlaceCollector : public RootCallback, public LivenessOracle {
 public:
  static const word MAX_STACK = 4096;

  explicit SandboxInPlaceCollector(TwoSpaceHeap* heap)
      : program_(heap->program_)
      , heap_(heap)
      , space_(heap->new_space()) {
    const char* capacity = getenv("TOIT_SANDBOX_GC_MARK_STACK");
    stack_capacity_ = 64;
    if (capacity != null && atol(capacity) > 0) stack_capacity_ = Utils::min<word>(atol(capacity), MAX_STACK);
    const char* parse = getenv("TOIT_SANDBOX_GC_PARSE");
    parse_ = parse != null && parse[0] == '1';
    const char* compact = getenv("TOIT_SANDBOX_GC_COMPACT");
    jonkers_ = compact != null && strcmp(compact, "jonkers") == 0;
  }

  ~SandboxInPlaceCollector() {
    free(pages_);
    free(ranges_);
  }

  void collect();

  uword pages_before() const { return page_count_; }
  uword pages_after() const { return kept_; }
  uword live_bytes() const { return live_bytes_; }
  uword moved_bytes() const { return moved_bytes_; }
  uword line_loss() const { return line_loss_; }
  uword rescans() const { return rescans_; }
  uword max_depth() const { return max_depth_; }

  // RootCallback: marking.
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) mark(roots[i]);
  }
  // Stacks are shrunk after the slide, at their places (as the proved
  // collector does): the places do not depend on it.
  bool shrink_stacks() const override { return false; }
  bool skip_marking(HeapObject* object) const override {
    if (!object->has_active_finalizer()) return false;
    if (!is_instance(object)) return false;
    return object->class_id() == program_->map_class_id();
  }

  // LivenessOracle: objects outside the heap are alive; heap objects once
  // marked.
  bool is_alive(HeapObject* object) override {
    if (!in_heap(object)) return true;
    return is_marked(raw_address(object));
  }
  bool has_active_finalizer(HeapObject* object) override {
    return object->has_active_finalizer();
  }

  bool in_heap(HeapObject* object) const {
    uword address = reinterpret_cast<uword>(object);
    word low = 0;
    word high = page_count_;
    while (low < high) {
      word mid = (low + high) >> 1;
      if (address < ranges_[2 * mid]) {
        high = mid;
      } else if (address >= ranges_[2 * mid + 1]) {
        low = mid + 1;
      } else {
        return true;
      }
    }
    return false;
  }

  static bool is_marked(uword address) {
    return (*GcMetadata::mark_bits_for(address) & bit(address)) != 0;
  }

  // The place of a marked object (after phase 2).
  static uword place(uword address) {
    uint32 below = *GcMetadata::mark_bits_for(address) & (bit(address) - 1);
    return *GcMetadata::cumulative_mark_bits_for(address) + (Utils::popcount(below) << WORD_SHIFT);
  }

 private:
  struct Page {
    Chunk* chunk;
    uword new_top;
  };
  static const uword LINE = 32 * WORD_SIZE;

  Program* program_;
  TwoSpaceHeap* heap_;
  SemiSpace* space_;
  Page* pages_ = null;
  uword* ranges_ = null;  // Sorted [start, end) of the pages.
  word page_count_ = 0;
  word kept_ = 0;
  HeapObject* stack_[MAX_STACK];
  word stack_capacity_;
  word stack_size_ = 0;
  bool overflowed_ = false;
  uword live_bytes_ = 0;
  uword moved_bytes_ = 0;
  uword line_loss_ = 0;
  uword rescans_ = 0;
  uword max_depth_ = 0;
  bool parse_ = false;
  bool jonkers_ = false;
 public:
  // GcStats::instructions() after marking, places, update, slide.
  uint64 phase_instructions_[4] = {0, 0, 0, 0};
 private:

  static uint32 bit(uword address) { return 1u << ((address >> WORD_SHIFT) & 31); }

  void mark(Object* value) {
    if (!is_heap_object(value)) return;
    HeapObject* object = HeapObject::cast(value);
    if (!in_heap(object)) return;
    uword address = raw_address(object);
    uint32* bits = GcMetadata::mark_bits_for(address);
    uint32 mask = bit(address);
    if ((*bits & mask) != 0) return;
    *bits |= mask;
    if (stack_size_ < stack_capacity_) {
      stack_[stack_size_++] = object;
      if (static_cast<uword>(stack_size_) > max_depth_) max_depth_ = stack_size_;
    } else {
      overflowed_ = true;
    }
  }

  void empty_stack() {
    while (stack_size_ > 0) {
      HeapObject* object = stack_[--stack_size_];
      object->roots_do(program_, this);
    }
  }

  uword next_marked(uword current, uword end) const;
  uword threaded_size(uword address) const;
  void jonkers(bool second);
  void thread_roots();
  void drain();
  void set_up();
  void compute_places();
  void update();
  void slide();
  void verify_and_poison();
  void shrink_moved_stacks();
};

void SandboxInPlaceCollector::set_up() {
  space_->flush();
  for (auto chunk : space_->chunk_list_) {
    USE(chunk);
    page_count_++;
  }
  pages_ = static_cast<Page*>(malloc(page_count_ * sizeof(Page)));
  ranges_ = static_cast<uword*>(malloc(2 * page_count_ * sizeof(uword)));
  if (pages_ == null || ranges_ == null) FATAL("sandbox in-place GC: no memory for the page table");
  // The pages in address order: the order the objects are compacted into
  // (as the proved collector, whose page table is sorted).
  word i = 0;
  for (auto chunk : space_->chunk_list_) {
    GcMetadata::clear_mark_bits_for_chunk(chunk);
    word j = i;
    while (j > 0 && ranges_[2 * (j - 1)] > chunk->start()) {
      ranges_[2 * j] = ranges_[2 * (j - 1)];
      ranges_[2 * j + 1] = ranges_[2 * (j - 1) + 1];
      pages_[j] = pages_[j - 1];
      j--;
    }
    ranges_[2 * j] = chunk->start();
    ranges_[2 * j + 1] = chunk->end();
    pages_[j].chunk = chunk;
    pages_[j].new_top = chunk->start();
    i++;
  }
}

// The next marked object at or after `current` in the page that ends at
// `end`, or 0. With TOIT_SANDBOX_GC_PARSE=1 by stepping over the unmarked
// objects (their sizes from their headers); by default by searching the
// mark bits, which only marked objects have (start bits during marking,
// all their words' bits after phase 2).
uword SandboxInPlaceCollector::next_marked(uword current, uword end) const {
  if (parse_) {
    while (!has_sentinel_at(current)) {
      if (is_marked(current)) return current;
      current += HeapObject::from_address(current)->size(program_);
    }
    return 0;
  }
  while (current < end) {
    uint32 bits = *GcMetadata::mark_bits_for(current) >> ((current >> WORD_SHIFT) & 31);
    if (bits != 0) {
      uword result = current + (static_cast<uword>(Utils::ctz(bits)) << WORD_SHIFT);
      return result < end ? result : 0;
    }
    current = (current & ~(LINE - 1)) + LINE;
  }
  return 0;
}

void SandboxInPlaceCollector::drain() {
  while (true) {
    empty_stack();
    if (!overflowed_) return;
    overflowed_ = false;
    rescans_++;
    for (word i = 0; i < page_count_; i++) {
      Chunk* chunk = pages_[i].chunk;
      uword current = chunk->start();
      while ((current = next_marked(current, chunk->end())) != 0) {
        HeapObject* object = HeapObject::from_address(current);
        object->roots_do(program_, this);  // May shrink a stack.
        empty_stack();
        current += object->size(program_);
      }
    }
  }
}

void SandboxInPlaceCollector::compute_places() {
  word dp = 0;
  uword cursor = pages_[0].chunk->start();
  uword limit = pages_[0].chunk->usable_end();
  for (word p = 0; p < page_count_; p++) {
    Chunk* chunk = pages_[p].chunk;
    uword line = 1;          // No line yet (lines are aligned).
    uword line_place = 0;    // Place of the first marked object of `line`.
    uword current = chunk->start();
    while ((current = next_marked(current, chunk->end())) != 0) {
      HeapObject* object = HeapObject::from_address(current);
      uword size = object->size(program_);
      live_bytes_ += size;
      // All the object's words get their bit (the first already has it).
      uword rest = current + WORD_SIZE;
      uword words = (size >> WORD_SHIFT) - 1;
      if (words > 0) Utils::mark_bits(GcMetadata::mark_bits_for(rest), static_cast<int>((rest >> WORD_SHIFT) & 31), words);
      uword* base = GcMetadata::cumulative_mark_bits_for(current);
      uword l = current & ~(LINE - 1);
      if (l != line) {
        line = l;
        line_place = cursor;
        uint32 below = *GcMetadata::mark_bits_for(current) & (bit(current) - 1);
        *base = cursor - (Utils::popcount(below) << WORD_SHIFT);
      }
      if (cursor + size > limit) {
        // The objects of this line go to the next page.
        if (dp >= p) FATAL("sandbox in-place GC: place after the object");
        line_loss_ += cursor - line_place;  // What next fit per object would have kept here.
        pages_[dp].new_top = line_place;
        dp++;
        uword start = pages_[dp].chunk->start();
        cursor = start + (cursor - line_place);
        *base += start - line_place;
        line_place = start;
        limit = pages_[dp].chunk->usable_end();
      }
      ASSERT(place(current) == cursor);
      cursor += size;
      current += size;
    }
  }
  pages_[dp].new_top = cursor;
  kept_ = dp + 1;
}

// Phase 3: references to heap objects get their places.
class InPlaceUpdater : public RootCallback {
 public:
  InPlaceUpdater(SandboxInPlaceCollector* collector, bool check) : collector_(collector), check_(check) {}
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) {
      Object* value = roots[i];
      if (!is_heap_object(value)) continue;
      HeapObject* object = HeapObject::cast(value);
      if (!collector_->in_heap(object)) continue;
      uword address = raw_address(object);
      if (check_ && !SandboxInPlaceCollector::is_marked(address)) {
        FATAL("sandbox in-place GC: slot %p points to an unmarked object %p", roots + i, value);
      }
      roots[i] = HeapObject::from_address(SandboxInPlaceCollector::place(address));
    }
  }

 private:
  SandboxInPlaceCollector* collector_;
  bool check_;
};

void SandboxInPlaceCollector::update() {
  InPlaceUpdater updater(this, gc_verify_enabled());
  ObjectHeap* roots = heap_->process_heap_;
  roots->iterate_roots(&updater);
  roots->iterate_finalization_roots(&updater);
  for (word i = 0; i < page_count_; i++) {
    Chunk* chunk = pages_[i].chunk;
    uword current = chunk->start();
    while ((current = next_marked(current, chunk->end())) != 0) {
      HeapObject* object = HeapObject::from_address(current);
      object->roots_do(program_, &updater);
      current += object->size(program_);
    }
  }
}

void SandboxInPlaceCollector::slide() {
  for (word i = 0; i < page_count_; i++) {
    Chunk* chunk = pages_[i].chunk;
    uword current = chunk->start();
    while ((current = next_marked(current, chunk->end())) != 0) {
      uword size = HeapObject::from_address(current)->size(program_);
      uword destination = place(current);
      if (destination != current) {
        memmove(reinterpret_cast<void*>(destination), reinterpret_cast<void*>(current), size);
        moved_bytes_ += size;
      }
      current += size;
    }
  }
}

// --- Jonkers threading (TOIT_SANDBOX_GC_COMPACT=jonkers): the comparison
// variant. No place table: every reference to a heap object is threaded
// into a chain through the object's header word (headers are smis, links
// are slot addresses with the heap tag), unthreaded when the object's place
// is known. Pass 1 (page order): an object's chain holds the roots and the
// references from objects before it; they get its place, then its own
// fields are threaded. Pass 2: the chains hold the references from objects
// after it (and from itself); they get its place, then it moves.
class InPlaceThreader : public RootCallback {
 public:
  explicit InPlaceThreader(SandboxInPlaceCollector* collector) : collector_(collector) {}
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) {
      Object* value = roots[i];
      if (!is_heap_object(value)) continue;
      HeapObject* object = HeapObject::cast(value);
      if (!collector_->in_heap(object)) continue;
      uword* header = reinterpret_cast<uword*>(raw_address(object));
      roots[i] = reinterpret_cast<Object*>(*header);
      *header = reinterpret_cast<uword>(&roots[i]) | Object::HEAP_TAG;
    }
  }

 private:
  SandboxInPlaceCollector* collector_;
};

// The size of the object at `address` whose header may be threaded.
uword SandboxInPlaceCollector::threaded_size(uword address) const {
  uword* header = reinterpret_cast<uword*>(address);
  uword head = *header;
  uword value = head;
  while ((value & Object::HEAP_TAG) != 0) value = *reinterpret_cast<uword*>(value - Object::HEAP_TAG);
  *header = value;
  uword size = HeapObject::from_address(address)->size(program_);
  *header = head;
  return size;
}

// Every slot in the chain of the object at `address` gets `place`; the
// header gets its original value back.
static void unthread(uword address, uword place) {
  uword* header = reinterpret_cast<uword*>(address);
  uword value = *header;
  uword target = reinterpret_cast<uword>(HeapObject::from_address(place));
  while ((value & Object::HEAP_TAG) != 0) {
    uword* slot = reinterpret_cast<uword*>(value - Object::HEAP_TAG);
    value = *slot;
    *slot = target;
  }
  *header = value;
}

void SandboxInPlaceCollector::jonkers(bool second) {
  InPlaceThreader threader(this);
  word dp = 0;
  uword cursor = pages_[0].chunk->start();
  uword limit = pages_[0].chunk->usable_end();
  for (word p = 0; p < page_count_; p++) {
    Chunk* chunk = pages_[p].chunk;
    uword current = chunk->start();
    while ((current = next_marked(current, chunk->end())) != 0) {
      uword size = threaded_size(current);
      if (cursor + size > limit) {
        if (dp >= p) FATAL("sandbox in-place GC: place after the object");
        pages_[dp].new_top = cursor;
        dp++;
        cursor = pages_[dp].chunk->start();
        limit = pages_[dp].chunk->usable_end();
      }
      unthread(current, cursor);
      if (!second) {
        live_bytes_ += size;
        HeapObject::from_address(current)->roots_do(program_, &threader);
      } else if (cursor != current) {
        memmove(reinterpret_cast<void*>(cursor), reinterpret_cast<void*>(current), size);
        moved_bytes_ += size;
      }
      cursor += size;
      current += size;
    }
  }
  pages_[dp].new_top = cursor;
  kept_ = dp + 1;
}

void SandboxInPlaceCollector::thread_roots() {
  InPlaceThreader threader(this);
  ObjectHeap* roots = heap_->process_heap_;
  roots->iterate_roots(&threader);
  roots->iterate_finalization_roots(&threader);
}

// Shrinks a stack in place (Stack::roots_do with shrink_stacks()), visiting
// nothing.
class StackShrinker : public RootCallback {
 public:
  void do_roots(Object** roots, word length) override {}
  bool shrink_stacks() const override { return true; }
};

// After the slide: every stack shrunk at its place, the words given up
// filled with one-word fillers (the extent stays).
void SandboxInPlaceCollector::shrink_moved_stacks() {
  StackShrinker shrinker;
  for (word i = 0; i < kept_; i++) {
    uword current = pages_[i].chunk->start();
    while (current < pages_[i].new_top) {
      HeapObject* object = HeapObject::from_address(current);
      uword size = object->size(program_);
      if (is_stack(object)) object->roots_do(program_, &shrinker);
      current += size;
    }
  }
}

void SandboxInPlaceCollector::verify_and_poison() {
  if (!gc_verify_enabled()) return;
  // The rest of each kept page and every freed page get the poison word.
  for (word i = 0; i < page_count_; i++) {
    Chunk* chunk = pages_[i].chunk;
    uword from = i < kept_ ? pages_[i].new_top + WORD_SIZE : chunk->start();
    for (uword p = from; p < chunk->end(); p += WORD_SIZE) {
      *reinterpret_cast<uword*>(p) = static_cast<uword>(0xb1b1b1b1b1b1b1b1ULL);
    }
  }
}

void SandboxInPlaceCollector::collect() {
  ObjectHeap* roots = heap_->process_heap_;
  set_up();

  roots->iterate_roots(this);
  drain();
  roots->process_registered_callback_finalizers(this, this);
  roots->process_finalizer_queue(this, this);
  drain();
  roots->process_registered_vm_finalizers(this, this);
  drain();

  if (GcStats::enabled()) phase_instructions_[0] = GcStats::instructions();
  if (jonkers_) {
    thread_roots();
    jonkers(false);
  } else {
    compute_places();
  }
  if (GcStats::enabled()) phase_instructions_[1] = GcStats::instructions();
  if (!jonkers_) update();
  if (GcStats::enabled()) phase_instructions_[2] = GcStats::instructions();
  if (jonkers_) {
    jonkers(true);
  } else {
    slide();
  }
  if (GcStats::enabled()) phase_instructions_[3] = GcStats::instructions();

  shrink_moved_stacks();
  for (word i = 0; i < kept_; i++) write_sentinel_at(pages_[i].new_top);
  verify_and_poison();
  uword closed = 0;
  while (space_->chunk_list_.remove_first() != null) {}
  for (word i = 0; i < page_count_; i++) {
    Chunk* chunk = pages_[i].chunk;
    if (i < kept_) {
      GcMetadata::clear_mark_bits_for_chunk(chunk);
      space_->chunk_list_.append(chunk);
      if (i < kept_ - 1) closed += pages_[i].new_top - chunk->start();
    } else {
      GcMetadata::clear_mark_bits_for_chunk(chunk);  // The next owner finds them clear.
      ObjectMemory::free_chunk(chunk);
    }
  }
  Chunk* last = pages_[kept_ - 1].chunk;
  space_->top_ = pages_[kept_ - 1].new_top;
  space_->limit_ = last->end();
  heap_->copying_closed_used_ = closed;
}
#endif  // TOIT_SANDBOX_GC_PROTOTYPES && !TOIT_EMBEDDED

#ifdef TOIT_SANDBOX_RUST_GC
// --- The proved in-place collector (verified/gc) ----------------------------
//
// TOIT_SANDBOX_GC=rust-inplace on hosts, Kconfig TOIT_SANDBOX_RUST_GC on
// devices (untrusted processes; rust-inplace-all and Kconfig
// TOIT_SANDBOX_RUST_GC_ALL: every process): the algorithm of the prototype above
// (mark with a fixed stack and rescans, places by the line rule, update,
// slide, stacks shrunk at their places), proved in Verus and called through
// one C entry. This class is the C++ side of that entry: it builds the
// tables the collector reads, and afterwards writes the roots back, acts on
// the finalizer verdicts and rebuilds the page list. Each table and what
// the collector assumes of it is verified/gc/TRUSTED.md section 10; the
// comments below name the clauses (E1-E6) of entry.rs's `entry_ok`.

extern "C" uword toit_gc_collect_inplace(uword* base, uword* ftab, uword nf, uword pw, uint16* ctab, uword ncls,
                                         uword sw, uword null, uword smin, uword map_cid, uword list_cid,
                                         uword tomb_cid, uword large_cid, uword* mtab, uint32* mbase, uword* ltab, uword* lbase,
                                         uword* roots, uword nroots, uword* nodes, uword ncb, uword nn,
                                         uword* tused);
#ifdef TOIT_SANDBOX_RUST_GC_GEN
// The minor collection's entry (entry.rs, `collect_minor`; in force since
// 2026-12-19, verified/gc/TRUSTED.md section 11). Returns the young pages kept
// (1 <= tn <= nf), RUST_MINOR_FULL (the root buffer filled up) or 0 (a
// table failed its check); in the last two cases nothing of the heap changed.
extern "C" uword toit_gc_collect_minor(uword* base, uword* ftab, uword nf, uword pw, uint16* ctab, uword ncls,
                                       uword sw, uword null, uword smin, uword map_cid, uword list_cid,
                                       uword tomb_cid, uword large_cid, uword* mtab, uint32* mbase, uword* ltab, uword* lbase,
                                       uword* roots, uword nroots, uword rcap, uword* slots,
                                       uword* nodes, uword ncb, uword nn, uword* tused,
                                       uword* otab, uword* oused, uword* cdtab, uword no, uint8* cbase,
                                       uword run_p, uword run_o);
static const uword RUST_MINOR_FULL = ~static_cast<uword>(0);
#endif

#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
// The sweeping collection (verified/gc/src/entry.rs, collect_sweep; crate
// feature `sweep`): the same tables and derivation point as the in-place
// collection, no stack shrinking; every page keeps its live objects in
// place, tused[0..nf) gets every page's new top (0: no live object), and
// the result is 0 (the page table was refused, nothing written) or one more
// than the live words.
extern "C" uword toit_gc_collect_sweep(uword* base, uword* ftab, uword nf, uword pw, uint16* ctab, uword ncls,
                                       uword sw, uword null, uword map_cid, uword list_cid,
                                       uword tomb_cid, uword large_cid, uword* mtab, uint32* mbase, uword* ltab, uword* lbase,
                                       uword* roots, uword nroots, uword* nodes, uword ncb, uword nn,
                                       uword* tused);
#endif

#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
// The evacuating collection (verified/gc/src/entry.rs, collect_evacuate;
// crate feature `evacuate`): the sweeping collection's tables and result,
// plus a budget (the most words to move) and the highest occupancy (per
// cent) of a page to evacuate, any values safe. Every page stays in the
// table with its new top in tused[0..nf) (0: no live object, among them the
// evacuated pages); the roots and the node slots hold the survivors' new
// addresses; the first line word of exactly the pages the copies went to is
// RUST_GC_TG_MARK (evshared::TG_MARK).
extern "C" uword toit_gc_collect_evacuate(uword* base, uword* ftab, uword nf, uword pw, uint16* ctab, uword ncls,
                                          uword sw, uword null, uword map_cid, uword list_cid,
                                          uword tomb_cid, uword large_cid, uword* mtab, uint32* mbase, uword* ltab, uword* lbase,
                                          uword* roots, uword nroots, uword* nodes, uword ncb, uword nn,
                                          uword* tused, uword budget, uword maxocc);
static const uword RUST_GC_TG_MARK = 0xfffffffe;
static const uword RUST_GC_EV_MARK = ~static_cast<uword>(0);

// The highest occupancy of an evacuated page, per cent (EVACUATE.md section
// 4: 90; host test knob TOIT_SANDBOX_GC_EVAC_MAXOCC; any value is safe).
static uword rust_evac_maxocc() {
  static word occ = -1;
  if (occ < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_EVAC_MAXOCC");
    occ = value != null ? Utils::max<word>(atol(value), 0) : 90;
  }
  return static_cast<uword>(occ);
}
#endif

// The words of the glue's tables: pages (chunk, start, mark words, line
// words, new top), roots (slot, value), nodes (six words; at least one
// node's room, so the pointer is valid), the VM nodes' external memory.
static uword rust_gc_words(uword pages, word roots, word nodes, word callback_nodes) {
  return 5 * pages + 2 * roots + 6 * Utils::max<word>(nodes, 1) + 2 * (nodes - callback_nodes);
}

// Room for roots and nodes added between two page additions without a
// growth at the collection (16 roots and 4 nodes).
static const uword RUST_GC_TABLE_SLACK = 2 * 16 + 8 * 4;

// Counters of all sandbox collections (printed with the heartbeat on
// devices: sandbox_rust_gc_counters). Collections of different heaps run
// on both cores: relaxed atomics.
static std::atomic<uint32> rust_gc_collections{0};
static std::atomic<uint32> rust_gc_max_us{0};
static std::atomic<uint32> rust_gc_sum_us{0};
static std::atomic<uint32> rust_gc_last_kept{0};
static std::atomic<uint32> rust_gc_max_kept{0};
static std::atomic<uint32> rust_gc_table_failures{0};
static std::atomic<uint32> rust_gc_long{0};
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
static std::atomic<uint32> rust_gc_migrated{0};
static std::atomic<uint32> rust_gc_max_pages{0};
static std::atomic<uint32> rust_gc_max_build_us{0};
static std::atomic<uint32> rust_gc_max_call_us{0};
static std::atomic<uint32> rust_gc_max_apply_us{0};
// The longest collection's parts and heap size (written by the collection
// that set the maximum; a diagnostic, not updated atomically as a whole).
static std::atomic<uint32> rust_gc_pages_at_max{0};
static std::atomic<uint32> rust_gc_build_at_max{0};
static std::atomic<uint32> rust_gc_call_at_max{0};
static std::atomic<uint32> rust_gc_apply_at_max{0};

// The class of a heap's process (the diagnostics and the policy for trusted
// heaps): the policy's kind, 0 the system process, 1 trusted containers, 2
// sandboxed containers.
static int rust_gc_kind(Process* process) {
  if (process == null) return PrimitivePolicy::TRUSTED;
  int kind = process->policy()->kind();
  return (kind >= 0 && kind <= 2) ? kind : PrimitivePolicy::TRUSTED;
}

// The tables by class (sandbox_rust_gc_print_tables): growths, failed
// growths, page additions that went on although the tables could not grow
// (trusted heaps: rust_gc_tables_optional), collections skipped for
// want of tables, the largest table (words).
static std::atomic<uint32> rust_gc_tab_growths[3];
static std::atomic<uint32> rust_gc_tab_failures[3];
static std::atomic<uint32> rust_gc_tab_soft[3];
static std::atomic<uint32> rust_gc_tab_skipped[3];
static std::atomic<uint32> rust_gc_tab_max_words[3];
// The system process: its tables (words) and what its last collection
// needed (words; pages, roots, nodes).
static std::atomic<uint32> rust_gc_system_capacity{0};
static std::atomic<uint32> rust_gc_system_need{0};
static std::atomic<uint32> rust_gc_system_pages{0};
static std::atomic<uint32> rust_gc_system_roots{0};
static std::atomic<uint32> rust_gc_system_nodes{0};
// Page additions of trusted heaps turned into collections by their growth
// target (rust_gc_trusted_collect_first).
static std::atomic<uint32> rust_gc_by_growth{0};

// Whether [value] became the new maximum.
static bool atomic_max(std::atomic<uint32>* cell, uint32 value) {
  uint32 old = cell->load(std::memory_order_relaxed);
  while (value > old) {
    if (cell->compare_exchange_weak(old, value, std::memory_order_relaxed)) return true;
  }
  return false;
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

static void sandbox_rust_gc_print_why();

void sandbox_rust_gc_print_tables() {
  static const char* const names[3] = { "system", "trusted", "untrusted" };
  auto get = [](std::atomic<uint32>& cell) { return static_cast<unsigned>(cell.load(std::memory_order_relaxed)); };
  for (int i = 0; i < 3; i++) {
    printf("[rust-gc-tables] %s growths=%u failed=%u soft=%u skipped=%u max_bytes=%u\n",
           names[i], get(rust_gc_tab_growths[i]), get(rust_gc_tab_failures[i]), get(rust_gc_tab_soft[i]),
           get(rust_gc_tab_skipped[i]), get(rust_gc_tab_max_words[i]) * static_cast<unsigned>(WORD_SIZE));
  }
  printf("[rust-gc-tables] system capacity_bytes=%u need_bytes=%u pages=%u roots=%u nodes=%u by_growth=%u\n",
         get(rust_gc_system_capacity) * static_cast<unsigned>(WORD_SIZE),
         get(rust_gc_system_need) * static_cast<unsigned>(WORD_SIZE),
         get(rust_gc_system_pages), get(rust_gc_system_roots), get(rust_gc_system_nodes), get(rust_gc_by_growth));
  sandbox_rust_gc_print_why();
}

// The core a collection runs on (devices), to see preemptions.
static int rust_gc_core() {
#ifdef TOIT_FREERTOS
  return static_cast<int>(xPortGetCoreID());
#else
  return 0;
#endif
}

// Forced table failures (test and diagnostic knobs). Host
// TOIT_SANDBOX_GC_TABLE_FAIL=1: every growth of every heap's tables fails,
// and each collection first drops them (tests/sandbox/rust-gc).
// TOIT_SANDBOX_GC_TABLE_FAIL=trusted:N on hosts, Kconfig
// TOIT_SANDBOX_RUST_GC_TABLE_FAIL_TRUSTED=N on devices (default 0, off): the
// same for the heaps of trusted processes (the system process included)
// only, and of every N + 1 growths N in a row fail
// (rust_gc_tables_optional's path, exercised at every collection).
// Returns -1 when every heap fails, N > 0 for trusted heaps, 0 off.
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
    const char* value = getenv("TOIT_SANDBOX_GC_TABLE_FAIL");
    mode = 0;
    if (value != null && value[0] == '1') mode = -1;
    if (value != null && strncmp(value, "trusted:", 8) == 0) mode = Utils::max<int>(atoi(value + 8), 0);
  }
  return mode;
#endif
}

// Whether the collections of a heap of class [kind] drop its tables first.
static bool rust_gc_table_drop(int kind) {
  int mode = rust_gc_table_fail_mode();
  return mode < 0 || (mode > 0 && kind != PrimitivePolicy::UNTRUSTED);
}

// Whether this growth of a heap of class [kind] fails (the knob).
static bool rust_gc_table_fail_now(int kind) {
  int mode = rust_gc_table_fail_mode();
  if (mode < 0) return true;
  if (mode == 0 || kind == PrimitivePolicy::UNTRUSTED) return false;
  static std::atomic<uint32> attempts{0};
  uint32 n = attempts.fetch_add(1, std::memory_order_relaxed);
  return (n % static_cast<uint32>(mode + 1)) != static_cast<uint32>(mode);
}

// Whether a page may be added to the heap of [process] although its tables
// could not grow (copying_allocate_slow). Trusted processes: an allocation
// failure in the system process stops the device
// (report_allocation_failure), and a trusted container has no quota that
// would bound it, so their tables alone never fail an allocation: the page
// is added all the same, and a collection that can't have its tables is
// skipped (the heap unchanged; the GC-and-retry protocol's retry then takes
// a page). Skipping a collection is always sound; it costs memory until the
// tables can be had again (each collection tries). Their allocations then
// fail only where a refused page fails them with the generational collector
// too. Sandboxed processes: the page is refused (OUT_OF_MEMORY for the
// allocation, as when the page can't be had; tests/sandbox/rust-gc/
// table-oom-test.toit).
static bool rust_gc_tables_optional(Process* process) {
  return rust_gc_kind(process) != PrimitivePolicy::UNTRUSTED;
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
  if (kind == PrimitivePolicy::SYSTEM) rust_gc_system_capacity.store(static_cast<uint32>(words), std::memory_order_relaxed);
  return true;
}

// The table words a collection of [pages] pages needs with the heap's
// roots and nodes now, plus the slack.
uword TwoSpaceHeap::rust_gc_table_words(uword pages) {
  class Counter : public RootCallback {
   public:
    word count = 0;
    void do_roots(Object** roots, word length) override { count += length; }
  } counter;
  process_heap_->iterate_roots(&counter);
  word callbacks = 0;
  word nodes = process_heap_->rust_gc_node_count(&callbacks);
  return rust_gc_words(pages, counter.count, nodes, callbacks) + RUST_GC_TABLE_SLACK;
}

class SandboxRustCollector {
 public:
  explicit SandboxRustCollector(TwoSpaceHeap* heap)
      : program_(heap->program_)
      , heap_(heap)
      , space_(heap->new_space()) {}

  void collect();

  uword pages_before() const { return nf_; }
  uword pages_after() const { return tn_; }
  uword live_bytes() const { return live_bytes_; }
  // The pages the collection frees go to the trusted heaps' page pool
  // (rust_pool_put) rather than straight back to the system heap.
  void set_retain(bool value) { retain_ = value; }
  // The collection kept an empty spare page (keep_spare_page).
  bool kept_spare() const { return kept_spare_; }
  // With the spare page: the last used page and its new top (its tail is
  // closed; TwoSpaceHeap::copying_allocate_slow may reopen it).
  Chunk* tail_chunk() const { return tail_chunk_; }
  uword tail_top() const { return tail_top_; }
  // The collection was skipped (no memory for its tables or the first page):
  // nothing changed.
  bool skipped() const { return skipped_; }
  // The phases of the collection in microseconds (wall clock): building the
  // tables, the Rust call, acting on the results.
  uint32 build_us() const { return static_cast<uint32>(t_call_ - t_start_); }
  uint32 call_us() const { return static_cast<uint32>(t_return_ - t_call_); }
  uint32 apply_us() const { return static_cast<uint32>(t_end_ - t_return_); }
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  // Sweep instead of compacting (TwoSpaceHeap::rust_sweep_decide).
  void set_sweep(bool value) { sweep_ = value; }
  bool swept() const { return sweep_ && !skipped_ && nf_ > 0; }
  // After a sweep: the bytes below the kept pages' tops that are not live
  // (one-word fillers), and the pages with a non-zero top.
  uword waste_bytes() const { return waste_bytes_; }
  uword kept_pages() const { return kept_pages_; }
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // Evacuate instead of sweeping (the policy's reason SWEEP_EVAC); needs
  // set_sweep(true). After the collection: the target pages the glue added
  // before the call, the words the evacuation moved (the sum of the tops of
  // the pages the collector marked as targets) and the budget it got.
  void set_evacuate(bool value) { evacuate_ = value; }
  bool evacuated() const { return evacuate_ && swept(); }
  uword targets_added() const { return targets_added_; }
  uword words_moved() const { return words_moved_; }
  uword budget_words() const { return budget_words_; }
#endif

#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // After collect(): the pages in table (address) order and their new tops
  // (valid until the next collection of the heap), for the generational
  // page list (TwoSpaceHeap::rust_gen_after_full).
  Chunk** chunks() const { return chunks_; }
  uword* tused() const { return tused_; }
  // The kept pages with live objects, chunks()[0 .. gen_kept()) (after a
  // sweep or an evacuation: apply_sweep moves the pages with a non-zero
  // new top to the front in table order, then the spare page, if kept).
  uword gen_kept() const {
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
    if (sweep_) return kept_pages_;
#endif
    return tn_;
  }
  // A minor collection of the young pages (TOIT_SANDBOX_RUST_GC_GEN):
  // MINOR_DONE, or MINOR_FALLBACK when nothing changed and a full collection
  // must run instead (the root buffer filled up, a table check failed, or
  // the tables could not grow).
  enum MinorResult { MINOR_DONE, MINOR_FALLBACK };
  MinorResult collect_minor();
  uword young_bytes() const { return young_bytes_; }
  bool buffer_full() const { return buffer_full_; }
  uword dirty_pages() const { return dirty_pages_; }
#endif

 private:
  // Every root slot ObjectHeap::iterate_roots visits, in its order (E2).
  class RootSlots : public RootCallback {
   public:
    Object*** slots = null;  // Null: only count.
    word count = 0;
    void do_roots(Object** roots, word length) override {
      for (word i = 0; i < length; i++) {
        if (slots != null) slots[count] = &roots[i];
        count++;
      }
    }
  };

  Program* program_;
  TwoSpaceHeap* heap_;
  SemiSpace* space_;
  bool skipped_ = false;
  bool retain_ = false;
  bool kept_spare_ = false;
  Chunk* tail_chunk_ = null;
  uword tail_top_ = 0;
  int64 t_start_ = 0;
  int64 t_call_ = 0;
  int64 t_return_ = 0;
  int64 t_end_ = 0;
  uword nf_ = 0;
  uword tn_ = 0;
  uword live_bytes_ = 0;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  bool sweep_ = false;
  uword waste_bytes_ = 0;
  uword kept_pages_ = 0;
  void apply_sweep(ObjectHeap* roots, Chunk** chunks, uword* tused, uword pw, uword live_words);
  void verify_sweep(Chunk** chunks, uword* tused);
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  bool evacuate_ = false;
  uword targets_added_ = 0;
  uword words_moved_ = 0;
  uword budget_words_ = 0;
  // The first line word of each page after the call (null: not an
  // evacuation), for verify_sweep.
  uword* ltab_ = null;
  void add_targets(word nroots, word nn, word ncb);
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  Chunk** chunks_ = null;
  uword* tused_ = null;
  uword young_bytes_ = 0;
  bool buffer_full_ = false;
  uword dirty_pages_ = 0;
  void verify_minor_before(Chunk** chunks, uword nf, HeapObject* running);
  void verify_minor_after(Chunk** young, uword nf, uword tn, uword* tused);
  void verify_minor_aged(Chunk* kept, uword used);
  void verify_minor_split(Chunk** kept, uword tn, const uword* tused);
  void verify_old_cards(Chunk** young, uword nf, HeapObject* skip, bool aged);
#endif

#ifndef TOIT_EMBEDDED
  void verify_and_poison(Chunk** chunks, uword* tused);
#endif
  bool keep_spare_page(ObjectHeap* roots, uword last_used_words);
};

// The spare page (SandboxRustCollector::collect): a collection that frees
// pages keeps the first of them empty and goes on allocating there, so that
// the free space after a collection is a whole page, as the generational
// collector's new space after a scavenge. A stack grows to 1.5 times its
// length (toit_v2_grow_stack), up to a page; the new stack must fit in one
// page, and a heap at the sandbox heap floor's growth mark can't add one:
// without the spare page such heaps died with "out of memory in 'stack
// grow'" (gc-device, two workers; reply-to-full-sandbox-test on 4 kB
// pages). Not when the system is below the floor itself: the trusted side's
// memory comes first, and the page goes back.
// The rule is "always" (measured on 4 kB pages, gc-device README: "half",
// keeping it only when the last page's tail is under half a page, also
// passes the tests but leaves stacks of 2 to 4 kB without room, and "task",
// sized by the running task's next stack, misses the other tasks' stacks).
// Host knob TOIT_SANDBOX_GC_SPARE: always (default), half, task, never.
enum RustGcSpareRule { SPARE_TASK, SPARE_ALWAYS, SPARE_NEVER, SPARE_HALF };

static RustGcSpareRule rust_gc_spare_rule() {
#ifdef TOIT_FREERTOS
#ifdef CONFIG_TOIT_SANDBOX_RUST_GC_SPARE_PAGE
  return SPARE_ALWAYS;  // Kconfig TOIT_SANDBOX_RUST_GC_SPARE_PAGE.
#else
  return SPARE_NEVER;
#endif
#else
  static int rule = -1;
  if (rule < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_SPARE");
    rule = SPARE_ALWAYS;
    if (value != null && strcmp(value, "task") == 0) rule = SPARE_TASK;
    if (value != null && strcmp(value, "never") == 0) rule = SPARE_NEVER;
    if (value != null && strcmp(value, "half") == 0) rule = SPARE_HALF;
  }
  return static_cast<RustGcSpareRule>(rule);
#endif
}

static bool rust_gc_trusted_spare();

bool SandboxRustCollector::keep_spare_page(ObjectHeap* roots, uword last_used_words) {
  RustGcSpareRule rule = rust_gc_spare_rule();
  if (rule == SPARE_NEVER) return false;
  if (!rust_gc_trusted_spare() && rust_gc_kind(heap_->process()) != PrimitivePolicy::UNTRUSTED) return false;
  word floor = Process::sandbox_heap_floor();
  if (floor > 0 && Process::system_free_bytes() < floor) return false;
  if (rule == SPARE_ALWAYS) return true;
  uword tail = TOIT_PAGE_SIZE - SENTINEL_SIZE - (last_used_words << WORD_SHIFT);
  uword need = TOIT_PAGE_SIZE / 2;
  if (rule == SPARE_TASK) {
    need = 0;
    Task* task = roots->task();
    if (task != null && task->has_stack()) {
      word length = task->stack()->length();
      need = Stack::allocation_size(length + (length >> 1));
    }
    if (need > TOIT_PAGE_SIZE - SENTINEL_SIZE) need = TOIT_PAGE_SIZE - SENTINEL_SIZE;
  }
  return tail < need;
}

// The growth budget near the growth mark (gc-rust-floor). Without it a heap
// collected by the proved collector takes a page whenever its last page is
// full and its limit and the growth mark allow it: the limit is two to four
// times the heap after the last collection, so between collections the heap
// grows with garbage until the system heap is at the growth mark, and every
// sandbox heap does so (the generational collector's heaps don't: their
// garbage dies in the one-page new space). Near the growth mark, the
// headroom above the floor is then all that is left for the messages,
// replies and system transients, and they reach the floor often. With the
// budget, while the system heap has less than the growth mark plus the soft
// margin free, a heap that has taken a page since its last collection (the
// spare page counts as one) collects before it takes another; in the retry
// after that collection it grows as before. Above the soft mark nothing
// changes. Kconfig TOIT_SANDBOX_RUST_GC_SOFT_KB (default 0: off); host knob
// TOIT_SANDBOX_GC_SOFT_KB (default 0). Off by default: on the device (two
// workers) the system heap sits below the growth mark almost all the time,
// so the budget rarely applies (gc-rust-floor: 8-9 K budget collections of
// 294-327 K, free memory and deaths unchanged).
static word rust_gc_soft_bytes() {
#ifdef TOIT_FREERTOS
#ifdef CONFIG_TOIT_SANDBOX_RUST_GC_SOFT_KB
  return static_cast<word>(CONFIG_TOIT_SANDBOX_RUST_GC_SOFT_KB) * KB;
#else
  return 0;
#endif
#else
  static word soft = -1;
  if (soft < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_SOFT_KB");
    soft = (value != null ? Utils::max<word>(atol(value), 0) : 0) * KB;
  }
  return soft;
#endif
}

// Whether a heap that has taken [pages_since_gc] pages since its last
// collection collects before it takes another (the growth budget above).
static bool rust_gc_collect_first(uword pages_since_gc) {
  if (pages_since_gc == 0) return false;
  word soft = rust_gc_soft_bytes();
  word floor = Process::sandbox_heap_floor();
  if (soft <= 0 || floor <= 0) return false;
  word mark = floor + Process::sandbox_growth_headroom() + soft;
  return Process::system_free_bytes() < mark;
}

// The growth target of trusted heaps (TOIT_SANDBOX_GC=rust-inplace-all,
// Kconfig TOIT_SANDBOX_RUST_GC_ALL). Without it a trusted heap collected by
// the proved collector grows up to its own limit before it collects
// (ObjectHeap::update_pending_limit: twice its pages and external memory
// after the last collection), with garbage; a generational heap's garbage
// dies in its one-page new space, so the system process's heap stays near
// its live size there. With a target of P percent, a trusted heap that has
// taken max(2, P% of the pages it kept) pages since its last collection
// (the spare page counts as one) collects before it takes another; the
// retry after that collection grows as before. Kconfig
// TOIT_SANDBOX_RUST_GC_TRUSTED_GROWTH_PCT, host knob
// TOIT_SANDBOX_GC_TRUSTED_GROWTH_PCT, both default 25 (0: off, only the
// limit). Measured on a classic ESP32 with two sandboxed workers
// (gc-all-device): with 0 the controller's heap held about 9 KB more than
// with the generational collector and the workers' calls per minute
// dropped by a quarter; 100 was little better; with 25 (and no spare page
// for trusted heaps, rust_gc_trusted_spare) heaps, free memory and calls
// were at the generational collector's.
static int rust_gc_trusted_growth_pct() {
#ifdef TOIT_FREERTOS
#ifdef CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_GROWTH_PCT
  return CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_GROWTH_PCT;
#else
  return 0;
#endif
#else
  static int pct = -1;
  if (pct < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_TRUSTED_GROWTH_PCT");
    pct = value != null ? Utils::max<int>(atoi(value), 0) : 25;
  }
  return pct;
#endif
}

// Whether a trusted heap of [size] bytes that has taken [pages_since_gc]
// pages since its last collection collects before it takes another.
static word rust_gc_trusted_room();
static word rust_gc_trusted_room_for(int kind);

// The budget of trusted heaps below the growth mark (gc-all-policy): while
// the system heap has less than the sandbox heap floor plus the growth
// headroom free, where the sandboxed heaps can't grow, a trusted heap that
// has taken this many pages since its last collection collects before it
// takes another (instead of max(2, the growth target)). Two sandboxed
// workers on a classic ESP32 left the system heap 9 KB below the growth
// mark with the growth target alone (the trusted heaps' garbage of up to
// two pages each), at the growth mark with the generational collector.
// Kconfig TOIT_SANDBOX_RUST_GC_TRUSTED_MARK_PAGES, host knob
// TOIT_SANDBOX_GC_TRUSTED_MARK_PAGES, both default 1 (0: off), for the system
// process only by default (rust_gc_trusted_mark_system_only); measurements
// in the gc-all-policy README.
static int rust_gc_knob(int device, const char* name, int host_default);

static int rust_gc_trusted_mark_pages() {
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_MARK_PAGES)
  static const int device = CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_MARK_PAGES;
#else
  static const int device = -1;
#endif
  static int pages = -1;
  if (pages < 0) pages = rust_gc_knob(device, "TOIT_SANDBOX_GC_TRUSTED_MARK_PAGES", 1);
  return pages;
}

// With Kconfig TOIT_SANDBOX_RUST_GC_TRUSTED_MARK_SYSTEM (host
// TOIT_SANDBOX_GC_TRUSTED_MARK_SYSTEM=1) the budget below the growth mark
// applies to the system process only: a trusted container that serves the
// sandboxes (the soak's controller) collected four times as often with it.
// Default on.
static bool rust_gc_trusted_mark_system_only() {
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_MARK_SYSTEM)
  static const int device = 1;
#else
  static const int device = 0;
#endif
  static int value = -1;
  if (value < 0) value = rust_gc_knob(device, "TOIT_SANDBOX_GC_TRUSTED_MARK_SYSTEM", 1);
  return value != 0;
}

static bool rust_gc_trusted_collect_first(int kind, uword size, uword pages_since_gc) {
  if (pages_since_gc == 0) return false;
  int mark_pages = rust_gc_trusted_mark_pages();
  if (mark_pages > 0 && (kind == PrimitivePolicy::SYSTEM || !rust_gc_trusted_mark_system_only())) {
    word floor = Process::sandbox_heap_floor();
    if (floor > 0 && Process::system_free_bytes() < floor + Process::sandbox_growth_headroom()) {
      return pages_since_gc >= static_cast<uword>(mark_pages);
    }
  }
  int pct = rust_gc_trusted_growth_pct();
  if (pct <= 0) return false;
  uword pages = size / TOIT_PAGE_SIZE;
  uword kept = pages > pages_since_gc ? pages - pages_since_gc : 0;
  uword budget = Utils::max<uword>(2, kept * static_cast<uword>(pct) / 100);
  if (pages_since_gc < budget) return false;
  // While memory is plentiful, the room of trusted heaps (gc-all-policy).
  word room = rust_gc_trusted_room_for(kind);
  return room <= 0 || pages_since_gc >= static_cast<uword>(room) / TOIT_PAGE_SIZE;
}

// Whether trusted heaps keep the spare page (keep_spare_page). Their growth
// is not bound by the sandbox heap floor, so a stack that grows right after
// a collection can take a new page; the spare pages of the system process
// and a trusted controller cost about 8 KB of free memory on a classic
// ESP32 and no trusted heap failed a stack growth without them
// (gc-all-device). Kconfig TOIT_SANDBOX_RUST_GC_TRUSTED_SPARE (default n);
// host knob TOIT_SANDBOX_GC_TRUSTED_SPARE=1 turns it on.
static bool rust_gc_trusted_spare() {
#ifdef TOIT_FREERTOS
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_ALL) && !defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_SPARE)
  return false;
#else
  return true;
#endif
#else
  static int spare = -1;
  if (spare < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_TRUSTED_SPARE");
    spare = (value != null && value[0] == '1') ? 1 : 0;
  }
  return spare == 1;
#endif
}

// A policy knob of trusted heaps (gc-all-policy): the Kconfig value on
// devices ([device], -1 when the option is not configured), else the host's
// environment variable [name] (a number; [host_default] without it).
static int rust_gc_knob(int device, const char* name, int host_default) {
#ifdef TOIT_FREERTOS
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
  // EXPERIMENTAL measurement builds (DEVICE-GEN.md stage 5): the
  // experiment's string may set the hosts' variable instead of the Kconfig
  // value.
  const char* value = getenv(name);
  if (value != null) return Utils::max<int>(atoi(value), 0);
#endif
  USE(name);
  USE(host_default);
  return device < 0 ? 0 : device;
#else
  USE(device);
  const char* value = getenv(name);
  return value != null ? Utils::max<int>(atoi(value), 0) : host_default;
#endif
}

#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_ROOM_PCT)
#define RUST_GC_KCONFIG_ROOM_PCT CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_ROOM_PCT
#else
#define RUST_GC_KCONFIG_ROOM_PCT -1
#endif
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_ROOM_MAX_KB)
#define RUST_GC_KCONFIG_ROOM_MAX_KB CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_ROOM_MAX_KB
#else
#define RUST_GC_KCONFIG_ROOM_MAX_KB -1
#endif
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_PAGES)
#define RUST_GC_KCONFIG_RETAIN_PAGES CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_PAGES
#else
#define RUST_GC_KCONFIG_RETAIN_PAGES -1
#endif
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_MS)
#define RUST_GC_KCONFIG_RETAIN_MS CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_MS
#else
#define RUST_GC_KCONFIG_RETAIN_MS -1
#endif
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_FREE_KB)
#define RUST_GC_KCONFIG_RETAIN_FREE_KB CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_FREE_KB
#else
#define RUST_GC_KCONFIG_RETAIN_FREE_KB -1
#endif
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_FLOOR_RELEASE)
#define RUST_GC_KCONFIG_RETAIN_FLOOR_RELEASE 1
#else
#define RUST_GC_KCONFIG_RETAIN_FLOOR_RELEASE 0
#endif
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_HARD)
#define RUST_GC_KCONFIG_RETAIN_HARD 1
#else
#define RUST_GC_KCONFIG_RETAIN_HARD 0
#endif
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_RESERVE)
#define RUST_GC_KCONFIG_RETAIN_RESERVE 1
#else
#define RUST_GC_KCONFIG_RETAIN_RESERVE 0
#endif

// The room of trusted heaps (gc-all-policy). With the growth target alone a
// small trusted heap collects every two pages, and its limit after a
// collection (ObjectHeap::update_pending_limit: twice its pages and external
// memory) makes a heap of one or two pages collect whenever it needs a page
// or its external memory grows by a few KB: a trusted container reading
// from a socket collected about every 1.9 KB (gc-all-device, the WiFi
// download), and a benchmark heap every two pages. With a room of P
// percent, a trusted heap may take P percent of the system heap's free
// memory above the growth mark (the sandbox heap floor plus the growth
// headroom; the whole free memory on a device without a floor), at most
// TOIT_SANDBOX_RUST_GC_TRUSTED_ROOM_MAX_KB, in pages or external memory
// since its last collection, whatever its growth target and its limit say:
// generous while memory is plentiful, nothing extra at the growth mark,
// where the sandboxes stop growing. Kconfig
// TOIT_SANDBOX_RUST_GC_TRUSTED_ROOM_PCT, host knob
// TOIT_SANDBOX_GC_TRUSTED_ROOM_PCT (0: off); the cap
// TOIT_SANDBOX_RUST_GC_TRUSTED_ROOM_MAX_KB, host
// TOIT_SANDBOX_GC_TRUSTED_ROOM_MAX_KB; defaults 50 and 32 KB. Measured on a
// classic ESP32 (gc-all-policy): the WiFi download from 0.73 to 0.96 of the
// generational collector's rate (0.996 with 100 %), the allocation-heavy
// benchmarks from 1.2-1.6 to 0.9-1.13 of its time; with two sandboxed
// workers the system heap is at or below the growth mark and nothing changes.
static word rust_gc_trusted_room() {
  static int pct = -1;
  static word max = 0;
  if (pct < 0) {
    max = static_cast<word>(rust_gc_knob(RUST_GC_KCONFIG_ROOM_MAX_KB, "TOIT_SANDBOX_GC_TRUSTED_ROOM_MAX_KB", 32)) * KB;
    pct = rust_gc_knob(RUST_GC_KCONFIG_ROOM_PCT, "TOIT_SANDBOX_GC_TRUSTED_ROOM_PCT", 50);
  }
  if (pct == 0 || max == 0) return 0;
  word mark = Process::sandbox_heap_floor();
  if (mark > 0) mark += Process::sandbox_growth_headroom();
  word free = Process::system_free_bytes();
  if (free <= mark) return 0;
  word room = (free - mark) / 100 * pct;
  return room < max ? room : max;
}

// The room of a heap of class [kind]: the system process gets it only with
// Kconfig TOIT_SANDBOX_RUST_GC_TRUSTED_ROOM_SYSTEM (host
// TOIT_SANDBOX_GC_TRUSTED_ROOM_SYSTEM=1), the default. The throughput the
// room is for is the trusted containers'; without it for the system process
// two soaks with two sandboxed workers had the same calls per minute and no
// relief eviction (gc-all-policy README, "next step"; not yet confirmed).
static word rust_gc_trusted_room_for(int kind) {
  if (kind == PrimitivePolicy::SYSTEM) {
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_TRUSTED_ROOM_SYSTEM)
    static const int device = 1;
#else
    static const int device = 0;
#endif
    static int system = -1;
    if (system < 0) system = rust_gc_knob(device, "TOIT_SANDBOX_GC_TRUSTED_ROOM_SYSTEM", 1);
    if (system == 0) return 0;
  }
  return rust_gc_trusted_room();
}

// The page pool of trusted heaps (gc-all-policy). Without it a trusted heap
// gives the pages a collection frees back to the system heap and takes new
// ones a moment later; on a classic ESP32 the system heap's largest free
// block then stayed at 8-12 KB with two sandboxed workers (20-24 KB with
// the generational collector, whose trusted heaps keep their pages):
// small allocations fill the holes, the next 4 KB aligned page comes from
// a larger block. With the pool, up to N pages freed by the collections of
// trusted heaps are kept, outside every heap (no space owns them; they are
// not in any heap's page list), and trusted heaps take their next pages
// from it. A pool page goes back to the system heap when it was not taken
// again within TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_MS, when the system heap
// has less than the sandbox heap floor plus
// TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_FREE_KB free, with
// TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_FLOOR_RELEASE when the floor refuses
// a page to a sandboxed heap, and in collections that try hard (the
// cross-process collections that are to give memory back). Kconfig
// TOIT_SANDBOX_RUST_GC_TRUSTED_RETAIN_PAGES, host knob
// TOIT_SANDBOX_GC_TRUSTED_RETAIN_PAGES (0: off; the others likewise with
// TOIT_SANDBOX_GC_TRUSTED_RETAIN_MS, _FREE_KB, _FLOOR_RELEASE, _HARD, _RESERVE).
// Default off: on the device (two sandboxed workers) the pool did not bring
// the largest free block back, and the pages it held were missing where
// the system heap was short (sandbox starts refused, the install-time
// verifier, relief evictions; gc-all-policy README).
static const int RUST_POOL_MAX = 8;
static Chunk* rust_pool_pages[RUST_POOL_MAX];
static int64 rust_pool_since[RUST_POOL_MAX];
static int rust_pool_count = 0;  // Under the lock.
// The same, read without the lock (a hint).
static std::atomic<int> rust_pool_size{0};
#ifdef TOIT_FREERTOS
static portMUX_TYPE rust_pool_mux = portMUX_INITIALIZER_UNLOCKED;
#define RUST_POOL_LOCK() portENTER_CRITICAL(&rust_pool_mux)
#define RUST_POOL_UNLOCK() portEXIT_CRITICAL(&rust_pool_mux)
#else
static std::mutex rust_pool_mutex;
#define RUST_POOL_LOCK() rust_pool_mutex.lock()
#define RUST_POOL_UNLOCK() rust_pool_mutex.unlock()
#endif
// Diagnostics: pages kept, taken again, refused (pool full or memory low),
// given back (aged, memory low, floor refusal, try-hard collection), the
// most pages held at once.
static std::atomic<uint32> rust_pool_kept{0};
static std::atomic<uint32> rust_pool_taken{0};
static std::atomic<uint32> rust_pool_refused{0};
static std::atomic<uint32> rust_pool_aged{0};
static std::atomic<uint32> rust_pool_low{0};
static std::atomic<uint32> rust_pool_floor{0};
static std::atomic<uint32> rust_pool_hard{0};
static std::atomic<uint32> rust_pool_max{0};
static std::atomic<uint32> rust_room_raised{0};
static std::atomic<uint32> rust_pool_rescued{0};

// The pool's knobs: struct RustPoolKnobs (rust_pool_knobs.h).
static const RustPoolKnobs& rust_pool_knobs() {
  static RustPoolKnobs knobs = { -1, 0, 0, false, false, false };
  if (knobs.pages < 0) {
    int ms = rust_gc_knob(RUST_GC_KCONFIG_RETAIN_MS, "TOIT_SANDBOX_GC_TRUSTED_RETAIN_MS", 10000);
    knobs.max_us = static_cast<int64>(ms) * 1000;
    knobs.keep_free = static_cast<word>(rust_gc_knob(RUST_GC_KCONFIG_RETAIN_FREE_KB, "TOIT_SANDBOX_GC_TRUSTED_RETAIN_FREE_KB", 0)) * KB;
    knobs.floor_release = rust_gc_knob(RUST_GC_KCONFIG_RETAIN_FLOOR_RELEASE, "TOIT_SANDBOX_GC_TRUSTED_RETAIN_FLOOR_RELEASE", 0) != 0;
    knobs.keep_hard = rust_gc_knob(RUST_GC_KCONFIG_RETAIN_HARD, "TOIT_SANDBOX_GC_TRUSTED_RETAIN_HARD", 0) != 0;
    knobs.reserve = rust_gc_knob(RUST_GC_KCONFIG_RETAIN_RESERVE, "TOIT_SANDBOX_GC_TRUSTED_RETAIN_RESERVE", 0) != 0;
    knobs.pages = Utils::min<int>(rust_gc_knob(RUST_GC_KCONFIG_RETAIN_PAGES, "TOIT_SANDBOX_GC_TRUSTED_RETAIN_PAGES", 0), RUST_POOL_MAX);
  }
  return knobs;
}

// Whether the pool may hold pages with [free] bytes free in the system heap.
static bool rust_pool_memory_ok(word free) {
  if (rust_pool_knobs().reserve) return true;  // The reserve is for when memory is short.
  word floor = Process::sandbox_heap_floor();
  if (floor <= 0) return true;
  return free >= floor + rust_pool_knobs().keep_free;
}

// Gives back the pool's pages that are older than the age limit, or all of
// them when [all]; [counter] counts the pages of the second kind.
static void rust_pool_trim(bool all, std::atomic<uint32>* counter) {
  const RustPoolKnobs& knobs = rust_pool_knobs();
  if (knobs.pages == 0) return;
  Chunk* release[RUST_POOL_MAX];
  int released = 0;
  int aged = 0;
  int64 now = OS::get_monotonic_time();
  RUST_POOL_LOCK();
  int kept = 0;
  for (int i = 0; i < rust_pool_count; i++) {
    bool old = knobs.max_us > 0 && now - rust_pool_since[i] > knobs.max_us;
    if (all || old) {
      release[released++] = rust_pool_pages[i];
      if (!all) aged++;
    } else {
      rust_pool_pages[kept] = rust_pool_pages[i];
      rust_pool_since[kept] = rust_pool_since[i];
      kept++;
    }
  }
  rust_pool_count = kept;
  rust_pool_size.store(kept, std::memory_order_relaxed);
  RUST_POOL_UNLOCK();
  for (int i = 0; i < released; i++) ObjectMemory::free_chunk(release[i]);
  if (aged > 0) rust_pool_aged.fetch_add(aged, std::memory_order_relaxed);
  if (released - aged > 0 && counter != null) counter->fetch_add(released - aged, std::memory_order_relaxed);
}

// A page that a collection of a trusted heap took out of the heap's page
// list: kept in the pool, or given back to the system heap.
static void rust_pool_put(Chunk* chunk) {
  const RustPoolKnobs& knobs = rust_pool_knobs();
  bool kept = false;
  if (knobs.pages > 0 && rust_pool_memory_ok(Process::system_free_bytes())) {
    chunk->set_owner(null);
    int64 now = OS::get_monotonic_time();
    uint32 count = 0;
    RUST_POOL_LOCK();
    if (rust_pool_count < knobs.pages) {
      rust_pool_pages[rust_pool_count] = chunk;
      rust_pool_since[rust_pool_count] = now;
      rust_pool_count++;
      rust_pool_size.store(rust_pool_count, std::memory_order_relaxed);
      count = static_cast<uint32>(rust_pool_count);
      kept = true;
    }
    RUST_POOL_UNLOCK();
    if (kept) {
      rust_pool_kept.fetch_add(1, std::memory_order_relaxed);
      atomic_max(&rust_pool_max, count);
    }
  }
  if (!kept) {
    if (knobs.pages > 0) rust_pool_refused.fetch_add(1, std::memory_order_relaxed);
    ObjectMemory::free_chunk(chunk);
  }
}

// A page for a trusted heap's space [owner] from the pool (null if empty).
static Chunk* rust_pool_take(Space* owner) {
  if (rust_pool_knobs().pages == 0) return null;
  Chunk* chunk = null;
  RUST_POOL_LOCK();
  if (rust_pool_count > 0) chunk = rust_pool_pages[--rust_pool_count];
  rust_pool_size.store(rust_pool_count, std::memory_order_relaxed);
  RUST_POOL_UNLOCK();
  if (chunk == null) return null;
  chunk->set_owner(owner);
  rust_pool_taken.fetch_add(1, std::memory_order_relaxed);
  return chunk;
}

// The pool's housekeeping at a collection of a trusted heap: aged pages,
// and all of them when memory is low.
static void rust_pool_tick() {
  if (rust_pool_knobs().pages == 0 || rust_pool_size.load(std::memory_order_relaxed) == 0) return;
  bool low = !rust_pool_memory_ok(Process::system_free_bytes());
  rust_pool_trim(low, &rust_pool_low);
}

// Why a collection was asked for (diagnostics by class, [rust-gc-why]):
// copying_allocate_slow's reasons (the heap's limit for a page, the sandbox
// heap floor, the growth target of trusted heaps, the growth budget near the
// growth mark, no page or no tables to be had), then at the collection
// itself: a collection that tries hard (the second attempt of the
// GC-and-retry protocol, cross-process collections), the system refused an
// external allocation, the heap's limit is used up (an external allocation
// over it; ObjectHeap::max_external_allocation), anything else (explicit
// collections, idle collections).
// Recorded on hosts and in devices with the heartbeat (Kconfig
// TOIT_HEARTBEAT_S), which prints them.
#if !defined(TOIT_EMBEDDED) || (defined(CONFIG_TOIT_HEARTBEAT_S) && CONFIG_TOIT_HEARTBEAT_S > 0)
#define RUST_GC_WHY 1
#else
#define RUST_GC_WHY 0
#endif
enum RustGcWhy {
  WHY_NONE, WHY_LIMIT, WHY_FLOOR, WHY_GROWTH, WHY_SOFT, WHY_NOPAGE,
  WHY_HARD, WHY_OOM, WHY_EXT, WHY_OTHER, WHY_COUNT
};
// Per class: the reasons, the bytes allocated since the last collection
// (16-byte units), the external memory at the collection (16-byte units),
// the pages before the collection (1, 2, 3, 4, 5-8, 9 or more), the phases
// (build, call, apply; microseconds).
enum {
  WHYF_N = WHY_COUNT, WHYF_ALLOC16, WHYF_EXT16, WHYF_P1, WHYF_P2, WHYF_P3, WHYF_P4, WHYF_P5, WHYF_P9,
  WHYF_BUILD_US, WHYF_CALL_US, WHYF_APPLY_US, WHYF_FIELDS
};
static std::atomic<uint32> rust_gc_why[3][WHYF_FIELDS];

static void rust_gc_why_add(int kind, int field, uint32 value) {
  rust_gc_why[kind][field].fetch_add(value, std::memory_order_relaxed);
}

static void sandbox_rust_gc_print_why() {
  static const char* const names[3] = { "system", "trusted", "untrusted" };
  for (int i = 0; i < 3; i++) {
    auto get = [&](int field) { return static_cast<unsigned>(rust_gc_why[i][field].load(std::memory_order_relaxed)); };
    printf("[rust-gc-why] %s n=%u limit=%u floor=%u growth=%u soft=%u nopage=%u hard=%u oom=%u ext=%u other=%u"
           " alloc_kb=%u ext_kb=%u pages=%u,%u,%u,%u,%u,%u phases_ms=%u,%u,%u\n",
           names[i], get(WHYF_N), get(WHY_LIMIT), get(WHY_FLOOR), get(WHY_GROWTH), get(WHY_SOFT), get(WHY_NOPAGE),
           get(WHY_HARD), get(WHY_OOM), get(WHY_EXT), get(WHY_OTHER), get(WHYF_ALLOC16) / 64, get(WHYF_EXT16) / 64,
           get(WHYF_P1), get(WHYF_P2), get(WHYF_P3), get(WHYF_P4), get(WHYF_P5), get(WHYF_P9),
           get(WHYF_BUILD_US) / 1000, get(WHYF_CALL_US) / 1000, get(WHYF_APPLY_US) / 1000);
  }
  auto get = [](std::atomic<uint32>& cell) { return static_cast<unsigned>(cell.load(std::memory_order_relaxed)); };
  printf("[rust-gc-pool] pages=%d max=%u kept=%u taken=%u refused=%u aged=%u low=%u floor=%u hard=%u room_raised=%u room=%d rescued=%u\n",
         rust_pool_size.load(std::memory_order_relaxed), get(rust_pool_max), get(rust_pool_kept), get(rust_pool_taken), get(rust_pool_refused),
         get(rust_pool_aged), get(rust_pool_low), get(rust_pool_floor), get(rust_pool_hard), get(rust_room_raised),
         static_cast<int>(rust_gc_trusted_room()), get(rust_pool_rescued));
}

#if defined(TOIT_SANDBOX_RUST_GC_EXPERIMENT) && defined(TOIT_SANDBOX_RUST_GC_GEN)
static word rust_gen_young_limit();
#endif

word TwoSpaceHeap::rust_gc_adjust_limit(word pending, uword reserved, word max) {
  if (!rust_inplace_ || process() == null || process()->policy()->is_untrusted()) return pending;
#if defined(TOIT_SANDBOX_RUST_GC_EXPERIMENT) && defined(TOIT_SANDBOX_RUST_GC_GEN)
  // EXPERIMENTAL (TOIT_SANDBOX_GC_YOUNG_LIMIT, DEVICE-GEN.md stage 5): a
  // trusted heap with generations may hold its young space on top of the
  // doubled heap (the C++ collector's new space is outside the old space's
  // limit), so that a small heap's minor collections are not all full
  // collections at its limit.
  // =2: trusted containers only, not the system process (whose idle young
  // space then stays at its doubled heap).
  word young_limit = rust_gen_young_limit();
  if (young_limit == 2 && rust_gc_kind(process()) == PrimitivePolicy::SYSTEM) young_limit = 0;
  if (rust_gen_ && young_limit != 0 && rust_gen_active()) {
    word young = static_cast<word>(rust_gen_young_pages() * TOIT_PAGE_SIZE);
    word raised = pending > INTPTR_MAX - young ? INTPTR_MAX : pending + young;
    if (max > 0 && raised > max) raised = max;
    if (raised > pending) pending = raised;
  }
#endif
  word room = rust_gc_trusted_room_for(rust_gc_kind(process()));
  if (room <= 0 || reserved > static_cast<uword>(INTPTR_MAX / 2)) return pending;
  word wanted = static_cast<word>(reserved) + room;
  if (max > 0 && wanted > max) wanted = max;
  if (wanted <= pending) return pending;
  rust_room_raised.fetch_add(1, std::memory_order_relaxed);
  return wanted;
}

// Collections of every process at the floor (gc-rust-floor). A heap of the
// generational collector that can't grow at the sandbox heap floor fails its
// allocation twice in a row (new space after the scavenge, then old space,
// whose growth the floor refuses) and so reaches the second attempt of the
// GC-and-retry protocol: a collection of every process, trying hard, which
// compacts the trusted processes too (their garbage is memory the system
// heap lacks; a trusted heap is not limited by the floor and is otherwise
// collected only when it fills its own limit). The proved collector's heap
// collects once and fits the retry in its spare page, so it never gets
// there, and the trusted processes keep their garbage: with two sandboxed
// workers the system heap sits about 10 KB lower. With this, a page addition
// refused by the floor makes that collection one of every process, trying
// hard, at most once per interval (Kconfig TOIT_SANDBOX_RUST_GC_CROSS_MS,
// default 100; 0 off; host knob TOIT_SANDBOX_GC_CROSS_MS, default 100): two
// workers on a classic ESP32 then had the generational collector's free
// system memory, deaths and throughput (gc-rust-floor README). With Kconfig
// TOIT_SANDBOX_RUST_GC_CROSS_IDLE (host TOIT_SANDBOX_GC_CROSS_IDLE=1) only the
// processes that are idle or waiting to run are collected, trying hard: no
// running process is preempted (the floor-stall round saw collections of
// busy processes at the floor fragment the system heap).
// With the proved collector for every process (gc-all-policy), the
// cross-process collections at the floor have less to gain: the trusted
// heaps collect at their growth target and hold at most a few pages of
// garbage, and each such collection is a whole-heap one of every process.
// Two sandboxed workers on a classic ESP32 asked for one every 110 ms (the
// interval's limit), and the trusted controller's heap was collected 16.7 K
// times in 30 minutes for them (of 28 K). Kconfig
// TOIT_SANDBOX_RUST_GC_ALL_CROSS_MS (-1: TOIT_SANDBOX_RUST_GC_CROSS_MS; 0
// off), host knob TOIT_SANDBOX_GC_ALL_CROSS_MS with rust-inplace-all; both
// default 0 (off): with it off two workers made 5,681-5,857 calls/min instead
// of 5,125-5,334 (gc-all-policy).
static int rust_gc_all_cross_interval_ms() {
#ifdef TOIT_FREERTOS
#if defined(CONFIG_TOIT_SANDBOX_RUST_GC_ALL) && defined(CONFIG_TOIT_SANDBOX_RUST_GC_ALL_CROSS_MS)
  return CONFIG_TOIT_SANDBOX_RUST_GC_ALL_CROSS_MS;
#else
  return -1;
#endif
#else
  static int interval = -2;
  if (interval == -2) {
    const char* value = getenv("TOIT_SANDBOX_GC_ALL_CROSS_MS");
    bool all = sandbox_gc_mode() == SANDBOX_GC_RUST_INPLACE_ALL;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
    all = all || sandbox_gc_mode() == SANDBOX_GC_RUST_SWEEP_ALL;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
    all = all || sandbox_gc_mode() == SANDBOX_GC_RUST_EVACUATE_ALL;
#endif
    interval = all ? (value != null ? Utils::max<int>(atoi(value), -1) : 0) : -1;
  }
  return interval;
#endif
}

static int rust_gc_cross_interval_ms() {
  int all = rust_gc_all_cross_interval_ms();
  if (all >= 0) return all;
#ifdef TOIT_FREERTOS
#ifdef CONFIG_TOIT_SANDBOX_RUST_GC_CROSS_MS
  return CONFIG_TOIT_SANDBOX_RUST_GC_CROSS_MS;
#else
  return 0;
#endif
#else
  static int interval = -1;
  if (interval < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_CROSS_MS");
    interval = value != null ? Utils::max<int>(atoi(value), 0) : 100;
  }
  return interval;
#endif
}

bool sandbox_rust_gc_cross_idle_only() {
#ifdef TOIT_FREERTOS
#ifdef CONFIG_TOIT_SANDBOX_RUST_GC_CROSS_IDLE
  return true;
#else
  return false;
#endif
#else
  static int idle = -1;
  if (idle < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_CROSS_IDLE");
    idle = (value != null && value[0] == '1') ? 1 : 0;
  }
  return idle == 1;
#endif
}

static std::atomic<uint32> rust_gc_cross_last_ms{0};

static bool rust_gc_cross_due() {
  int interval = rust_gc_cross_interval_ms();
  if (interval <= 0) return false;
  uint32 now = static_cast<uint32>(OS::get_monotonic_time() / 1000);
  uint32 last = rust_gc_cross_last_ms.load(std::memory_order_relaxed);
  if (now - last < static_cast<uint32>(interval)) return false;
  return rust_gc_cross_last_ms.compare_exchange_strong(last, now, std::memory_order_relaxed);
}

// The tail of the last used page (gc-rust-floor). A collection that keeps
// the spare page leaves the allocation top at the spare page's start and the
// tail of the page before it closed (sandbox_gc_verdicts): before, that tail
// stayed unused until the next collection, so the room between two
// collections was one page. With this, once the spare page is too full for
// an object, the allocation reopens that tail (if the object fits) before it
// takes a new page or asks for a collection: the heap is the same, and its
// shape at the next collection is the one a page addition leaves (every page
// holds objects from its start up to a sentinel). On a heap of a few 4 KB
// pages at the floor, the tail is a third of the room. Kconfig
// TOIT_SANDBOX_RUST_GC_REUSE_TAIL (default off); host knob
// TOIT_SANDBOX_GC_REUSE_TAIL=1 turns it on. Off by default: on the device it
// did not reduce the collections (gc-rust-floor: about 100 K tails reopened
// per 30 minutes, 293-332 K collections against 271-306 K without).
static bool rust_gc_reuse_tail() {
#ifdef TOIT_FREERTOS
#ifdef CONFIG_TOIT_SANDBOX_RUST_GC_REUSE_TAIL
  return true;
#else
  return false;
#endif
#else
  static int reuse = -1;
  if (reuse < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_REUSE_TAIL");
    reuse = (value != null && value[0] == '1') ? 1 : 0;
  }
  return reuse == 1;
#endif
}

void SandboxRustCollector::collect() {
  t_start_ = OS::get_monotonic_time();
  ObjectHeap* roots = heap_->process_heap_;
  space_->flush();
  for (auto chunk : space_->chunk_list_) {
    USE(chunk);
    nf_++;
  }
  if (nf_ == 0) {
    // No page yet: nothing to collect; one page for the allocation window.
    // Without memory for it the heap stays empty and the allocation fails.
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
    return;
  }
  RootSlots counter;
  roots->iterate_roots(&counter);
  word nroots = counter.count;
  word ncb = 0;
  word nn = roots->rust_gc_node_count(&ncb);
  // The tables, all of words: pages (chunk, start, mark words, line words,
  // new top), roots (slot, value), nodes (six words; at least one node's
  // room, so the pointer is valid), the VM nodes' external memory.
  // They are the heap's (TwoSpaceHeap::rust_gc_tables_), kept from the last
  // collection and grown when a page was added, so normally nothing is
  // allocated here. If they must grow and can't, the collection is skipped
  // before anything is written: the heap is unchanged, and the allocation
  // that asked for the collection fails with OUT_OF_MEMORY (the GC-and-retry
  // protocol), as when a page can't be had.
  uword words = rust_gc_words(nf_, nroots, nn, ncb);
  int kind = rust_gc_kind(heap_->process());
  if (kind == PrimitivePolicy::SYSTEM) {
    rust_gc_system_need.store(static_cast<uint32>(words), std::memory_order_relaxed);
    rust_gc_system_pages.store(static_cast<uint32>(nf_), std::memory_order_relaxed);
    rust_gc_system_roots.store(static_cast<uint32>(nroots), std::memory_order_relaxed);
    rust_gc_system_nodes.store(static_cast<uint32>(nn), std::memory_order_relaxed);
  }
  if (rust_gc_table_drop(kind)) {
    free(heap_->rust_gc_tables_);
    heap_->rust_gc_tables_ = null;
    heap_->rust_gc_capacity_ = 0;
    if (kind == PrimitivePolicy::SYSTEM) rust_gc_system_capacity.store(0, std::memory_order_relaxed);
  }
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
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // An evacuation's target pages, after the tables for the heap's own pages
  // are had (so that nothing below can skip the collection with pages
  // added) and admitted as any page is.
  if (evacuate_) add_targets(nroots, nn, ncb);
#endif
#ifdef TOIT_GC_DEVICE_STATS
  toit_gc_tick(DEVICE_PH_TABLES);
#endif
  uword* next = heap_->rust_gc_tables_;
  auto take = [&](uword n) { uword* result = next; next += n; return result; };
  Chunk** chunks = reinterpret_cast<Chunk**>(take(nf_));
  uword* ftab = take(nf_);
  uword* mtab = take(nf_);
  uword* ltab = take(nf_);
  uword* tused = take(nf_);
  Object*** slots = reinterpret_cast<Object***>(take(nroots));
  uword* values = take(nroots);
  uword* nodes = take(6 * Utils::max<word>(nn, 1));
  uword* external = take(2 * (nn - ncb));
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  chunks_ = chunks;
  tused_ = tused;
#endif

  // E1, E3: the pages in address order (the collector checks the order:
  // space::check_ftab), each of TOIT_PAGE_SIZE bytes, with their GC
  // metadata: the mark words (one bit per heap word) and the line words (one
  // per 32 heap words) that GcMetadata keeps for every heap page.
  word count = 0;
  for (auto chunk : space_->chunk_list_) {
    if (chunk->size() != static_cast<uword>(TOIT_PAGE_SIZE)) FATAL("sandbox Rust GC: a page of %zu bytes", static_cast<size_t>(chunk->size()));
    word j = count++;
    while (j > 0 && chunks[j - 1]->start() > chunk->start()) {
      chunks[j] = chunks[j - 1];
      j--;
    }
    chunks[j] = chunk;
  }
  for (uword i = 0; i < nf_; i++) {
    uword start = chunks[i]->start();
    ftab[i] = start;
    mtab[i] = reinterpret_cast<uword>(GcMetadata::mark_bits_for(start));
    ltab[i] = reinterpret_cast<uword>(GcMetadata::cumulative_mark_bits_for(start));
    tused[i] = 0;
  }
  // E2: the root slots and their values.
  RootSlots recorder;
  recorder.slots = slots;
  roots->iterate_roots(&recorder);
  ASSERT(recorder.count == nroots);
  for (word i = 0; i < nroots; i++) values[i] = reinterpret_cast<uword>(*slots[i]);
  // E4: the finalizer nodes.
  roots->rust_gc_fill_nodes(nodes, external);

  word height = program_->global_max_stack_height();
  uword smin = height >= 0
      ? static_cast<uword>(2 * height + RESERVED_STACK_FOR_CALLS + Stack::V2_FRAME_WORDS + Stack::V2_STACK_RESERVE)
      : ~static_cast<uword>(0);
  uword pw = TOIT_PAGE_SIZE / WORD_SIZE;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  if (sweep_) {
    // The sweeping collection (SWEEP.md; the assumption
    // sandbox_gc_sweep_verdicts, S1-S6, in force): the same tables, no stack shrinking (smin is
    // the entry's own), every page's new top in tused.
    USE(smin);
#ifdef TOIT_GC_DEVICE_STATS
    toit_gc_tick(DEVICE_PH_CALL);
#endif
    t_call_ = OS::get_monotonic_time();
    uword result;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
    if (evacuate_) {
      // The evacuating collection (EVACUATE.md; the in-force extension of
      // sandbox_gc_sweep_verdicts, EVACUATE.md section 9): the sweep's
      // tables, a budget of a quarter of the table's words (the pages added
      // above included), pages up to 90 % live (test knob
      // TOIT_SANDBOX_GC_EVAC_MAXOCC, per cent).
      budget_words_ = nf_ * pw / 4;
      result = toit_gc_collect_evacuate(reinterpret_cast<uword*>(ftab[0]), ftab, nf_, pw,
                                        program_->class_bits.data(), program_->class_bits.length(),
                                        Stack::v2_array_word(), reinterpret_cast<uword>(program_->null_object()),
                                        Smi::value(program_->map_class_id()), Smi::value(program_->list_class_id()),
                                        Smi::value(program_->tombstone_class_id()), Smi::value(program_->large_array_class_id()),
                                        mtab, reinterpret_cast<uint32*>(mtab[0]), ltab, reinterpret_cast<uword*>(ltab[0]),
                                        values, nroots, nodes, ncb, nn, tused, budget_words_, rust_evac_maxocc());
      t_return_ = OS::get_monotonic_time();
#ifdef TOIT_GC_DEVICE_STATS
      toit_gc_tick(DEVICE_PH_APPLY);
#endif
      if (result == 0) FATAL("sandbox Rust GC: the page table was refused (evacuation)");
      // The words moved: the tops of the target pages (proved: exactly the
      // pages whose first line word is TG_MARK, each dense with copies up to
      // its top), read before anything reuses the line words. A top >= pw
      // stops the VM in apply_sweep (before any sum could matter).
      ltab_ = ltab;
      for (uword i = 0; i < nf_; i++) {
        if (*reinterpret_cast<uword*>(ltab[i]) == RUST_GC_TG_MARK && tused[i] < pw) words_moved_ += tused[i];
      }
    } else
#endif
    {
      result = toit_gc_collect_sweep(reinterpret_cast<uword*>(ftab[0]), ftab, nf_, pw,
                                     program_->class_bits.data(), program_->class_bits.length(),
                                     Stack::v2_array_word(), reinterpret_cast<uword>(program_->null_object()),
                                     Smi::value(program_->map_class_id()), Smi::value(program_->list_class_id()),
                                     Smi::value(program_->tombstone_class_id()), Smi::value(program_->large_array_class_id()),
                                     mtab, reinterpret_cast<uint32*>(mtab[0]), ltab, reinterpret_cast<uword*>(ltab[0]),
                                     values, nroots, nodes, ncb, nn, tused);
      t_return_ = OS::get_monotonic_time();
#ifdef TOIT_GC_DEVICE_STATS
      toit_gc_tick(DEVICE_PH_APPLY);
#endif
    }
    if (result == 0) FATAL("sandbox Rust GC: the page table was refused (sweep)");
    uword live_words = result - 1;
    // S1: the roots written back (unchanged values after a sweep; after an
    // evacuation the survivors' new addresses); S2: the verdicts acted on as
    // after a compaction (an evacuation's KEEP and QUEUE write back key and
    // lambda words that may be new addresses).
    for (word i = 0; i < nroots; i++) *slots[i] = reinterpret_cast<Object*>(values[i]);
    roots->rust_gc_apply_verdicts(nodes, external);
    apply_sweep(roots, chunks, tused, pw, live_words);
    t_end_ = OS::get_monotonic_time();
    return;
  }
#endif
#ifdef TOIT_GC_DEVICE_STATS
  toit_gc_tick(DEVICE_PH_CALL);
#endif
  t_call_ = OS::get_monotonic_time();
  tn_ = toit_gc_collect_inplace(reinterpret_cast<uword*>(ftab[0]), ftab, nf_, pw,
                                program_->class_bits.data(), program_->class_bits.length(),
                                Stack::v2_array_word(), reinterpret_cast<uword>(program_->null_object()), smin,
                                Smi::value(program_->map_class_id()), Smi::value(program_->list_class_id()),
                                Smi::value(program_->tombstone_class_id()), Smi::value(program_->large_array_class_id()),
                                mtab, reinterpret_cast<uint32*>(mtab[0]), ltab, reinterpret_cast<uword*>(ltab[0]),
                                values, nroots, nodes, ncb, nn, tused);
  t_return_ = OS::get_monotonic_time();
#ifdef TOIT_GC_DEVICE_STATS
  toit_gc_tick(DEVICE_PH_APPLY);
#endif
  if (tn_ == 0 || tn_ > nf_) FATAL("sandbox Rust GC: the page table was refused (%zu)", static_cast<size_t>(tn_));

  // The results: the roots written back into their slots, the verdicts
  // acted on (TRUSTED.md section 10, "after the call").
  for (word i = 0; i < nroots; i++) *slots[i] = reinterpret_cast<Object*>(values[i]);
  roots->rust_gc_apply_verdicts(nodes, external);
  uword closed = 0;
  for (uword i = 0; i < tn_; i++) {
    if (tused[i] >= pw) FATAL("sandbox Rust GC: page %zu used to its last word", static_cast<size_t>(i));
    uword top = chunks[i]->start() + (tused[i] << WORD_SHIFT);
    write_sentinel_at(top);
    live_bytes_ += tused[i] << WORD_SHIFT;
    if (i + 1 < tn_) closed += tused[i] << WORD_SHIFT;
  }
#ifndef TOIT_EMBEDDED
  verify_and_poison(chunks, tused);
#endif
  // The page list: the first tn pages in address order and, if the
  // collection freed pages, the first of them kept empty (the spare page),
  // the others freed. With the spare page the allocation goes on in a whole
  // free page, as the generational collector's after a scavenge (its new
  // space is a fresh page): an object of up to a page (a stack that grows)
  // then fits without the heap growing, which the sandbox heap floor may
  // refuse; the rest of the last used page stays free until the next
  // collection. The spare page stays in the heap's size (the floor counts
  // it). Every page's mark bits are cleared (the next owner of a freed page
  // finds them clear; ObjectMemory::allocate_chunk clears them too).
#ifdef TOIT_GC_DEVICE_STATS
  toit_gc_tick(DEVICE_PH_PAGES);
#endif
  bool spare = tn_ < nf_ && keep_spare_page(roots, tused[tn_ - 1]);
  while (space_->chunk_list_.remove_first() != null) {}
  for (uword i = 0; i < nf_; i++) {
    GcMetadata::clear_mark_bits_for_chunk(chunks[i]);
    if (i < tn_ || (spare && i == tn_)) {
      space_->chunk_list_.append(chunks[i]);
    } else {
      // A trusted heap's freed page may go to the page pool instead of the
      // system heap (rust_pool_put): either way it leaves the heap.
      if (retain_) {
        rust_pool_put(chunks[i]);
      } else {
        ObjectMemory::free_chunk(chunks[i]);
      }
    }
  }
  if (spare) {
    closed += tused[tn_ - 1] << WORD_SHIFT;
    space_->top_ = chunks[tn_]->start();
    space_->limit_ = chunks[tn_]->end();
    write_sentinel_at(space_->top_);
    rust_gc_spare_kept.fetch_add(1, std::memory_order_relaxed);
    kept_spare_ = true;
    tail_chunk_ = chunks[tn_ - 1];
    tail_top_ = chunks[tn_ - 1]->start() + (tused[tn_ - 1] << WORD_SHIFT);
  } else {
    if (tn_ < nf_) rust_gc_spare_refused.fetch_add(1, std::memory_order_relaxed);
    space_->top_ = chunks[tn_ - 1]->start() + (tused[tn_ - 1] << WORD_SHIFT);
    space_->limit_ = chunks[tn_ - 1]->end();
  }
  heap_->copying_closed_used_ = closed;
  t_end_ = OS::get_monotonic_time();
}

#ifndef TOIT_EMBEDDED
// TOIT_SANDBOX_GC_VERIFY=1: after the collection, every reference the
// runtime holds into the heap's pages (roots, finalizer nodes, the fields of
// every object in the kept pages) must be the start of an object below the
// top of a kept page; then the rest of each kept page and every freed page
// get the poison word. The object starts are recorded in the mark bits,
// which the caller clears afterwards.
class RustGcChecker : public RootCallback {
 public:
  RustGcChecker(Chunk** chunks, uword* tused, uword nf, uword tn)
      : chunks_(chunks), tused_(tused), nf_(nf), tn_(tn) {}
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) {
      Object* value = roots[i];
      if (!is_heap_object(value)) continue;
      uword address = reinterpret_cast<uword>(value) - Object::HEAP_TAG;
      word low = 0;
      word high = nf_;
      while (low < high) {
        word mid = (low + high) >> 1;
        if (address < chunks_[mid]->start()) {
          high = mid;
        } else if (address >= chunks_[mid]->end()) {
          low = mid + 1;
        } else {
          bool ok = static_cast<uword>(mid) < tn_ &&
                    address < chunks_[mid]->start() + (tused_[mid] << WORD_SHIFT) &&
                    (*GcMetadata::mark_bits_for(address) & (1u << ((address >> WORD_SHIFT) & 31))) != 0;
          if (!ok) FATAL("sandbox Rust GC: slot %p holds %p, not an object of the heap", roots + i, value);
          break;
        }
      }
    }
  }

 private:
  Chunk** chunks_;
  uword* tused_;
  uword nf_;
  uword tn_;
};

void SandboxRustCollector::verify_and_poison(Chunk** chunks, uword* tused) {
  if (!gc_verify_enabled()) return;
  for (uword i = 0; i < nf_; i++) GcMetadata::clear_mark_bits_for_chunk(chunks[i]);
  for (uword i = 0; i < tn_; i++) {
    uword top = chunks[i]->start() + (tused[i] << WORD_SHIFT);
    for (uword current = chunks[i]->start(); current < top; ) {
      *GcMetadata::mark_bits_for(current) |= 1u << ((current >> WORD_SHIFT) & 31);
      current += HeapObject::from_address(current)->size(program_);
    }
  }
  RustGcChecker checker(chunks, tused, nf_, tn_);
  heap_->process_heap_->iterate_roots(&checker);
  heap_->process_heap_->iterate_finalization_roots(&checker);
  for (uword i = 0; i < tn_; i++) {
    uword top = chunks[i]->start() + (tused[i] << WORD_SHIFT);
    for (uword current = chunks[i]->start(); current < top; ) {
      HeapObject* object = HeapObject::from_address(current);
      object->roots_do(program_, &checker);
      current += object->size(program_);
    }
  }
  for (uword i = 0; i < nf_; i++) {
    uword from = i < tn_ ? chunks[i]->start() + (tused[i] << WORD_SHIFT) + WORD_SIZE : chunks[i]->start();
    for (uword p = from; p < chunks[i]->end(); p += WORD_SIZE) {
      *reinterpret_cast<uword*>(p) = static_cast<uword>(0xb1b1b1b1b1b1b1b1ULL);
    }
  }
}
#endif  // TOIT_EMBEDDED

#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
// --- The sweeping full collection (CMake TOIT_SANDBOX_RUST_GC_SWEEP) ---------
//
// Hosts only, TOIT_SANDBOX_GC=rust-sweep or rust-sweep-all; verified/gc/
// SWEEP.md. The collection is collect_sweep (verified/gc/src/entry.rs): the
// in-place trace, then every page swept in place: its marked objects stay
// where they are, the words between them become one-word fillers, the word
// after the last one the zero sentinel, the page's new top. Its statement is
// sweepst::sw_done; what this glue does with the results is the
// assumption sandbox_gc_sweep_verdicts, S1-S6 (SWEEP.md section
// 6), in force since 2026-12-19. The fillers stay unused until a compaction: allocation
// goes on above the tops only, in the spare page, a new page, or (without a
// freed page) at the top of the last kept page.
//
// Accounting after a sweep: Space::size is the kept pages and the spare page,
// as after a compaction (the heap quota and the sandbox heap floor count
// pages: ObjectHeap::reserved_heap_bytes), so the fillers count against the
// quota; the policy (TwoSpaceHeap::rust_sweep_decide) compacts at the quota,
// at the floor, after a failed page and on try-hard before an allocation is
// refused. The used bytes (TwoSpaceHeap::new_space_used) are the live bytes
// plus what was allocated since: copying_closed_used_ keeps its meaning (the
// bytes below the tops of the pages closed for allocation) and
// copying_waste_, the fillers' bytes, is subtracted.

#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
// --- The evacuating full collection (CMake TOIT_SANDBOX_RUST_GC_EVACUATE) ----
//
// Hosts only, TOIT_SANDBOX_GC=rust-evacuate or rust-evacuate-all; verified/
// gc/EVACUATE.md. The collection is collect_evacuate (verified/gc/src/
// entry.rs): the sweep, then the objects of the sparsest pages copied into
// pages without a live object (the targets), each old header holding the
// copy's address, every reference translated, the evacuated pages' tops 0.
// Its statement is evst::ev_done; the result has the sweep's shape, so
// apply_sweep does what follows the call (EVACUATE.md section 9, in force).
//
// The targets: the collector takes the pages whose top is 0 after the sweep;
// a heap's garbage is rarely a whole page (EVACUATE.md 3.2), so the glue
// adds empty pages before the call, at most `want` of them: while no
// evacuation of this heap since its last compaction has moved a word, a
// quarter of its pages (rounded up); else 1.25 times the words the last one
// that moved any moved, in pages, plus 2; never more than a quarter of its
// pages plus 2 (so `want` is bounded by the heap as it is, not by its
// history; a compaction forgets the words moved: TwoSpaceHeap::collect).
// A trusted heap takes them from the page pool first (as its growth does,
// TwoSpaceHeap::copying_allocate_slow), then from the system heap.
// Each is admitted as a page the heap takes right after a collection
// is: only while TwoSpaceHeap::rust_evac_room (its quota and, when a sandbox
// heap floor is configured, the room above the growth mark with a margin,
// for every process) leaves a page,
// and only with the tables for it; a page that can't be had is no error
// (fewer targets: the collector evacuates less or nothing). The pages are
// on the heap's page list (Space::size, the quota) from their addition
// until apply_sweep, which frees the pages of top 0 (the evacuated ones and
// the unused targets) except the spare page: an unused target page is
// normally kept as the spare page, so the heap can end the collection with
// one page more than before (EVACUATE.md 9.8 (S5); within the quota: each
// added page was admitted against it). The collector needs nothing of
// their contents (EVACUATE.md 8.1 (4)): a sentinel at their start keeps the
// page list well formed in the meantime.
// The admission of a page is that of a page the heap takes right after a
// collection: the heap quota (ObjectHeap::max_heap_size against the heap's
// pages and external memory, ObjectHeap::reserved_heap_bytes: the limit a
// collection installs for the rest of its primitive, ObjectHeap::gc) and,
// when a floor is configured, the system's free bytes above the growth mark
// (Process::sandbox_heap_room; for a trusted process the same room, computed
// here) less a margin of the start bytes
// (Process::sandbox_start_bytes): an evacuation never takes the system
// below the growth mark plus the start bytes, so it never turns an allowed
// sandbox start into a refused one, and other sandboxes keep at least the
// start bytes above the growth mark for their growth while it holds its
// pages (EVACUATE.md 9.8, the policy). The heuristic limit that asks for a
// collection (twice the heap after the last one) is a trigger, not a bound:
// a collection asked for by it is typically where an evacuation is due.
// Without a quota and a floor the room is unlimited (`want` bounds the
// pages).
word TwoSpaceHeap::rust_evac_room() {
  ObjectHeap* heap = process_heap_;
  word room = INTPTR_MAX;
  if (heap->has_max_heap_size()) {
    // ObjectHeap::reserved_heap_bytes, saturating as it does.
    uword external = heap->external_memory();
    uword total = external > UINTPTR_MAX - size() ? UINTPTR_MAX : size() + external;
    uword max = static_cast<uword>(heap->max_heap_size());
    room = total >= max ? 0 : static_cast<word>(max - total);
  }
  Process* owner = process();
  if (owner != null) {
    word floor_room = owner->sandbox_heap_room();
    if (floor_room < 0 && Process::sandbox_heap_floor() > 0) {
      // A trusted process (sandbox_heap_room is the sandboxed processes'
      // room): with a floor configured its evacuation keeps the same
      // margin, so that its target pages never take the system below the
      // growth mark plus the start bytes, which the other processes need
      // (EVACUATE.md 9.8, (E0); in force).
      const word mark = Process::sandbox_heap_floor() + Process::sandbox_growth_headroom();
      const word free = Process::system_free_bytes();
      floor_room = free > mark ? free - mark : 0;
    }
    if (floor_room >= 0) {
      // The margin: the start bytes stay free above the growth mark.
      word margin = Process::sandbox_start_bytes();
      floor_room = floor_room > margin ? floor_room - margin : 0;
      if (floor_room < room) room = floor_room;
    }
  }
  return room;
}

void SandboxRustCollector::add_targets(word nroots, word nn, word ncb) {
  uword cap = TOIT_PAGE_SIZE / WORD_SIZE - 1;
  uword last = heap_->rust_evac_last_words_;
  uword quarter = (nf_ + 3) / 4;
  uword want = last == 0 ? quarter : (last + last / 4 + cap - 1) / cap + 2;
  want = Utils::min(want, quarter + 2);
  // A trusted heap's pages come from the page pool first (as in
  // TwoSpaceHeap::copying_allocate_slow; not in the pool's reserve mode).
  Process* owner = heap_->process();
  bool pool_heap = owner != null && !owner->policy()->is_untrusted() && !rust_pool_knobs().reserve;
  word room = heap_->rust_evac_room();
  uword admissible = room < TOIT_PAGE_SIZE ? 0 : static_cast<uword>(room) / TOIT_PAGE_SIZE;
  uword k = Utils::min(want, admissible);
  if (k == 0) return;
  // The tables for the pages to come (the tables for the heap's own pages
  // are had: if these can't be, they stay and no target is added).
  if (!heap_->rust_gc_reserve(rust_gc_words(nf_ + k, nroots, nn, ncb))) return;
  for (uword i = 0; i < k; i++) {
    // Each page on its own (the floor's room shrinks as the system heap
    // gives pages).
    if (heap_->rust_evac_room() < TOIT_PAGE_SIZE) break;
    Chunk* chunk = null;
    if (pool_heap && rust_pool_size.load(std::memory_order_relaxed) > 0) chunk = rust_pool_take(space_);
    if (chunk == null) chunk = ObjectMemory::allocate_chunk(space_, TOIT_PAGE_SIZE);
    if (chunk == null) break;
    write_sentinel_at(chunk->start());
    space_->chunk_list_.append(chunk);
    nf_++;
    targets_added_++;
  }
#ifndef TOIT_EMBEDDED
  // TOIT_SANDBOX_GC_VERIFY=1: the heap with its target pages is within its
  // quota.
  if (gc_verify_enabled() && targets_added_ > 0 && heap_->process_heap_->has_max_heap_size() &&
      heap_->size() + heap_->process_heap_->external_memory() > static_cast<uword>(heap_->process_heap_->max_heap_size())) {
    FATAL("sandbox Rust GC: %zu target pages beyond the heap quota", static_cast<size_t>(targets_added_));
  }
#endif
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
  if (heap_->stats_ != null) heap_->stats_->note_pages(heap_->size() / TOIT_PAGE_SIZE);
#endif
}
#endif

void SandboxRustCollector::apply_sweep(ObjectHeap* roots, Chunk** chunks, uword* tused, uword pw, uword live_words) {
  // S3: the sentinel at each kept page's top (below its last word).
  uword kept = 0;
  uword top_words = 0;
  uword last = nf_;        // The last page with a non-zero top, in table order.
  uword first_free = nf_;  // The first page with top 0.
  for (uword i = 0; i < nf_; i++) {
    if (tused[i] >= pw) FATAL("sandbox Rust GC: page %zu used to its last word (sweep)", static_cast<size_t>(i));
    if (tused[i] != 0) {
      write_sentinel_at(chunks[i]->start() + (tused[i] << WORD_SHIFT));
      kept++;
      top_words += tused[i];
      last = i;
    } else if (first_free == nf_) {
      first_free = i;
    }
  }
  // S5: the live words are at most the sum of the tops (proved:
  // collect_sw's postcondition; checked here, before they are turned into
  // bytes, so that no shift drops a bit of a value the contract excludes).
  if (live_words > top_words) FATAL("sandbox Rust GC: %zu live words above the tops' %zu", static_cast<size_t>(live_words), static_cast<size_t>(top_words));
  live_bytes_ = live_words << WORD_SHIFT;
  waste_bytes_ = (top_words - live_words) << WORD_SHIFT;
  kept_pages_ = kept;
#ifndef TOIT_EMBEDDED
  verify_sweep(chunks, tused);
#endif
  // S3, S4: the page list. The pages with a non-zero top in table order;
  // then, if a page has top 0, the first of them as the allocation page:
  // always when no page has a live object (the heap keeps a page), else if
  // keep_spare_page says so (the spare page). The other pages with top 0 are
  // freed (a trusted heap's to its page pool). Without a page of top 0 kept,
  // the allocation goes on at the top of the last kept page. S6: every page's
  // mark bits are cleared.
  bool empty = kept == 0;
#ifdef TOIT_GC_DEVICE_STATS
  toit_gc_tick(DEVICE_PH_PAGES);
#endif
  bool spare = first_free < nf_ && (empty || keep_spare_page(roots, tused[last]));
  while (space_->chunk_list_.remove_first() != null) {}
  for (uword i = 0; i < nf_; i++) {
    GcMetadata::clear_mark_bits_for_chunk(chunks[i]);
    if (tused[i] != 0) {
      space_->chunk_list_.append(chunks[i]);
    } else if (!(spare && i == first_free)) {
      if (retain_) {
        rust_pool_put(chunks[i]);
      } else {
        ObjectMemory::free_chunk(chunks[i]);
      }
    }
  }
  uword closed = top_words << WORD_SHIFT;
  if (spare) {
    Chunk* page = chunks[first_free];
    space_->chunk_list_.append(page);
    space_->top_ = page->start();
    space_->limit_ = page->end();
    write_sentinel_at(space_->top_);
    if (!empty) {
      rust_gc_spare_kept.fetch_add(1, std::memory_order_relaxed);
      kept_spare_ = true;
      tail_chunk_ = chunks[last];
      tail_top_ = chunks[last]->start() + (tused[last] << WORD_SHIFT);
    }
  } else {
    if (first_free < nf_) rust_gc_spare_refused.fetch_add(1, std::memory_order_relaxed);
    closed -= tused[last] << WORD_SHIFT;
    space_->top_ = chunks[last]->start() + (tused[last] << WORD_SHIFT);
    space_->limit_ = chunks[last]->end();
  }
  tn_ = kept + (spare ? 1 : 0);
  heap_->copying_closed_used_ = closed;
  heap_->copying_waste_ = waste_bytes_;
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // With generations (the combined modes; GENSWEEP.md): the kept pages are
  // the next old pages, in the page list's order (the pages with a non-zero
  // top in table order) with their new tops, then the spare page:
  // TwoSpaceHeap::rust_gen_after_full takes them from the front of the
  // tables (gen_kept()). The rest of the tables is not read again.
  if (heap_->rust_gen_) {
    Chunk* spare_page = spare ? chunks[first_free] : null;
    uword j = 0;
    for (uword i = 0; i < nf_; i++) {
      if (tused[i] == 0) continue;
      chunks[j] = chunks[i];
      tused[j] = tused[i];
      j++;
    }
    if (j != kept) FATAL("sandbox Rust GC: %zu kept pages, %zu counted (sweep)", static_cast<size_t>(kept), static_cast<size_t>(j));
    if (spare) {
      chunks[j] = spare_page;
      tused[j] = 0;
    }
  }
#endif
}

#ifndef TOIT_EMBEDDED
// TOIT_SANDBOX_GC_VERIFY=1 after a sweep: every kept page is walked object by
// object, fillers included, from its start to exactly its top (the sentinel
// there); the fillers are exactly the one-word filler and their bytes are
// the waste, the objects' bytes the live bytes the collector returned; every
// reference the runtime holds into the pages (roots, finalizer roots, the
// fields of every object below a top) is the start of an object (not a
// filler) below the top of a kept page (RustGcChecker); a reachability walk
// from the roots and the finalizer roots reaches only such objects and
// reaches every kept object (a sweep keeps exactly the marked objects). Then
// the rest of each kept page after its sentinel and every page with top 0
// get the poison word.
// After an evacuation (TOIT_SANDBOX_RUST_GC_EVACUATE) the same checks apply
// to the result, which has the sweep's shape: the copies are kept objects
// on the target pages, and since a page of top 0 has no address below its
// top, a reference into an evacuated page (or any page of top 0) fails the
// reference check. In addition: the pages marked as targets have a non-zero
// top and no filler, their tops add up to the words moved, at most the
// budget, and the pages marked as evacuated have top 0.
// (malloc, not std containers: the VM has no throwing operator new.)
class SweepReach : public RootCallback {
 public:
  SweepReach(Chunk** chunks, uword nf) : chunks_(chunks), nf_(nf) {
    uword words = nf * (TOIT_PAGE_SIZE / WORD_SIZE);
    seen_bits_ = static_cast<uint32*>(calloc((words + 31) / 32, sizeof(uint32)));
    if (seen_bits_ == null) FATAL("sandbox Rust GC: no memory for the verify mode's reachability walk");
  }
  ~SweepReach() {
    free(seen_bits_);
    free(stack_);
  }
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) push(roots[i]);
  }
  void push(Object* value) {
    if (!is_heap_object(value)) return;
    uword address = reinterpret_cast<uword>(value) - Object::HEAP_TAG;
    word page = find(address);
    if (page < 0) return;  // Not in the pages (the program heap).
    uword bit = page * (TOIT_PAGE_SIZE / WORD_SIZE) + ((address - chunks_[page]->start()) >> WORD_SHIFT);
    if ((seen_bits_[bit / 32] & (1u << (bit % 32))) != 0) return;
    seen_bits_[bit / 32] |= 1u << (bit % 32);
    seen_++;
    if (depth_ == capacity_) {
      capacity_ = capacity_ == 0 ? 1024 : 2 * capacity_;
      stack_ = static_cast<uword*>(realloc(stack_, capacity_ * sizeof(uword)));
      if (stack_ == null) FATAL("sandbox Rust GC: no memory for the verify mode's reachability walk");
    }
    stack_[depth_++] = address;
  }
  bool empty() const { return depth_ == 0; }
  uword pop() { return stack_[--depth_]; }
  uword seen() const { return seen_; }
  word find(uword address) const {
    word low = 0;
    word high = nf_;
    while (low < high) {
      word mid = (low + high) >> 1;
      if (address < chunks_[mid]->start()) {
        high = mid;
      } else if (address >= chunks_[mid]->end()) {
        low = mid + 1;
      } else {
        return mid;
      }
    }
    return -1;
  }

 private:
  Chunk** chunks_;
  uword nf_;
  uint32* seen_bits_ = null;
  uword seen_ = 0;
  uword* stack_ = null;
  uword depth_ = 0;
  uword capacity_ = 0;
};

void SandboxRustCollector::verify_sweep(Chunk** chunks, uword* tused) {
  if (!gc_verify_enabled()) return;
  uword filler = reinterpret_cast<uword>(FreeListRegion::single_free_word_header());
  for (uword i = 0; i < nf_; i++) GcMetadata::clear_mark_bits_for_chunk(chunks[i]);
  uword filler_bytes = 0;
  uword object_bytes = 0;
  uword objects = 0;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // After an evacuation: the pages marked as targets are dense (no filler)
  // with a non-zero top, their tops add up to the words moved, at most the
  // budget; the pages marked as evacuated have top 0 (so the checks below
  // find no reference into them).
  uword target_words = 0;
  if (ltab_ != null) {
    for (uword i = 0; i < nf_; i++) {
      uword kind = *reinterpret_cast<uword*>(ltab_[i]);
      if (kind == RUST_GC_TG_MARK) {
        if (tused[i] == 0) FATAL("sandbox Rust GC: target page %zu with top 0 (evacuation)", static_cast<size_t>(i));
        target_words += tused[i];
      } else if (kind == RUST_GC_EV_MARK && tused[i] != 0) {
        FATAL("sandbox Rust GC: evacuated page %zu with top %zu (evacuation)", static_cast<size_t>(i), static_cast<size_t>(tused[i]));
      }
    }
    if (target_words != words_moved_ || words_moved_ > budget_words_) {
      FATAL("sandbox Rust GC: targets' tops %zu, words moved %zu, budget %zu (evacuation)",
            static_cast<size_t>(target_words), static_cast<size_t>(words_moved_), static_cast<size_t>(budget_words_));
    }
  }
#endif
  for (uword i = 0; i < nf_; i++) {
    if (tused[i] == 0) continue;
    uword top = chunks[i]->start() + (tused[i] << WORD_SHIFT);
    uword current = chunks[i]->start();
    bool target = false;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
    target = ltab_ != null && *reinterpret_cast<uword*>(ltab_[i]) == RUST_GC_TG_MARK;
#endif
    while (current < top) {
      if (*reinterpret_cast<uword*>(current) == filler) {
        if (target) FATAL("sandbox Rust GC: a filler at %p on a target page (evacuation)", reinterpret_cast<void*>(current));
        filler_bytes += WORD_SIZE;
        current += WORD_SIZE;
        continue;
      }
      HeapObject* object = HeapObject::from_address(current);
      if (is_free_list_region(object)) FATAL("sandbox Rust GC: a free-list region at %p below a top (sweep)", reinterpret_cast<void*>(current));
      uword size = object->size(program_);
      if (size == 0 || size > top - current) FATAL("sandbox Rust GC: the object at %p crosses its page's top (sweep)", reinterpret_cast<void*>(current));
      *GcMetadata::mark_bits_for(current) |= 1u << ((current >> WORD_SHIFT) & 31);
      object_bytes += size;
      objects++;
      current += size;
    }
    if (*reinterpret_cast<uword*>(top) != 0) FATAL("sandbox Rust GC: no sentinel at page %zu's top (sweep)", static_cast<size_t>(i));
  }
  if (filler_bytes != waste_bytes_ || object_bytes != live_bytes_) {
    FATAL("sandbox Rust GC: fillers %zu / waste %zu, objects %zu / live %zu bytes (sweep)",
          static_cast<size_t>(filler_bytes), static_cast<size_t>(waste_bytes_),
          static_cast<size_t>(object_bytes), static_cast<size_t>(live_bytes_));
  }
  // References: RustGcChecker with every page in the table (a page with top
  // 0 has no address below its top).
  RustGcChecker checker(chunks, tused, nf_, nf_);
  heap_->process_heap_->iterate_roots(&checker);
  heap_->process_heap_->iterate_finalization_roots(&checker);
  for (uword i = 0; i < nf_; i++) {
    uword top = chunks[i]->start() + (tused[i] << WORD_SHIFT);
    for (uword current = chunks[i]->start(); current < top; ) {
      if (*reinterpret_cast<uword*>(current) == filler) {
        current += WORD_SIZE;
        continue;
      }
      HeapObject* object = HeapObject::from_address(current);
      object->roots_do(program_, &checker);
      current += object->size(program_);
    }
  }
  // Reachability.
  class Pusher : public RootCallback {
   public:
    explicit Pusher(SweepReach* reach) : reach_(reach) {}
    void do_roots(Object** roots, word length) override { reach_->do_roots(roots, length); }
   private:
    SweepReach* reach_;
  };
  SweepReach reach(chunks, nf_);
  heap_->process_heap_->iterate_roots(&reach);
  heap_->process_heap_->iterate_finalization_roots(&reach);
  Pusher pusher(&reach);
  while (!reach.empty()) {
    uword address = reach.pop();
    if ((*GcMetadata::mark_bits_for(address) & (1u << ((address >> WORD_SHIFT) & 31))) == 0) {
      FATAL("sandbox Rust GC: %p reached but not a kept object (sweep)", reinterpret_cast<void*>(address));
    }
    HeapObject::from_address(address)->roots_do(program_, &pusher);
  }
  if (reach.seen() != objects) {
    FATAL("sandbox Rust GC: %zu kept objects, %zu reachable (sweep)", static_cast<size_t>(objects), static_cast<size_t>(reach.seen()));
  }
  for (uword i = 0; i < nf_; i++) {
    uword from = tused[i] != 0 ? chunks[i]->start() + (tused[i] << WORD_SHIFT) + WORD_SIZE : chunks[i]->start();
    for (uword p = from; p < chunks[i]->end(); p += WORD_SIZE) {
      *reinterpret_cast<uword*>(p) = static_cast<uword>(0xb1b1b1b1b1b1b1b1ULL);
    }
  }
}
#endif  // TOIT_EMBEDDED

// The policy (SWEEP.md section 2.3): a full collection sweeps unless
//   - it tries hard (the second attempt of the GC-and-retry protocol, the
//     cross-process collections): a sweep frees whole pages only. This rule
//     is what makes a heap's refusals those of compaction alone: every
//     refusal of an allocation, an external allocation, a stack growth or a
//     received message comes after the retry loop's try-hard attempt,
//     which compacts this heap (SWEEP.md section 6, the policy);
//   - the heap is collected on behalf of another process (its process is
//     suspended: a target of a cross-process, idle-process or floor
//     collection), so every heap such a collection reaches is compacted;
//   - the heap is at a bound a compaction may get it below: the page that
//     asked for the collection was refused at the sandbox heap floor or by
//     the system heap, the system refused an external allocation, the
//     system heap is below the growth mark (the floor plus the growth
//     headroom), or a page more would exceed the heap's quota
//     (ObjectHeap::max_heap_size; the fillers count against it, Space::size
//     being pages). For a TRUSTED heap the bound rule (rust_sweep_bound_rule,
//     default 1; DEVICE-GEN.md stage 11) does not count the system below the
//     growth mark (rule 2: nor a page refused to the heap): the rules below
//     decide; the system process's heap keeps every bound unless its old
//     pages' tails count as waste; after a refused page no evacuation is
//     chosen;
//   - the heap is smaller than TOIT_SANDBOX_GC_SWEEP_MIN_KB (default 1024 KB,
//     0 in the combined modes; 0: no minimum): small heaps compact every
//     time (SWEEP.md 1.3: half of a small heap's partly live page is dead
//     after a collection; with minor collections the combined modes sweep
//     them, GENSWEEP.md 8);
//   - the waste the last sweep left (its fillers) is at least max(1 page,
//     1/D of the pages it kept), D = TOIT_SANDBOX_GC_SWEEP_WASTE_DIV
//     (default 8; 0: no waste trigger).
// In the evacuate modes (CMake TOIT_SANDBOX_RUST_GC_EVACUATE, hosts;
// TOIT_SANDBOX_GC=rust-evacuate[-all]; EVACUATE.md section 4) every rule
// above stays, and the waste rule comes in two steps: when the waste is at
// least max(1 page, 1/E of the kept pages), E = TOIT_SANDBOX_GC_EVAC_DIV
// (default 32, 8 in the combined modes; 0: never), the collection evacuates
// (SWEEP_EVAC) if a target page can be added (TwoSpaceHeap::rust_evac_room, the quota and the floor
// less the start bytes, leaves two pages; SandboxRustCollector::add_targets
// admits each page the same way);
// otherwise (no room for target pages: near the quota, or, with a floor
// configured, within the start bytes above the growth mark) the sweep's
// waste rule above
// decides between a sweep and a compaction.
// TOIT_SANDBOX_GC_SWEEP_FORCE=compact|sweep|evacuate (tests): every decision
// that the rules above leave to the size and waste rules (evacuate: in the
// evacuate modes only; elsewhere it sweeps); cycle: sweep, evacuate,
// compact in turn.
// In the combined modes (TOIT_SANDBOX_GC=rust-minor-sweep[-all],
// rust-minor-evacuate[-all]; CMake TOIT_SANDBOX_RUST_GC_GEN with _SWEEP or
// _EVACUATE, hosts; verified/gc/GENSWEEP.md, in force) a collection is a
// minor one by the minor modes' rules (TwoSpaceHeap::collect: not trying
// hard, generations on, no full collection owed, and the heap below its
// limit); otherwise it is a full one and every rule above decides its kind
// unchanged. A minor collection takes no page and frees only young pages,
// so the rules that make a heap's refusals those of compaction alone (the
// try-hard rule) keep their reason.
enum RustSweepReason {
  SWEEP_SWEEP, SWEEP_HARD, SWEEP_BOUND, SWEEP_QUOTA, SWEEP_SMALL, SWEEP_WASTE, SWEEP_FORCED, SWEEP_OTHER, SWEEP_EVAC, SWEEP_REASONS
};

// TOIT_SANDBOX_GC_SWEEP_MIN_KB: KB of the heap's pages (Space::size). Default
// 1024; 0 in the combined modes (GENSWEEP.md 8: with minor collections the
// growth-phase collections of small heaps sweep, as the C++ collector's
// mark-sweeps).
static uword rust_sweep_min_bytes() {
  static word bytes = -1;
  if (bytes < 0) {
    word fallback = 1024;
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    if (sandbox_rust_combined_selected()) fallback = 0;
#endif
    const char* value = getenv("TOIT_SANDBOX_GC_SWEEP_MIN_KB");
    bytes = (value != null ? Utils::max<word>(atol(value), 0) : fallback) * KB;
  }
  return static_cast<uword>(bytes);
}

static uword rust_sweep_waste_div() {
  static word div = -1;
  if (div < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_SWEEP_WASTE_DIV");
    div = value != null ? Utils::max<word>(atol(value), 0) : 8;
  }
  return static_cast<uword>(div);
}

#ifdef TOIT_SANDBOX_RUST_GC_GEN
// TOIT_SANDBOX_GC_WASTE_TAILS=1 (off by default; SMALLHEAPS.md): with
// generations, the waste rules of rust_sweep_decide also count the old
// pages' free tails (the bytes above their used words), which pages promoted
// by minor collections are mostly made of on small heaps; the fillers alone
// (copying_waste_) miss them, so sweeps keep the sparse pages and the
// doubled limit is taken of them.
// =2 (stage 11, DEVICE-GEN.md section 63): the tails count for the system
// process's heap only (long-lived: its sparse pages are memory the whole
// device misses), not for the other heaps (rust_sweep_tails_counted).
static int rust_sweep_waste_tails_mode() {
  static int value = -1;
  if (value < 0) {
    const char* text = getenv("TOIT_SANDBOX_GC_WASTE_TAILS");
    value = (text != null && (text[0] == '1' || text[0] == '2') && text[1] == '\0') ? text[0] - '0' : 0;
  }
  return value;
}

static bool rust_sweep_waste_tails() { return rust_sweep_waste_tails_mode() != 0; }

static bool rust_sweep_tails_counted(Process* owner) {
  return rust_sweep_waste_tails_mode() != 2 || rust_gc_kind(owner) == PrimitivePolicy::SYSTEM;
}
#endif

#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
// TOIT_SANDBOX_GC_EVAC_DIV: a divisor of the kept pages' bytes. Default 32; 8
// in the combined modes, the sweep's waste divisor (GENSWEEP.md 8: an
// evacuation where the sweep mode would compact, none in the growth phase).
static uword rust_evac_div() {
  static word div = -1;
  if (div < 0) {
    word fallback = 32;
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    if (sandbox_rust_combined_selected()) fallback = 8;
#endif
    const char* value = getenv("TOIT_SANDBOX_GC_EVAC_DIV");
    div = value != null ? Utils::max<word>(atol(value), 0) : fallback;
  }
  return static_cast<uword>(div);
}
#endif

// 0: no force, 1: compact, 2: sweep, 3: evacuate.
static int rust_sweep_force() {
  static int force = -1;
  if (force < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_SWEEP_FORCE");
    force = 0;
    if (value != null && strcmp(value, "compact") == 0) force = 1;
    if (value != null && strcmp(value, "sweep") == 0) force = 2;
    if (value != null && strcmp(value, "evacuate") == 0) force = 3;
    if (value != null && strcmp(value, "cycle") == 0) force = 4;
  }
  return force;
}

// TOIT_SANDBOX_GC_SWEEP_FORCE=cycle (tests, the combined modes): the
// decisions left to the size and waste rules cycle through a sweep, an
// evacuation (in the evacuate modes; elsewhere a sweep) and a compaction,
// counted over the whole VM.
static int rust_sweep_cycle_next() {
  static std::atomic<uint32> counter{0};
  return static_cast<int>(counter.fetch_add(1, std::memory_order_relaxed) % 3);
}

// The bound rule (TOIT_SANDBOX_GC_BOUND_RULE; verified/gc/DEVICE-GEN.md stage
// 11, the policy paragraphs of SWEEP.md 6.1 and EVACUATE.md 9.8): which
// bounds compact a TRUSTED heap's full collection that neither tries hard nor
// is made for another process.
//   0: every bound (the rule before stage 11);
//   1 (default): every bound but the system below the growth mark (the floor
//      plus the growth headroom): there the waste and evacuation rules
//      decide, and an evacuation needs rust_evac_room's margin, which is 0 below the mark;
//   2: also not a page refused to this heap (WHY_NOPAGE: by the
//      system heap, the page pool or the collector's tables; also when the
//      last old page's tail was reopened instead): the collection sweeps or
//      compacts by the waste rule and never evacuates.
//      Measured on the classic ESP32 (DEVICE-GEN.md section 63): no gain over
//      1, and more try-hard escalations (a sweep that empties no page leaves
//      the retry refused again), so 1 is the default.
// The system's refusal of an external allocation (WHY_OOM, the last
// allocation result) and the heap's quota compact under every rule; so does
// every bound of a sandboxed heap (and of a heap without a process), and of
// the system process's heap unless the waste rule counts its old pages'
// tails (TOIT_SANDBOX_GC_WASTE_TAILS 1 or 2 with generations active for the
// heap; rust_sweep_decide). What keeps the
// guarantees (DEVICE-GEN.md section 61): every refusal follows the retry
// loops' try-hard attempt, which compacts (first rule below); a heap
// collected for another process compacts (second rule). A sandbox refused a
// page at the floor collects every process it can claim, trying hard, in
// its retry's second attempt (already in its first through
// rust_gc_cross_due where the cross interval is on: not by default in
// rust-sweep-all, rust-evacuate-all and the device builds); a sandbox start
// short of memory fails once with CROSS_PROCESS_GC, whose retry does the
// same. A trusted heap such a collection does not reach (busy on the other
// core, or another cross-process collection under way) keeps its sweeps'
// fillers and tails meanwhile (review of the bound rule, 2(c)).
static int rust_sweep_bound_rule() {
  static int rule = -1;
  if (rule < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_BOUND_RULE");
    rule = 1;
    if (value != null && value[0] >= '0' && value[0] <= '2' && value[1] == '\0') rule = value[0] - '0';
  }
  return rule;
}

bool TwoSpaceHeap::rust_sweep_decide(bool try_hard, int why) {
  int reason = SWEEP_SWEEP;
  ObjectHeap* heap = process_heap_;
  Process* owner = process();
  word floor = Process::sandbox_heap_floor();
  // Whether the waste rule below counts this heap's old pages' free tails:
  // TOIT_SANDBOX_GC_WASTE_TAILS 1, or 2 and the system process's heap
  // (rust_sweep_tails_counted), with generations active for this heap.
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  bool tails_counted = rust_sweep_waste_tails() && rust_sweep_tails_counted(owner) && rust_gen_ && rust_gen_active();
#else
  bool tails_counted = false;
#endif
  // The bound rule applies to trusted heaps only, and to the system
  // process's heap only when the waste rule counts its tails (review of the
  // bound rule, A6; finding 1 of the independent check, decided 2026-12-20:
  // the knob alone does not lift the exception): without them its sweeps
  // below the growth mark keep its sparse promoted pages (DEVICE-GEN.md
  // section 63: 85.5 KB free at the driver's start instead of 102-104), and
  // its out-of-memory restarts the device.
  int rule = 0;
  if (owner != null && !owner->policy()->is_untrusted()) {
    rule = rust_sweep_bound_rule();
    if (rust_gc_kind(owner) == PrimitivePolicy::SYSTEM && !tails_counted) rule = 0;
  }
  bool below_mark = floor > 0 && Process::system_free_bytes() < floor + Process::sandbox_growth_headroom();
  bool refused_page = why == WHY_NOPAGE;
  rust_sweep_relaxed_ = 0;
  if (try_hard) {
    reason = SWEEP_HARD;
  } else if (owner != null && owner->is_suspended()) {
    // Collected on behalf of another process: a target of a cross-process,
    // idle-process or floor collection (Scheduler::scan_gc_targets suspends
    // it), whose purpose is memory for someone else.
    reason = SWEEP_OTHER;
  } else if (why == WHY_FLOOR || (refused_page && rule < 2) || why == WHY_OOM || heap->system_refused_memory() ||
             (below_mark && rule < 1)) {
    // At a bound of this heap or of the system (below the growth mark,
    // where sandboxed heaps can't grow).
    reason = SWEEP_BOUND;
  } else if (heap->has_max_heap_size() &&
             size() + heap->external_memory() + TOIT_PAGE_SIZE > static_cast<uword>(heap->max_heap_size())) {
    // As ObjectHeap::reserved_heap_bytes (the heap's pages and its external
    // memory) against the quota.
    reason = SWEEP_QUOTA;
  } else if (rust_sweep_force() != 0) {
    int force = rust_sweep_force();
    if (force == 4) {
      // cycle: sweep, evacuate, compact.
      int step = rust_sweep_cycle_next();
      force = step == 0 ? 2 : step == 1 ? 3 : 1;
    }
    reason = force == 1 ? SWEEP_FORCED : SWEEP_SWEEP;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
    // Never an evacuation right after a refused page (the bound rule).
    if (force == 3 && rust_evac_ && !refused_page) reason = SWEEP_EVAC;
#endif
  } else if (size() < rust_sweep_min_bytes()) {
    reason = SWEEP_SMALL;
  } else {
    uword waste = copying_waste_;
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    if (tails_counted) {
      waste += rust_gen_old_count_ * TOIT_PAGE_SIZE - rust_gen_old_bytes_;
    }
#endif
    uword div = rust_sweep_waste_div();
    uword bound = div == 0 ? 0 : Utils::max<uword>(TOIT_PAGE_SIZE, rust_sweep_kept_ * TOIT_PAGE_SIZE / div);
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
    uword ediv = rust_evac_ ? rust_evac_div() : 0;
    uword ebound = ediv == 0 ? 0 : Utils::max<uword>(TOIT_PAGE_SIZE, rust_sweep_kept_ * TOIT_PAGE_SIZE / ediv);
    // A page was just refused (the bound rule 2 lets such a collection get
    // here): no target pages are asked for; the sweep's waste rule decides.
    if (ediv != 0 && !refused_page && waste >= ebound && rust_evac_room() >= 2 * TOIT_PAGE_SIZE) {
      reason = SWEEP_EVAC;
    } else
#endif
    if (div != 0 && waste >= bound) reason = SWEEP_WASTE;
  }
  // The diagnostic counts only the decisions the relaxed rule changed: a
  // sweep or an evacuation where the rule before compacted (a compaction
  // for the quota, the minimum size, a forced one or the waste is the same
  // kind as the bound's; review of the bound rule, B6).
  if (reason == SWEEP_SWEEP || reason == SWEEP_EVAC) {
    if (refused_page && rule >= 2) {
      rust_sweep_relaxed_ = 2;
    } else if (below_mark && rule >= 1) {
      rust_sweep_relaxed_ = 1;
    }
  }
  rust_sweep_reason_ = static_cast<uint8>(reason);
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  if (reason == SWEEP_EVAC) return true;
#endif
  return reason == SWEEP_SWEEP;
}

// Counters (hosts; TOIT_SANDBOX_GC_SWEEP_TRACE=1 prints one line per
// collection, "[rust-sweep] ...", and a summary at exit to stderr;
// TOIT_SANDBOX_GC_SWEEP_TRACE=/PATH appends only the summary to the file,
// for test suites that compare their output).
static std::atomic<uint32> rust_sweep_counts[SWEEP_REASONS];
// Per kind: 0 sweeps, 1 compactions, 2 evacuations.
static std::atomic<uint64> rust_sweep_call_us[3];
static std::atomic<uint32> rust_sweep_max_call_us[3];
static std::atomic<uint64> rust_sweep_moved{0};
static std::atomic<uint64> rust_sweep_targets{0};
static std::atomic<uint64> rust_sweep_max_waste{0};
// The bound rule's relaxed decisions (rust_sweep_relaxed_ 1, 2) by kind: 0 swept, 1
// compacted, 2 evacuated.
static std::atomic<uint32> rust_sweep_relaxed_counts[3][3];

// 0: off, 1: stderr, 2: the summary to a file.
static int rust_sweep_trace_mode() {
  static int trace = -1;
  if (trace < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_SWEEP_TRACE");
    trace = 0;
    if (value != null && value[0] == '1') trace = 1;
    if (value != null && value[0] == '/') trace = 2;
  }
  return trace;
}

static bool rust_sweep_trace() { return rust_sweep_trace_mode() == 1; }

// A decision the bound rule relaxed (rust_sweep_relaxed_ 1: the growth mark,
// 2: a refused page), by the collection's kind; traced as
// "[rust-sweep-relaxed] mark|page sweep|compact|evacuate".
static void rust_sweep_count_relaxed(int relaxed, bool swept, int reason) {
  if (relaxed <= 0 || relaxed > 2) return;
  int kind = reason == SWEEP_EVAC ? 2 : swept ? 0 : 1;
  rust_sweep_relaxed_counts[relaxed][kind].fetch_add(1, std::memory_order_relaxed);
  if (rust_sweep_trace()) {
    static const char* const kinds[3] = { "sweep", "compact", "evacuate" };
    fprintf(stderr, "[rust-sweep-relaxed] %s %s\n", relaxed == 1 ? "mark" : "page", kinds[kind]);
  }
}

static void rust_sweep_summary() {
  auto get = [](std::atomic<uint32>& cell) { return static_cast<unsigned>(cell.load(std::memory_order_relaxed)); };
  FILE* out = stderr;
  if (rust_sweep_trace_mode() == 2) {
    out = fopen(getenv("TOIT_SANDBOX_GC_SWEEP_TRACE"), "a");
    if (out == null) return;
  }
  fprintf(out, "[rust-sweep-summary] sweeps=%u compactions: hard=%u bound=%u quota=%u small=%u waste=%u forced=%u other=%u"
                  " call_ms: sweep=%llu compact=%llu max_call_us: sweep=%u compact=%u max_waste_kb=%llu\n",
          get(rust_sweep_counts[SWEEP_SWEEP]), get(rust_sweep_counts[SWEEP_HARD]), get(rust_sweep_counts[SWEEP_BOUND]),
          get(rust_sweep_counts[SWEEP_QUOTA]), get(rust_sweep_counts[SWEEP_SMALL]), get(rust_sweep_counts[SWEEP_WASTE]),
          get(rust_sweep_counts[SWEEP_FORCED]), get(rust_sweep_counts[SWEEP_OTHER]),
          static_cast<unsigned long long>(rust_sweep_call_us[0].load() / 1000),
          static_cast<unsigned long long>(rust_sweep_call_us[1].load() / 1000),
          get(rust_sweep_max_call_us[0]), get(rust_sweep_max_call_us[1]),
          static_cast<unsigned long long>(rust_sweep_max_waste.load() / KB));
  if (get(rust_sweep_counts[SWEEP_EVAC]) > 0) {
    fprintf(out, "[rust-sweep-summary] evacuations=%u call_ms=%llu max_call_us=%u moved_kb=%llu targets_added=%llu\n",
            get(rust_sweep_counts[SWEEP_EVAC]), static_cast<unsigned long long>(rust_sweep_call_us[2].load() / 1000),
            get(rust_sweep_max_call_us[2]), static_cast<unsigned long long>(rust_sweep_moved.load() / KB),
            static_cast<unsigned long long>(rust_sweep_targets.load()));
  }
  if (get(rust_sweep_relaxed_counts[1][0]) + get(rust_sweep_relaxed_counts[1][1]) + get(rust_sweep_relaxed_counts[1][2]) +
      get(rust_sweep_relaxed_counts[2][0]) + get(rust_sweep_relaxed_counts[2][1]) + get(rust_sweep_relaxed_counts[2][2]) > 0) {
    // The bound rule's relaxed decisions: sweeps / compactions / evacuations.
    fprintf(out, "[rust-sweep-summary] bound-rule=%d relaxed: mark=%u/%u/%u page=%u/%u/%u\n", rust_sweep_bound_rule(),
            get(rust_sweep_relaxed_counts[1][0]), get(rust_sweep_relaxed_counts[1][1]), get(rust_sweep_relaxed_counts[1][2]),
            get(rust_sweep_relaxed_counts[2][0]), get(rust_sweep_relaxed_counts[2][1]), get(rust_sweep_relaxed_counts[2][2]));
  }
  if (out != stderr) fclose(out);
}

// [moved]: the bytes an evacuation moved, [targets]: the pages added for it.
static void rust_sweep_record(bool swept, int reason, uword pages_before, uword pages_after, uword live, uword waste,
                              uint32 build_us, uint32 call_us, uint32 apply_us, uword moved = 0, uword targets = 0) {
  if (!swept && (reason == SWEEP_SWEEP || reason == SWEEP_EVAC)) reason = SWEEP_FORCED;  // A compaction that wasn't decided (nothing to sweep).
  rust_sweep_counts[reason].fetch_add(1, std::memory_order_relaxed);
  bool evacuated = reason == SWEEP_EVAC;
  int kind = evacuated ? 2 : swept ? 0 : 1;
  if (evacuated) {
    rust_sweep_moved.fetch_add(moved, std::memory_order_relaxed);
    rust_sweep_targets.fetch_add(targets, std::memory_order_relaxed);
  }
  rust_sweep_call_us[kind].fetch_add(call_us, std::memory_order_relaxed);
  atomic_max(&rust_sweep_max_call_us[kind], call_us);
  uint64 old = rust_sweep_max_waste.load(std::memory_order_relaxed);
  while (waste > old && !rust_sweep_max_waste.compare_exchange_weak(old, waste, std::memory_order_relaxed)) {}
  if (rust_sweep_trace_mode() == 0) return;
  static std::atomic<bool> registered{false};
  if (!registered.exchange(true)) atexit(rust_sweep_summary);
  if (!rust_sweep_trace()) return;
  static const char* const names[SWEEP_REASONS] = { "sweep", "hard", "bound", "quota", "small", "waste", "forced", "other", "evacuate" };
  if (evacuated) {
    fprintf(stderr, "[rust-sweep] evacuate reason=%s pages=%zu->%zu live_kb=%zu waste_kb=%zu build_us=%u call_us=%u apply_us=%u moved_kb=%zu targets=%zu\n",
            names[reason], static_cast<size_t>(pages_before), static_cast<size_t>(pages_after),
            static_cast<size_t>(live / KB), static_cast<size_t>(waste / KB), static_cast<unsigned>(build_us), static_cast<unsigned>(call_us), static_cast<unsigned>(apply_us),
            static_cast<size_t>(moved / KB), static_cast<size_t>(targets));
    return;
  }
  fprintf(stderr, "[rust-sweep] %s reason=%s pages=%zu->%zu live_kb=%zu waste_kb=%zu build_us=%u call_us=%u apply_us=%u\n",
          swept ? "sweep" : "compact", names[reason], static_cast<size_t>(pages_before), static_cast<size_t>(pages_after),
          static_cast<size_t>(live / KB), static_cast<size_t>(waste / KB), static_cast<unsigned>(build_us), static_cast<unsigned>(call_us), static_cast<unsigned>(apply_us));
}
#endif  // TOIT_SANDBOX_RUST_GC_SWEEP

#ifdef TOIT_SANDBOX_RUST_GC_GEN
// --- The proved minor collection (TOIT_SANDBOX_RUST_GC_GEN, hosts) ---------
//
// verified/gc/GENERATIONAL.md section 15 (stage C). The heap is the proved
// collector's (one page list, bump allocation), split by whole pages: the
// first TwoSpaceHeap::rust_gen_old_count_ pages of the list are old (kept by
// an earlier collection; their used words in rust_gen_used_), the rest are
// young (taken since the last collection that ran; the first of them a fresh
// page). Objects lie past an old page's used words only while generations
// are off or after the last old page's tail was reopened where the fresh
// page is not taken (copying_allocate_slow: max_external_allocation below a
// page, the collector's tables for it refused, or the system heap or the
// page pool refusing it); then no minor collection runs before a full
// collection that ran
// (rust_gen_minor_allowed). A minor collection is
// one call of entry::collect_minor (verified/gc/src/entry.rs) with the young
// pages as from-space and the old pages' tables; it promotes every survivor
// (the kept young pages become old pages, in table order, after the old
// ones). The remembered set is GcMetadata's card table: one byte per 32
// words, the card of an object's header, set by the barriers. Every
// collection leaves no young object, so the glue clears the cards of the
// heap's own pages after each (gen::lemma_rs_empty_young: any card state is
// then a remembered set). A minor collection whose root buffer fills up or
// whose tables fail their run-time check changes nothing: a full collection
// (the proved collector over all pages) runs instead.
//
// What the C++ guarantees for the call is the derivation point's text T1
// and, for the results, T2 (verified/gc/GENERATIONAL.md section 9, verified/
// gc/TRUSTED.md section 11; in force since 2026-12-19); the comments below
// name T1's clauses. T1 has two cases: TOIT_SANDBOX_GC=rust-inplace-minor runs
// minor collections on the heaps of untrusted processes only (case U: the
// remembered-set invariant rests on the verified core's barriers, the
// primitives' card clauses of verified/CONTRACTS.toml [prim_cards] and the
// VM's other stores, hypothesis H-CARDS-U); rust-inplace-minor-all on every
// heap of a format-2 program (case T adds the trusted-only primitives and
// the program heap, hypothesis H-CARDS-T: not proved; the default C++
// collector relies on the same cards; format-1 heaps are never collected
// by the proved collector: sandbox_copying_gc_wanted). Verify mode
// (TOIT_SANDBOX_GC_VERIFY=1) checks the invariant itself before every minor
// collection in both cases.
//
// Policy (hosts): generations are on once the old space is at least
// TOIT_SANDBOX_GC_GEN_MIN_KB (default 1024; 0 in the combined modes,
// GENSWEEP.md 8); then a minor collection runs when the young pages reach
// clamp(old / 8, 1 MB, 4 MB) (TOIT_SANDBOX_GC_YOUNG_DIV, _YOUNG_MIN_KB,
// _YOUNG_MAX_KB; TOIT_SANDBOX_GC_YOUNG_KB: a fixed size instead; a trusted
// heap's growth target, rust_gc_trusted_collect_first, may ask earlier) and
// a page is to be added; a full
// collection when the heap reaches its limit (twice the heap after the last
// full collection, ObjectHeap::update_pending_limit: the old space has
// doubled), when the last minor collection freed less than a quarter of
// the young space, when a page could not be had, when the caller tries hard,
// and as the fallback. TOIT_SANDBOX_GC_GEN_ROOM (default 4096): the least
// room for gathered slots (the root buffer; at least 1/256 of the old
// space's words).

static word rust_gen_env(const char* name, word fallback) {
  const char* value = getenv(name);
  if (value == null || value[0] == '\0') return fallback;
  return Utils::max<word>(atol(value), 0);
}

#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
// EXPERIMENTAL knobs of the device measurement builds (DEVICE-GEN.md
// sections 14 and 15; off by default): TOIT_SANDBOX_GC_QUOTA_MINOR=1, a
// minor collection first at a sandboxed heap's quota (TwoSpaceHeap::collect);
// TOIT_SANDBOX_GC_CUTS=1, the glue cuts of a minor collection.
static bool rust_gen_quota_minor() {
  static word value = -1;
  if (value < 0) value = rust_gen_env("TOIT_SANDBOX_GC_QUOTA_MINOR", 0);
  return value == 1;
}

static bool rust_gen_cuts() {
  static word value = -1;
  if (value < 0) value = rust_gen_env("TOIT_SANDBOX_GC_CUTS", 0);
  return value == 1;
}
#endif

// TOIT_SANDBOX_GC_GEN_MIN_KB: KB of the old pages' used words
// (rust_gen_old_bytes_, fillers included). Default 1024; 0 (always) in the
// combined modes (GENSWEEP.md 8).
static uword rust_gen_min_old_bytes() {
  static word value = -1;
  if (value < 0) {
    word fallback = 1024;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
    if (sandbox_rust_combined_selected()) fallback = 0;
#endif
    value = rust_gen_env("TOIT_SANDBOX_GC_GEN_MIN_KB", fallback) * KB;
  }
  return static_cast<uword>(value);
}

static word rust_gen_young_kb() {
  static word value = -2;
  if (value == -2) value = rust_gen_env("TOIT_SANDBOX_GC_YOUNG_KB", 0);
  return value;
}

// Why a collection of a heap with generations is a full one (GCGEN2's
// full_why, in this order).
enum {
  RUST_GEN_WHY_OFF,       // Generations off (old space under the minimum).
  RUST_GEN_WHY_LIMIT,     // The heap's limit: the old space doubled.
  RUST_GEN_WHY_FREED,     // The last minor freed too little (FREED_PCT).
  RUST_GEN_WHY_HARD,      // The caller tries hard.
  RUST_GEN_WHY_PAGE,      // A page was refused, or an old page's tail reopened.
  RUST_GEN_WHY_FALLBACK,  // The minor collection fell back (buffer, check, tables).
};

// TOIT_SANDBOX_GC_GEN_FREED_PCT: the share of the young space a minor
// collection must free, else the next collection is a full one (stage C:
// 25; default 0 since stage F: full collections only at the heap's limit,
// as the C++ collector's promotion failure, or on try-hard).
static word rust_gen_freed_pct() {
  static word value = -1;
  if (value < 0) value = Utils::min<word>(rust_gen_env("TOIT_SANDBOX_GC_GEN_FREED_PCT", 0), 100);
  return value;
}

// TOIT_SANDBOX_GC_GEN_FULL_EVERY (tests; TwoSpaceHeap::collect): whether
// this collection, which would be a minor one, is a full one instead.
static bool rust_gen_full_every_due() {
  static word every = -1;
  static std::atomic<uint32> counter{0};
  if (every < 0) every = rust_gen_env("TOIT_SANDBOX_GC_GEN_FULL_EVERY", 0);
  if (every == 0) return false;
  return (counter.fetch_add(1, std::memory_order_relaxed) + 1) % static_cast<uint32>(every) == 0;
}

static uword rust_gen_room_min() {
  static word value = -1;
  if (value < 0) value = Utils::max<word>(rust_gen_env("TOIT_SANDBOX_GC_GEN_ROOM", 4096), 1);
  return static_cast<uword>(value);
}

bool TwoSpaceHeap::rust_gen_active() const {
  return rust_gen_ && rust_gen_old_count_ > 0 && rust_gen_old_bytes_ >= rust_gen_min_old_bytes();
}

// T1's E6 (every object outside the young pages lies on an old page below
// its used words) holds exactly when no full collection is owed and
// generations are on: an old page's tail is allocated into only when it is
// reopened where the fresh page is not taken (max_external_allocation below
// a page, the collector's tables for it refused, or the system heap or the
// page pool refusing it: copying_allocate_slow, which sets
// rust_gen_full_next_) or while generations are off (after a full
// collection that left the old space under TOIT_SANDBOX_GC_GEN_MIN_KB, the
// page list is the proved collector's; rust_gen_active only changes at a
// collection that ran). rust_gen_full_next_ is cleared only by
// rust_gen_after_full after a full collection that ran.
bool TwoSpaceHeap::rust_gen_minor_allowed() const {
  return !rust_gen_full_next_ && rust_gen_active();
}

// TOIT_SANDBOX_GC_GEN_TAIL_SKIP=1 (hosts; a test knob, see
// TwoSpaceHeap::rust_gen_test_limit_).
static bool rust_gen_tail_skip_mode() {
  static int mode = -1;
  if (mode < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_GEN_TAIL_SKIP");
    mode = (value != null && value[0] == '1') ? 1 : 0;
  }
  return mode == 1;
}

// Whether the test knob skips this full collection (the first one after a
// tail reopening it caused).
bool TwoSpaceHeap::rust_gen_take_test_skip() {
  if (!rust_gen_test_skip_) return false;
  rust_gen_test_skip_ = false;
  return true;
}

// The young space without TOIT_SANDBOX_GC_YOUNG_KB: clamp(old / D, MIN, MAX)
// bytes, D = TOIT_SANDBOX_GC_YOUNG_DIV (default 8; at least 1), MIN =
// TOIT_SANDBOX_GC_YOUNG_MIN_KB (default 1024 KB), MAX =
// TOIT_SANDBOX_GC_YOUNG_MAX_KB (default 4096 KB; at least MIN).
static uword rust_gen_young_div() {
  static word value = -1;
  if (value < 0) value = Utils::max<word>(rust_gen_env("TOIT_SANDBOX_GC_YOUNG_DIV", 8), 1);
  return static_cast<uword>(value);
}

static uword rust_gen_young_min_bytes() {
  static word value = -1;
  if (value < 0) value = rust_gen_env("TOIT_SANDBOX_GC_YOUNG_MIN_KB", 1024) * KB;
  return static_cast<uword>(value);
}

static uword rust_gen_young_max_bytes() {
  static word value = -1;
  if (value < 0) value = rust_gen_env("TOIT_SANDBOX_GC_YOUNG_MAX_KB", 4096) * KB;
  return Utils::max<uword>(static_cast<uword>(value), rust_gen_young_min_bytes());
}

uword TwoSpaceHeap::rust_gen_young_pages() const {
  uword bytes;
  word fixed = rust_gen_young_kb();
  if (fixed > 0) {
    bytes = static_cast<uword>(fixed) * KB;
  } else {
    bytes = Utils::min<uword>(Utils::max<uword>(rust_gen_old_bytes_ / rust_gen_young_div(), rust_gen_young_min_bytes()),
                              rust_gen_young_max_bytes());
  }
  return Utils::max<uword>(bytes / TOIT_PAGE_SIZE, 1);
}

bool TwoSpaceHeap::rust_gen_reserve(uword words) {
  if (words <= rust_gen_capacity_) return true;
  uword* tables = static_cast<uword*>(malloc(words * WORD_SIZE));
  if (tables == null) return false;
  free(rust_gen_tables_);
  rust_gen_tables_ = tables;
  rust_gen_capacity_ = words;
  return true;
}

#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
// EXPERIMENTAL memory knobs of the device measurement builds (DEVICE-GEN.md
// stage 5; off by default):
// TOIT_SANDBOX_GC_YOUNG_EXT=1: the external memory a heap took since its
// last collection counts toward its young space, a page per 4 KB (as a
// scavenge frees the young external byte arrays of the C++ collector's heap
// every new space).
// TOIT_SANDBOX_GC_GEN_TABLES_FREE=1: a collection that tries hard (the
// retry of a failed allocation, the collections of every process) first
// gives back the minor collection's tables; =2: every
// minor collection gives them back when it is done (they are allocated
// again by the next one).
static bool rust_gen_young_ext() {
  static word value = -1;
  if (value < 0) value = rust_gen_env("TOIT_SANDBOX_GC_YOUNG_EXT", 0);
  return value == 1;
}

static word rust_gen_tables_free() {
  static word value = -1;
  if (value < 0) value = rust_gen_env("TOIT_SANDBOX_GC_GEN_TABLES_FREE", 0);
  return value;
}

// EXPERIMENTAL policy knobs of stage 7 (DEVICE-GEN.md section 39; off by
// default): TOIT_SANDBOX_GC_PAGE_MINOR=1, a young page the system heap
// refused does not make the next collection a full one
// (copying_allocate_slow); TOIT_SANDBOX_GC_LIMIT_MINOR=1 or 2, a trusted heap
// at its limit runs a minor collection while its old space fits the limit
// (TwoSpaceHeap::collect).
static bool rust_gen_page_minor() {
  static word value = -1;
  if (value < 0) value = rust_gen_env("TOIT_SANDBOX_GC_PAGE_MINOR", 0);
  return value == 1;
}

static word rust_gen_limit_minor() {
  static word value = -1;
  if (value < 0) value = rust_gen_env("TOIT_SANDBOX_GC_LIMIT_MINOR", 0);
  return value == 1 || value == 2 ? value : 0;
}

// TOIT_SANDBOX_GC_YOUNG_LIMIT=1 (every trusted heap) or 2 (trusted
// containers, not the system process): TwoSpaceHeap::rust_gc_adjust_limit.
static word rust_gen_young_limit() {
  static word value = -1;
  if (value < 0) value = rust_gen_env("TOIT_SANDBOX_GC_YOUNG_LIMIT", 0);
  return value == 1 || value == 2 ? value : 0;
}

// With TOIT_SANDBOX_GC_YOUNG_EXT=1: whether an external allocation of
// [size] bytes (a received message's out-of-line blocks, a primitive's
// external byte array) is refused for now, so that the GC-and-retry
// protocol runs a minor collection first: the young space (its pages and
// the external memory taken since the last collection) is full. Never in
// the retry (the collection ran; the retry takes the memory).
static bool rust_gen_young_trusted_only();

bool TwoSpaceHeap::rust_gen_external_refused(word size) {
  if (!rust_gen_ || !rust_gen_young_ext() || size <= 0 || !rust_gen_active() ||
      process_heap_->retrying_primitive()) {
    return false;
  }
  if (rust_gen_young_trusted_only() && (process() == null || process()->policy()->is_untrusted())) return false;
  uword external = process_heap_->external_memory();
  if (external <= rust_gen_ext_base_) return false;
  uword young = copying_pages_since_gc_ * TOIT_PAGE_SIZE + (external - rust_gen_ext_base_) + static_cast<uword>(size);
  return young >= rust_gen_young_pages() * TOIT_PAGE_SIZE;
}

// TOIT_SANDBOX_GC_YOUNG_TRUSTED=1: the young-space trigger and the external
// share (rust_gen_young_taken, rust_gen_external_refused) for trusted heaps
// only; a sandboxed heap's collections stay its quota's and limit's.
static bool rust_gen_young_trusted_only() {
  static word value = -1;
  if (value < 0) value = rust_gen_env("TOIT_SANDBOX_GC_YOUNG_TRUSTED", 0);
  return value == 1;
}

uword TwoSpaceHeap::rust_gen_young_taken() {
  if (rust_gen_young_trusted_only() && (process() == null || process()->policy()->is_untrusted())) return 0;
  uword pages = copying_pages_since_gc_;
  if (!rust_gen_young_ext()) return pages;
  uword external = process_heap_->external_memory();
  if (external > rust_gen_ext_base_) pages += (external - rust_gen_ext_base_) / TOIT_PAGE_SIZE;
  return pages;
}

void TwoSpaceHeap::rust_gen_drop_tables() {
  free(rust_gen_tables_);
  rust_gen_tables_ = null;
  rust_gen_capacity_ = 0;
}
#endif

bool TwoSpaceHeap::rust_gen_old_reserve(uword pages) {
  if (pages <= rust_gen_old_capacity_) return true;
  uword capacity = Utils::max<uword>(pages + pages / 2, 16);
  Chunk** old = static_cast<Chunk**>(malloc(capacity * sizeof(Chunk*)));
  uword* used = static_cast<uword*>(malloc(capacity * WORD_SIZE));
  if (old == null || used == null) {
    free(old);
    free(used);
    return false;
  }
  for (uword i = 0; i < rust_gen_old_count_; i++) {
    old[i] = rust_gen_old_[i];
    used[i] = rust_gen_used_[i];
  }
  free(rust_gen_old_);
  free(rust_gen_used_);
  rust_gen_old_ = old;
  rust_gen_used_ = used;
  rust_gen_old_capacity_ = capacity;
  return true;
}

bool TwoSpaceHeap::rust_gen_clear_cards(Chunk* chunk, bool only_if_dirty) {
  // The page's own card bytes (T2: no other heap's): pages are card-aligned.
  uint8* from = GcMetadata::remembered_set_for(chunk->start());
  uint8* to = GcMetadata::remembered_set_for(chunk->end());
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
  if (only_if_dirty && rust_gen_cuts() && ((to - from) % WORD_SIZE) == 0) {
    // EXPERIMENTAL cut (TOIT_SANDBOX_GC_CUTS=1, DEVICE-GEN.md section 14):
    // the same test a word of card bytes at a time.
    uword clean = (~static_cast<uword>(0) / 0xff) * static_cast<uint8>(GcMetadata::NO_NEW_SPACE_POINTERS);
    bool dirty = false;
    for (uint8* p = from; p < to; p += WORD_SIZE) {
      uword w;
      memcpy(&w, p, WORD_SIZE);
      if (w != clean) {
        dirty = true;
        break;
      }
    }
    if (!dirty) return false;
    only_if_dirty = false;
  }
#endif
  if (only_if_dirty) {
    bool dirty = false;
    for (uint8* p = from; p < to; p++) {
      if (*p != GcMetadata::NO_NEW_SPACE_POINTERS) {
        dirty = true;
        break;
      }
    }
    if (!dirty) return false;
  }
  memset(from, GcMetadata::NO_NEW_SPACE_POINTERS, to - from);
  return true;
}

void TwoSpaceHeap::rust_gen_fresh_page(Chunk* spare) {
  // T2: the young space starts page-aligned after every collection. With
  // [spare] (an empty page the collection kept) allocation goes on there;
  // without it the allocation window is closed at the last old page's top,
  // so the next allocation takes a fresh page in copying_allocate_slow (where
  // the heap's limit and the floor apply), not the tail of a kept page
  // (except the last old page's tail where that page is not taken, which
  // makes the next collection a full one).
  copying_current_ = null;
  rust_tail_chunk_ = null;
  if (spare != null) {
    semi_space_.chunk_list_.append(spare);
    semi_space_.top_ = spare->start();
    semi_space_.limit_ = spare->end();
    write_sentinel_at(semi_space_.top_);
    copying_closed_used_ = rust_gen_old_bytes_;
    copying_pages_since_gc_ = 1;
  } else {
    ASSERT(rust_gen_old_count_ > 0);
    uword last = rust_gen_old_count_ - 1;
    uword top = rust_gen_old_[last]->start() + (rust_gen_used_[last] << WORD_SHIFT);
    semi_space_.top_ = top;
    semi_space_.limit_ = top;
    copying_closed_used_ = rust_gen_old_bytes_ - (rust_gen_used_[last] << WORD_SHIFT);
    copying_pages_since_gc_ = 0;
  }
}

// Aging (verified/gc/SMALLHEAPS.md; off by default; in force: with it on,
// T1's E7 and T2's relinking and card sentences read as SMALLHEAPS.md
// section 5 says). TOIT_SANDBOX_GC_AGE_PCT=P (0: off): a minor collection
// whose survivors fit one page and fill at most P % of it keeps that page
// young instead of promoting it: allocation goes on in its tail, and the
// next minor collection collects the survivors again. With whole-page
// promotion every minor collection takes at least one page into the old
// space; on small heaps that page is mostly empty (SMALLHEAPS.md section 2).
// P is capped at 50, the largest value measured (SMALLHEAPS.md sections 4
// and 5.10): a page kept young keeps at least half of it free, so the next
// allocation finds room in its tail.
static word rust_gen_age_pct() {
  static word value = -1;
  if (value < 0) value = Utils::min<word>(rust_gen_env("TOIT_SANDBOX_GC_AGE_PCT", 0), 50);
  return value;
}

bool TwoSpaceHeap::rust_gen_age_wanted(uword tn, uword used) {
  word pct = rust_gen_age_pct();
  return pct > 0 && tn == 1 && (used << WORD_SHIFT) * 100 <= static_cast<uword>(pct) * TOIT_PAGE_SIZE;
}

// After a minor collection that kept [chunk] young with [used] words: the
// allocation window over its tail (the sentinel at its top is written).
// The page is the only young page; the old pages are closed.
void TwoSpaceHeap::rust_gen_age_page(Chunk* chunk, uword used) {
  copying_current_ = null;
  rust_tail_chunk_ = null;
  semi_space_.top_ = chunk->start() + (used << WORD_SHIFT);
  semi_space_.limit_ = chunk->end();
  copying_closed_used_ = rust_gen_old_bytes_;
  copying_pages_since_gc_ = 1;
}

// After a minor collection that kept [tn] of the [nf] young pages (table
// order, new tops [tused]): when aging applies (rust_gen_age_wanted), the
// kept page stays young: the page list is the old pages, unchanged and in
// their order, then it; the other young pages are freed, each once; the
// allocation window opens at its new top. The old records are not written,
// and neither is any card byte: an old object that refers to a survivor
// referred to a young object before the collection (gage::
// theorem_aging_remembered), so its header card was dirty then (T1's E7)
// and stays so (no card byte cleared: the hypothesis marks_kept(cp0,
// cps[0]) of gmut::theorem_minor_chain_aging); the kept page's own card bytes are
// not read while it is young and are cleared when it is promoted. Nothing
// here reads a slot or an object, so what ran since the write-back (verify
// mode's walk may shrink a stack in place) cannot mislead it. Returns
// whether the page was kept young.
bool TwoSpaceHeap::rust_gen_age(Chunk** young, const uword* tused, uword nf, uword tn) {
  if (!rust_gen_age_wanted(tn, tused[0])) return false;
  ChunkList* list = &semi_space_.chunk_list_;
  while (list->remove_first() != null) {}
  for (uword p = 0; p < rust_gen_old_count_; p++) list->append(rust_gen_old_[p]);
  list->append(young[0]);
  for (uword i = 1; i < nf; i++) ObjectMemory::free_chunk(young[i]);
  rust_gen_age_page(young[0], tused[0]);
  return true;
}

// Split promotion (verified/gc/DENSE.md; off by default; with it on, the
// split rule's sentences of T1's E6/E7 and of T2 apply, in force by
// independent review: GENERATIONAL.md section 9). The minor collection
// compacts its survivors into a prefix of the young pages (places' next fit,
// slide), so the kept pages 0 .. tn-2 are full up to the next-fit waste and
// only the last kept page is partly filled. TOIT_SANDBOX_GC_SPLIT=X (0: off,
// capped at 50 as aging is; DEVICE-GEN.md stage 14): when that last page's
// new top is below X % of a page, the other kept pages are promoted and the last one stays young, the allocation
// window over its tail (as aging keeps its one page); the next minor
// collection compacts its survivors with the new ones, so promoted pages are
// full. Aging (TOIT_SANDBOX_GC_AGE_PCT) is the case of no page promoted and
// keeps its own rule and card behaviour; the split applies to any tn >= 1
// that aging leaves (tn == 1 kept young with the split's card clause).
// Proved: gpart::theorem_minor_chain_split (0 <= m < tn kept pages promoted;
// here m = tn - 1). The cap: above 50 a page kept young (tn = 1) may have
// too little room left in its tail, and with a one-page young space a
// minor collection that frees nothing runs before the try-hard full one
// (measured on the classic ESP32 at X = 100: 1.9x the GC cycles of X = 0).
static word rust_gen_split_pct() {
  static word value = -1;
  if (value < 0) value = Utils::min<word>(rust_gen_env("TOIT_SANDBOX_GC_SPLIT", 0), 50);
  return value;
}

bool TwoSpaceHeap::rust_gen_split_wanted(uword tn, uword used) {
  word pct = rust_gen_split_pct();
  return pct > 0 && tn >= 1 && (used << WORD_SHIFT) * 100 < static_cast<uword>(pct) * TOIT_PAGE_SIZE;
}

void TwoSpaceHeap::rust_gen_set_cards(Chunk* chunk) {
  // The page's own card bytes (T2: no other heap's): pages are card-aligned.
  uint8* from = GcMetadata::remembered_set_for(chunk->start());
  uint8* to = GcMetadata::remembered_set_for(chunk->end());
  memset(from, GcMetadata::NEW_SPACE_POINTERS, to - from);
}

// The index of the old page starting at [start] among the [no] sorted old
// starts [osorted], or [no].
static uword rust_gen_split_index(const uword* osorted, uword no, uword start) {
  word low = 0;
  word high = no;
  while (low < high) {
    word mid = (low + high) >> 1;
    if (start < osorted[mid]) {
      high = mid;
    } else if (start > osorted[mid]) {
      low = mid + 1;
    } else {
      return mid;
    }
  }
  return no;
}

// The card clause for the old pages with the split rule (gpart::
// split_cards_ok): the old pages (their sorted starts [osorted], [no] of
// them) that must keep their card bytes: each that holds a gathered slot
// whose word after the write-back is a tagged word (w % 4 == 1: HEAP_TAG
// under NON_SMI_TAG_MASK) whose address lies on the page kept young below its
// new top, [low, high) (gpart::young_word: one range test per gathered slot).
// The gathered slots are the slot buffer's entries [sbuf] (absolute slot
// addresses, gscan::bufs_ok) up to the first zero word or [room] entries:
// the glue zeroes the buffer before the call, and the card scan appends
// entries in order. Read right after the call, before anything else
// writes the heap (verify mode's walk may shrink an old stack in place).
// [keep] gets one byte per sorted old page, non-zero: keep.
static void rust_gen_split_keep(const uword* osorted, uword no, const uword* sbuf, uword room, uword low, uword high,
                                uint8* keep) {
  for (uword p = 0; p < no; p++) keep[p] = 0;
  for (uword i = 0; i < room && sbuf[i] != 0; i++) {
    uword slot = sbuf[i];
    uword w = *reinterpret_cast<const uword*>(slot);
    if ((w & 3) != 1 || w - 1 < low || w - 1 >= high) continue;
    // The slot's old page: the last sorted start at or below it.
    word lo = 0;
    word hi = no;
    while (lo < hi) {
      word mid = (lo + hi) >> 1;
      if (osorted[mid] <= slot) {
        lo = mid + 1;
      } else {
        hi = mid;
      }
    }
    if (lo > 0 && slot < osorted[lo - 1] + TOIT_PAGE_SIZE) keep[lo - 1] = 1;
  }
}

// After a minor collection that kept [tn] of the [nf] young pages (table
// order, new tops [tused]) when the split applies (rust_gen_split_wanted):
// the card bytes of each old page cleared unless [keep] says it holds a
// gathered slot that now refers to the page kept young (gpart::
// split_cards_ok); kept pages 0 .. tn-2 become old pages (recorded after the
// old ones with their new tops as used words, every card byte SET: gpart::
// promo_cards, the promoted survivors may refer to the page kept young and
// no card scan has seen them); page tn-1 stays young as aging keeps its page:
// the page list is the old pages, unchanged and in their order, then the
// promoted pages in table order, then it; the young pages from tn on are
// freed, each once; the allocation window opens at its new top (no fresh
// page). Its own card bytes are not written (not read while it is young;
// written when it is promoted or kept by a full collection). Returns the
// bytes promoted; [dirty] counts the old pages whose cards were cleared.
uword TwoSpaceHeap::rust_gen_split(Chunk** young, const uword* tused, uword nf, uword tn, const uword* osorted,
                                   const uint8* keep, uword* dirty) {
  uword no = rust_gen_old_count_;
  uword m = tn - 1;
  for (uword p = 0; p < no; p++) {
    uword index = rust_gen_split_index(osorted, no, rust_gen_old_[p]->start());
    if (index < no && keep[index] != 0) continue;
    if (rust_gen_clear_cards(rust_gen_old_[p], true)) (*dirty)++;
  }
  ChunkList* list = &semi_space_.chunk_list_;
  while (list->remove_first() != null) {}
  for (uword p = 0; p < no; p++) list->append(rust_gen_old_[p]);
  uword bytes = 0;
  for (uword i = 0; i < m; i++) {
    list->append(young[i]);
    rust_gen_old_[no + i] = young[i];
    rust_gen_used_[no + i] = tused[i];
    bytes += tused[i] << WORD_SHIFT;
    rust_gen_set_cards(young[i]);
  }
  list->append(young[m]);
  for (uword i = tn; i < nf; i++) ObjectMemory::free_chunk(young[i]);
  rust_gen_old_count_ = no + m;
  rust_gen_old_bytes_ += bytes;
  rust_gen_age_page(young[m], tused[m]);
  return bytes;
}

void TwoSpaceHeap::rust_gen_after_full(bool ran, uword pages_since, uword pages_before, Chunk** chunks, const uword* tused,
                                       uword tn, bool kept_spare) {
  if (!ran) {
    // The collection was skipped (its tables or the heap's first page could
    // not be had): nothing changed, and nothing of the generational state
    // changes either. In particular a full collection owed stays owed: an
    // old page whose tail was reopened still holds objects past its used
    // words, which a minor collection would neither scan nor update
    // (GENERATIONAL.md section 9, T2).
    copying_pages_since_gc_ = pages_since;
    return;
  }
  rust_gen_full_next_ = false;
  if (pages_before == 0) {
    // The heap's first page: young.
    rust_gen_old_count_ = 0;
    rust_gen_old_bytes_ = 0;
    copying_pages_since_gc_ = 1;
    return;
  }
  if (!rust_gen_old_reserve(tn)) {
    // No room to record the old pages: this heap goes on without
    // generations (every collection a full one).
    rust_gen_ = false;
    rust_gen_old_count_ = 0;
    return;
  }
  // The kept pages, in table (address) order with their new tops, are the
  // old pages (T2; their tiling: tiling::lemma_kept_otiled). After a sweep
  // or an evacuation (the combined modes, GENSWEEP.md, in force) they are
  // the pages with a non-zero new top, in table order (apply_sweep moved
  // them to the front of the tables), their fillers below the tops (their
  // tiling: gsweep::theorem_sw_next_minor, theorem_ev_next_minor).
  rust_gen_old_bytes_ = 0;
  for (uword i = 0; i < tn; i++) {
    rust_gen_old_[i] = chunks[i];
    rust_gen_used_[i] = tused[i];
    rust_gen_old_bytes_ += tused[i] << WORD_SHIFT;
    rust_gen_clear_cards(chunks[i], false);
  }
  rust_gen_old_count_ = tn;
#ifndef TOIT_EMBEDDED
  // Verify mode: the records are the page list's first pages, each old page
  // is tiled by objects and one-word fillers up to its used words (T1's E6
  // for the next minor collection: tiling::lemma_kept_otiled after a
  // compaction, gsweep::theorem_sw_next_minor / theorem_ev_next_minor after
  // a sweep or an evacuation) and its cards are clear.
  if (gc_verify_enabled()) {
    uword index = 0;
    for (auto chunk : semi_space_.chunk_list_) {
      if (index < tn && chunk != rust_gen_old_[index]) FATAL("sandbox Rust GC: old page %zu is not the page list's", static_cast<size_t>(index));
      index++;
    }
    if (index < tn) FATAL("sandbox Rust GC: %zu old pages, the page list has %zu", static_cast<size_t>(tn), static_cast<size_t>(index));
    Program* program = process_heap_->program();
    for (uword p = 0; p < tn; p++) {
      uword current = rust_gen_old_[p]->start();
      uword end = current + (rust_gen_used_[p] << WORD_SHIFT);
      while (current < end) {
        uword size = HeapObject::from_address(current)->size(program);
        if (size == 0 || current + size > end) {
          FATAL("sandbox Rust GC: old page %zu is not tiled at %p after a full collection", static_cast<size_t>(p), reinterpret_cast<void*>(current));
        }
        current += size;
      }
      uint8* card = GcMetadata::remembered_set_for(rust_gen_old_[p]->start());
      uint8* card_end = GcMetadata::remembered_set_for(rust_gen_old_[p]->end());
      for (; card < card_end; card++) {
        if (*card != GcMetadata::NO_NEW_SPACE_POINTERS) FATAL("sandbox Rust GC: old page %zu has a dirty card after a full collection", static_cast<size_t>(p));
      }
    }
  }
#endif
  if (!rust_gen_active()) {
    // Generations off (the old space under TOIT_SANDBOX_GC_GEN_MIN_KB): the
    // next collection is a full one whatever is allocated where (the old
    // space only changes at a collection that ran: rust_gen_minor_allowed),
    // so the page list stays as the proved collector left it (the tail of
    // the last page may be reopened), exactly as with
    // TOIT_SANDBOX_GC=rust-inplace.
    return;
  }
  rust_tail_chunk_ = null;  // No allocation into the tail of a kept page.
  if (kept_spare) {
    // The spare page (empty, the allocation top at its start) is the first
    // young page.
    rust_gen_clear_cards(chunks[tn], false);
    copying_pages_since_gc_ = 1;
  } else {
    rust_gen_fresh_page(null);
  }
}

// The steps of a minor collection's glue as functions of their own, so that
// the model-checker jobs (verified/cxx/harness/gen_glue.cc, GENERATIONAL.md
// section 16.2) check exactly this code.

// E1, E3, E8: the young pages (the list's pages after the first [no]) into
// [chunks], sorted by address (insertion sort; the collector's check_ftab
// checks the order). Returns how many.
static uword rust_gen_young_table(ChunkList* list, uword no, Chunk** chunks) {
  uword count = 0;
  uword index = 0;
  for (auto chunk : *list) {
    if (index++ < no) continue;
    if (chunk->size() != static_cast<uword>(TOIT_PAGE_SIZE)) FATAL("sandbox Rust GC: a page of %zu bytes", static_cast<size_t>(chunk->size()));
    uword j = count++;
    while (j > 0 && chunks[j - 1]->start() > chunk->start()) {
      chunks[j] = chunks[j - 1];
      j--;
    }
    chunks[j] = chunk;
  }
  return count;
}

// Sorts [n] words in place (heapsort: n log n for thousands of old pages,
// no library call).
static void rust_gen_sort_words(uword* a, uword n) {
  auto sift = [a](uword root, uword end) {
    while (2 * root + 1 < end) {
      uword child = 2 * root + 1;
      if (child + 1 < end && a[child] < a[child + 1]) child++;
      if (a[root] >= a[child]) return;
      uword t = a[root]; a[root] = a[child]; a[child] = t;
      root = child;
    }
  };
  for (uword i = n / 2; i > 0; i--) sift(i - 1, n);
  for (uword end = n; end > 1; end--) {
    uword t = a[0]; a[0] = a[end - 1]; a[end - 1] = t;
    sift(0, end - 1);
  }
}

// E6: the old pages in the protocol's order with their used words and first
// card bytes, and their starts sorted (for rust_gen_is_old).
static void rust_gen_old_tables(Chunk** old, const uword* used, uword no,
                                uword* otab, uword* oused, uword* cdtab, uword* osorted) {
  for (uword p = 0; p < no; p++) {
    otab[p] = old[p]->start();
    oused[p] = used[p];
    cdtab[p] = reinterpret_cast<uword>(GcMetadata::remembered_set_for(otab[p]));
    osorted[p] = otab[p];
  }
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
  if (rust_gen_cuts()) {
    // EXPERIMENTAL cut (TOIT_SANDBOX_GC_CUTS=1, DEVICE-GEN.md section 14):
    // the same sorted array by insertion sort, linear on the old pages'
    // usual near address order (pages kept by a full collection are in
    // address order, promoted pages follow), instead of a heap sort.
    for (uword i = 1; i < no; i++) {
      uword v = osorted[i];
      uword j = i;
      while (j > 0 && osorted[j - 1] > v) {
        osorted[j] = osorted[j - 1];
        j--;
      }
      osorted[j] = v;
    }
    return;
  }
#endif
  rust_gen_sort_words(osorted, no);
}

// E7: where the running stack (the untagged [address], 0: none) is among the
// old pages: page and word offset, or [run_p] = [no] when on none.
static void rust_gen_find_running(const uword* otab, const uword* oused, uword no, uword address,
                                  uword* run_p, uword* run_o) {
  *run_p = no;
  *run_o = 0;
  if (address == 0) return;
  for (uword p = 0; p < no; p++) {
    if (otab[p] <= address && address < otab[p] + (oused[p] << WORD_SHIFT)) {
      *run_p = p;
      *run_o = (address - otab[p]) >> WORD_SHIFT;
      return;
    }
  }
}

// T2: the page list after a minor collection that kept [tn] of the [nf]
// young pages (table order): the old pages, then the kept young pages, which
// become old pages [no ..] with their new tops as used words; the first
// freed young page is returned (the fresh page; not in the list), the others
// freed.
static Chunk* rust_gen_relink(ChunkList* list, Chunk** old, uword* used, uword no,
                              Chunk** young, const uword* tused, uword nf, uword tn) {
  while (list->remove_first() != null) {}
  for (uword p = 0; p < no; p++) list->append(old[p]);
  Chunk* spare = null;
  for (uword i = 0; i < nf; i++) {
    if (i < tn) {
      list->append(young[i]);
      old[no + i] = young[i];
      used[no + i] = tused[i];
    } else if (i == tn) {
      spare = young[i];
    } else {
      ObjectMemory::free_chunk(young[i]);
    }
  }
  return spare;
}

// The old pages before a minor collection, their starts sorted: whether a
// finalizer node's key is old (ObjectHeap::rust_gen_fill_nodes).
struct OldPages {
  const uword* starts;
  uword count;
};

static bool rust_gen_is_old(void* data, HeapObject* key) {
  const OldPages* pages = static_cast<const OldPages*>(data);
  uword address = reinterpret_cast<uword>(key) - Object::HEAP_TAG;
  word low = 0;
  word high = pages->count;
  while (low < high) {
    word mid = (low + high) >> 1;
    if (address < pages->starts[mid]) {
      high = mid;
    } else if (address >= pages->starts[mid] + TOIT_PAGE_SIZE) {
      low = mid + 1;
    } else {
      return true;
    }
  }
  return false;
}

SandboxRustCollector::MinorResult SandboxRustCollector::collect_minor() {
  t_start_ = OS::get_monotonic_time();
  TwoSpaceHeap* heap = heap_;
  ObjectHeap* roots = heap->process_heap_;
  // E6: no object outside the young pages may lie beyond an old page's used
  // words (a reopened tail, or generations off): refused before anything is
  // read or written, whatever the caller's policy decided.
  if (!heap->rust_gen_minor_allowed()) return MINOR_FALLBACK;
  space_->flush();
  uword no = heap->rust_gen_old_count_;
  uword total = 0;
  for (auto chunk : space_->chunk_list_) {
    // The old pages are the list's first ones (rust_gen_after_full and the
    // relinking below keep it so).
    if (total < no && chunk != heap->rust_gen_old_[total]) FATAL("sandbox Rust GC (minor): the page list lost its old prefix");
    total++;
  }
  if (total <= no) return MINOR_FALLBACK;  // No young page.
  nf_ = total - no;
  young_bytes_ = heap->new_space_used() - heap->rust_gen_old_bytes_;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  // After a sweep the used bytes leave out the old pages' fillers
  // (copying_waste_), which rust_gen_old_bytes_ (the old pages' used words)
  // counts.
  young_bytes_ += heap->copying_waste_;
#endif
  RootSlots counter;
  roots->iterate_roots(&counter);
  word nroots = counter.count;
  word ncb = 0;
  // Room for every node (the minor array may leave some VM nodes out).
  word nn = roots->rust_gc_node_count(&ncb);
  // E9: the root array has room for the gathered slots, the slot buffer as
  // many words; at least TOIT_SANDBOX_GC_GEN_ROOM and 1/256 of the old
  // space's words (a workload with more remembered young references falls
  // back to a full collection: correct, slower).
  uword room = Utils::max<uword>(rust_gen_room_min(), (heap->rust_gen_old_bytes_ >> WORD_SHIFT) / 256);
  uword rcap = nroots + room;
  // With the split rule (TOIT_SANDBOX_GC_SPLIT) one byte per old page more:
  // which old pages keep their card bytes (rust_gen_split_keep).
  bool split_on = rust_gen_split_pct() > 0;
  uword kwords = split_on ? (no + WORD_SIZE - 1) / WORD_SIZE : 0;
  uword words = 5 * nf_ + 4 * no + nroots + rcap + room + 6 * Utils::max<word>(nn, 1) + 2 * (nn - ncb);
  words += kwords;
  // The tables are the heap's (kept and grown); if they or the old-page
  // arrays can't grow, nothing was written: a full collection instead.
  if (!heap->rust_gen_reserve(words) || !heap->rust_gen_old_reserve(no + nf_)) return MINOR_FALLBACK;
#ifdef TOIT_GC_DEVICE_STATS
  toit_gc_tick(DEVICE_PH_TABLES);
#endif
  uword* next = heap->rust_gen_tables_;
  auto take = [&](uword n) { uword* result = next; next += n; return result; };
  Chunk** chunks = reinterpret_cast<Chunk**>(take(nf_));
  uword* ftab = take(nf_);
  uword* mtab = take(nf_);
  uword* ltab = take(nf_);
  uword* tused = take(nf_);
  uword* otab = take(no);
  uword* oused = take(no);
  uword* cdtab = take(no);
  uword* osorted = take(no);
  Object*** slots = reinterpret_cast<Object***>(take(nroots));
  uword* values = take(rcap);
  uword* sbuf = take(room);
  uword* nodes = take(6 * Utils::max<word>(nn, 1));
  uword* external = take(2 * (nn - ncb));
  uint8* keep = reinterpret_cast<uint8*>(take(kwords));

  // E1, E3, E8: the young pages in address order (check_ftab checks it),
  // with their mark and line words.
  rust_gen_young_table(&space_->chunk_list_, no, chunks);
  for (uword i = 0; i < nf_; i++) {
    uword start = chunks[i]->start();
    ftab[i] = start;
    mtab[i] = reinterpret_cast<uword>(GcMetadata::mark_bits_for(start));
    ltab[i] = reinterpret_cast<uword>(GcMetadata::cumulative_mark_bits_for(start));
    tused[i] = 0;
  }
  // E6: the old pages in the protocol's order with their used words and
  // their first card bytes.
  rust_gen_old_tables(heap->rust_gen_old_, heap->rust_gen_used_, no, otab, oused, cdtab, osorted);
  OldPages old_pages = { osorted, no };
  // E2: the roots.
  RootSlots recorder;
  recorder.slots = slots;
  roots->iterate_roots(&recorder);
  ASSERT(recorder.count == nroots);
  for (word i = 0; i < nroots; i++) values[i] = reinterpret_cast<uword>(*slots[i]);
  // E4: the finalizer nodes, those of old keys as gfin.rs says (a callback
  // node with the queued kind, a VM node left out).
  nn = roots->rust_gen_node_count(&ncb, rust_gen_is_old, &old_pages);
  roots->rust_gen_fill_nodes(nodes, external, rust_gen_is_old, &old_pages);
  // E7: the running stack (written without a barrier) and where it is
  // among the old pages; run_p == no: it is young, or there is none.
  HeapObject* running = null;
  Task* task = roots->task();
  if (task != null && task->has_stack()) running = task->stack();
  uword run_p;
  uword run_o;
  rust_gen_find_running(otab, oused, no, running == null ? 0 : reinterpret_cast<uword>(running) - Object::HEAP_TAG,
                        &run_p, &run_o);
#ifndef TOIT_EMBEDDED
  verify_minor_before(chunks, nf_, running);
#endif

  word height = program_->global_max_stack_height();
  uword smin = height >= 0
      ? static_cast<uword>(2 * height + RESERVED_STACK_FOR_CALLS + Stack::V2_FRAME_WORDS + Stack::V2_STACK_RESERVE)
      : ~static_cast<uword>(0);
  uword pw = TOIT_PAGE_SIZE / WORD_SIZE;
  uint8* cbase = GcMetadata::remembered_set_for(no > 0 ? otab[0] : ftab[0]);
  // With the split rule the glue reads the slot buffer after the call
  // (rust_gen_split_keep): its entries count up to the first zero word.
  if (split_on) memset(sbuf, 0, room * WORD_SIZE);
#ifdef TOIT_GC_DEVICE_STATS
  toit_gc_tick(DEVICE_PH_CALL);
#endif
  t_call_ = OS::get_monotonic_time();
  uword result = toit_gc_collect_minor(reinterpret_cast<uword*>(ftab[0]), ftab, nf_, pw,
                                       program_->class_bits.data(), program_->class_bits.length(),
                                       Stack::v2_array_word(), reinterpret_cast<uword>(program_->null_object()), smin,
                                       Smi::value(program_->map_class_id()), Smi::value(program_->list_class_id()),
                                       Smi::value(program_->tombstone_class_id()), Smi::value(program_->large_array_class_id()),
                                       mtab, reinterpret_cast<uint32*>(mtab[0]), ltab, reinterpret_cast<uword*>(ltab[0]),
                                       values, nroots, rcap, sbuf, nodes, ncb, nn, tused,
                                       otab, oused, cdtab, no, cbase, run_p, run_o);
  t_return_ = OS::get_monotonic_time();
#ifdef TOIT_GC_DEVICE_STATS
  toit_gc_tick(DEVICE_PH_APPLY);
#endif
  if (result == 0 || result == RUST_MINOR_FULL) {
    // T2: nothing of the heap changed (the real roots, the nodes, the pages,
    // the mark bits); a full collection runs instead.
    buffer_full_ = result == RUST_MINOR_FULL;
    return MINOR_FALLBACK;
  }
  if (result > nf_) FATAL("sandbox Rust GC (minor): %zu pages kept of %zu", static_cast<size_t>(result), static_cast<size_t>(nf_));
  tn_ = result;
  // Split promotion (DENSE.md; T2, in force, GENERATIONAL.md section 9): when
  // aging does not keep the page
  // and the last kept page is filled below the split percentage, the other
  // kept pages are promoted and it stays young. Its card clause for the old
  // pages reads the gathered slots now, right after the write-back (the
  // words gpart::split_cards_ok speaks of), before anything else runs.
  bool split = split_on && !TwoSpaceHeap::rust_gen_age_wanted(tn_, tused[0]) &&
               TwoSpaceHeap::rust_gen_split_wanted(tn_, tused[tn_ - 1]);
  if (split) {
    uword low = chunks[tn_ - 1]->start();
    rust_gen_split_keep(osorted, no, sbuf, room, low, low + (tused[tn_ - 1] << WORD_SHIFT), keep);
  }

  // T2: the roots written back, the verdicts acted on, a sentinel at each
  // kept young page's new top.
  for (word i = 0; i < nroots; i++) *slots[i] = reinterpret_cast<Object*>(values[i]);
  roots->rust_gen_apply_verdicts(nodes, external, rust_gen_is_old, &old_pages);
  for (uword i = 0; i < tn_; i++) {
    if (tused[i] >= pw) FATAL("sandbox Rust GC: page %zu used to its last word", static_cast<size_t>(i));
    write_sentinel_at(chunks[i]->start() + (tused[i] << WORD_SHIFT));
    live_bytes_ += tused[i] << WORD_SHIFT;
  }
#ifndef TOIT_EMBEDDED
  verify_minor_after(chunks, nf_, tn_, tused);
#endif
  // T2: the young pages' mark bits cleared; the old page list followed by
  // the kept young pages in table order; the first freed young page kept
  // empty as the fresh page, the others freed.
#ifdef TOIT_GC_DEVICE_STATS
  toit_gc_tick(DEVICE_PH_MARKCLR);
  heap->device_gc_info_[0] = static_cast<uint32>(nf_);
  heap->device_gc_info_[1] = static_cast<uint32>(no);
  heap->device_gc_info_[2] = static_cast<uint32>(live_bytes_);
  heap->device_gc_info_[3] = static_cast<uint32>(nroots);
  heap->device_gc_info_[4] = 0;
  heap->device_gc_info_[5] = static_cast<uint32>(tn_);
#endif
  for (uword i = 0; i < nf_; i++) GcMetadata::clear_mark_bits_for_chunk(chunks[i]);
#ifdef TOIT_GC_DEVICE_STATS
  toit_gc_tick(DEVICE_PH_PAGES);
#endif
  // Aging (in force, SMALLHEAPS.md section 5): the kept page stays young;
  // no card byte is written.
  if (heap->rust_gen_age(chunks, tused, nf_, tn_)) {
    heap->rust_gen_aged_++;
    heap->rust_gen_aged_bytes_ += live_bytes_;
#ifndef TOIT_EMBEDDED
    verify_minor_aged(chunks[0], tused[0]);
#endif
    t_end_ = OS::get_monotonic_time();
    return MINOR_DONE;
  }
  // Split promotion (DENSE.md; T2, in force, GENERATIONAL.md section 9): kept
  // pages 0 .. tn-2 promoted with
  // their card bytes set, page tn-1 young, the old pages' cards cleared but
  // where a gathered slot refers to that page.
  if (split) {
    heap->rust_gen_split(chunks, tused, nf_, tn_, osorted, keep, &dirty_pages_);
    heap->rust_gen_split_count_++;
    heap->rust_gen_split_young_ += tused[tn_ - 1] << WORD_SHIFT;
    heap->rust_gen_promoted_pages_ += tn_ - 1;
#ifndef TOIT_FREERTOS
    verify_minor_split(chunks, tn_, tused);
#endif
    t_end_ = OS::get_monotonic_time();
    return MINOR_DONE;
  }
  Chunk* spare = rust_gen_relink(&space_->chunk_list_, heap->rust_gen_old_, heap->rust_gen_used_, no,
                                 chunks, tused, nf_, tn_);
  heap->rust_gen_promoted_pages_ += tn_;
  heap->rust_gen_old_count_ = no + tn_;
  heap->rust_gen_old_bytes_ += live_bytes_;
  // T2: the cards of the heap's own pages cleared (nothing is young now):
  // the old pages that had a dirty card, the promoted pages, the fresh one.
  for (uword p = 0; p < no; p++) {
    if (TwoSpaceHeap::rust_gen_clear_cards(heap->rust_gen_old_[p], true)) dirty_pages_++;
  }
  for (uword i = 0; i < tn_; i++) TwoSpaceHeap::rust_gen_clear_cards(chunks[i], false);
  if (spare != null) TwoSpaceHeap::rust_gen_clear_cards(spare, false);
  heap->rust_gen_fresh_page(spare);
  t_end_ = OS::get_monotonic_time();
  return MINOR_DONE;
}

#ifndef TOIT_EMBEDDED
// Verify mode (TOIT_SANDBOX_GC_VERIFY=1), before the call: the remembered-set
// invariant T1's E7 derives (every old object but the running stack that
// holds a young reference has a dirty header card) and the old pages' tiling
// (E6). A violation is a store that missed the barrier.
class RustMinorCardCheck : public RootCallback {
 public:
  RustMinorCardCheck(Program* program, Chunk** young, uword nf) : program_(program), young_(young), nf_(nf) {}
  HeapObject* holder = null;
  bool dirty = false;
  // After an aging collection (verify_minor_aged) rather than before one.
  bool aged = false;
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) {
      Object* value = roots[i];
      if (!is_heap_object(value)) continue;
      uword address = reinterpret_cast<uword>(value) - Object::HEAP_TAG;
      if (!is_young(address) || dirty) continue;
      FATAL("sandbox Rust GC (minor): the old object %p (class %zd, tag %d) holds the young %p in its word %zd,"
            " but its card is clean (%s)",
            holder, static_cast<ssize_t>(Smi::value(holder->class_id())), static_cast<int>(holder->class_tag()), value,
            static_cast<ssize_t>((reinterpret_cast<uword>(&roots[i]) - (reinterpret_cast<uword>(holder) - Object::HEAP_TAG)) >> WORD_SHIFT),
            aged ? "after an aging or split minor collection: a card cleared that the remembered set needs"
                 : "a store without the write barrier");
    }
  }

 private:
  bool is_young(uword address) const {
    word low = 0;
    word high = nf_;
    while (low < high) {
      word mid = (low + high) >> 1;
      if (address < young_[mid]->start()) {
        high = mid;
      } else if (address >= young_[mid]->end()) {
        low = mid + 1;
      } else {
        return true;
      }
    }
    return false;
  }
  Program* program_;
  Chunk** young_;
  uword nf_;
};

// A verify-mode root walk of [object]. In a TOIT_DEBUG build run with
// -Xshrink_stacks_a_lot, Stack::roots_do shrinks every stack it visits in
// place (Stack::shrink_v2_for_gc: a memmove of the used part, fillers
// after), here also an old stack around a minor collection: that is a store
// into the stack, so the stack's header card is marked as the write
// barrier would (verified/gc/SMALLHEAPS.md section 5.6).
static void rust_minor_verify_roots(HeapObject* object, Program* program, RootCallback* cb) {
#ifdef TOIT_DEBUG
  word length = is_stack(object) ? Stack::cast(object)->length() : 0;
  object->roots_do(program, cb);
  if (is_stack(object) && Stack::cast(object)->length() != length) GcMetadata::insert_into_remembered_set(object);
#else
  object->roots_do(program, cb);
#endif
}

void SandboxRustCollector::verify_minor_before(Chunk** chunks, uword nf, HeapObject* running) {
  if (!gc_verify_enabled()) return;
  verify_old_cards(chunks, nf, running, false);
}

// Verify mode, after a minor collection that kept its page young (aging):
// the remembered-set invariant for that page, the running stack included
// (the start of gmut::theorem_minor_chain_aging: rs_ok after the glue; the running stack's
// card was marked by grun::mark_running before the card scan, and the glue
// clears no card byte).
void SandboxRustCollector::verify_minor_aged(Chunk* kept, uword used) {
  if (!gc_verify_enabled()) return;
  USE(used);
  verify_old_cards(&kept, 1, null, true);
}

// Verify mode, after a minor collection that split (DENSE.md): the page list
// is the old records (the promoted pages last among them, each with its new
// top as used words and every card byte set: gpart::promo_cards), then the
// page kept young; and the remembered-set invariant for that page, the
// running stack included, over every old page, the promoted ones too (the
// start of gpart::theorem_minor_chain_split: rs_ok after the glue; a card
// cleared that an old object referring to the young page needs is reported
// here: the card clause gpart::split_cards_ok).
void SandboxRustCollector::verify_minor_split(Chunk** kept, uword tn, const uword* tused) {
  if (!gc_verify_enabled()) return;
  uword no = heap_->rust_gen_old_count_;
  if (no < tn - 1) FATAL("sandbox Rust GC (split): %zu old pages, %zu promoted", static_cast<size_t>(no), static_cast<size_t>(tn - 1));
  uword index = 0;
  for (auto chunk : space_->chunk_list_) {
    Chunk* expected = index < no ? heap_->rust_gen_old_[index] : kept[tn - 1];
    if (index > no || chunk != expected) FATAL("sandbox Rust GC (split): page %zu of the page list is not the expected one", static_cast<size_t>(index));
    index++;
  }
  if (index != no + 1) FATAL("sandbox Rust GC (split): the page list has %zu pages, expected %zu", static_cast<size_t>(index), static_cast<size_t>(no + 1));
  for (uword i = 0; i + 1 < tn; i++) {
    uword p = no - (tn - 1) + i;
    if (heap_->rust_gen_old_[p] != kept[i] || heap_->rust_gen_used_[p] != tused[i]) {
      FATAL("sandbox Rust GC (split): promoted page %zu is not recorded as old page %zu", static_cast<size_t>(i), static_cast<size_t>(p));
    }
    uint8* card = GcMetadata::remembered_set_for(kept[i]->start());
    uint8* card_end = GcMetadata::remembered_set_for(kept[i]->end());
    for (; card < card_end; card++) {
      if (*card == GcMetadata::NO_NEW_SPACE_POINTERS) FATAL("sandbox Rust GC (split): promoted page %zu has a clear card", static_cast<size_t>(i));
    }
  }
  verify_old_cards(&kept[tn - 1], 1, null, true);
}

// Every old object but [skip] that refers into the [nf] pages [young]
// (address order) has a dirty header card; the old pages are tiled.
void SandboxRustCollector::verify_old_cards(Chunk** young, uword nf, HeapObject* skip, bool aged) {
  RustMinorCardCheck checker(program_, young, nf);
  checker.aged = aged;
  HeapObject* running = skip;
  // A sweep's one-word fillers (the combined modes): stepped over, as the
  // card scan does (gscan::scan_page).
  uword filler = reinterpret_cast<uword>(FreeListRegion::single_free_word_header());
  for (uword p = 0; p < heap_->rust_gen_old_count_; p++) {
    uword start = heap_->rust_gen_old_[p]->start();
    uword end = start + (heap_->rust_gen_used_[p] << WORD_SHIFT);
    uword current = start;
    while (current < end) {
      if (*reinterpret_cast<uword*>(current) == filler) {
        current += WORD_SIZE;
        continue;
      }
      HeapObject* object = HeapObject::from_address(current);
      uword size = object->size(program_);
      if (size == 0 || current + size > end) {
        FATAL("sandbox Rust GC (minor): old page %zu is not tiled at %p", static_cast<size_t>(p), reinterpret_cast<void*>(current));
      }
      if (object != running) {
        checker.holder = object;
        checker.dirty = *GcMetadata::remembered_set_for(current) != GcMetadata::NO_NEW_SPACE_POINTERS;
        rust_minor_verify_roots(object, program_, &checker);
      }
      current += size;
    }
  }
}

// Verify mode, after the call: the heap against a whole-heap walk. Every
// page that holds objects now (the old pages, the kept young pages) is
// walked object by object (object starts recorded in the mark bits); every
// reference the runtime holds (roots, finalizer nodes) and every reference
// slot of every object on those pages must be the start of an object below
// its page's top (or outside the heap's pages: the program heap); a slot
// into a freed young page is a dangling reference. Then a reachability walk
// from the roots over the whole heap (old and promoted objects alike) checks
// the same for every object it reaches. Freed space is poisoned.
// (The VM forbids the throwing operator new: plain arrays, no STL.)
struct RustMinorPage {
  uword start;
  uword top;
  uint32* visited;  // One bit per word (the reachability walk).
};

static int rust_minor_page_compare(const void* a, const void* b) {
  uword x = static_cast<const RustMinorPage*>(a)->start;
  uword y = static_cast<const RustMinorPage*>(b)->start;
  return x < y ? -1 : (x > y ? 1 : 0);
}

static RustMinorPage* rust_minor_find(RustMinorPage* pages, uword count, uword address) {
  word low = 0;
  word high = count;
  while (low < high) {
    word mid = (low + high) >> 1;
    RustMinorPage* page = &pages[mid];
    if (address < page->start) {
      high = mid;
    } else if (address >= page->start + TOIT_PAGE_SIZE) {
      low = mid + 1;
    } else {
      return page;
    }
  }
  return null;
}

class RustMinorHeapCheck : public RootCallback {
 public:
  RustMinorHeapCheck(RustMinorPage* pages, uword count, RustMinorPage* freed, uword freed_count)
      : pages_(pages), count_(count), freed_(freed), freed_count_(freed_count) {}
  // The reachability walk: reached objects are pushed here (null: only check).
  HeapObject** worklist = null;
  uword worklist_size = 0;
  uword worklist_capacity = 0;
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) {
      Object* value = roots[i];
      if (!is_heap_object(value)) continue;
      uword address = reinterpret_cast<uword>(value) - Object::HEAP_TAG;
      RustMinorPage* page = rust_minor_find(pages_, count_, address);
      if (page == null) {
        if (rust_minor_find(freed_, freed_count_, address) != null) {
          FATAL("sandbox Rust GC (minor): slot %p holds %p, in a freed young page", roots + i, value);
        }
        continue;  // Outside the heap's pages (the program heap).
      }
      bool ok = address < page->top &&
                (*GcMetadata::mark_bits_for(address) & (1u << ((address >> WORD_SHIFT) & 31))) != 0;
      if (!ok) FATAL("sandbox Rust GC (minor): slot %p holds %p, not an object of the heap", roots + i, value);
      if (worklist == null) continue;
      uword word_index = (address - page->start) >> WORD_SHIFT;
      uint32 bit = 1u << (word_index & 31);
      if ((page->visited[word_index >> 5] & bit) != 0) continue;
      page->visited[word_index >> 5] |= bit;
      if (worklist_size == worklist_capacity) {
        uword capacity = Utils::max<uword>(2 * worklist_capacity, 1024);
        HeapObject** grown = static_cast<HeapObject**>(realloc(worklist, capacity * sizeof(HeapObject*)));
        if (grown == null) FATAL("sandbox Rust GC (minor): verify mode out of memory");
        worklist = grown;
        worklist_capacity = capacity;
      }
      worklist[worklist_size++] = HeapObject::cast(value);
    }
  }

 private:
  RustMinorPage* pages_;
  uword count_;
  RustMinorPage* freed_;
  uword freed_count_;
};

void SandboxRustCollector::verify_minor_after(Chunk** young, uword nf, uword tn, uword* tused) {
  if (!gc_verify_enabled()) return;
  uword no = heap_->rust_gen_old_count_;
  uword count = no + tn;
  uword freed_count = nf - tn;
  uword bitmap_words = TOIT_PAGE_SIZE / WORD_SIZE / 32;
  RustMinorPage* pages = static_cast<RustMinorPage*>(malloc((count + freed_count + 1) * sizeof(RustMinorPage)));
  uint32* bitmaps = static_cast<uint32*>(calloc(count * bitmap_words + 1, sizeof(uint32)));
  if (pages == null || bitmaps == null) FATAL("sandbox Rust GC (minor): verify mode out of memory");
  RustMinorPage* freed = pages + count;
  for (uword p = 0; p < no; p++) {
    uword start = heap_->rust_gen_old_[p]->start();
    pages[p] = {start, start + (heap_->rust_gen_used_[p] << WORD_SHIFT), null};
  }
  for (uword i = 0; i < tn; i++) pages[no + i] = {young[i]->start(), young[i]->start() + (tused[i] << WORD_SHIFT), null};
  for (uword i = tn; i < nf; i++) freed[i - tn] = {young[i]->start(), young[i]->start(), null};
  qsort(pages, count, sizeof(RustMinorPage), rust_minor_page_compare);
  qsort(freed, freed_count, sizeof(RustMinorPage), rust_minor_page_compare);
  for (uword p = 0; p < count; p++) pages[p].visited = bitmaps + p * bitmap_words;
  for (uword i = 0; i < nf; i++) GcMetadata::clear_mark_bits_for_chunk(young[i]);
  // A sweep's one-word fillers (the combined modes, GENSWEEP.md) tile the
  // old pages too, but they are no objects: a reference to one fails the
  // check below (the sweep's own check, verify_sweep).
  uword filler = reinterpret_cast<uword>(FreeListRegion::single_free_word_header());
  for (uword p = 0; p < count; p++) {
    for (uword current = pages[p].start; current < pages[p].top; ) {
      if (*reinterpret_cast<uword*>(current) != filler) {
        *GcMetadata::mark_bits_for(current) |= 1u << ((current >> WORD_SHIFT) & 31);
      }
      uword size = HeapObject::from_address(current)->size(program_);
      if (size == 0 || current + size > pages[p].top) {
        FATAL("sandbox Rust GC (minor): a page is not tiled at %p after the collection", reinterpret_cast<void*>(current));
      }
      current += size;
    }
  }
  // Every reference of the runtime and of every object on every page.
  RustMinorHeapCheck checker(pages, count, freed, freed_count);
  heap_->process_heap_->iterate_roots(&checker);
  heap_->process_heap_->iterate_finalization_roots(&checker);
  for (uword p = 0; p < count; p++) {
    for (uword current = pages[p].start; current < pages[p].top; ) {
      if (*reinterpret_cast<uword*>(current) == filler) {
        current += WORD_SIZE;
        continue;
      }
      HeapObject* object = HeapObject::from_address(current);
      rust_minor_verify_roots(object, program_, &checker);
      current += object->size(program_);
    }
  }
  // The reachability walk from the roots over the whole heap.
  checker.worklist = static_cast<HeapObject**>(malloc(1024 * sizeof(HeapObject*)));
  if (checker.worklist == null) FATAL("sandbox Rust GC (minor): verify mode out of memory");
  checker.worklist_capacity = 1024;
  heap_->process_heap_->iterate_roots(&checker);
  while (checker.worklist_size > 0) {
    HeapObject* object = checker.worklist[--checker.worklist_size];
    rust_minor_verify_roots(object, program_, &checker);
  }
  free(checker.worklist);
  for (uword p = 0; p < count; p++) {
    for (uword current = pages[p].start; current < pages[p].top; ) {
      *GcMetadata::mark_bits_for(current) &= ~(1u << ((current >> WORD_SHIFT) & 31));
      current += HeapObject::from_address(current)->size(program_);
    }
  }
  free(bitmaps);
  free(pages);
  for (uword i = 0; i < nf; i++) {
    uword from = i < tn ? young[i]->start() + (tused[i] << WORD_SHIFT) + WORD_SIZE : young[i]->start();
    for (uword p = from; p < young[i]->end(); p += WORD_SIZE) {
      *reinterpret_cast<uword*>(p) = static_cast<uword>(0xb1b1b1b1b1b1b1b1ULL);
    }
  }
}
#endif  // TOIT_EMBEDDED

void TwoSpaceHeap::rust_gen_print_stats() {
  if (!rust_gen_ && rust_gen_minors_ == 0 && rust_gen_fulls_ == 0) return;
  const char* value = getenv("TOIT_GC_STATS");
  if (value == null || value[0] == '0') return;
  printf("GCGEN2 pid=%d minors=%zu fulls=%zu fallbacks=%zu buffer_full=%zu minor_us=%llu max_minor_us=%llu full_us=%llu"
         " max_full_us=%llu young=%llu promoted=%llu dirty_pages=%llu peak_pages=%zu old_pages=%zu tails=%zu"
         " build_us=%llu call_us=%llu apply_us=%llu max_parts_us=%u,%u,%u"
         " full_why=%zu,%zu,%zu,%zu,%zu,%zu full_live=%llu full_old_before=%llu old_dead=%llu max_full_live=%zu skipped=%zu aged=%zu aged_bytes=%llu"
         " split=%zu split_young=%llu promoted_pages=%llu\n", rust_gen_pid_,
         static_cast<size_t>(rust_gen_minors_), static_cast<size_t>(rust_gen_fulls_),
         static_cast<size_t>(rust_gen_fallbacks_), static_cast<size_t>(rust_gen_buffer_full_),
         static_cast<unsigned long long>(rust_gen_minor_us_), static_cast<unsigned long long>(rust_gen_max_minor_us_),
         static_cast<unsigned long long>(rust_gen_full_us_), static_cast<unsigned long long>(rust_gen_max_full_us_),
         static_cast<unsigned long long>(rust_gen_young_bytes_), static_cast<unsigned long long>(rust_gen_promoted_bytes_),
         static_cast<unsigned long long>(rust_gen_dirty_pages_), static_cast<size_t>(rust_gen_peak_pages_),
         static_cast<size_t>(rust_gen_old_count_), static_cast<size_t>(rust_gen_tails_),
         static_cast<unsigned long long>(rust_gen_build_us_), static_cast<unsigned long long>(rust_gen_call_us_),
         static_cast<unsigned long long>(rust_gen_apply_us_), static_cast<unsigned>(rust_gen_max_parts_[0]), static_cast<unsigned>(rust_gen_max_parts_[1]), static_cast<unsigned>(rust_gen_max_parts_[2]),
         static_cast<size_t>(rust_gen_full_why_[0]), static_cast<size_t>(rust_gen_full_why_[1]), static_cast<size_t>(rust_gen_full_why_[2]),
         static_cast<size_t>(rust_gen_full_why_[3]), static_cast<size_t>(rust_gen_full_why_[4]), static_cast<size_t>(rust_gen_full_why_[5]),
         static_cast<unsigned long long>(rust_gen_full_live_), static_cast<unsigned long long>(rust_gen_full_old_before_),
         static_cast<unsigned long long>(rust_gen_old_dead_), static_cast<size_t>(rust_gen_max_full_live_),
         static_cast<size_t>(rust_gen_skipped_), static_cast<size_t>(rust_gen_aged_),
         static_cast<unsigned long long>(rust_gen_aged_bytes_),
         static_cast<size_t>(rust_gen_split_count_), static_cast<unsigned long long>(rust_gen_split_young_),
         static_cast<unsigned long long>(rust_gen_promoted_pages_));
  fflush(stdout);
}
#endif  // TOIT_SANDBOX_RUST_GC_GEN
#endif  // TOIT_SANDBOX_RUST_GC

// --- TwoSpaceHeap's copying mode ----------------------------------------------

void TwoSpaceHeap::enable_copying_gc() {
  ASSERT(old_space_.is_empty());
  copying_ = true;
#ifdef TOIT_SANDBOX_RUST_GC
  rust_inplace_ = sandbox_rust_gc_selected();
#endif
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  rust_sweep_ = sandbox_rust_sweep_selected();
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  rust_evac_ = sandbox_rust_evacuate_selected();
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // Every page is young until the first collection.
  rust_gen_ = sandbox_rust_minor_selected();
#endif
#ifdef TOIT_SANDBOX_GC_TAIL
  SandboxGcMode gen_mode = sandbox_gc_mode();
  gen_ = gen_mode == SANDBOX_GC_RUST_INPLACE_GEN || gen_mode == SANDBOX_GC_RUST_INPLACE_GEN_ALL;
  const char* nursery = getenv("TOIT_SANDBOX_GC_NURSERY");
  if (nursery != null && atol(nursery) > 0) gen_nursery_pages_ = static_cast<uword>(atol(nursery));
  const char* nursery_pct = getenv("TOIT_SANDBOX_GC_NURSERY_PCT");
  if (nursery_pct != null && atol(nursery_pct) > 0) gen_nursery_pct_ = static_cast<uword>(atol(nursery_pct));
#endif
#if defined(TOIT_SANDBOX_RUST_GC_SWEEP) && defined(TOIT_SANDBOX_GC_TAIL)
  // The sweeping full collection is not designed for the generational modes
  // (a minor collection over swept pages: SWEEP.md stage S3). The selection
  // gives one mode per run; this refuses any future mode that sets both.
  if (gen_ && rust_sweep_) FATAL("sandbox GC: the sweep modes do not combine with the generational modes");
#endif
#ifndef TOIT_EMBEDDED
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
  inplace_ = sandbox_inplace_gc_selected();
#endif
  const char* budget = getenv("TOIT_SANDBOX_GC_BUDGET");
  if (budget != null && atol(budget) > 0) copying_page_budget_ = static_cast<uword>(atol(budget));
  const char* stress = getenv("TOIT_SANDBOX_GC_STRESS");
  if (stress != null) {
    long window = atol(stress);
    if (window > 0) {
      // The window is first cut after the first collection: the heap is
      // still being set up (the first task) when this is called.
      copying_stress_window_ = Utils::round_up(static_cast<uword>(window), WORD_SIZE);
    }
  }
#endif
}

void TwoSpaceHeap::copying_cut_window() {
  if (copying_stress_window_ == 0 || semi_space_.chunk_list_.is_empty()) return;
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // The current page is an old one (closed at its top, rust_gen_fresh_page):
  // no window into its tail.
  if (rust_gen_ && copying_pages_since_gc_ == 0 && rust_gen_active()) return;
#endif
  uword end = copying_current_chunk()->end();
  uword limit = semi_space_.top_ + copying_stress_window_;
  semi_space_.limit_ = (limit < end && limit > semi_space_.top_) ? limit : end;
}

uword TwoSpaceHeap::copying_allocate_slow(uword size) {
  // No page holds the object and its sentinel (written so that the sum
  // can't wrap: a size within SENTINEL_SIZE of the word's top took a page
  // and then failed in it).
  if (size >= static_cast<uword>(TOIT_PAGE_SIZE) - SENTINEL_SIZE) return 0;
  if (copying_stress_window_ != 0 && !semi_space_.chunk_list_.is_empty()) {
    // Test mode: outside a retry every allocation beyond the window asks
    // for a collection; in a retry the window moves on in the same page.
    if (!process_heap_->retrying_primitive()) return 0;
    Chunk* current = copying_current_chunk();
    bool current_old = false;
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    // Never into the tail of an old page (rust_gen_fresh_page).
    current_old = rust_gen_ && copying_pages_since_gc_ == 0 && rust_gen_active();
#endif
    if (!current_old && current->end() - semi_space_.top_ > size) {
      semi_space_.limit_ = current->end();
      uword result = semi_space_.try_allocate(size);
      copying_cut_window();
      return result;
    }
  }
  if (copying_page_budget_ != 0 && copying_pages_since_gc_ >= copying_page_budget_ &&
      !process_heap_->retrying_primitive()) {
    return 0;  // Collect before growing further.
  }
#ifdef TOIT_SANDBOX_RUST_GC
  if (rust_tail_chunk_ != null && rust_tail_chunk_->end() - rust_tail_top_ > size) {
    // After a collection that kept the spare page, the spare page is now too
    // full for this object: reopen the closed tail of the page before it
    // (rust_gc_reuse_tail). No page is taken: the heap's size is unchanged.
    semi_space_.flush();
    copying_closed_used_ += semi_space_.top_ - copying_current_chunk()->start();
    copying_closed_used_ -= rust_tail_top_ - rust_tail_chunk_->start();
    copying_current_ = rust_tail_chunk_;
    semi_space_.top_ = rust_tail_top_;
    semi_space_.limit_ = rust_tail_chunk_->end();
    rust_tail_chunk_ = null;
    rust_gc_tails_reopened.fetch_add(1, std::memory_order_relaxed);
    uword result = semi_space_.try_allocate(size);
    copying_cut_window();
    return result;
  }
#endif
  word room = max_external_allocation();
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // The window is closed at the last old page's top (rust_gen_fresh_page)
  // and the object with its sentinel fits that page's tail: where the fresh
  // page is not taken (below: the heap's room, the collector's tables, the
  // page provider), the allocation goes on in that tail.
  bool old_tail_fits = rust_gen_ && copying_pages_since_gc_ == 0 && rust_gen_active() &&
                       !semi_space_.chunk_list_.is_empty() && copying_current_chunk()->end() - semi_space_.top_ > size;
  if ((room < TOIT_PAGE_SIZE || rust_gen_test_limit_) && old_tail_fits) {
    // The heap can't take a fresh page (max_external_allocation leaves less
    // than a page: its limit, its quota or the sandbox heap floor; or the
    // hosts' test knob) and the window is closed at the last old page's
    // top (rust_gen_fresh_page): allocate
    // in that page's tail, as the proved collector without generations
    // does. Its objects are then not all old: the next collection is a full
    // one, and no minor collection runs before a full collection that ran
    // (rust_gen_after_full, rust_gen_minor_allowed).
    if (rust_gen_test_limit_) {
      // The test knob: the full collection after this reopening is skipped.
      rust_gen_test_limit_ = false;
      rust_gen_test_skip_ = true;
    }
    rust_gen_full_next_ = true;
    rust_gen_next_why_ = RUST_GEN_WHY_PAGE;
    rust_gen_tails_++;
    semi_space_.limit_ = copying_current_chunk()->end();
    uword result = semi_space_.try_allocate(size);
    copying_cut_window();
    return result;
  }
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
  if (rust_gen_ && room >= TOIT_PAGE_SIZE && rust_gen_active() &&
      rust_gen_young_taken() >= rust_gen_young_pages() && !process_heap_->retrying_primitive()) {
#else
  if (rust_gen_ && room >= TOIT_PAGE_SIZE && rust_gen_active() &&
      copying_pages_since_gc_ >= rust_gen_young_pages() && !process_heap_->retrying_primitive()) {
#endif
    return 0;  // The young space is full: a minor collection (TwoSpaceHeap::collect).
  }
#endif
#ifdef TOIT_SANDBOX_GC_TAIL
  if (gen_) {
    if (room < TOIT_PAGE_SIZE) {
      gen_full_wanted_ = true;  // The limit: the old space has grown by its factor.
    } else if (copying_pages_since_gc_ >= Utils::max(gen_nursery_pages_, gen_old_used_ / 100 * gen_nursery_pct_ / TOIT_PAGE_SIZE) &&
               !process_heap_->retrying_primitive()) {
      return 0;  // The nursery is full: a minor collection.
    }
  }
#endif
  if (room < TOIT_PAGE_SIZE) {
    // Over the limit (-1) or too close: collect.
#ifdef TOIT_SANDBOX_RUST_GC
    // Which bound asked for it (diagnostic, the heartbeat's [rust-gc]): the
    // heap's own limit (ObjectHeap::max_external_allocation: twice the
    // heap after the last collection, or the quota) or the sandbox heap
    // floor (Process::sandbox_heap_room).
    if (rust_inplace_) {
      word heap_room = process_heap_->max_external_allocation();
      if (heap_room < TOIT_PAGE_SIZE) {
        rust_gc_by_limit.fetch_add(1, std::memory_order_relaxed);
        rust_gc_why_ = WHY_LIMIT;
      } else {
        rust_gc_by_floor.fetch_add(1, std::memory_order_relaxed);
        rust_gc_why_ = WHY_FLOOR;
        // The trusted heaps' page pool gives its pages back when a
        // sandboxed heap is refused at the floor (if so configured).
        if (rust_pool_size.load(std::memory_order_relaxed) > 0 && rust_pool_knobs().floor_release && !rust_pool_knobs().reserve) rust_pool_trim(true, &rust_pool_floor);
        if (rust_gc_cross_due()) {
          rust_cross_requested_ = true;
          rust_gc_cross_requests.fetch_add(1, std::memory_order_relaxed);
        }
      }
    }
#endif
    return 0;
  }
#ifdef TOIT_SANDBOX_RUST_GC
  if (rust_inplace_ && !process_heap_->retrying_primitive() && process()->policy()->is_untrusted() &&
      rust_gc_collect_first(copying_pages_since_gc_)) {
    // Near the growth mark: collect before growing further (the growth
    // budget, rust_gc_collect_first). Sandboxed heaps only, like the floor
    // itself (Process::sandbox_heap_room): a trusted heap collected by the
    // proved collector (TOIT_SANDBOX_GC=rust-inplace-all, Kconfig
    // TOIT_SANDBOX_RUST_GC_ALL) grows up to its own limit, as a trusted
    // heap of the generational collector does, or to its growth target
    // (rust_gc_trusted_collect_first, below).
    rust_gc_by_soft.fetch_add(1, std::memory_order_relaxed);
    rust_gc_why_ = WHY_SOFT;
    return 0;
  }
  if (rust_inplace_ && !process_heap_->retrying_primitive() && !process()->policy()->is_untrusted() &&
      rust_gc_trusted_collect_first(rust_gc_kind(process()), this->size(), copying_pages_since_gc_)) {
    // A trusted heap at its growth target (rust_gc_trusted_collect_first):
    // collect before growing further; the retry grows if it must.
    rust_gc_by_growth.fetch_add(1, std::memory_order_relaxed);
    rust_gc_why_ = WHY_GROWTH;
    return 0;
  }
  if (rust_inplace_) {
    // The proved collector's tables for one page more (rust_gc_tables_):
    // grown here, where a page is allocated anyway, so that a collection
    // allocates nothing. Without them the page is not added either, except
    // in trusted processes (rust_gc_tables_optional).
    uword pages = 1;
    for (auto chunk : semi_space_.chunk_list_) {
      USE(chunk);
      pages++;
    }
    if (!rust_gc_reserve(rust_gc_table_words(pages))) {
      if (!rust_gc_tables_optional(process())) {
#ifdef TOIT_SANDBOX_RUST_GC_GEN
        if (old_tail_fits) {
          // No page without its tables, but the last old page's tail needs
          // neither a page nor a table growth: reopened as for a page the
          // system heap refuses (below; no bytes were closed yet).
          rust_gen_full_next_ = true;  // E6, as below.
          rust_gen_next_why_ = RUST_GEN_WHY_PAGE;
          rust_gen_tails_++;
          rust_gc_why_ = WHY_NOPAGE;  // A refused page: the reason of the full collection owed (rust_sweep_decide).
          semi_space_.limit_ = copying_current_chunk()->end();
          uword result = semi_space_.try_allocate(size);
          copying_cut_window();
          return result;
        }
#endif
        report_malloc_failed();
        rust_gc_why_ = WHY_NOPAGE;
        return 0;
      }
      rust_gc_tab_soft[rust_gc_kind(process())].fetch_add(1, std::memory_order_relaxed);
    }
  }
#endif
  if (!semi_space_.chunk_list_.is_empty()) {
    semi_space_.flush();
    copying_closed_used_ += semi_space_.top_ - copying_current_chunk()->start();
  }
  Chunk* chunk = null;
#ifdef TOIT_SANDBOX_RUST_GC
  // A trusted heap's next page comes from the page pool if it has one
  // (rust_pool_take); in reserve mode (rust_pool_knobs().reserve) only when
  // the system heap can't supply one.
  bool pool_heap = rust_inplace_ && !process()->policy()->is_untrusted();
  if (pool_heap && !rust_pool_knobs().reserve && rust_pool_size.load(std::memory_order_relaxed) > 0) {
    chunk = rust_pool_take(&semi_space_);
  }
  if (chunk == null)
#endif
  chunk = ObjectMemory::allocate_chunk(&semi_space_, TOIT_PAGE_SIZE);
#ifdef TOIT_SANDBOX_RUST_GC
  if (chunk == null && pool_heap && rust_pool_size.load(std::memory_order_relaxed) > 0) {
    chunk = rust_pool_take(&semi_space_);
    if (chunk != null) rust_pool_rescued.fetch_add(1, std::memory_order_relaxed);
  }
#endif
  if (chunk == null) {
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    // The system heap (or the page pool) refused the fresh page while the
    // window is closed at the last old page's top (rust_gen_fresh_page):
    // allocate in that page's tail, as at the heap's limit and with the
    // tables refused above (T2 with E6: no page is added; the next
    // collection is a full one and no minor collection runs before it,
    // rust_gen_minor_allowed). Without this a
    // heap whose last collection left room in its last page failed the
    // allocation (in the system process: a restart) whenever the system
    // heap had no free page (verified/gc/DEVICE-GEN.md section 28; hosts
    // and devices). The reason stays a refused page, as without the
    // reopening: the full collection owed is one after a refused page
    // (rust_sweep_decide): it compacts (a bound), except a trusted heap's
    // under the bound rule 2, which sweeps or compacts by the waste rule; it
    // never asks the system heap for target pages.
    if (old_tail_fits) {
      copying_closed_used_ -= semi_space_.top_ - copying_current_chunk()->start();
      rust_gen_full_next_ = true;  // E6: the reopened tail's objects are not all old.
      rust_gen_next_why_ = RUST_GEN_WHY_PAGE;
      rust_gen_tails_++;
      rust_gc_why_ = WHY_NOPAGE;
      semi_space_.limit_ = copying_current_chunk()->end();
      uword result = semi_space_.try_allocate(size);
      copying_cut_window();
      return result;
    }
#endif
    report_malloc_failed();
#ifdef TOIT_SANDBOX_GC_TAIL
    gen_full_wanted_ = true;
#endif
#ifdef TOIT_SANDBOX_RUST_GC
    rust_gc_why_ = WHY_NOPAGE;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
    // EXPERIMENTAL (TOIT_SANDBOX_GC_PAGE_MINOR=1, DEVICE-GEN.md stage 7): the
    // system heap refused a young page while no full collection is owed and
    // the young space has pages: the next collection may be a minor one
    // (it frees the young pages' garbage and keeps the first freed page as
    // the fresh one). E6 is untouched: no old page was allocated into (the
    // flag stays set when a tail was reopened since the last full
    // collection), and a minor collection that can't run falls back to a
    // full one as before.
    bool page_minor = rust_gen_page_minor() && !rust_gen_full_next_ && copying_pages_since_gc_ > 0 &&
                      rust_gen_active();
#endif
    rust_gen_full_next_ = true;  // No page: the next collection is a full one.
    rust_gen_next_why_ = RUST_GEN_WHY_PAGE;
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
    if (page_minor) rust_gen_full_next_ = false;
#endif
#endif
    return 0;
  }
  copying_pages_since_gc_++;
  semi_space_.chunk_list_.append(chunk);
  copying_current_ = null;  // The new page is the last one.
  semi_space_.top_ = chunk->start();
  semi_space_.limit_ = chunk->end();
  write_sentinel_at(semi_space_.top_);
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
  if (stats_ != null) stats_->note_pages(this->size() / TOIT_PAGE_SIZE);
#endif
  uword result = semi_space_.try_allocate(size);
  copying_cut_window();
  return result;
}

#ifdef TOIT_SANDBOX_GC_PROTOTYPES
// --- Statistics (TOIT_SANDBOX_GC_PROTOTYPES) ----------------------------------

bool GcStats::enabled() {
#ifdef TOIT_EMBEDDED
  return false;
#else
  static int enabled = -1;
  if (enabled < 0) {
    const char* value = getenv("TOIT_GC_STATS");
    enabled = (value != null && value[0] != '\0' && strcmp(value, "0") != 0) ? 1 : 0;
  }
  return enabled == 1;
#endif
}

uint64 GcStats::instructions() {
#if defined(TOIT_LINUX)
  static thread_local int fd = -2;
  if (fd == -2) {
    struct perf_event_attr attr;
    memset(&attr, 0, sizeof(attr));
    attr.type = PERF_TYPE_HARDWARE;
    attr.size = sizeof(attr);
    attr.config = PERF_COUNT_HW_INSTRUCTIONS;
    attr.exclude_kernel = 1;
    attr.exclude_hv = 1;
    fd = static_cast<int>(syscall(__NR_perf_event_open, &attr, 0, -1, -1, 0));
  }
  if (fd < 0) return 0;
  uint64 count = 0;
  if (read(fd, &count, sizeof(count)) != sizeof(count)) return 0;
  return count;
#else
  return 0;
#endif
}

void GcStats::record_inplace(uword pages_before, uword pages_after, uword live, uword moved, uword rescans, uword depth) {
  inplace_gcs++;
  live_bytes += live;
  if (live > max_live_bytes) max_live_bytes = live;
  moved_bytes += moved;
  mark_rescans += rescans;
  if (depth > max_mark_depth) max_mark_depth = depth;
  if (pages_before > max_from_pages) max_from_pages = pages_before;
  if (pages_after > max_kept_pages) max_kept_pages = pages_after;
  note_pages(pages_before);
}

void GcStats::record_copying(uword from_pages, uword to_pages, uword copied, uword waste) {
  copying_gcs++;
  copied_bytes += copied;
  if (copied > max_copied_bytes) max_copied_bytes = copied;
  if (to_pages > max_to_pages) max_to_pages = to_pages;
  if (from_pages > max_from_pages) max_from_pages = from_pages;
  if (from_pages > 0) {
    int ratio = static_cast<int>(to_pages * 1000 / from_pages);
    if (ratio > max_to_over_from) max_to_over_from = ratio;
  }
  to_space_waste += waste;
  note_pages(from_pages + to_pages);
}

#endif  // TOIT_SANDBOX_GC_PROTOTYPES

// --- Heap dumps for the differential test of the proved collector -----------

#if defined(TOIT_SANDBOX_GC_PROTOTYPES) && !defined(TOIT_EMBEDDED)
// With TOIT_GC_DUMP=DIR, every copying collection writes the heap before it
// (DIR/gc-OSPID-PID-N-before.bin) and after it (-after.bin), up to
// TOIT_GC_DUMP_MAX (default 50) collections per process: the pages, the
// root values (ObjectHeap::iterate_roots) and what is needed to read the
// objects (word size, page bytes, the stack array word, the null object's
// address, the class bits). verified/gc/tests/difftest.rs runs the proved
// collector on each "before" and compares its result with "after" up to
// renumbering. Host only, test only.

// Writes each root value as it is visited; the count goes before them.
class RootRecorder : public RootCallback {
 public:
  explicit RootRecorder(FILE* file) : file_(file) {
    count_position_ = ftell(file_);
    uint64 zero = 0;
    fwrite(&zero, sizeof(zero), 1, file_);
  }
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) {
      uint64 v64 = reinterpret_cast<uword>(roots[i]);
      fwrite(&v64, sizeof(v64), 1, file_);
      count_++;
    }
  }
  void write() {
    long end = ftell(file_);
    fseek(file_, count_position_, SEEK_SET);
    fwrite(&count_, sizeof(count_), 1, file_);
    fseek(file_, end, SEEK_SET);
  }

 private:
  FILE* file_;
  long count_position_ = 0;
  uint64 count_ = 0;
};

static void write_u64(FILE* file, uint64 v) {
  fwrite(&v, sizeof(v), 1, file);
}

static int os_pid() {
#if defined(TOIT_LINUX)
  return static_cast<int>(getpid());
#else
  return 0;
#endif
}

static int gc_dump_max() {
  const char* max = getenv("TOIT_GC_DUMP_MAX");
  return max != null ? atoi(max) : 50;
}

void TwoSpaceHeap::dump_copying_heap(const char* phase) {
  const char* dir = getenv("TOIT_GC_DUMP");
  if (dir == null || copying_dump_count_ >= gc_dump_max()) return;
  Process* owner = process();
  char path[512];
  snprintf(path, sizeof(path), "%s/gc-%d-%d-%d-%s.bin", dir, os_pid(),
           owner != null ? owner->id() : -1, copying_dump_count_, phase);
  FILE* file = fopen(path, "wb");
  if (file == null) return;
  semi_space_.flush();
  write_u64(file, 0x31444347544f4954ULL);  // "TOITGCD1".
  write_u64(file, WORD_SIZE);
  write_u64(file, Stack::v2_array_word());
  write_u64(file, reinterpret_cast<uword>(program_->null_object()));
  word classes = program_->class_bits.length();
  write_u64(file, classes);
  for (word i = 0; i < classes; i++) write_u64(file, static_cast<uint16>(program_->class_bits[i]));
  uint64 pages = 0;
  for (auto chunk : semi_space_.chunk_list_) {
    USE(chunk);
    pages++;
  }
  write_u64(file, pages);
  for (auto chunk : semi_space_.chunk_list_) {
    bool last = chunk == semi_space_.chunk_list_.last();
    uword used = last ? semi_space_.top_ - chunk->start() : chunk->end() - chunk->start();
    write_u64(file, chunk->start());
    write_u64(file, chunk->end() - chunk->start());
    write_u64(file, used);
    fwrite(reinterpret_cast<void*>(chunk->start()), 1, chunk->end() - chunk->start(), file);
  }
  RootRecorder roots(file);
  process_heap_->iterate_roots(&roots);
  roots.write();
  // The finalizer nodes: list, kind, node, key, lambda (null for VM nodes).
  long count_position = ftell(file);
  uint64 zero = 0;
  fwrite(&zero, sizeof(zero), 1, file);
  struct NodeWriter { FILE* file; uint64 count; } writer = { file, 0 };
  process_heap_->dump_finalizer_nodes(&writer, [](void* context, int list, int kind, void* node, Object* key, Object* lambda) {
    auto w = static_cast<NodeWriter*>(context);
    write_u64(w->file, list);
    write_u64(w->file, kind);
    write_u64(w->file, reinterpret_cast<uword>(node));
    write_u64(w->file, reinterpret_cast<uword>(key));
    write_u64(w->file, reinterpret_cast<uword>(lambda));
    w->count++;
  });
  long end = ftell(file);
  fseek(file, count_position, SEEK_SET);
  write_u64(file, writer.count);
  fseek(file, end, SEEK_SET);
  // The room a shrunk stack keeps above its records (Stack::shrink_v2_for_gc):
  // the proved collector's Ctx::smin.
  word height = program_->global_max_stack_height();
  uint64 smin = (program_->is_format2() && height >= 0)
      ? static_cast<uint64>(2 * height + RESERVED_STACK_FOR_CALLS + Stack::V2_FRAME_WORDS + Stack::V2_STACK_RESERVE)
      : static_cast<uint64>(UINTPTR_MAX);
  write_u64(file, smin);
  // The class ids of maps, lists, tombstones and large arrays (weak maps).
  write_u64(file, Smi::value(program_->map_class_id()));
  write_u64(file, Smi::value(program_->list_class_id()));
  write_u64(file, Smi::value(program_->tombstone_class_id()));
  write_u64(file, Smi::value(program_->large_array_class_id()));
  fclose(file);
}
#endif

GcType TwoSpaceHeap::collect(bool try_hard) {
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
  if (stats_ == null && GcStats::enabled()) stats_ = _new GcStats();
  bool stats = stats_ != null;
  uint64 instructions = 0;
  uint64 start_us = 0;
  if (stats) {
    Process* owner = process();
    if (owner != null) {
      stats_->pid = owner->id();
      stats_->untrusted = owner->policy()->is_untrusted();
    }
    stats_->copying = copying_;
#ifndef TOIT_EMBEDDED
    stats_->inplace = inplace_;
#endif
#ifdef TOIT_SANDBOX_RUST_GC
    stats_->rust_inplace = rust_inplace_;
    if (rust_inplace_) stats_->inplace = true;
#endif
#ifdef TOIT_SANDBOX_GC_TAIL
    stats_->gen = gen_;
    stats_->gen_nursery_pages = gen_nursery_pages_;
#endif
    stats_->note_pages(size() / TOIT_PAGE_SIZE);
    start_us = OS::get_monotonic_time();
    instructions = GcStats::instructions();
  }
#endif
  GcType type;
  if (copying_) {
    malloc_failed_ = false;
    total_bytes_allocated_.fetch_add(new_space_used(), std::memory_order_relaxed);
#ifdef TOIT_SANDBOX_GC_TAIL
    // The tail-nursery prototype: a minor collection unless the heap is at
    // its limit, a page could not be had, or the caller tries hard.
    if (gen_ && !try_hard && !gen_full_wanted_ && copying_current_ == null) {
      type = gen_minor_collect();
      copying_pages_since_gc_ = 0;
      copying_cut_window();
      total_bytes_allocated_.fetch_sub(new_space_used(), std::memory_order_relaxed);
      goto done;
    }
    uword gen_used_before = gen_ ? new_space_used() : 0;
    uword gen_old_before = gen_ ? gen_old_used_ : 0;
#endif
#ifdef TOIT_SANDBOX_RUST_GC
    if (rust_inplace_) {
#if defined(TOIT_SANDBOX_GC_PROTOTYPES) && !defined(TOIT_EMBEDDED)
      dump_copying_heap("before");
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
      int64 gen_start = 0;
      int gen_why = RUST_GEN_WHY_OFF;
      uword rust_old_before = 0;
      // The pages taken since the last collection, for a full collection
      // that is skipped (rust_gen_after_full).
      uword gen_pages_since = copying_pages_since_gc_;
      if (rust_gen_) {
        if (rust_gen_pid_ < 0 && process() != null) rust_gen_pid_ = process()->id();
        rust_gen_peak_pages_ = Utils::max<uword>(rust_gen_peak_pages_, size() / TOIT_PAGE_SIZE);
        gen_start = OS::get_monotonic_time();
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
        // EXPERIMENTAL (TOIT_SANDBOX_GC_GEN_TABLES_FREE): a collection that
        // tries hard is a full one; the minor tables go back first.
        if (try_hard && rust_gen_tables_free() >= 1) rust_gen_drop_tables();
#endif
        // A minor collection unless the heap is at its limit (the old space
        // has doubled since the last full collection), the last minor freed
        // too little, a page could not be had, or the caller tries hard.
        bool minor = !try_hard && rust_gen_minor_allowed() && max_external_allocation() >= TOIT_PAGE_SIZE;
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
        // EXPERIMENTAL prototype (knob TOIT_SANDBOX_GC_QUOTA_MINOR=1, off by
        // default; verified/gc/DEVICE-GEN.md section 15): a sandboxed heap at
        // its quota with aging on and a young space of one page (the aged
        // page or the spare page) collects it with a minor collection
        // first; the retry's collection tries hard as before. No page is
        // added: a minor collection keeps at most its young pages.
        if (!minor && !try_hard && rust_gen_quota_minor() && rust_gen_age_pct() > 0 && copying_pages_since_gc_ == 1 &&
            rust_gen_minor_allowed() && process() != null && process()->policy()->is_untrusted()) {
          minor = true;
        }
        // EXPERIMENTAL (TOIT_SANDBOX_GC_LIMIT_MINOR=1, DEVICE-GEN.md stage
        // 7): a trusted heap at its limit runs a minor collection while its
        // OLD space (old pages and external memory) and one more page are
        // within the limit, as the C++ collector scavenges at any heap size
        // and collects its old space only when the old space reaches the
        // limit. Not trying hard, E6 holding (rust_gen_minor_allowed), young
        // pages present; the limit itself is not raised (the young space
        // counts toward it, so at the limit the young space is the pages
        // the limit leaves). =2 also for a heap collected for another
        // process (Scheduler::scan_gc_targets) whatever its limit.
        if (!minor && !try_hard && rust_gen_limit_minor() != 0 && rust_gen_minor_allowed() &&
            copying_pages_since_gc_ > 0 && process() != null && !process()->policy()->is_untrusted()) {
          uword old = rust_gen_old_count_ * TOIT_PAGE_SIZE + process_heap_->external_memory();
          word limit = process_heap_->limit();
          if (limit > 0 && old + TOIT_PAGE_SIZE <= static_cast<uword>(limit)) minor = true;
          if (rust_gen_limit_minor() == 2 && process()->is_suspended()) minor = true;
        }
#endif
        // Test knob TOIT_SANDBOX_GC_GEN_FULL_EVERY=N: every N-th collection
        // that would be a minor one is a full one, not trying hard (so that
        // the sweep modes' policy decides its kind: with
        // TOIT_SANDBOX_GC_SWEEP_FORCE=cycle, sweeps, evacuations and
        // compactions in turn).
        if (minor && rust_gen_full_every_due()) minor = false;
        // Why a full collection (GCGEN2 statistics).
        gen_why = try_hard ? RUST_GEN_WHY_HARD
            : rust_gen_full_next_ ? rust_gen_next_why_
            : !rust_gen_active() ? RUST_GEN_WHY_OFF
            : RUST_GEN_WHY_LIMIT;
        rust_old_before = rust_gen_old_bytes_;
        if (minor) {
          gen_why = RUST_GEN_WHY_FALLBACK;
          SandboxRustCollector minor_collector(this);
          if (minor_collector.collect_minor() == SandboxRustCollector::MINOR_DONE) {
#ifdef TOIT_GC_DEVICE_STATS
            toit_gc_tick(DEVICE_PH_POST);
#endif
            uint64 us = OS::get_monotonic_time() - gen_start;
            rust_gen_minors_++;
            rust_gen_minor_us_ += us;
            rust_gen_build_us_ += minor_collector.build_us();
            rust_gen_call_us_ += minor_collector.call_us();
            rust_gen_apply_us_ += minor_collector.apply_us();
            if (us > rust_gen_max_minor_us_) {
              rust_gen_max_minor_us_ = us;
              rust_gen_max_parts_[0] = minor_collector.build_us();
              rust_gen_max_parts_[1] = minor_collector.call_us();
              rust_gen_max_parts_[2] = minor_collector.apply_us();
            }
            uword young = minor_collector.young_bytes();
            uword kept = minor_collector.live_bytes();
            rust_gen_young_bytes_ += young;
            rust_gen_promoted_bytes_ += kept;
            rust_gen_dirty_pages_ += minor_collector.dirty_pages();
            // The "freed too little" rule (stage C: 25 %), off by default
            // since stage F (TOIT_SANDBOX_GC_GEN_FREED_PCT; GENERATIONAL.md
            // section 16): a minor collection that freed less than that
            // share of the young space makes the next collection a full one.
            word freed_pct = rust_gen_freed_pct();
            if (freed_pct > 0 && (kept >= young || (young - kept) * 100 < young * static_cast<uword>(freed_pct))) {
              rust_gen_full_next_ = true;
              rust_gen_next_why_ = RUST_GEN_WHY_FREED;
            }
            // The test knob: the next page request takes the heap's limit as
            // reached when this minor collection closed the window at the
            // last old page's top (rust_gen_test_limit_).
            if (copying_pages_since_gc_ == 0 && rust_gen_tail_skip_mode()) rust_gen_test_limit_ = true;
            if (Flags::tracegc) {
              printf("[sandbox rust minor gc %d: young %zu -> %zu bytes in %zu of %zu pages, old %zu pages, %llu us]\n",
                     rust_gen_pid_, static_cast<size_t>(young), static_cast<size_t>(kept),
                     static_cast<size_t>(minor_collector.pages_after()), static_cast<size_t>(minor_collector.pages_before()),
                     static_cast<size_t>(rust_gen_old_count_), static_cast<unsigned long long>(us));
            }
            rust_gc_why_ = WHY_NONE;
            copying_cut_window();
            total_bytes_allocated_.fetch_sub(new_space_used(), std::memory_order_relaxed);
#ifdef TOIT_GC_DEVICE_STATS
            device_gc_kind_ = 3;  // src/heap.cc, DEVICE_GC_MINOR.
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
            if (rust_gen_tables_free() == 2) rust_gen_drop_tables();
#endif
            type = NEW_SPACE_GC;
            goto done;
          }
          rust_gen_fallbacks_++;
          if (minor_collector.buffer_full()) rust_gen_buffer_full_++;
        }
      }
#endif
      SandboxRustCollector collector(this);
      int kind = rust_gc_kind(process());
      // Why this collection (diagnostics, [rust-gc-why]) and what the heap
      // allocated since the last one.
      int why = rust_gc_why_;
      rust_gc_why_ = WHY_NONE;
      if (try_hard) {
        why = WHY_HARD;
      } else if (why == WHY_NONE) {
        if (process_heap_->system_refused_memory()) {
          why = WHY_OOM;
        } else if (process_heap_->max_external_allocation() < TOIT_PAGE_SIZE) {
          why = WHY_EXT;
        } else {
          why = WHY_OTHER;
        }
      }
      uword used_before = used();
      uword external = process_heap_->external_memory();
      if (kind != PrimitivePolicy::UNTRUSTED) {
        // The trusted heaps' page pool (rust_pool_put): a collection that
        // tries hard gives memory back, the others may keep their freed
        // pages.
        if (try_hard && !rust_pool_knobs().keep_hard && !rust_pool_knobs().reserve) {
          if (rust_pool_size.load(std::memory_order_relaxed) > 0) rust_pool_trim(true, &rust_pool_hard);
        } else {
          rust_pool_tick();
          collector.set_retain(rust_pool_knobs().pages > 0);
        }
      }
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
      if (rust_sweep_) collector.set_sweep(rust_sweep_decide(try_hard, why));
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
      if (rust_sweep_ && rust_sweep_reason_ == SWEEP_EVAC) collector.set_evacuate(true);
#endif
      int core = rust_gc_core();
      int64 rust_start = OS::get_monotonic_time();
      collector.collect();
#ifdef TOIT_GC_DEVICE_STATS
      toit_gc_tick(DEVICE_PH_POST);
#endif
#ifdef TOIT_GC_DEVICE_STATS
      // src/heap.cc, DEVICE_GC_COMPACT, _SWEEP, _EVACUATE, _SKIPPED.
      device_gc_kind_ = 4;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
      if (collector.swept()) device_gc_kind_ = 5;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
      if (collector.evacuated()) device_gc_kind_ = 6;
#endif
      if (collector.skipped() || collector.pages_before() == 0) device_gc_kind_ = 7;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
      if (rust_sweep_ && !collector.skipped() && collector.pages_before() > 0) {
        if (collector.swept()) {
          rust_sweep_kept_ = collector.kept_pages();  // copying_waste_: apply_sweep.
        } else {
          copying_waste_ = 0;
          rust_sweep_kept_ = 0;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
          // A compaction forgets the words moved (the target pages' rule,
          // SandboxRustCollector::add_targets, starts again from the heap).
          rust_evac_last_words_ = 0;
#endif
        }
        uword moved = 0;
        uword targets = 0;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
        if (collector.evacuated()) {
          // The target pages' rule (SandboxRustCollector::add_targets): the
          // words the last evacuation that moved any moved.
          if (collector.words_moved() > 0) rust_evac_last_words_ = collector.words_moved();
          moved = collector.words_moved() << WORD_SHIFT;
          targets = collector.targets_added();
        }
#endif
        rust_sweep_count_relaxed(rust_sweep_relaxed_, collector.swept(), rust_sweep_reason_);
        rust_sweep_record(collector.swept(), rust_sweep_reason_, collector.pages_before(), collector.pages_after(),
                          collector.live_bytes(), copying_waste_, collector.build_us(), collector.call_us(),
                          collector.apply_us(), moved, targets);
      }
#endif
      if (RUST_GC_WHY && !collector.skipped() && collector.pages_before() > 0) {
        uword pages_before = collector.pages_before();
        rust_gc_why_add(kind, WHYF_N, 1);
        rust_gc_why_add(kind, why, 1);
        if (used_before > rust_gc_used_after_) {
          rust_gc_why_add(kind, WHYF_ALLOC16, static_cast<uint32>((used_before - rust_gc_used_after_) >> 4));
        }
        rust_gc_why_add(kind, WHYF_EXT16, static_cast<uint32>(external >> 4));
        int bucket = pages_before >= 9 ? WHYF_P9 : pages_before >= 5 ? WHYF_P5 : WHYF_P1 + static_cast<int>(pages_before) - 1;
        rust_gc_why_add(kind, bucket, 1);
        rust_gc_why_add(kind, WHYF_BUILD_US, collector.build_us());
        rust_gc_why_add(kind, WHYF_CALL_US, collector.call_us());
        rust_gc_why_add(kind, WHYF_APPLY_US, collector.apply_us());
        rust_gc_used_after_ = used();
      }
      if (!collector.skipped() && collector.pages_before() > 0) {
        uint32 us = static_cast<uint32>(OS::get_monotonic_time() - rust_start);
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
#if defined(TOIT_SANDBOX_GC_PROTOTYPES) && !defined(TOIT_EMBEDDED)
      dump_copying_heap("after");
      if (getenv("TOIT_GC_DUMP") != null) copying_dump_count_++;
#endif
      // The spare page counts as a page taken since the collection (the
      // growth budget near the growth mark, rust_gc_collect_first).
      copying_pages_since_gc_ = collector.kept_spare() ? 1 : 0;
      if (!collector.skipped()) {
        // The allocation page is the last one again; with the spare page, the
        // tail of the page before it can be reopened once the spare page is
        // full (rust_gc_reuse_tail).
        copying_current_ = null;
        rust_tail_chunk_ = rust_gc_reuse_tail() ? collector.tail_chunk() : null;
        rust_tail_top_ = collector.tail_top();
#ifdef TOIT_SANDBOX_GC_TAIL
        if (gen_) gen_after_full(gen_used_before, gen_old_before, collector.live_bytes());
#endif
      }
#ifdef TOIT_SANDBOX_RUST_GC_GEN
      if (rust_gen_) {
#ifdef TOIT_GC_DEVICE_STATS
        toit_gc_tick(DEVICE_PH_PAGES);
#endif
        rust_gen_after_full(!collector.skipped(), gen_pages_since, collector.pages_before(), collector.chunks(),
                            collector.tused(), collector.gen_kept(), collector.kept_spare());
#ifdef TOIT_GC_DEVICE_STATS
        toit_gc_tick(DEVICE_PH_POST);
#endif
        if (collector.skipped()) rust_gen_skipped_++;
        if (!collector.skipped()) {
          uint64 us = OS::get_monotonic_time() - gen_start;
          rust_gen_fulls_++;
          rust_gen_full_us_ += us;
          if (us > rust_gen_max_full_us_) {
            rust_gen_max_full_us_ = us;
            rust_gen_max_full_live_ = collector.live_bytes();
          }
          rust_gen_full_why_[gen_why]++;
          rust_gen_full_live_ += collector.live_bytes();
          // Old bytes that died since they became old, at least: the old
          // space before the collection less everything live after it
          // (which includes young survivors).
          if (rust_old_before > collector.live_bytes()) rust_gen_old_dead_ += rust_old_before - collector.live_bytes();
          rust_gen_full_old_before_ += rust_old_before;
          if (Flags::tracegc) {
            printf("[sandbox rust full gc %d: %zu -> %zu pages, live %zu, %llu us]\n", rust_gen_pid_,
                   static_cast<size_t>(collector.pages_before()), static_cast<size_t>(collector.pages_after()),
                   static_cast<size_t>(collector.live_bytes()), static_cast<unsigned long long>(us));
          }
        }
      }
#endif
      copying_cut_window();
      total_bytes_allocated_.fetch_sub(new_space_used(), std::memory_order_relaxed);
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
      if (stats && !collector.skipped()) {
        stats_->record_inplace(collector.pages_before(), collector.pages_after(), collector.live_bytes(), 0, 0, 0);
        if (Flags::tracegc) {
          printf("[sandbox rust gc %d: %zu -> %zu pages, live %zu]\n", stats_->pid,
                 static_cast<size_t>(collector.pages_before()), static_cast<size_t>(collector.pages_after()),
                 static_cast<size_t>(collector.live_bytes()));
        }
      }
#endif
      type = FULL_GC;
      goto done;
    }
#endif
#if defined(TOIT_SANDBOX_GC_PROTOTYPES) && !defined(TOIT_EMBEDDED)
    dump_copying_heap("before");
    if (inplace_) {
      SandboxInPlaceCollector collector(this);
      collector.collect();
      dump_copying_heap("after");
      if (getenv("TOIT_GC_DUMP") != null) copying_dump_count_++;
      copying_pages_since_gc_ = 0;
      copying_cut_window();
      total_bytes_allocated_.fetch_sub(new_space_used(), std::memory_order_relaxed);
      if (stats) {
        stats_->record_inplace(collector.pages_before(), collector.pages_after(), collector.live_bytes(),
                               collector.moved_bytes(), collector.rescans(), collector.max_depth());
        stats_->phase_instructions[0] += collector.phase_instructions_[0] - instructions;
        stats_->line_loss_bytes += collector.line_loss();
        if (collector.line_loss() > stats_->max_line_loss_bytes) stats_->max_line_loss_bytes = collector.line_loss();
        for (int i = 1; i < 4; i++) stats_->phase_instructions[i] += collector.phase_instructions_[i] - collector.phase_instructions_[i - 1];
        if (Flags::tracegc) {
          printf("[sandbox in-place gc %d: %zu -> %zu pages, live %zu, moved %zu, rescans %zu, depth %zu]\n",
                 stats_->pid, static_cast<size_t>(collector.pages_before()),
                 static_cast<size_t>(collector.pages_after()),
                 static_cast<size_t>(collector.live_bytes()), static_cast<size_t>(collector.moved_bytes()),
                 static_cast<size_t>(collector.rescans()), static_cast<size_t>(collector.max_depth()));
        }
      }
      type = FULL_GC;
      goto done;
    }
#endif
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
    SandboxCopyingCollector collector(this);
    collector.collect();
#ifndef TOIT_EMBEDDED
    dump_copying_heap("after");
    if (getenv("TOIT_GC_DUMP") != null) copying_dump_count_++;
#endif
    copying_pages_since_gc_ = 0;
    copying_cut_window();
    total_bytes_allocated_.fetch_sub(new_space_used(), std::memory_order_relaxed);
    if (stats) {
      stats_->record_copying(collector.from_pages(), collector.to_pages(),
                            collector.copied_bytes(), collector.waste());
      if (Flags::tracegc) {
        printf("[sandbox gc %d: %zu -> %zu pages, copied %zu, waste %zu, external %zu, limit %zd]\n",
               stats_->pid, static_cast<size_t>(collector.from_pages()),
               static_cast<size_t>(collector.to_pages()),
               static_cast<size_t>(collector.copied_bytes()), static_cast<size_t>(collector.waste()),
               static_cast<size_t>(process_heap_->external_memory()),
               static_cast<ssize_t>(process_heap_->limit()));
      }
    }
    type = FULL_GC;
#else
    // A copying-mode heap always has its sandbox collector (sandbox_gc_mode
    // selects only the ones this VM has).
    UNREACHABLE();
#endif
  } else {
    type = collect_new_space(try_hard);
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
    if (stats) {
      // The scavenge used the spare chunk (one page) next to from-space.
      stats_->note_pages(size() / TOIT_PAGE_SIZE + 1);
    }
#endif
  }
#if defined(TOIT_SANDBOX_RUST_GC) || (defined(TOIT_SANDBOX_GC_PROTOTYPES) && !defined(TOIT_EMBEDDED))
done:
#endif
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
  if (stats) {
    uint64 spent = GcStats::instructions() - instructions;
    uint64 us = OS::get_monotonic_time() - start_us;
    stats_->collections++;
    stats_->gc_instructions += spent;
    if (spent > stats_->max_gc_instructions) stats_->max_gc_instructions = spent;
    stats_->gc_us += us;
    if (us > stats_->max_gc_us) stats_->max_gc_us = us;
#ifdef TOIT_SANDBOX_GC_TAIL
    if (gen_ && type == NEW_SPACE_GC) {
      stats_->gen_minor_us += us;
      if (us > stats_->gen_max_minor_us) stats_->gen_max_minor_us = us;
      stats_->gen_minor_instr += spent;
      if (spent > stats_->gen_max_minor_instr) stats_->gen_max_minor_instr = spent;
    } else if (gen_) {
      stats_->gen_full_us += us;
      if (us > stats_->gen_max_full_us) stats_->gen_max_full_us = us;
      stats_->gen_full_instr += spent;
      if (spent > stats_->gen_max_full_instr) stats_->gen_max_full_instr = spent;
    }
#endif
  }
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
  // The young space's external share starts again (rust_gen_young_taken).
  if (copying_) rust_gen_ext_base_ = process_heap_->external_memory();
#endif
  return type;
}

#ifdef TOIT_SANDBOX_GC_PROTOTYPES
void GcStats::print(TwoSpaceHeap* heap) {
  if (!enabled() || pid < 0) return;
  printf("GCSTATS pid=%d untrusted=%d mode=%s collections=%zu scavenges=%zu full=%zu compacting=%zu copying=%zu"
         " survivors=%llu max_survivors=%zu promoted=%llu copied=%llu max_copied=%zu"
         " gc_instr=%llu max_gc_instr=%llu gc_us=%llu max_gc_us=%llu peak_pages=%zu"
         " max_from_pages=%zu max_to_pages=%zu max_to_over_from=%d to_waste=%llu allocated=%llu full_instr=%llu full_live=%llu full_space=%llu"
         " inplace=%zu live=%llu max_live=%zu moved=%llu rescans=%zu max_mark_depth=%zu max_kept_pages=%zu phase_instr=%llu,%llu,%llu,%llu line_loss=%llu max_line_loss=%zu\n",
         pid, untrusted ? 1 : 0,
#ifdef TOIT_SANDBOX_GC_TAIL
         gen ? "rust-inplace-gen" :
#endif
         rust_inplace ? "rust-inplace" : inplace ? "inplace" : copying ? "copying" : "generational",
         static_cast<size_t>(collections), static_cast<size_t>(scavenges),
         static_cast<size_t>(full_gcs), static_cast<size_t>(compacting_gcs),
         static_cast<size_t>(copying_gcs),
         static_cast<unsigned long long>(survivor_bytes), static_cast<size_t>(max_survivor_bytes),
         static_cast<unsigned long long>(promoted_bytes),
         static_cast<unsigned long long>(copied_bytes), static_cast<size_t>(max_copied_bytes),
         static_cast<unsigned long long>(gc_instructions),
         static_cast<unsigned long long>(max_gc_instructions),
         static_cast<unsigned long long>(gc_us), static_cast<unsigned long long>(max_gc_us),
         static_cast<size_t>(peak_pages), static_cast<size_t>(max_from_pages),
         static_cast<size_t>(max_to_pages), max_to_over_from,
         static_cast<unsigned long long>(to_space_waste),
         static_cast<unsigned long long>(heap->total_bytes_allocated()),
         static_cast<unsigned long long>(full_instructions),
         static_cast<unsigned long long>(full_live_bytes),
         static_cast<unsigned long long>(full_space_bytes),
         static_cast<size_t>(inplace_gcs), static_cast<unsigned long long>(live_bytes),
         static_cast<size_t>(max_live_bytes), static_cast<unsigned long long>(moved_bytes),
         static_cast<size_t>(mark_rescans), static_cast<size_t>(max_mark_depth),
         static_cast<size_t>(max_kept_pages),
         static_cast<unsigned long long>(phase_instructions[0]), static_cast<unsigned long long>(phase_instructions[1]),
         static_cast<unsigned long long>(phase_instructions[2]), static_cast<unsigned long long>(phase_instructions[3]),
         static_cast<unsigned long long>(line_loss_bytes), static_cast<size_t>(max_line_loss_bytes));
#ifdef TOIT_SANDBOX_GC_TAIL
  if (gen) print_gen();
#endif
  fflush(stdout);
}
#endif  // TOIT_SANDBOX_GC_PROTOTYPES

#endif  // TOIT_SANDBOX_COPYING_HEAP

}  // namespace toit
