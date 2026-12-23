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

// The combined modes' handover after a sweep or an evacuation, the glue
// alone (GENSWEEP.md 7.2's `gen-glue-full` with the sweep's page list; the
// job gen-glue-full-sweep): CMake TOIT_SANDBOX_RUST_GC_GEN with
// TOIT_SANDBOX_RUST_GC_SWEEP (hosts only). verified/gc/GENSWEEP.md 7.1
// clause 3 (T2's full-collection sentence in the combined modes) and clause
// 5 ((S4) with generations active). The functions under test are the VM's,
// extracted from src/sandbox_gc.cc (mc-mutants/gen-sweep.sh,
// gen_sweep_glue_inc): the class SandboxRustCollector,
// SandboxRustCollector::apply_sweep (its generational block: the kept
// pages moved to the front of the tables, the kept page of top 0 after
// them) and TwoSpaceHeap::{rust_gen_after_full, rust_gen_old_reserve,
// rust_gen_active, rust_gen_minor_allowed, rust_gen_fresh_page}. The
// harness hands apply_sweep a sweep's result (the table: the heap's pages
// in address order; any new tops below the page's words, 0 among them in
// any position, so the kept pages need not be a prefix of the table; any
// live words up to their sum) and then calls rust_gen_after_full with the
// arguments TwoSpaceHeap::collect passes after a sweep that ran
// (collector.chunks(), tused(), gen_kept(), kept_spare()), the window, the
// current page, the tail and the pages taken as collect sets them before
// the call (copying_pages_since_gc_ = kept_spare() ? 1 : 0, no current
// page, the tail the collector named or none: rust_gc_reuse_tail). That
// collect makes these calls in this order on a sweep's result is
// gc-rebuild-gen-sweep*'s (the VM's TwoSpaceHeap::collect, slow tier). An
// evacuation's result reaches the same code (apply_sweep, its generational
// block, rust_gen_after_full) with the target pages among the table's.
// Properties (group `handover`):
//   a full collection that ran pays the full collection owed;
//   without room for the records generations go off (no old page);
//   the old pages are the pages with a non-zero new top in table order
//     with their new tops, their bytes the sum of the tops (T2; T1 E6's
//     records for the next minor collection);
//   the page list is the old pages in table order, then the kept page of
//     top 0 (if any) at the end;
//   the card bytes cleared are exactly the old pages' and, with
//     generations active, the kept page of top 0's (rust_gen_clear_cards
//     by its contract, gen-glue-cards: a stub that records the pages);
//   with generations active: no current page and no reopenable tail; with
//     the kept page of top 0 beside an old page, that page is the young
//     space, the window over it from its start, one page taken; otherwise
//     the window is closed at the last old page's top (top and limit
//     there, no page taken, the closed bytes the old pages' less the last
//     one's), so the next allocation takes a fresh page;
//   with generations inactive the window and the tail as apply_sweep and
//     collect left them ((S4) without generations: gc-rebuild-sweep's);
//   the glue does not stop the VM on such a result (no FATAL).
// Stubs, outside the properties: Chunk's constructor (descriptors at fixed
// page-aligned addresses, no memory behind them), the sentinel write
// (recorded nowhere: gc-rebuild-sweep's property), the mark bits' clearing
// (memset), ObjectMemory::free_chunk and the page pool, keep_spare_page
// (any answer), the hosts' verify modes (off), TOIT_SANDBOX_GC_GEN_MIN_KB
// (any value), malloc (the records' growth may fail). The heap object is
// declared, not defined (arbitrary contents; the members used are set).
// Bounds: CXXV_NF pages (3: every position of a page of top 0 among
// kept ones); the old records before: none with room for none, or any
// count with room for one page or for all.

#include "prelude.h"
#include <stdlib.h>
#include <string.h>
#include <atomic>
static void* cxxv_clear(void* p, int, size_t) { return p; }
#define private public
#define protected public
#define memset cxxv_clear
#include "heap.h"
#include "objects_inline.h"
#include "process.h"
#include "third_party/dartino/two_space_heap.h"
#include "third_party/dartino/gc_metadata.h"
#undef memset
#undef protected
#undef private

#ifndef CXXV_NF
#define CXXV_NF 3
#endif

using namespace toit;

static const int NF = CXXV_NF;
static const uword PAGE = TOIT_PAGE_SIZE;
static const uword PW = TOIT_PAGE_SIZE / WORD_SIZE;

static int nfreed;
static Chunk* freed_pages[CXXV_NF];
static bool keep_called, keep_answer;
static int ncleared;
static Chunk* cleared[CXXV_NF + 1];

static void* cxxv_malloc(size_t size) {
  if (nondet_bool()) return nullptr;
  return malloc(size);
}
static void cxxv_sentinel(uword) {}

