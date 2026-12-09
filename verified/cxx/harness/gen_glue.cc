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

// The glue of the proved minor collection (CMake TOIT_SANDBOX_RUST_GC_GEN,
// hosts only; verified/gc/GENERATIONAL.md sections 15.6 and 16.2; the
// derivation point's T1 and the after-the-call text T2 are PROPOSED,
// awaiting the owner). The functions under test are the VM's, extracted from
// src/sandbox_gc.cc by run.sh (gen_glue_inc) into gen_glue.inc:
// rust_gen_young_table, rust_gen_sort_words, rust_gen_old_tables,
// rust_gen_find_running, rust_gen_relink, OldPages and rust_gen_is_old,
// TwoSpaceHeap::{rust_gen_clear_cards, rust_gen_fresh_page,
// rust_gen_reserve, rust_gen_old_reserve, rust_gen_active,
// rust_gen_minor_allowed, rust_gen_after_full}. One job per CXXV_GEN_JOB, each
// over every input within its bounds (at most 3 old and 3 young pages, page
// starts symbolic where the property depends on them):
//   1 RELINK (T2): the page list after a minor collection is the old pages,
//     then the kept young pages in table order; they become old pages with
//     their new tops; the first freed young page is the fresh page, every
//     other freed one is freed exactly once; the heap never grows.
//   2 YOUNG TABLE (T1 E1, E8) and 8 OLD TABLES (T1 E6): the young table is the list's pages after the
//     old ones, sorted by address; the old tables are the old pages in the
//     protocol's order with their used words and first card bytes; the
//     sorted copy is sorted and a permutation of them.
//   4 RUNNING (T1 E7): the running stack's place among the old pages.
//   5 CARDS (T2): clearing a page's cards writes exactly that page's card
//     bytes (no other heap's), and reports whether one was dirty.
//   6 RESERVE and 9 OLD RESERVE (T2, the fallback): a failed growth of the tables (6) or of the
//     old-page arrays leaves them as they were (the minor collection then
//     falls back having written nothing); a successful one keeps the old
//     pages' records.
//   7 FRESH (T2): after a collection the young space starts page-aligned:
//     the fresh page last in the list with the allocation window over all
//     of it, or the window closed at the last old page's top.
//   10 SKIPPED (T2, the fallback: a full collection that is skipped; the
//     trusted-text review's finding 1): a skipped full collection changes
//     no generational state (old pages, used words, page list, window, pages
//     taken since the last collection), so a full collection owed (an old
//     page's tail reopened at the heap's limit) stays owed and no minor
//     collection is allowed before a full collection that ran; one that ran
//     pays it (its result reduced to the heap's first page: recording kept
//     pages clears their card bytes, beyond the job's memory).
// (3, the node array, is gen_nodes.cc.) Stubs, outside the properties:
// Chunk's constructor (a descriptor), ObjectMemory::free_chunk (records),
// malloc and free (any allocation may fail; frees recorded), the metadata
// bias (a scratch card table, as heap_quota.h's).

#include "prelude.h"
#include <stdlib.h>
#include <string.h>
#define private public
#define protected public
#include "heap.h"
#include "objects_inline.h"
#include "third_party/dartino/two_space_heap.h"
#undef protected
#undef private

using namespace toit;

static unsigned nfreed;
static Chunk* freed[4];
static unsigned nreleased;
static void* released[4];

static void* cxxv_malloc(size_t size) {
  if (nondet_bool()) return nullptr;
  return malloc(size);
}
static void cxxv_free(void* p) {
  if (p != nullptr && nreleased < 4) released[nreleased++] = p;
}

namespace toit {
Chunk::Chunk(Space* owner, uword start, uword size)
    : owner_(owner), start_(start), end_(start + size), scavenge_pointer_(start) {}
Chunk::~Chunk() {}
void ObjectMemory::free_chunk(Chunk* chunk) {
  CXXV_ASSERT(nfreed < 4, "freed: a bounded number of pages is freed");
  freed[nfreed++] = chunk;
}
// TOIT_SANDBOX_GC_GEN_MIN_KB (a knob read from the environment): any value.
static uword cxxv_min_old_bytes;
static uword rust_gen_min_old_bytes() { return cxxv_min_old_bytes; }
#define malloc cxxv_malloc
#define free cxxv_free
#define qsort cxxv_no_qsort
#include "gen_glue.inc"
#undef malloc
#undef free
#undef qsort
}  // namespace toit

