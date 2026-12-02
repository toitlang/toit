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

// The tail nursery, variant C0: an UNPROVED PROTOTYPE for measurements
// (gc-tail-nursery; design C of the full-gc study). Hosts only: compiled
// when the VM has both the proved collector (CMake TOIT_SANDBOX_RUST_GC) and
// the C++ prototypes (TOIT_SANDBOX_GC_PROTOTYPES), never on a device, and
// selected at run time with TOIT_SANDBOX_GC=rust-inplace-gen (untrusted
// processes) or rust-inplace-gen-all (every format-2 process). Nothing in
// verified/ calls or describes it.
//
// The heap is the proved collector's: one list of pages, bump allocation.
// The boundary is the allocation top after the last collection (a page of
// the list and an address in it): the objects below it are old, the ones
// allocated since are young. Allocation always adds young objects at the
// top. A minor collection (this file) is the in-place algorithm of the
// proved collector (the C++ prototype's phases in src/sandbox_gc.cc:
// mark with a fixed stack and rescans, places by the line rule, update,
// slide) restricted to the young region, with every old object as a root:
//   1. Mark from the roots and from every slot of every old object (a walk
//      over the old pages); finalizer and weak-map passes with "alive =
//      old, or marked".
//   2. Places: next fit from the boundary, over the young pages in list
//      order (the boundary page first; its old head is neither marked nor
//      moved).
//   3. Update: the roots, the finalizer nodes, every old object's slots (a
//      second walk) and the marked young objects' slots.
//   4. Slide; young stacks shrunk at their places; the young pages after
//      the last one used are freed.
// Every survivor is promoted: the new boundary is the new top. A full
// collection is the proved collector's (src/sandbox_gc.cc), asked for when
// the heap reaches its limit (twice, or four times with a quota, the heap
// after the last full collection), when a page can't be had, or when the
// caller tries hard (the second attempt of the GC-and-retry protocol,
// cross-process collections).
//
// Finalizers and weak maps in a minor collection: a young key that is not
// marked is unreachable from the roots and the old objects (a superset of
// the reachable set), so its finalizer runs (Toit: queued; VM: the external
// memory is freed); an old key is alive. Weak maps are traced strongly in a
// minor (nothing is zapped; a young unreachable map is reset as in a full
// collection); a full collection zaps as the proved collector does.
//
// Knobs: TOIT_SANDBOX_GC_NURSERY (pages allocated after a collection before
// the next minor one, default 2); TOIT_SANDBOX_GC_GEN_CARDS=1 also counts the
// old objects on dirty cards of the core's write barrier (the remembered set
// a card variant C1 would scan) and clears the cards after each collection;
// TOIT_SANDBOX_GC_VERIFY=1 checks every reference of the heap after each
// minor collection and poisons the freed space.

#include "sandbox_gc.h"

#ifdef TOIT_SANDBOX_GC_TAIL

#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <time.h>

#include "flags.h"
#include "heap.h"
#include "objects_inline.h"
#include "os.h"
#include "process.h"
#include "utils.h"
#include "third_party/dartino/two_space_heap.h"

namespace toit {

static uint64 tail_now_ns() {
  struct timespec ts;
  clock_gettime(CLOCK_MONOTONIC, &ts);
  return static_cast<uint64>(ts.tv_sec) * 1000000000ULL + static_cast<uint64>(ts.tv_nsec);
}

static bool tail_env_flag(const char* name) {
  const char* value = getenv(name);
  return value != null && value[0] != '\0' && value[0] != '0';
}

static bool tail_verify() {
  static int enabled = -1;
  if (enabled < 0) enabled = tail_env_flag("TOIT_SANDBOX_GC_VERIFY") ? 1 : 0;
  return enabled == 1;
}

static bool tail_cards() {
  static int enabled = -1;
  if (enabled < 0) enabled = tail_env_flag("TOIT_SANDBOX_GC_GEN_CARDS") ? 1 : 0;
  return enabled == 1;
}

static word tail_mark_stack_capacity() {
  static word capacity = -1;
  if (capacity < 0) {
    const char* value = getenv("TOIT_SANDBOX_GC_MARK_STACK");
    capacity = 64;  // As the proved collector (mark.rs).
    if (value != null && atol(value) > 0) capacity = Utils::min<word>(atol(value), 4096);
  }
  return capacity;
}

static inline uword tail_raw(HeapObject* object) {
  return reinterpret_cast<uword>(object) - Object::HEAP_TAG;
}

static const uword POISON = static_cast<uword>(0xb1b1b1b1b1b1b1b1ULL);

class SandboxTailCollector : public RootCallback, public LivenessOracle {
 public:
  static const word MAX_STACK = 4096;
  static const uword LINE = 32 * WORD_SIZE;