namespace toit {
Chunk::Chunk(Space* owner, uword start, uword size)
    : owner_(owner), start_(start), end_(start + size), scavenge_pointer_(start) {}
Chunk::~Chunk() {}
void ObjectMemory::free_chunk(Chunk* chunk) {
  CXXV_ASSUME(nfreed < NF);
  freed_pages[nfreed++] = chunk;
}
static void rust_pool_put(Chunk* chunk) { ObjectMemory::free_chunk(chunk); }
static std::atomic<uint32> rust_gc_spare_kept{0};
static std::atomic<uint32> rust_gc_spare_refused{0};
static uword min_old_h;
static uword rust_gen_min_old_bytes() { return min_old_h; }
static bool cxxv_gen_verify() { return false; }
void fail(const char*, ...) {
  CXXV_ASSERT(false, "handover: the glue does not stop the VM on a sweep's result");
  exit(0);
}
// rust_gen_clear_cards by its contract (gen-glue-cards).
bool TwoSpaceHeap::rust_gen_clear_cards(Chunk* chunk, bool only_if_dirty) {
  bool result = only_if_dirty ? nondet_bool() : true;
  if (result) {
    CXXV_ASSUME(ncleared < NF + 1);
    cleared[ncleared++] = chunk;
  }
  return result;
}
#define malloc cxxv_malloc
#define write_sentinel_at cxxv_sentinel
#define private public
#include "gen_sweep_glue.inc"
#undef private
#undef write_sentinel_at
#undef malloc
bool SandboxRustCollector::keep_spare_page(ObjectHeap*, uword) {
  CXXV_ASSUME(!keep_called);
  keep_called = true;
  keep_answer = nondet_bool();
  return keep_answer;
}
#ifndef TOIT_FREERTOS
void SandboxRustCollector::verify_sweep(Chunk**, uword*) {}
#endif
}  // namespace toit

extern TwoSpaceHeap heap_under_test;

static bool was_cleared(const Chunk* chunk) {
  bool found = false;
  for (int k = 0; k < ncleared; k++) found = found || cleared[k] == chunk;
  return found;
}

