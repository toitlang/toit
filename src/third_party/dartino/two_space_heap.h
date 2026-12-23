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
    bytes += rust_gen_capacity_ * WORD_SIZE + rust_gen_old_capacity_ * 2 * WORD_SIZE;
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
  // Copying mode (src/sandbox_gc.cc): a new page for an allocation that does
  // not fit the current one, within the heap limit; 0 asks for a collection.
  uword copying_allocate_slow(uword size);
  bool copying_ = false;
  // Bytes used in the pages of the copying space before the current one.
  uword copying_closed_used_ = 0;
  // The page allocated in when it is not the last one (copying_current_chunk).
  Chunk* copying_current_ = null;
  // Test only (TOIT_SANDBOX_GC_STRESS): the allocation window is cut to this
  // many bytes, and an allocation beyond it outside a retry asks for a
  // collection (every primitive that allocates then goes through the GC and
  // retry protocol). 0: off.
  uword copying_stress_window_ = 0;
  // Measurement knob (TOIT_SANDBOX_GC_BUDGET): collect after this many new pages
  // since the last collection even below the heap limit. 0: only the limit.
  uword copying_page_budget_ = 0;
  uword copying_pages_since_gc_ = 0;
  void copying_cut_window();
#if defined(TOIT_SANDBOX_GC_PROTOTYPES) && !defined(TOIT_EMBEDDED)
  // The heap dumps of the differential test (src/sandbox_gc.cc, TOIT_GC_DUMP).
  void dump_copying_heap(const char* phase);
  int copying_dump_count_ = 0;
  // TOIT_SANDBOX_GC=inplace: collections of this copying-mode heap use the
  // in-place collector (src/sandbox_gc.cc), a prototype.
  bool inplace_ = false;
#endif
#ifdef TOIT_SANDBOX_RUST_GC
  // TOIT_SANDBOX_GC=rust-inplace (hosts) or Kconfig TOIT_SANDBOX_RUST_GC
  // (devices): collections of this copying-mode heap use the proved in-place
  // collector (verified/gc, src/sandbox_gc.cc).
  bool rust_inplace_ = false;
  // The proved collector's tables (SandboxRustCollector): kept from one
  // collection to the next and grown when a page is added
  // (copying_allocate_slow), so that a collection normally allocates
  // nothing. A collection whose tables cannot be had is skipped: the heap
  // is unchanged and the allocation that asked for it fails with
  // OUT_OF_MEMORY.
  uword* rust_gc_tables_ = null;
  uword rust_gc_capacity_ = 0;  // Words.
  // After a collection that kept the spare page: the last used page and its
  // top. Its tail is closed (allocation goes on in the spare page); once the
  // spare page is full, copying_allocate_slow reopens the tail for an object
  // that fits before it takes a new page or asks for a collection.
  Chunk* rust_tail_chunk_ = null;
  uword rust_tail_top_ = 0;
  // A page addition refused at the sandbox heap floor asked for its
  // collection to be one of every process, trying hard
  // (rust_gc_cross_due; Scheduler::gc takes the request).
  bool rust_cross_requested_ = false;
  bool rust_gc_reserve(uword words);
  uword rust_gc_table_words(uword pages);
  // Why copying_allocate_slow last asked for a collection (src/sandbox_gc.cc,
  // RustGcWhy; a diagnostic) and the bytes in use after the last collection.
  uint8 rust_gc_why_ = 0;
  uword rust_gc_used_after_ = 0;
#ifdef TOIT_SANDBOX_RUST_GC_SWEEP
  // CMake TOIT_SANDBOX_RUST_GC_SWEEP (hosts), TOIT_SANDBOX_GC=rust-sweep or
  // rust-sweep-all: full collections sweep instead of compacting unless the
  // policy (rust_sweep_decide, src/sandbox_gc.cc) asks for a compaction.
  bool rust_sweep_ = false;
  // The bytes of one-word fillers the last sweep left below the tops of the
  // kept pages (0 after a compaction), and the pages it kept: the
  // compaction trigger and the used bytes (new_space_used).
  uword copying_waste_ = 0;
  uword rust_sweep_kept_ = 0;
  // Whether the next full collection sweeps (true) or compacts, for a
  // collection that tries hard or not and the reason [why] (RustGcWhy);
  // the decision's reason in rust_sweep_reason_ (RustSweepReason).
  bool rust_sweep_decide(bool try_hard, int why);
  uint8 rust_sweep_reason_ = 0;
  // Which bound the bound rule (rust_sweep_bound_rule; a diagnostic) did not
  // count for a trusted heap when that made the last decision a sweep or an
  // evacuation instead of a compaction: 0 none, 1 the system below the
  // growth mark, 2 a refused page.
  uint8 rust_sweep_relaxed_ = 0;