static const uword PAGE = TOIT_PAGE_SIZE;
static const uword PW = TOIT_PAGE_SIZE / WORD_SIZE;
static const uword REGION = uword(1) << (WORD_BIT_SIZE - 4);

// A symbolic page start: page-aligned, in [PAGE, REGION).
static uword page_start() {
  uword s = nondet_ulong();
  CXXV_ASSUME(s % PAGE == 0 && s >= PAGE && s < REGION);
  return s;
}

static uword nondet_upto(uword n) {
  uword v = nondet_ulong();
  CXXV_ASSUME(v <= n);
  return v;
}

#if CXXV_GEN_JOB == 1
int main() {
  Chunk* pages[6];
  for (uword k = 0; k < 6; k++) pages[k] = new Chunk(nullptr, (k + 1) * PAGE, PAGE);
  uword no = nondet_upto(3);
  uword nf = nondet_upto(3);
  CXXV_ASSUME(nf >= 1);
  uword tn = nondet_upto(nf);
  CXXV_ASSUME(tn >= 1);  // collect_minor: 1 <= tn <= nf.
  Chunk* old[6];
  uword used[6];
  uword used0[3];
  for (uword p = 0; p < no; p++) {
    old[p] = pages[p];
    used[p] = used0[p] = nondet_upto(PW - 1);
  }
  Chunk* young[3];
  uword tused[3];
  for (uword i = 0; i < nf; i++) {
    young[i] = pages[no + i];
    tused[i] = nondet_upto(PW - 1);
  }
  ChunkList list;
  // Any content before (relink rebuilds the list).
  if (nondet_bool()) list.append(pages[5]);
  Chunk* spare = rust_gen_relink(&list, old, used, no, young, tused, nf, tn);
  uword index = 0;
  for (auto chunk : list) {
    CXXV_ASSERT(index < no + tn, "relink: the list holds the old and the kept young pages only");
    Chunk* expected = index < no ? old[index] : young[index - no];
    CXXV_ASSERT(chunk == expected, "relink: the old pages, then the kept young pages in table order");
    index++;
  }
  CXXV_ASSERT(index == no + tn, "relink: every old and kept young page is in the list");
  for (uword p = 0; p < no; p++) {
    CXXV_ASSERT(old[p] == pages[p] && used[p] == used0[p], "relink: the old pages' records are unchanged");
  }
  for (uword i = 0; i < tn; i++) {
    CXXV_ASSERT(old[no + i] == young[i] && used[no + i] == tused[i], "relink: a kept young page is old with its new top");
  }
  CXXV_ASSERT(spare == (tn < nf ? young[tn] : nullptr), "freed: the first freed young page is the fresh page");
  CXXV_ASSERT(nfreed == (tn + 1 < nf ? nf - tn - 1 : 0), "freed: every other freed young page is freed once");
  for (uword k = 0; k < nfreed; k++) {
    CXXV_ASSERT(freed[k] == young[tn + 1 + k], "freed: every other freed young page is freed once");
  }
  CXXV_ASSERT(index + (spare != nullptr ? 1 : 0) + nfreed == no + nf, "freed: the heap never grows");
}
#endif

#if CXXV_GEN_JOB == 2
int main() {
  uword no = nondet_upto(2);
  uword nf = nondet_upto(2);
  CXXV_ASSUME(nf >= 1);
  Chunk* all[6];
  uword starts[6];
  for (uword k = 0; k < no + nf; k++) {
    starts[k] = page_start();
    for (uword m = 0; m < k; m++) CXXV_ASSUME(starts[m] != starts[k]);
    all[k] = new Chunk(nullptr, starts[k], PAGE);
  }
  ChunkList list;
  for (uword k = 0; k < no + nf; k++) list.append(all[k]);
  // Any card table placement (only the arithmetic of remembered_set_for).
  GcMetadata::singleton_.remembered_set_bias_ = nondet_ulong();
  Chunk* chunks[3];
  uword count = rust_gen_young_table(&list, no, chunks);
  CXXV_ASSERT(count == nf, "young_table: every young page is in the table");
  for (uword i = 0; i < nf; i++) {
    bool found = false;
    for (uword k = no; k < no + nf; k++) found = found || chunks[i] == all[k];
    CXXV_ASSERT(found, "young_table: the table holds the young pages only");
    if (i > 0) CXXV_ASSERT(chunks[i - 1]->start() < chunks[i]->start(), "young_table: sorted by address");
  }
}
#endif

