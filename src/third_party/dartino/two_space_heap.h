// Copyright (c) 2022, the Dartino project authors. Please see the AUTHORS file
// for details. All rights reserved. Use of this source code is governed by a
// BSD-style license that can be found in the LICENSE.md file.

#pragma once

#include "../../top.h"

#include "../../objects.h"
#include "object_memory.h"
#include "gc_metadata.h"
#ifdef TOIT_SANDBOX_COPYING_HEAP
#include "../../sandbox_gc.h"
#endif

namespace toit {

class ScavengeVisitor;
class SandboxRustCollector;

class HeapObjectFunctionVisitor : public HeapObjectVisitor {
 public:
  HeapObjectFunctionVisitor(Program* program, const std::function<void (HeapObject*)>& func)
    : HeapObjectVisitor(program)
    , func_(func) {}

  virtual uword visit(HeapObject* object) override {
    func_(object);
    return object->size(program_);
  }

 private:
  const std::function<void (HeapObject*)>& func_;
};

#if defined(TOIT_SANDBOX_RUST_GC_GEN) && !defined(TOIT_EMBEDDED)
// Frees verify mode's page cache of a heap (sandbox_gc.cc).
void rust_verify_cache_free(void* cache);
#endif

// TwoSpaceHeap represents the container for all HeapObjects.
class TwoSpaceHeap {
 public:
  TwoSpaceHeap(Program* program, ObjectHeap* process_heap, Chunk* chunk);
  ~TwoSpaceHeap();

  // Allocate raw object. Returns null if a garbage collection is
  // needed.
  HeapObject* allocate(uword size);

  // Allocate raw object. Returns null if new space is full.
  inline uword allocate_new_space(uword size) {
#ifdef TOIT_SANDBOX_COPYING_HEAP
    uword result = semi_space_.try_allocate(size);
    // The copying mode of sandboxed processes (src/sandbox_gc.h) grows its
    // single space by a page before asking for a collection.
    if (result == 0 && copying_) result = copying_allocate_slow(size);
    return result;
#else
    return semi_space_.try_allocate(size);
#endif
  }

#ifdef TOIT_SANDBOX_COPYING_HEAP
  // Sandboxed processes only (src/sandbox_gc.h; CMake TOIT_SANDBOX_RUST_GC or
  // the host prototypes TOIT_SANDBOX_GC_PROTOTYPES): the whole heap is one
  // space of pages, collected by a sandbox collector.
  void enable_copying_gc();
  bool is_copying() const { return copying_; }
#ifdef TOIT_GC_DEVICE_STATS
  // EXPERIMENTAL measurement (Kconfig TOIT_GC_DEVICE_STATS): what the last
  // collection of this copying-mode heap was (src/heap.cc, DEVICE_GC_*),
  // set by collect (src/sandbox_gc.cc).
  uint8 device_gc_kind_ = 0;
  // What the last minor collection worked on (src/heap.cc prints the sums):
  // young pages, old pages, survivor bytes, roots, 0 (the slots gathered
  // under the removed aging slot buffer: no longer recorded), pages
  // kept; set by collect_minor (src/sandbox_gc.cc).
  uint32 device_gc_info_[6] = {};
  // The bytes of the proved collector's tables this heap holds now (its
  // full collection's and, with generations, the minor collection's).
  uword device_gc_table_bytes() const {
    uword bytes = 0;
#ifdef TOIT_SANDBOX_RUST_GC
    bytes += rust_gc_capacity_ * WORD_SIZE;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
    bytes += rust_gen_old_capacity_ * 2 * WORD_SIZE;
#endif
    return bytes;
  }
#endif
  // The allocation of the copying mode (ObjectHeap::allocate_raw): the
  // space grows by a page within the limit, else null asks for a
  // collection; old space is never used.
  HeapObject* copying_allocate(uword size) {
    uword result = allocate_new_space(size);
    return result == 0 ? null : HeapObject::from_address(result);
  }

  // The entry of every collection with sandbox collectors (ObjectHeap::gc):
  // dispatches to the sandbox collector or the generational one.
  GcType collect(bool try_hard);
#endif

  SemiSpace* new_space() { return &semi_space_; }
  const SemiSpace* new_space() const { return &semi_space_; }

  SemiSpace* take_space();

#ifdef TOIT_DEBUG
  // Used for debugging.  Give it an address, and it will tell you where there
  // are pointers to that address.  If the address is part of the heap it will
  // also tell you which part.  Reduced functionality if you are not on Linux,
  // since it uses the /proc filesystem.
  // To actually call this from gdb you probably need to remove the
  // --gc-sections flag from the linker in the build scripts.
  void find(uword word);
#endif