  explicit SandboxTailCollector(TwoSpaceHeap* heap)
      : program_(heap->program_)
      , heap_(heap)
      , space_(heap->new_space())
      , stack_capacity_(tail_mark_stack_capacity())
      , cards_(tail_cards()) {}

  ~SandboxTailCollector() {
    free(chunks_);
    free(pages_);
    free(ranges_);
  }

  void collect();

  // RootCallback: marking. During the walk over the old objects the visited
  // slots are counted (the remembered-set estimates).
  void do_roots(Object** roots, word length) override {
    if (scanning_old_) {
      for (word i = 0; i < length; i++) {
        if (mark(roots[i])) {
          old_young_slots_++;
          old_hit_ = true;
        }
      }
    } else {
      for (word i = 0; i < length; i++) mark(roots[i]);
    }
  }
  // Young stacks are shrunk after the slide, at their places; old ones only
  // by full collections (shrinking them in place here would modify old
  // objects, a clause more for a proof; it made no difference to the gcload
  // stress workload at its quota edge).
  bool shrink_stacks() const override { return false; }
  // Weak maps are traced strongly in a minor collection.
  bool skip_marking(HeapObject* object) const override { return false; }

  // LivenessOracle: old objects (and the program heap) are alive; young ones
  // once marked.
  bool is_alive(HeapObject* object) override {
    if (!in_young(object)) return true;
    return is_marked(tail_raw(object));
  }
  bool has_active_finalizer(HeapObject* object) override {
    return object->has_active_finalizer();
  }