#endif
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  // CMake TOIT_SANDBOX_RUST_GC_EVACUATE (hosts), TOIT_SANDBOX_GC=rust-evacuate
  // or rust-evacuate-all: a sweep mode whose waste trigger evacuates
  // (rust_sweep_decide's reason SWEEP_EVAC; src/sandbox_gc.cc). The words the
  // last evacuation of this heap that moved any moved, since its last
  // compaction (0 after a compaction; the target pages' rule).
  bool rust_evac_ = false;
  uword rust_evac_last_words_ = 0;
  // The bytes the heap may still take in pages (the target pages' admission
  // and the policy's room test; src/sandbox_gc.cc).
  word rust_evac_room();
#endif

 public:
  // The limit a collection of a trusted heap installs: at least [pending]
  // (ObjectHeap::update_pending_limit) and at least the room the policy
  // gives trusted heaps above [reserved] bytes (src/sandbox_gc.cc,
  // rust_gc_trusted_room); at most [max] when it is positive.
  word rust_gc_adjust_limit(word pending, uword reserved, word max);

 private:
#endif
#ifdef TOIT_SANDBOX_GC_TAIL
  // The tail-nursery prototype (src/sandbox_gc_tail.cc, TOIT_SANDBOX_GC=
  // rust-inplace-gen): the objects below the boundary (the allocation top
  // after the last collection: a page of the list and an address in it) are
  // old, the ones allocated since are young. A minor collection compacts the
  // young ones in place with every old object as a root; a full collection
  // is the proved collector's.
  friend class SandboxTailCollector;
  bool gen_ = false;
  Chunk* gen_boundary_chunk_ = null;  // Null: no collection yet (all young).
  uword gen_boundary_ = 0;
  uword gen_nursery_pages_ = 2;
  // TOIT_SANDBOX_GC_NURSERY_PCT: the nursery is at least this percentage of
  // the old space (0: a fixed nursery).
  uword gen_nursery_pct_ = 0;
  // The last refusal was the heap's limit (or a page could not be had): the
  // next collection is a full one.
  bool gen_full_wanted_ = false;
  // The bytes used below the boundary (all of the heap's used bytes right
  // after a collection; allocation only adds young objects).
  uword gen_old_used_ = 0;
  GcType gen_minor_collect();
  void gen_after_full(uword used_before, uword old_before, uword live_after);
  // The page list after a minor collection: [pages] in this order, the
  // allocation top in the last one, [closed] bytes used before it.
  void gen_install(Chunk** pages, word count, uword top, uword closed);