#if CXXV_GEN_JOB == 8
// 8 OLD TABLES (T1 E6; job 2's second half, a job of its own for time).
int main() {
  uword no = nondet_upto(2);
  Chunk* all[3];
  for (uword k = 0; k < no; k++) {
    uword start = page_start();
    for (uword m = 0; m < k; m++) CXXV_ASSUME(all[m]->start() != start);
    all[k] = new Chunk(nullptr, start, PAGE);
  }
  GcMetadata::singleton_.remembered_set_bias_ = 0;  // The arithmetic only (any bias: the same expression).
  uword used[3], otab[3], oused[3], cdtab[3], osorted[3];
  for (uword p = 0; p < no; p++) used[p] = nondet_upto(PW - 1);
  rust_gen_old_tables(all, used, no, otab, oused, cdtab, osorted);
  for (uword p = 0; p < no; p++) {
    CXXV_ASSERT(otab[p] == all[p]->start() && oused[p] == used[p], "old_tables: the old pages in order with their used words");
    CXXV_ASSERT(cdtab[p] == reinterpret_cast<uword>(GcMetadata::remembered_set_for(all[p]->start())),
                "old_tables: each page's first card byte");
    if (p > 0) CXXV_ASSERT(osorted[p - 1] < osorted[p], "old_tables: the sorted starts are sorted");
    bool found = false;
    for (uword q = 0; q < no; q++) found = found || osorted[p] == otab[q];
    CXXV_ASSERT(found, "old_tables: the sorted starts are the old pages' starts");
  }
}
#endif

#if CXXV_GEN_JOB == 4
int main() {
  uword no = nondet_upto(3);
  uword otab[3], oused[3];
  for (uword p = 0; p < no; p++) {
    otab[p] = page_start();
    for (uword q = 0; q < p; q++) CXXV_ASSUME(otab[q] != otab[p]);
    oused[p] = nondet_upto(PW - 1);
  }
  uword address = nondet_ulong();
  CXXV_ASSUME(address % WORD_SIZE == 0 && address < REGION);
  uword run_p = 7, run_o = 7;
  rust_gen_find_running(otab, oused, no, address, &run_p, &run_o);
  CXXV_ASSERT(run_p <= no, "running: a page index or none");
  if (run_p < no) {
    CXXV_ASSERT(address != 0 && otab[run_p] <= address && address < otab[run_p] + oused[run_p] * WORD_SIZE,
                "running: the stack starts below the page's used words");
    CXXV_ASSERT(run_o == (address - otab[run_p]) / WORD_SIZE, "running: its word offset");
  } else {
    for (uword p = 0; p < no; p++) {
      CXXV_ASSERT(address == 0 || !(otab[p] <= address && address < otab[p] + oused[p] * WORD_SIZE),
                  "running: none only when on no old page");
    }
  }
}
#endif

#if CXXV_GEN_JOB == 5
static const uword CARDS = TOIT_PAGE_SIZE >> GcMetadata::CARD_SIZE_LOG_2;
static uint8 table[3 * CARDS];
int main() {
  // A fixed page start (the card arithmetic is the same for every page; a
  // symbolic one gives the model checker an address without an object).
  uword start = 16 * PAGE;
  // The page's first card byte is table[CARDS]: its neighbours' cards on
  // either side (another heap's pages).
  GcMetadata::singleton_.remembered_set_bias_ = reinterpret_cast<uword>(&table[CARDS]) - (start >> GcMetadata::CARD_SIZE_LOG_2);
  uint8 before[3 * CARDS];
  for (uword k = 0; k < 3 * CARDS; k++) table[k] = before[k] = nondet_bool() ? 0 : 1;
  Chunk chunk(nullptr, start, PAGE);
  bool only_if_dirty = nondet_bool();
  bool dirty = false;
  for (uword k = CARDS; k < 2 * CARDS; k++) dirty = dirty || before[k] != 0;
  bool result = TwoSpaceHeap::rust_gen_clear_cards(&chunk, only_if_dirty);
  for (uword k = 0; k < 3 * CARDS; k++) {
    bool own = CARDS <= k && k < 2 * CARDS;
    if (!own) CXXV_ASSERT(table[k] == before[k], "cards: no other page's card byte is written");
    else if (result) CXXV_ASSERT(table[k] == 0, "cards: every card byte of the page is cleared");
    else CXXV_ASSERT(table[k] == before[k], "cards: nothing written when nothing is cleared");
  }
  CXXV_ASSERT(only_if_dirty ? result == dirty : result, "cards: the result says whether a card was dirty");
}
#endif