  bool in_young(HeapObject* object) const {
    uword address = reinterpret_cast<uword>(object);
    if (address - lo_ >= hi_ - lo_) return false;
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

  static uword place(uword address) {
    uint32 below = *GcMetadata::mark_bits_for(address) & (bit(address) - 1);
    return *GcMetadata::cumulative_mark_bits_for(address) + (Utils::popcount(below) << WORD_SHIFT);
  }

  // Results.
  uword young_bytes_ = 0;
  uword live_bytes_ = 0;
  uword old_bytes_ = 0;
  uword old_objects_ = 0;
  uword old_young_objects_ = 0;
  uword old_young_bytes_ = 0;
  uword old_young_slots_ = 0;
  uword dirty_objects_ = 0;
  uword dirty_bytes_ = 0;
  uword dirty_cards_ = 0;
  uword old_cards_ = 0;
  uint64 old_scan_ns_ = 0;
  uint64 phase_ns_[5] = {0, 0, 0, 0, 0};
  uint64 total_ns_ = 0;

 private:
  struct Page {
    Chunk* chunk;
    uword start;    // The boundary for the first page, else the chunk's start.
    uword new_top;
  };

  Program* program_;
  TwoSpaceHeap* heap_;
  SemiSpace* space_;
  Chunk** chunks_ = null;  // The whole list, in list order.
  word chunk_count_ = 0;
  word first_young_ = 0;   // Index of the boundary page in chunks_.
  uword boundary_ = 0;
  Page* pages_ = null;     // The young pages, in compaction order.
  uword* ranges_ = null;   // Sorted [start, end) of the young pages.
  word page_count_ = 0;
  word kept_ = 0;
  uword lo_ = 0;
  uword hi_ = 0;
  HeapObject* stack_[MAX_STACK];
  word stack_capacity_;
  word stack_size_ = 0;
  bool overflowed_ = false;
  bool scanning_old_ = false;
  bool old_hit_ = false;
  bool cards_;

  static uint32 bit(uword address) { return 1u << ((address >> WORD_SHIFT) & 31); }

  // Marks a young object; true if the value is a young object.
  bool mark(Object* value) {
    if (!is_heap_object(value)) return false;
    HeapObject* object = HeapObject::cast(value);
    if (!in_young(object)) return false;
    uword address = tail_raw(object);
    uint32* bits = GcMetadata::mark_bits_for(address);
    uint32 mask = bit(address);
    if ((*bits & mask) != 0) return true;
    *bits |= mask;
    if (stack_size_ < stack_capacity_) {
      stack_[stack_size_++] = object;
    } else {
      overflowed_ = true;
    }
    return true;
  }

  void empty_stack() {
    while (stack_size_ > 0) {
      HeapObject* object = stack_[--stack_size_];
      object->roots_do(program_, this);
    }
  }

  uword next_marked(uword current, uword end) const {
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

  // Calls [f] (which returns the object's size) on every old object: the
  // pages before the boundary page up to their sentinels, then the boundary
  // page up to the boundary.
  template <typename F>
  void old_objects_do(F f) {
    for (word i = 0; i <= first_young_; i++) {
      Chunk* chunk = chunks_[i];
      uword current = chunk->start();
      if (i == first_young_) {
        while (current < boundary_) {
          HeapObject* object = HeapObject::from_address(current);
          current += f(object);
        }
      } else {
        while (!has_sentinel_at(current)) {
          HeapObject* object = HeapObject::from_address(current);
          current += f(object);
        }
      }
    }
  }

  bool set_up();
  void mark_old();
  void drain();
  void compute_places();
  void update();
  void slide();
  void shrink_young_stacks();
  void finish();
  void verify_and_poison(Chunk** freed, word freed_count);
};

bool SandboxTailCollector::set_up() {
  space_->flush();
  for (ChunkListIterator it = space_->chunk_list_begin(); it != space_->chunk_list_end(); ++it) chunk_count_++;
  if (chunk_count_ == 0) return false;
  chunks_ = static_cast<Chunk**>(malloc(chunk_count_ * sizeof(Chunk*)));
  if (chunks_ == null) FATAL("tail-nursery prototype: no memory for the page list");
  word i = 0;
  first_young_ = -1;
  Chunk* boundary_chunk = heap_->gen_boundary_chunk_;
  for (ChunkListIterator it = space_->chunk_list_begin(); it != space_->chunk_list_end(); ++it) {
    Chunk* chunk = *it;
    if (chunk == boundary_chunk) first_young_ = i;
    chunks_[i++] = chunk;
  }
  if (boundary_chunk == null) {
    // No collection yet: everything is young.
    first_young_ = 0;
    boundary_ = chunks_[0]->start();
  } else {
    if (first_young_ < 0) FATAL("tail-nursery prototype: the boundary page is not in the heap");
    boundary_ = heap_->gen_boundary_;
  }
  page_count_ = chunk_count_ - first_young_;
  pages_ = static_cast<Page*>(malloc(page_count_ * sizeof(Page)));
  ranges_ = static_cast<uword*>(malloc(2 * page_count_ * sizeof(uword)));
  if (pages_ == null || ranges_ == null) FATAL("tail-nursery prototype: no memory for the page table");
  lo_ = ~static_cast<uword>(0);
  hi_ = 0;
  for (word p = 0; p < page_count_; p++) {
    Chunk* chunk = chunks_[first_young_ + p];
    GcMetadata::clear_mark_bits_for_chunk(chunk);
    uword start = p == 0 ? boundary_ : chunk->start();
    pages_[p].chunk = chunk;
    pages_[p].start = start;
    pages_[p].new_top = start;
    // Insertion sort of the ranges by address (a few pages).
    word j = p;
    while (j > 0 && ranges_[2 * (j - 1)] > start) {
      ranges_[2 * j] = ranges_[2 * (j - 1)];
      ranges_[2 * j + 1] = ranges_[2 * (j - 1) + 1];
      j--;
    }
    ranges_[2 * j] = start;
    ranges_[2 * j + 1] = chunk->end();
    if (start < lo_) lo_ = start;
    if (chunk->end() > hi_) hi_ = chunk->end();
  }
  // Tagged pointers are one above the object start.
  hi_ += Object::HEAP_TAG;
  young_bytes_ = heap_->new_space_used() - heap_->gen_old_used_;
  return true;
}

// The roots of the minor collection besides the runtime's: every slot of
// every old object.
void SandboxTailCollector::mark_old() {
  uint64 start = tail_now_ns();
  scanning_old_ = true;
  bool cards = cards_;
  old_objects_do([&](HeapObject* object) -> uword {
    uword size = object->size(program_);
    old_objects_++;
    old_bytes_ += size;
    if (cards && *GcMetadata::remembered_set_for(tail_raw(object)) != GcMetadata::NO_NEW_SPACE_POINTERS) {
      dirty_objects_++;
      dirty_bytes_ += size;
    }
    old_hit_ = false;
    object->roots_do(program_, this);
    if (old_hit_) {
      old_young_objects_++;
      old_young_bytes_ += size;
    }
    // The young objects found are traced after the walk (drain; a full mark
    // stack only marks, and the young pages are rescanned), so that the
    // walk's time is the old objects' alone.
    return size;
  });
  scanning_old_ = false;
  if (cards) {
    for (word i = 0; i <= first_young_; i++) {
      Chunk* chunk = chunks_[i];
      uword end = i == first_young_ ? boundary_ : chunk->end();
      for (uword card = chunk->start(); card < end; card += GcMetadata::CARD_SIZE) {
        old_cards_++;
        if (*GcMetadata::remembered_set_for(card) != GcMetadata::NO_NEW_SPACE_POINTERS) dirty_cards_++;
      }
    }
  }
  old_scan_ns_ += tail_now_ns() - start;
}

void SandboxTailCollector::drain() {
  while (true) {
    empty_stack();
    if (!overflowed_) return;
    overflowed_ = false;
    for (word i = 0; i < page_count_; i++) {
      uword current = pages_[i].start;
      uword end = pages_[i].chunk->end();
      while ((current = next_marked(current, end)) != 0) {
        HeapObject* object = HeapObject::from_address(current);
        object->roots_do(program_, this);
        empty_stack();
        current += object->size(program_);
      }
    }
  }
}

// Phase 2 of the in-place algorithm (SandboxInPlaceCollector::compute_places)
// with the destination starting at the boundary.
void SandboxTailCollector::compute_places() {
  word dp = 0;
  uword cursor = pages_[0].start;
  uword limit = pages_[0].chunk->usable_end();
  for (word p = 0; p < page_count_; p++) {
    Chunk* chunk = pages_[p].chunk;
    uword line = 1;
    uword line_place = 0;
    uword current = pages_[p].start;
    while ((current = next_marked(current, chunk->end())) != 0) {
      HeapObject* object = HeapObject::from_address(current);
      uword size = object->size(program_);
      live_bytes_ += size;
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
        if (dp >= p) FATAL("tail-nursery prototype: place after the object");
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

class TailUpdater : public RootCallback {
 public:
  TailUpdater(SandboxTailCollector* collector, bool check) : collector_(collector), check_(check) {}
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) {
      Object* value = roots[i];
      if (!is_heap_object(value)) continue;
      HeapObject* object = HeapObject::cast(value);
      if (!collector_->in_young(object)) continue;
      uword address = tail_raw(object);
      if (check_ && !SandboxTailCollector::is_marked(address)) {
        FATAL("tail-nursery prototype: slot %p points to an unmarked young object %p", roots + i, value);
      }
      roots[i] = HeapObject::from_address(SandboxTailCollector::place(address));
    }
  }

 private:
  SandboxTailCollector* collector_;
  bool check_;
};

void SandboxTailCollector::update() {
  TailUpdater updater(this, tail_verify());
  ObjectHeap* roots = heap_->process_heap_;
  roots->iterate_roots(&updater);
  roots->iterate_finalization_roots(&updater);
  uint64 start = tail_now_ns();
  old_objects_do([&](HeapObject* object) -> uword {
    uword size = object->size(program_);
    object->roots_do(program_, &updater);
    return size;
  });
  old_scan_ns_ += tail_now_ns() - start;
  for (word i = 0; i < page_count_; i++) {
    uword current = pages_[i].start;
    uword end = pages_[i].chunk->end();
    while ((current = next_marked(current, end)) != 0) {
      HeapObject* object = HeapObject::from_address(current);
      object->roots_do(program_, &updater);
      current += object->size(program_);
    }
  }
}

void SandboxTailCollector::slide() {
  for (word i = 0; i < page_count_; i++) {
    uword current = pages_[i].start;
    uword end = pages_[i].chunk->end();
    while ((current = next_marked(current, end)) != 0) {
      uword size = HeapObject::from_address(current)->size(program_);
      uword destination = place(current);
      if (destination != current) {
        memmove(reinterpret_cast<void*>(destination), reinterpret_cast<void*>(current), size);
      }
      current += size;
    }
  }
}

class TailStackShrinker : public RootCallback {
 public:
  void do_roots(Object** roots, word length) override {}
  bool shrink_stacks() const override { return true; }
};

void SandboxTailCollector::shrink_young_stacks() {
  TailStackShrinker shrinker;
  for (word i = 0; i < kept_; i++) {
    uword current = i == 0 ? pages_[0].start : pages_[i].chunk->start();
    while (current < pages_[i].new_top) {
      HeapObject* object = HeapObject::from_address(current);
      uword size = object->size(program_);
      if (is_stack(object)) object->roots_do(program_, &shrinker);
      current += size;
    }
  }
}

// TOIT_SANDBOX_GC_VERIFY=1: every reference the runtime holds into the heap
// (roots, finalizer nodes, the slots of every object of every page, old and
// young) must be the start of an object below its page's top, and no
// reference may point into a page the collection freed; then the freed
// space is poisoned. The object starts are recorded in the mark bits, which
// are cleared afterwards.
struct TailRange {
  uword start;
  uword end;
  uword top;  // 0 for a freed page.
};

static int tail_range_compare(const void* a, const void* b) {
  uword x = static_cast<const TailRange*>(a)->start;
  uword y = static_cast<const TailRange*>(b)->start;
  return x < y ? -1 : (x > y ? 1 : 0);
}

class TailChecker : public RootCallback {
 public:
  TailChecker(TailRange* ranges, word count) : ranges_(ranges), count_(count) {}
  void do_roots(Object** roots, word length) override {
    for (word i = 0; i < length; i++) {
      Object* value = roots[i];
      if (!is_heap_object(value)) continue;
      uword address = reinterpret_cast<uword>(value) - Object::HEAP_TAG;
      word low = 0;
      word high = count_;
      while (low < high) {
        word mid = (low + high) >> 1;
        if (address < ranges_[mid].start) {
          high = mid;
        } else if (address >= ranges_[mid].end) {
          low = mid + 1;
        } else {
          if (ranges_[mid].top == 0) FATAL("tail-nursery prototype: slot %p holds %p, in a freed page", roots + i, value);
          bool ok = address < ranges_[mid].top &&
                    (*GcMetadata::mark_bits_for(address) & (1u << ((address >> WORD_SHIFT) & 31))) != 0;
          if (!ok) FATAL("tail-nursery prototype: slot %p holds %p, not an object of the heap", roots + i, value);
          break;
        }
      }
    }
  }

 private:
  TailRange* ranges_;
  word count_;
};

void SandboxTailCollector::verify_and_poison(Chunk** freed, word freed_count) {
  if (!tail_verify()) return;
  // The heap as it is now (the old pages and the kept young pages) and the
  // freed pages, sorted by address.
  word count = first_young_ + kept_;
  word all = count + freed_count;
  TailRange* ranges = static_cast<TailRange*>(malloc(all * sizeof(TailRange)));
  if (ranges == null) FATAL("tail-nursery prototype: no memory to verify");
  for (word i = 0; i < first_young_; i++) {
    uword current = chunks_[i]->start();
    while (!has_sentinel_at(current)) current += HeapObject::from_address(current)->size(program_);
    ranges[i] = { chunks_[i]->start(), chunks_[i]->end(), current };
  }
  for (word p = 0; p < kept_; p++) {
    ranges[first_young_ + p] = { pages_[p].chunk->start(), pages_[p].chunk->end(), pages_[p].new_top };
  }
  for (word f = 0; f < freed_count; f++) ranges[count + f] = { freed[f]->start(), freed[f]->end(), 0 };
  for (word i = 0; i < count; i++) {
    uword start = ranges[i].start;
    memset(GcMetadata::mark_bits_for(start), 0, (ranges[i].end - start) >> GcMetadata::MARK_BITS_SHIFT);
    for (uword current = start; current < ranges[i].top;) {
      *GcMetadata::mark_bits_for(current) |= 1u << ((current >> WORD_SHIFT) & 31);
      current += HeapObject::from_address(current)->size(program_);
    }
  }
  qsort(ranges, all, sizeof(TailRange), tail_range_compare);
  TailChecker checker(ranges, all);
  heap_->process_heap_->iterate_roots(&checker);
  heap_->process_heap_->iterate_finalization_roots(&checker);
  for (word i = 0; i < all; i++) {
    for (uword current = ranges[i].start; current < ranges[i].top;) {
      HeapObject* object = HeapObject::from_address(current);
      object->roots_do(program_, &checker);
      current += object->size(program_);
    }
  }
  for (word i = 0; i < all; i++) {
    memset(GcMetadata::mark_bits_for(ranges[i].start), 0, (ranges[i].end - ranges[i].start) >> GcMetadata::MARK_BITS_SHIFT);
  }
  free(ranges);
  // Poison: the rest of each kept young page (after its sentinel) and every
  // freed page.
  for (word p = 0; p < kept_; p++) {
    for (uword a = pages_[p].new_top + WORD_SIZE; a < pages_[p].chunk->end(); a += WORD_SIZE) {
      *reinterpret_cast<uword*>(a) = POISON;
    }
  }
  for (word f = 0; f < freed_count; f++) {
    for (uword a = freed[f]->start(); a < freed[f]->end(); a += WORD_SIZE) *reinterpret_cast<uword*>(a) = POISON;
  }
}

// The page list after the collection: the old pages as they were, then the
// kept young pages in compaction order; the other young pages freed.
void SandboxTailCollector::finish() {
  for (word p = 0; p < kept_; p++) write_sentinel_at(pages_[p].new_top);
  word freed_count = page_count_ - kept_;
  Chunk** freed = freed_count > 0 ? static_cast<Chunk**>(malloc(freed_count * sizeof(Chunk*))) : null;
  if (freed_count > 0 && freed == null) FATAL("tail-nursery prototype: no memory for the freed pages");
  for (word p = kept_; p < page_count_; p++) freed[p - kept_] = pages_[p].chunk;
  verify_and_poison(freed, freed_count);
  // The old pages' used bytes, from the heap's count (gen_old_used_ is all of
  // the heap's used bytes after the last collection).
  uword head = boundary_ - chunks_[first_young_]->start();
  uword closed = heap_->gen_old_used_ - head;  // The old pages before the boundary page.
  // The new list reuses chunks_: the old pages, then the kept young pages.
  for (word p = 0; p < page_count_; p++) {
    Chunk* chunk = pages_[p].chunk;
    GcMetadata::clear_mark_bits_for_chunk(chunk);
    if (p < kept_) {
      chunks_[first_young_ + p] = chunk;
      if (p < kept_ - 1) closed += pages_[p].new_top - chunk->start();
    }
  }
  heap_->gen_install(chunks_, first_young_ + kept_, pages_[kept_ - 1].new_top, closed);
  for (word f = 0; f < freed_count; f++) ObjectMemory::free_chunk(freed[f]);
  free(freed);
}

void SandboxTailCollector::collect() {
  uint64 t0 = tail_now_ns();
  if (!set_up()) return;
  ObjectHeap* roots = heap_->process_heap_;

  roots->iterate_roots(this);
  empty_stack();
  mark_old();
  drain();
  roots->process_registered_callback_finalizers(this, this);
  roots->process_finalizer_queue(this, this);
  drain();
  roots->process_registered_vm_finalizers(this, this);
  drain();
  uint64 t1 = tail_now_ns();
  compute_places();
  uint64 t2 = tail_now_ns();
  uint64 old_before_update = old_scan_ns_;
  update();
  uint64 t3 = tail_now_ns();
  slide();
  uint64 t4 = tail_now_ns();
  shrink_young_stacks();
  finish();
  uint64 t5 = tail_now_ns();
  uint64 old_mark = old_before_update;
  uint64 old_update = old_scan_ns_ - old_before_update;
  phase_ns_[0] = (t1 - t0) - old_mark;
  phase_ns_[1] = t2 - t1;
  phase_ns_[2] = (t3 - t2) - old_update;
  phase_ns_[3] = t4 - t3;
  phase_ns_[4] = t5 - t4;
  total_ns_ = t5 - t0;
}

// After every collection with TOIT_SANDBOX_GC_GEN_CARDS: the young region is
// empty, so no old object holds a young reference and every card of the
// heap's pages can be cleared.
static void tail_clear_cards(SemiSpace* space) {
  for (ChunkListIterator it = space->chunk_list_begin(); it != space->chunk_list_end(); ++it) {
    GcMetadata::initialize_remembered_set_for_chunk(*it);
  }
}

void TwoSpaceHeap::gen_install(Chunk** pages, word count, uword top, uword closed) {
  while (semi_space_.chunk_list_.remove_first() != null) {}
  for (word i = 0; i < count; i++) semi_space_.chunk_list_.append(pages[i]);
  Chunk* last = pages[count - 1];
  semi_space_.top_ = top;
  semi_space_.limit_ = last->end();
  copying_closed_used_ = closed;
  copying_current_ = null;
  // Every survivor is promoted: the boundary is the new top.
  gen_boundary_chunk_ = last;
  gen_boundary_ = top;
  gen_old_used_ = new_space_used();
}

GcType TwoSpaceHeap::gen_minor_collect() {
  SandboxTailCollector collector(this);
  collector.collect();
  if (tail_cards()) tail_clear_cards(&semi_space_);
  if (stats_ != null) {
    GcStats* s = stats_;
    s->gen_minors++;
    s->gen_young_bytes += collector.young_bytes_;
    s->gen_survived_bytes += collector.live_bytes_;
    if (collector.live_bytes_ > s->gen_max_survived) s->gen_max_survived = collector.live_bytes_;
    s->gen_old_bytes += collector.old_bytes_;
    if (collector.old_bytes_ > s->gen_max_old_bytes) s->gen_max_old_bytes = collector.old_bytes_;
    s->gen_old_objects += collector.old_objects_;
    s->gen_old_young_objects += collector.old_young_objects_;
    s->gen_old_young_bytes += collector.old_young_bytes_;
    s->gen_old_young_slots += collector.old_young_slots_;
    s->gen_dirty_objects += collector.dirty_objects_;
    s->gen_dirty_bytes += collector.dirty_bytes_;
    s->gen_dirty_cards += collector.dirty_cards_;
    s->gen_old_cards += collector.old_cards_;
    s->gen_minor_ns += collector.total_ns_;
    if (collector.total_ns_ > s->gen_max_minor_ns) {
      s->gen_max_minor_ns = collector.total_ns_;
      s->gen_old_scan_ns_at_max = collector.old_scan_ns_;
    }
    s->gen_old_scan_ns += collector.old_scan_ns_;
    if (collector.old_scan_ns_ > s->gen_max_old_scan_ns) s->gen_max_old_scan_ns = collector.old_scan_ns_;
    for (int i = 0; i < 5; i++) s->gen_phase_ns[i] += collector.phase_ns_[i];
    s->note_pages(size() / TOIT_PAGE_SIZE);
    if (Flags::tracegc) {
      printf("[tail-nursery minor %d: young %zu, survived %zu, old %zu (%zu objects), %llu ns (old walks %llu), pages %zu, external %zu]\n",
             s->pid, static_cast<size_t>(collector.young_bytes_), static_cast<size_t>(collector.live_bytes_),
             static_cast<size_t>(collector.old_bytes_), static_cast<size_t>(collector.old_objects_),
             static_cast<unsigned long long>(collector.total_ns_),
             static_cast<unsigned long long>(collector.old_scan_ns_), static_cast<size_t>(size() / TOIT_PAGE_SIZE),
             static_cast<size_t>(process_heap_->external_memory()));
    }
  }
  return NEW_SPACE_GC;
}

void TwoSpaceHeap::gen_after_full(uword used_before, uword old_before, uword live_after) {
  // The tail reuse of the proved collector's glue would allocate into an old
  // page: never in this mode.
  rust_tail_chunk_ = null;
  gen_full_wanted_ = false;
  gen_boundary_chunk_ = copying_current_chunk();
  gen_boundary_ = semi_space_.top_;
  gen_old_used_ = new_space_used();
  if (tail_cards()) tail_clear_cards(&semi_space_);
  if (Flags::tracegc) {
    printf("[tail-nursery full: pages %zu, external %zu, limit %zd]\n", static_cast<size_t>(size() / TOIT_PAGE_SIZE),
           static_cast<size_t>(process_heap_->external_memory()), static_cast<ssize_t>(process_heap_->limit()));
  }
  if (stats_ != null) {
    stats_->gen_fulls++;
    stats_->gen_full_used_before += used_before;
    stats_->gen_full_old_before += old_before;
    stats_->gen_full_live_after += live_after;
    uword pages = size() / TOIT_PAGE_SIZE;
    if (pages > stats_->gen_max_heap_pages_full) stats_->gen_max_heap_pages_full = pages;
  }
}

void GcStats::print_gen() {
  printf("GCGEN pid=%d nursery=%zu minors=%zu fulls=%zu minor_us=%llu max_minor_us=%llu full_us=%llu max_full_us=%llu"
         " minor_instr=%llu full_instr=%llu max_minor_instr=%llu max_full_instr=%llu young=%llu survived=%llu max_survived=%zu old=%llu max_old=%zu"
         " old_objects=%llu old_young_objects=%llu old_young_bytes=%llu old_young_slots=%llu"
         " dirty_objects=%llu dirty_bytes=%llu dirty_cards=%llu old_cards=%llu"
         " minor_ns=%llu max_minor_ns=%llu old_scan_ns=%llu max_old_scan_ns=%llu old_scan_ns_at_max=%llu"
         " phase_ns=%llu,%llu,%llu,%llu,%llu full_used_before=%llu full_old_before=%llu full_live_after=%llu"
         " max_full_pages=%zu\n",
         pid, static_cast<size_t>(gen_nursery_pages), static_cast<size_t>(gen_minors), static_cast<size_t>(gen_fulls),
         static_cast<unsigned long long>(gen_minor_us), static_cast<unsigned long long>(gen_max_minor_us),
         static_cast<unsigned long long>(gen_full_us), static_cast<unsigned long long>(gen_max_full_us),
         static_cast<unsigned long long>(gen_minor_instr), static_cast<unsigned long long>(gen_full_instr),
         static_cast<unsigned long long>(gen_max_minor_instr), static_cast<unsigned long long>(gen_max_full_instr),
         static_cast<unsigned long long>(gen_young_bytes), static_cast<unsigned long long>(gen_survived_bytes),
         static_cast<size_t>(gen_max_survived), static_cast<unsigned long long>(gen_old_bytes),
         static_cast<size_t>(gen_max_old_bytes), static_cast<unsigned long long>(gen_old_objects),
         static_cast<unsigned long long>(gen_old_young_objects), static_cast<unsigned long long>(gen_old_young_bytes),
         static_cast<unsigned long long>(gen_old_young_slots), static_cast<unsigned long long>(gen_dirty_objects),
         static_cast<unsigned long long>(gen_dirty_bytes), static_cast<unsigned long long>(gen_dirty_cards),
         static_cast<unsigned long long>(gen_old_cards), static_cast<unsigned long long>(gen_minor_ns),
         static_cast<unsigned long long>(gen_max_minor_ns), static_cast<unsigned long long>(gen_old_scan_ns),
         static_cast<unsigned long long>(gen_max_old_scan_ns), static_cast<unsigned long long>(gen_old_scan_ns_at_max),
         static_cast<unsigned long long>(gen_phase_ns[0]), static_cast<unsigned long long>(gen_phase_ns[1]),
         static_cast<unsigned long long>(gen_phase_ns[2]), static_cast<unsigned long long>(gen_phase_ns[3]),
         static_cast<unsigned long long>(gen_phase_ns[4]), static_cast<unsigned long long>(gen_full_used_before),
         static_cast<unsigned long long>(gen_full_old_before), static_cast<unsigned long long>(gen_full_live_after),
         static_cast<size_t>(gen_max_heap_pages_full));
}

}  // namespace toit

#endif  // TOIT_SANDBOX_GC_TAIL