#endif
#ifdef TOIT_SANDBOX_RUST_GC_GEN
  // The proved minor collection (src/sandbox_gc.cc, CMake
  // TOIT_SANDBOX_RUST_GC_GEN, hosts only; TOIT_SANDBOX_GC=rust-inplace-minor
  // or rust-inplace-minor-all). The first rust_gen_old_count_ pages of the
  // copying space's page list are old (rust_gen_old_[i], used words
  // rust_gen_used_[i]: kept by a collection that ran; allocated into again
  // only in the tail of the last one reopened where the fresh page is not
  // taken: max_external_allocation below a page (the heap's limit, quota or
  // the sandbox floor), the collector's tables for it refused, or the
  // system heap or the page pool refusing it; after which a full collection
  // is owed, rust_gen_full_next_); the rest are
  // young (taken since the last collection that ran, the first a fresh
  // page). See SandboxRustCollector::collect_minor.
 public:
  bool is_rust_gen() const { return rust_gen_; }
  // Prints the GCGEN2 line (TOIT_GC_STATS=1) when the heap goes away.
  void rust_gen_print_stats();

 private:
  bool rust_gen_ = false;
  uword rust_gen_old_count_ = 0;
  uword rust_gen_old_capacity_ = 0;
  Chunk** rust_gen_old_ = null;
  uword* rust_gen_used_ = null;
  uword rust_gen_old_bytes_ = 0;
  // The next collection is a full one: the last old page's tail was reopened
  // where the fresh page is not taken (max_external_allocation below a page,
  // the collector's tables for it refused, or the system heap or the page
  // pool refusing it; an old page then holds objects allocated since the
  // last collection: no minor collection may run before a full collection
  // that ran), a page could not be had, or the last minor collection freed
  // too little. Set in copying_allocate_slow and collect, cleared only by
  // rust_gen_after_full after a full collection that was not skipped;
  // collect_minor refuses while it is set (rust_gen_minor_allowed).
  bool rust_gen_full_next_ = false;
  int rust_gen_next_why_ = 0;  // Why rust_gen_full_next_ (RUST_GEN_WHY_*).
  // The tables of a minor collection (young pages, old pages, the root
  // array with the room for gathered slots, the slot buffer, the nodes).
  uword* rust_gen_tables_ = null;
  uword rust_gen_capacity_ = 0;  // Words.
  bool rust_gen_reserve(uword words);
#ifdef TOIT_SANDBOX_RUST_GC_EXPERIMENT
  // EXPERIMENTAL (Kconfig TOIT_SANDBOX_RUST_GC_EXPERIMENT; DEVICE-GEN.md
  // stage 5): the external memory after the last collection, for the
  // young space's external share (rust_gen_young_taken); the minor
  // collection's tables given back (rust_gen_drop_tables).
  uword rust_gen_ext_base_ = 0;
  uword rust_gen_young_taken();
  void rust_gen_drop_tables();
 public:
  bool rust_gen_external_refused(word size);
 private:
#endif
  bool rust_gen_old_reserve(uword pages);
  // Whether generations are on for the heap now (the old space at least
  // TOIT_SANDBOX_GC_GEN_MIN_KB) and the young pages that trigger a minor.
  bool rust_gen_active() const;
  uword rust_gen_young_pages() const;
  // Whether a minor collection may run now: generations on and no full
  // collection owed (every object outside the young pages lies on an old
  // page below its used words; T1's E6).
  bool rust_gen_minor_allowed() const;
  // The generational state after a full collection. [ran]: the collection
  // was not skipped; then the kept pages ([chunks], [tn] of the
  // [pages_before], new tops [tused]) are old. A skipped collection changed
  // nothing: the generational state stays as it was, including the pages
  // taken since the last collection ([pages_since], before it) and any full
  // collection owed.
  void rust_gen_after_full(bool ran, uword pages_since, uword pages_before, Chunk** chunks, const uword* tused,
                           uword tn, bool kept_spare);
  // Test knob TOIT_SANDBOX_GC_GEN_TAIL_SKIP=1 (hosts): the heap's limit is
  // taken as reached at the first page request after a minor collection
  // that closed the window at the last old page's top, and the full
  // collection after that tail reopening is skipped as if its tables could
  // not be had (tests/sandbox/rust-gc/minor-test.toit, "tail-skip").
  bool rust_gen_test_limit_ = false;
  bool rust_gen_test_skip_ = false;
  bool rust_gen_take_test_skip();
  // After any collection: the young space starts on a fresh page ([spare],
  // an empty page the collection kept, or a new one).
  void rust_gen_fresh_page(Chunk* spare);
  // Aging (TOIT_SANDBOX_GC_AGE_PCT, off by default; SMALLHEAPS.md, in force:
  // T1/T2 change with it): whether a minor collection that kept [tn] young
  // pages, the first with [used] words, keeps that page young; the
  // allocation window over its tail; after such a collection (the page
  // list rebuilt, the other young pages freed, the window opened; no card
  // byte and no old-space word written) whether it aged.
  static bool rust_gen_age_wanted(uword tn, uword used);
  void rust_gen_age_page(Chunk* chunk, uword used);
  bool rust_gen_age(Chunk** young, const uword* tused, uword nf, uword tn);
  uword rust_gen_aged_ = 0;            // Minors that kept their survivors young.
  uint64 rust_gen_aged_bytes_ = 0;
  // Split promotion (TOIT_SANDBOX_GC_SPLIT, off by default; verified/gc/
  // DENSE.md; T1/T2's split sentences, in force, GENERATIONAL.md section 9): whether a
  // minor collection that kept [tn] young pages, the last with [used] words,
  // keeps that last page young and promotes the others; after such a
  // collection (the old pages' card bytes cleared as [keep] allows, the
  // promoted pages recorded as old pages with every card byte set, the page
  // list rebuilt, the young pages past the kept ones freed, the window opened
  // at the last kept page's top) the bytes promoted. [osorted] are the old
  // pages' starts before the collection, sorted, [keep] one byte each (non-zero:
  // the page keeps its card bytes); [dirty] counts the old pages cleared.
  static bool rust_gen_split_wanted(uword tn, uword used);
  uword rust_gen_split(Chunk** young, const uword* tused, uword nf, uword tn, const uword* osorted, const uint8* keep,
                       uword* dirty);
  // Sets every card byte of [chunk] (its own, GcMetadata).
  static void rust_gen_set_cards(Chunk* chunk);
  uword rust_gen_split_count_ = 0;      // Minors that split (promoted all kept pages but the last).
  uint64 rust_gen_split_young_ = 0;     // Of them: the bytes kept young on the last page.
  uint64 rust_gen_promoted_pages_ = 0;  // Minors: pages that became old pages.
  // Clears the card bytes of [chunk] (its own, GcMetadata).
  static bool rust_gen_clear_cards(Chunk* chunk, bool only_if_dirty);
  // Statistics (GCGEN2 line).
  uword rust_gen_minors_ = 0;
  uword rust_gen_fulls_ = 0;
  uword rust_gen_fallbacks_ = 0;       // Minors that ended in a full collection (buffer, table check, tables).
  uword rust_gen_buffer_full_ = 0;     // Of them: the root buffer filled up.
  uword rust_gen_tails_ = 0;           // Old page tails reopened at the limit (copying_allocate_slow).
  uword rust_gen_skipped_ = 0;         // Full collections skipped (no tables, no first page).
  uint64 rust_gen_minor_us_ = 0;
  uint64 rust_gen_max_minor_us_ = 0;
  uint64 rust_gen_full_us_ = 0;
  uint64 rust_gen_max_full_us_ = 0;
  uint64 rust_gen_young_bytes_ = 0;    // Minors: young bytes before.
  uint64 rust_gen_promoted_bytes_ = 0; // Minors: bytes kept (promoted).
  uint64 rust_gen_dirty_pages_ = 0;    // Minors: old pages with a dirty card.
  uword rust_gen_peak_pages_ = 0;
  // Minors: the glue building the tables, the Rust call, acting on the
  // results (us; SandboxRustCollector::build_us etc.), and the parts of the
  // longest minor.
  uint64 rust_gen_build_us_ = 0;
  uint64 rust_gen_call_us_ = 0;
  uint64 rust_gen_apply_us_ = 0;
  uint32 rust_gen_max_parts_[3] = {0, 0, 0};
  // Fulls: by reason (RUST_GEN_WHY_*), live bytes after them, the old space
  // before them, old bytes dead at them (at least: the old space less
  // everything live after), live bytes of the longest.
  uword rust_gen_full_why_[7] = {0, 0, 0, 0, 0, 0, 0};
  uint64 rust_gen_full_live_ = 0;
  uint64 rust_gen_full_old_before_ = 0;
  uint64 rust_gen_old_dead_ = 0;
  uword rust_gen_max_full_live_ = 0;
  int rust_gen_pid_ = -1;
#endif
#endif  // TOIT_SANDBOX_COPYING_HEAP
#ifdef TOIT_SANDBOX_GC_PROTOTYPES
  // Allocated at the first collection when TOIT_GC_STATS is set (hosts only).
  GcStats* stats_ = null;
#endif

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