#if CXXV_GEN_JOB == 6 || CXXV_GEN_JOB == 9
int main() {
  // The heap's storage, zeroed; the job sets the members it uses (calloc:
  // ESBMC's own extent of the object, poly-view-check.sh).
  TwoSpaceHeap* heap = static_cast<TwoSpaceHeap*>(calloc(1, sizeof(TwoSpaceHeap)));
  CXXV_ASSUME(heap != nullptr);
  // The tables as a collection left them.
  uword capacity = nondet_upto(2);
  uword* tables = capacity == 0 ? nullptr : static_cast<uword*>(malloc(capacity * WORD_SIZE));
  CXXV_ASSUME(capacity == 0 || tables != nullptr);
  heap->rust_gen_tables_ = tables;
  heap->rust_gen_capacity_ = capacity;
  static Chunk a(nullptr, PAGE, PAGE), b(nullptr, 2 * PAGE, PAGE);
  uword old_capacity = nondet_upto(2);
  uword count = nondet_upto(old_capacity);
  Chunk** old = old_capacity == 0 ? nullptr : static_cast<Chunk**>(malloc(old_capacity * sizeof(Chunk*)));
  uword* used = old_capacity == 0 ? nullptr : static_cast<uword*>(malloc(old_capacity * WORD_SIZE));
  CXXV_ASSUME(old_capacity == 0 || (old != nullptr && used != nullptr));
  uword used0[2];
  for (uword p = 0; p < count; p++) {
    old[p] = p == 0 ? &a : &b;
    used[p] = used0[p] = nondet_upto(PW - 1);
  }
  heap->rust_gen_old_ = old;
  heap->rust_gen_used_ = used;
  heap->rust_gen_old_capacity_ = old_capacity;
  heap->rust_gen_old_count_ = count;
  if (CXXV_GEN_JOB == 6) {  // 6: the tables; 9: the old-page arrays (a job each, for time).
    uword words = nondet_upto(4);
    bool ok = heap->rust_gen_reserve(words);
    if (ok) {
      CXXV_ASSERT(heap->rust_gen_capacity_ >= words && (words == 0 || heap->rust_gen_tables_ != nullptr),
                  "records: a successful growth gives the room asked for");
    } else {
      CXXV_ASSERT(heap->rust_gen_tables_ == tables && heap->rust_gen_capacity_ == capacity && nreleased == 0,
                  "fallback: a failed growth leaves the tables as they were");
    }
  } else {
    uword pages = nondet_upto(3);
    bool ok = heap->rust_gen_old_reserve(pages);
    if (ok) {
      CXXV_ASSERT(heap->rust_gen_old_capacity_ >= pages && heap->rust_gen_old_count_ == count,
                  "records: a successful growth gives the room asked for");
      for (uword p = 0; p < count; p++) {
        CXXV_ASSERT(heap->rust_gen_old_[p] == (p == 0 ? &a : &b) && heap->rust_gen_used_[p] == used0[p],
                    "records: a successful growth keeps the old pages' records");
      }
    } else {
      CXXV_ASSERT(heap->rust_gen_old_ == old && heap->rust_gen_used_ == used && heap->rust_gen_old_capacity_ == old_capacity,
                  "fallback: a failed growth leaves the old pages' records as they were");
      for (uword p = 0; p < count; p++) {
        CXXV_ASSERT(old[p] == (p == 0 ? &a : &b) && used[p] == used0[p],
                    "fallback: a failed growth leaves the old pages' records as they were");
      }
      for (uword k = 0; k < nreleased; k++) {
        CXXV_ASSERT(released[k] != old && released[k] != used, "fallback: a failed growth frees no record");
      }
    }
  }
}
#endif