  void validate();

  OldSpace* old_space() { return &old_space_; }

  uword size() const { return old_space_.size() + new_space()->size(); }

  Chunk* swap_semi_spaces(SemiSpace& from, SemiSpace& to);

  Process* process();

  // Iterate over all objects in the heap.
  void iterate_objects(HeapObjectVisitor* visitor) {
    semi_space_.iterate_objects(visitor);
    old_space_.iterate_objects(visitor);
  }

  void do_objects(const std::function<void (HeapObject*)>& func) {
    HeapObjectFunctionVisitor visitor(program_, func);
    iterate_objects(&visitor);
  }

  void iterate_chunks(void* context, process_chunk_callback_t* callback) {
    semi_space_.iterate_chunks(context, process(), callback);
    old_space_.iterate_chunks(context, process(), callback);
  }

  // Flush will write cached values back to object memory.
  // Flush must be called before traveral of heap.
  void flush() {
    semi_space_.flush();
    old_space_.flush();
  }

  // Returns the number of bytes allocated in the space.
#ifdef TOIT_SANDBOX_COPYING_HEAP
  word used() const { return old_space_.used() + new_space_used(); }

  // The used bytes of the new space (in copying mode: of all its pages, the
  // last one up to the top).
  word new_space_used() const {
    if (!copying_) return semi_space_.used();
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
    // After a sweep the fillers below the tops are not used (src/sandbox_gc.cc,
    // SandboxRustCollector::apply_sweep): the used bytes are the live ones and
    // what was allocated since.
    if (semi_space_.chunk_list_.is_empty()) return copying_closed_used_ - copying_waste_;
    return copying_closed_used_ + (semi_space_.top() - copying_current_chunk()->start()) - copying_waste_;
#else
    if (semi_space_.chunk_list_.is_empty()) return copying_closed_used_;
    return copying_closed_used_ + (semi_space_.top() - copying_current_chunk()->start());
#endif
  }

  // The page the copying mode allocates in: the last one, except after the
  // proved collector's spare page filled and the tail of the page before it
  // was reopened (copying_allocate_slow).
  Chunk* copying_current_chunk() const {
    return copying_current_ != null ? copying_current_ : semi_space_.chunk_list_.last();
  }
#else
  word used() const { return old_space_.used() + semi_space_.used(); }
#endif

  HeapObject* new_space_allocation_failure(uword size);

  bool has_empty_new_space() { return semi_space_.top() == semi_space_.single_chunk_start(); }

  void allocated_foreign_memory(uword size);

  void freed_foreign_memory(uword size);

  GcType collect_new_space(bool try_hard);
  GcType collect_old_space(bool force_compact);
  GcType collect_old_space_if_needed(bool force_compact, bool force);
  bool perform_garbage_collection(bool force_compact);
  bool cross_process_gc_needed() const { return malloc_failed_; }
  void report_malloc_failed() { malloc_failed_ = true; }
  void sweep_heap();
  void compact_heap();
  void set_promotion_failed() { old_space_.set_promotion_failed(true); }

  uint64 total_bytes_allocated() const;

  word max_external_allocation();

#ifdef TOIT_SANDBOX_RUST_GC
  // Whether the collection asked for last should collect every process,
  // trying hard (src/sandbox_gc.cc, rust_gc_cross_due); clears the request.
  bool take_rust_cross_request() {
    bool result = rust_cross_requested_;
    rust_cross_requested_ = false;
    return result;
  }
#endif

 private:
  friend class ScavengeVisitor;
  friend class SandboxCopyingCollector;
  friend class SandboxInPlaceCollector;
  friend class SandboxRustCollector;

  void do_scavenge(ScavengeVisitor* visitor);
  void record_direct_old_allocation(uword address, uword size);

#ifdef TOIT_SANDBOX_COPYING_HEAP
  uword copying_allocate_slow(uword size);
  bool copying_ = false;
  uword copying_closed_used_ = 0;
  Chunk* copying_current_ = null;
  uword copying_stress_window_ = 0;
  uword copying_page_budget_ = 0;
  uword copying_pages_since_gc_ = 0;
  void copying_cut_window();
#ifdef TOIT_SANDBOX_RUST_GC
  bool rust_inplace_ = false;
  uword* rust_gc_tables_ = null;
  uword rust_gc_capacity_ = 0;
  Chunk* rust_tail_chunk_ = null;
  uword rust_tail_top_ = 0;
  bool rust_cross_requested_ = false;
  bool rust_gc_reserve(uword words);
  uword rust_gc_table_words(uword pages);
  uint8 rust_gc_why_ = 0;
  uword rust_gc_used_after_ = 0;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  bool rust_sweep_ = false;
  uword copying_waste_ = 0;
  uword rust_sweep_kept_ = 0;
  bool rust_sweep_decide(bool try_hard, int why);
  uint8 rust_sweep_reason_ = 0;
#endif