int main() {
  TwoSpaceHeap* heap = &heap_under_test;
  SemiSpace& space = heap->semi_space_;
  ChunkList* list = &space.chunk_list_;
  list->anchor_.next_ = list->anchor_.prev_ = &list->anchor_;
  // The table: the heap's pages in address order.
  static Chunk* chunks[NF + 1];
  static uword tused[NF + 1];
  static Chunk* pages[NF];
  uword sum = 0;
  for (int i = 0; i < NF; i++) {
    pages[i] = new Chunk(&space, (2 * static_cast<uword>(i) + 1) * PAGE, PAGE);
    CXXV_ASSUME(pages[i] != nullptr);
    list->append(pages[i]);
    chunks[i] = pages[i];
    uword t = nondet_ulong();
    CXXV_ASSUME(t < PW);
    tused[i] = t;
    sum += t;
  }
  uword live = nondet_ulong();
  CXXV_ASSUME(live <= sum);
  uword orig[NF];
  for (int i = 0; i < NF; i++) orig[i] = tused[i];

  // The generational state before (generations on: the handover's branch).
  static Chunk* old_store[NF + 1];
  static uword used_store[NF + 1];
  heap->rust_gen_ = true;
  // Room for none, for one page (two kept pages need a growth, which may
  // fail with a record kept), or for every page.
  int room = nondet_int();
  CXXV_ASSUME(0 <= room && room <= 2);
  // (Room for one: malloc'ed, as the glue frees it when it grows.)
  Chunk** old_one = static_cast<Chunk**>(malloc(sizeof(Chunk*)));
  uword* used_one = static_cast<uword*>(malloc(sizeof(uword)));
  CXXV_ASSUME(old_one != nullptr && used_one != nullptr);
  heap->rust_gen_old_ = room == 0 ? nullptr : room == 1 ? old_one : old_store;
  heap->rust_gen_used_ = room == 0 ? nullptr : room == 1 ? used_one : used_store;
  heap->rust_gen_old_capacity_ = room == 0 ? 0 : room == 1 ? 1 : NF + 1;
  uword count = nondet_ulong();
  CXXV_ASSUME(count <= heap->rust_gen_old_capacity_);
  for (uword p = 0; p < count; p++) {
    heap->rust_gen_old_[p] = pages[0];
    heap->rust_gen_used_[p] = nondet_ulong();
  }
  heap->rust_gen_old_count_ = count;
  heap->rust_gen_old_bytes_ = nondet_ulong();
  heap->rust_gen_full_next_ = nondet_bool();
  min_old_h = nondet_ulong();
  heap->copying_closed_used_ = nondet_ulong();
  uword since = nondet_ulong();

  // The sweep's result handed to the glue, then rust_gen_after_full as
  // TwoSpaceHeap::collect calls it.
  SandboxRustCollector collector(heap);
  collector.nf_ = NF;
  collector.sweep_ = true;
  collector.chunks_ = chunks;
  collector.tused_ = tused;
  collector.apply_sweep(nullptr, chunks, tused, PW, live);
  heap->copying_pages_since_gc_ = collector.kept_spare() ? 1 : 0;
  heap->copying_current_ = nullptr;
  heap->rust_tail_chunk_ = nondet_bool() ? collector.tail_chunk() : nullptr;
  heap->rust_tail_top_ = collector.tail_top();
  uword top_after = space.top_, limit_after = space.limit_;
  Chunk* tail_after = heap->rust_tail_chunk_;
  heap->rust_gen_after_full(true, since, collector.pages_before(), collector.chunks(), collector.tused(),
                            collector.gen_kept(), collector.kept_spare());

  // What the texts name, from the collector's result (orig: the glue moves
  // its tables): the pages with a non-zero new top in table order; the
  // first page of top 0, kept when no page has a live object or
  // keep_spare_page agreed.
  int seq[NF];
  int n = 0, zero = -1;
  uword old_sum = 0;
  for (int i = 0; i < NF; i++) {
    if (orig[i] != 0) {
      seq[n++] = i;
      old_sum += orig[i];
    } else if (zero < 0) {
      zero = i;
    }
  }
  bool spare = zero >= 0 && (n == 0 || (keep_called && keep_answer));

  CXXV_ASSERT(!heap->rust_gen_full_next_, "handover: a full collection that ran pays the one owed");
  if (!heap->rust_gen_) {
    CXXV_ASSERT(heap->rust_gen_old_count_ == 0 && !heap->rust_gen_minor_allowed(),
                "handover: without room for the records generations go off");
    return 0;
  }
  bool ok = heap->rust_gen_old_count_ == static_cast<uword>(n) && heap->rust_gen_old_bytes_ == (old_sum << WORD_SHIFT);
  for (int i = 0; i < n && i < static_cast<int>(heap->rust_gen_old_count_); i++) {
    ok = ok && heap->rust_gen_old_[i] == pages[seq[i]] && heap->rust_gen_used_[i] == orig[seq[i]];
  }
  CXXV_ASSERT(ok, "handover: the old pages are the pages with a non-zero new top in table order with their new tops");
  // The page list: the old pages, then the kept page of top 0.
  ChunkList::Element* e = list->anchor_.next_;
  bool order = true;
  for (int i = 0; i < n; i++) {
    order = order && e != &list->anchor_ && static_cast<Chunk*>(e) == pages[seq[i]];
    if (e != &list->anchor_) e = e->next_;
  }
  if (spare) {
    order = order && e != &list->anchor_ && static_cast<Chunk*>(e) == pages[zero];
    if (e != &list->anchor_) e = e->next_;
  }
  CXXV_ASSERT(order && e == &list->anchor_, "handover: the page list is the old pages in table order, then the kept page of top 0");
  bool active = heap->rust_gen_active();
  Chunk* young = spare && n > 0 && active ? pages[zero] : nullptr;
  bool cards = true;
  for (int i = 0; i < n; i++) cards = cards && was_cleared(pages[seq[i]]);
  if (young != nullptr) cards = cards && was_cleared(young);
  for (int k = 0; k < ncleared; k++) {
    bool own = young != nullptr && cleared[k] == young;
    for (int i = 0; i < n; i++) own = own || cleared[k] == pages[seq[i]];
    cards = cards && own;
  }
  CXXV_ASSERT(cards, "handover: the card bytes cleared are the old pages' and, with generations active, the kept page of top 0's");
  if (!active) {
    CXXV_ASSERT(space.top_ == top_after && space.limit_ == limit_after && heap->rust_tail_chunk_ == tail_after &&
                heap->copying_current_ == nullptr,
                "handover: with generations inactive the window and the tail as the collection left them");
    return 0;
  }
  CXXV_ASSERT(heap->copying_current_ == nullptr && heap->rust_tail_chunk_ == nullptr,
              "handover: with generations active no current page and no reopenable tail");
  if (young != nullptr) {
    CXXV_ASSERT(space.top_ == young->start() && space.limit_ == young->end() && heap->copying_current_chunk() == young &&
                heap->copying_pages_since_gc_ == 1,
                "handover: with generations active the kept page of top 0 is the young space, the window from its start");
    return 0;
  }
  Chunk* last = pages[seq[n - 1]];
  uword top = last->start() + (orig[seq[n - 1]] << WORD_SHIFT);
  CXXV_ASSERT(heap->copying_current_chunk() == last && space.top_ == top && space.limit_ == top &&
              heap->copying_pages_since_gc_ == 0 &&
              heap->copying_closed_used_ == (old_sum << WORD_SHIFT) - (orig[seq[n - 1]] << WORD_SHIFT),
              "handover: with generations active and no kept page of top 0 the window is closed at the last old page's top");
  return 0;
}