#if CXXV_GEN_JOB == 7
alignas(WORD_SIZE) static uword fresh_memory[4];
int main() {
  // The heap's storage, zeroed; the job sets the members it uses (calloc:
  // ESBMC's own extent of the object, poly-view-check.sh).
  TwoSpaceHeap* heap = static_cast<TwoSpaceHeap*>(calloc(1, sizeof(TwoSpaceHeap)));
  CXXV_ASSUME(heap != nullptr);
  ChunkList* list = &heap->semi_space_.chunk_list_;
  list->anchor_.next_ = list->anchor_.prev_ = &list->anchor_;
  static Chunk o1(nullptr, PAGE, PAGE), o2(nullptr, 3 * PAGE, PAGE);
  static Chunk spare_page(nullptr, reinterpret_cast<uword>(fresh_memory), PAGE);
  static Chunk* old[2] = { &o1, &o2 };
  static uword used[2];
  uword no = nondet_upto(2);
  CXXV_ASSUME(no >= 1);  // After a collection with generations on.
  uword bytes = 0;
  for (uword p = 0; p < no; p++) {
    used[p] = nondet_upto(PW - 1);
    bytes += used[p] * WORD_SIZE;
    list->append(old[p]);
  }
  heap->rust_gen_old_ = old;
  heap->rust_gen_used_ = used;
  heap->rust_gen_old_count_ = no;
  heap->rust_gen_old_bytes_ = bytes;
  heap->copying_current_ = nondet_bool() ? &o1 : nullptr;
  heap->rust_tail_chunk_ = nondet_bool() ? &o1 : nullptr;
  bool with_spare = nondet_bool();
  heap->rust_gen_fresh_page(with_spare ? &spare_page : nullptr);
  CXXV_ASSERT(heap->copying_current_ == nullptr && heap->rust_tail_chunk_ == nullptr,
              "fresh: allocation goes to the list's last page, no old tail reopened");
  Chunk* last = nullptr;
  uword n = 0;
  for (auto chunk : *list) { last = chunk; n++; }
  uword last_top = old[no - 1]->start() + used[no - 1] * WORD_SIZE;
  if (with_spare) {
    CXXV_ASSERT(n == no + 1 && last == &spare_page, "fresh: the fresh page is the list's last");
    CXXV_ASSERT(heap->semi_space_.top_ == spare_page.start() && heap->semi_space_.limit_ == spare_page.end(),
                "fresh: the window is the whole fresh page");
    CXXV_ASSERT(heap->copying_closed_used_ == bytes && heap->copying_pages_since_gc_ == 1,
                "fresh: the old pages are closed, the fresh page the only young one");
  } else {
    CXXV_ASSERT(n == no && last == old[no - 1], "fresh: no page added");
    CXXV_ASSERT(heap->semi_space_.top_ == last_top && heap->semi_space_.limit_ == last_top,
                "fresh: the window is closed at the last old page's top");
    CXXV_ASSERT(heap->copying_closed_used_ == bytes - used[no - 1] * WORD_SIZE && heap->copying_pages_since_gc_ == 0,
                "fresh: the old pages are closed, no young page yet");
  }
}
#endif