 public:
  word rust_gc_adjust_limit(word pending, uword reserved, word max);

 private:
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
 public:
  bool is_rust_gen() const { return rust_gen_; }
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
  bool rust_gen_external_refused(word size) { USE(size); return false; }
#endif

 private:
  static const uword RUST_GEN_MAX_RUNS = 256;
  bool rust_gen_ = false;
  uword rust_gen_old_count_ = 0;
  uword rust_gen_old_capacity_ = 0;
  Chunk** rust_gen_old_ = null;
  uword* rust_gen_used_ = null;
  uword rust_gen_old_bytes_ = 0;
  uword rust_gen_tail_pg_ = 0;
  uword* rust_gen_runs_ = null;   // 3 * RUST_GEN_MAX_RUNS words (page, off, len).
  uword rust_gen_nruns_ = 0;
#ifndef TOIT_EMBEDDED
  void* rust_verify_cache_ = null;  // Verify mode's page cache (sandbox_gc.cc, RustVerifyCache).
#endif
  bool rust_gen_full_next_ = false;
  bool rust_gen_test_limit_ = false;
  bool rust_gen_test_skip_ = false;
  bool rust_gen_old_reserve(uword pages);
  bool rust_gen_active() const;
  uword rust_gen_young_pages() const;
  bool rust_gen_minor_allowed() const;
  bool rust_gen_take_test_skip();
  void rust_gen_after_full(bool ran, uword pages_since, uword pages_before, Chunk** chunks, const uword* tused,
                           uword tn, bool kept_spare, const uword* runs_out, uword run_cnt, const uword* kept_map);
  void rust_gen_fresh_page(Chunk* spare);
  static bool rust_gen_clear_cards(Chunk* chunk, bool only_if_dirty);
#endif
#endif  // TOIT_SANDBOX_COPYING_HEAP

  Program* program_;
  ObjectHeap* process_heap_;
  OldSpace old_space_;
  SemiSpace semi_space_;
  Chunk* spare_chunk_ = null;  // Only used for large heap heuristics mode.
  uword water_mark_;
  uword semi_space_size_;
  std::atomic<uint64> total_bytes_allocated_{0};
  bool large_allocation_failed_ = false;
  bool malloc_failed_ = false;
};

// Helper class for copying HeapObjects.
class ScavengeVisitor : public RootCallback {
 public:
  explicit ScavengeVisitor(Program* program, TwoSpaceHeap* heap, Chunk* to_chunk)
      : program_(program),
        to_start_(to_chunk->start()),
        to_size_(to_chunk->size()),
        from_start_(heap->new_space()->single_chunk_start()),
        from_size_(heap->new_space()->single_chunk_size()),
        to_(program, to_chunk),
        old_(heap->old_space()),
        record_(&dummy_record_),
        water_mark_(heap->water_mark_) {}

  SemiSpace* to_space() { return &to_; }

  void complete_scavenge() {
    bool work_found = true;
    while (work_found) {
      bool young_work = to_.complete_scavenge(this);
      bool old_work = old_->complete_scavenge(this);
      work_found = young_work || old_work;
    }
  }

  virtual void do_root(Object** p) { do_roots(p, 1); }

  inline bool in_from_space(Object* object) {
    if (is_smi(object)) return false;
    return reinterpret_cast<uword>(object) - from_start_ < from_size_;
  }

  inline bool in_to_space(HeapObject* object) {
    return reinterpret_cast<uword>(object) - to_start_ < to_size_;
  }

  virtual void do_roots(Object** start, word count);

  bool trigger_old_space_gc() { return trigger_old_space_gc_; }

  void set_record_to_dummy_address() {
    record_ = &dummy_record_;
  }

  void set_record_new_space_pointers(uint8* p) { record_ = p; }

 private:
  inline void scavenge_root(Object** p);

  template <class SomeSpace>
  static inline HeapObject* clone_into_space(Program* program, HeapObject* original, SomeSpace* to);

  Program* program_;
  uword to_start_;
  uword to_size_;
  uword from_start_;
  uword from_size_;
  SemiSpace to_;
  OldSpace* old_;
  bool trigger_old_space_gc_ = false;
  uint8* record_;
  // Avoid checking for null by having a default place to write the remembered
  // set byte.
  uint8 dummy_record_;
  uword water_mark_;
};

}  // namespace toit