#if CXXV_GEN_JOB == 10
// 10 SKIPPED: a full collection that is skipped, then one that runs.
int main() {
  // The heap's storage, zeroed; the job sets the members it uses (calloc:
  // ESBMC's own extent of the object, poly-view-check.sh).
  TwoSpaceHeap* heap = static_cast<TwoSpaceHeap*>(calloc(1, sizeof(TwoSpaceHeap)));
  CXXV_ASSUME(heap != nullptr);
  ChunkList* list = &heap->semi_space_.chunk_list_;
  list->anchor_.next_ = list->anchor_.prev_ = &list->anchor_;
  static Chunk o1(nullptr, PAGE, PAGE), o2(nullptr, 3 * PAGE, PAGE), y1(nullptr, 5 * PAGE, PAGE);
  // The state before the collection: generations on, one or two old pages
  // (any used words), maybe a young page, any window, any full collection
  // owed (a reopened tail sets it: copying_allocate_slow).
  Chunk** old = static_cast<Chunk**>(malloc(2 * sizeof(Chunk*)));
  uword* used = static_cast<uword*>(malloc(2 * WORD_SIZE));
  CXXV_ASSUME(old != nullptr && used != nullptr);
  uword no = nondet_upto(2);
  CXXV_ASSUME(no >= 1);
  uword bytes = 0;
  uword used0[2];
  for (uword p = 0; p < no; p++) {
    old[p] = p == 0 ? &o1 : &o2;
    used[p] = used0[p] = nondet_upto(PW - 1);
    bytes += used[p] * WORD_SIZE;
    list->append(old[p]);
  }
  bool young = nondet_bool();
  if (young) list->append(&y1);
  heap->rust_gen_ = true;
  heap->rust_gen_old_ = old;
  heap->rust_gen_used_ = used;
  heap->rust_gen_old_capacity_ = 2;
  heap->rust_gen_old_count_ = no;
  heap->rust_gen_old_bytes_ = bytes;
  cxxv_min_old_bytes = nondet_upto(2 * PAGE);
  bool owed = nondet_bool();
  heap->rust_gen_full_next_ = owed;
  heap->rust_gen_next_why_ = 4;
  uword top = nondet_ulong(), limit = nondet_ulong();
  heap->semi_space_.top_ = top;
  heap->semi_space_.limit_ = limit;
  Chunk* current = nondet_bool() ? &o1 : nullptr;
  heap->copying_current_ = current;
  heap->rust_tail_chunk_ = nullptr;
  uword closed = nondet_ulong();
  heap->copying_closed_used_ = closed;
  uword since = nondet_upto(3);
  // TwoSpaceHeap::collect sets the pages taken since the collection from
  // the collector's spare page before rust_gen_after_full, skipped or not.
  heap->copying_pages_since_gc_ = nondet_upto(1);

  // A skipped full collection (any of the collector's other results).
  heap->rust_gen_after_full(false, since, nondet_upto(3), nullptr, nullptr, nondet_upto(3), nondet_bool());
  CXXV_ASSERT(heap->rust_gen_full_next_ == owed, "skipped: a full collection owed stays owed");
  CXXV_ASSERT(!owed || !heap->rust_gen_minor_allowed(), "skipped: no minor collection before a full collection that ran");
  CXXV_ASSERT(heap->rust_gen_ && heap->rust_gen_old_ == old && heap->rust_gen_used_ == used &&
              heap->rust_gen_old_count_ == no && heap->rust_gen_old_bytes_ == bytes,
              "skipped: the old pages stay");
  for (uword p = 0; p < no; p++) {
    CXXV_ASSERT(old[p] == (p == 0 ? &o1 : &o2) && used[p] == used0[p], "skipped: the old pages stay");
  }
  uword n = 0;
  for (auto chunk : *list) {
    CXXV_ASSERT(n < no ? chunk == old[n] : chunk == &y1, "skipped: the page list stays");
    n++;
  }
  CXXV_ASSERT(n == no + (young ? 1 : 0), "skipped: the page list stays");
  CXXV_ASSERT(heap->semi_space_.top_ == top && heap->semi_space_.limit_ == limit && heap->copying_current_ == current &&
              heap->rust_tail_chunk_ == nullptr && heap->copying_closed_used_ == closed,
              "skipped: the window stays");
  CXXV_ASSERT(heap->copying_pages_since_gc_ == since, "skipped: the pages taken since the last collection stay");

  // Then a full collection that ran. Its result is the heap's first page
  // (pages_before == 0): with kept pages to record, the card bytes the
  // function clears made the job run out of memory at 4 GB (ESBMC 8.6);
  // the full collection owed is paid by the statement right after the
  // skipped branch, before any of the result is looked at.
  heap->rust_gen_after_full(true, since, 0, nullptr, nullptr, 1, false);
  CXXV_ASSERT(!heap->rust_gen_full_next_, "ran: a full collection that ran pays the one owed");
  CXXV_ASSERT(heap->rust_gen_old_count_ == 0 && heap->copying_pages_since_gc_ == 1, "ran: the heap's first page is young");
}
#endif
