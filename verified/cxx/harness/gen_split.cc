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

// The split-promotion glue of the proved minor collection (CMake
// TOIT_SANDBOX_RUST_GC_GEN, hosts and the experimental device build;
// TOIT_SANDBOX_GC_SPLIT, off by default; verified/gc/DENSE.md: the split
// sentences of T1 and T2, in force, GENERATIONAL.md section 9). The functions
// under test are the VM's, extracted from src/sandbox_gc.cc by run.sh
// (gen_split_inc, mc-mutants/gen-split.sh) into gen_split.inc:
// TwoSpaceHeap::{rust_gen_split_wanted, rust_gen_split, rust_gen_age_page},
// rust_gen_split_index and rust_gen_split_keep, and gen_split_cards.inc:
// TwoSpaceHeap::rust_gen_set_cards. collect_minor computes the keep bytes
// (rust_gen_split_keep) right after the call and calls rust_gen_split once
// per minor collection that returned MINOR_DONE, did not age and wants the
// split, after the write-back. Three jobs (CXXV_SPLIT_JOB):
//
// 1 SPLIT (gen-glue-split). The collector's result, constrained only by
// what the proofs and the glue's own checks give: 1 <= tn <= nf <= 3 kept
// of nf young pages, new tops tused[i] < PW; no <= 2 old pages, distinct
// from the young ones, in any protocol order (their sorted starts osorted,
// as rust_gen_old_tables builds them), used words < PW; the keep bytes ANY
// bytes (job 2 checks how they are computed); the percentage any value in
// [0, 100]. The pages are integer addresses with no memory behind them (page
// k at (16 + k) * PAGE): a read or write of any page word is an
// invalid-pointer dereference, which ESBMC reports, so the verdict also says
// that this part of the glue reads and writes no heap word. The card writers
// rust_gen_clear_cards and rust_gen_set_cards are stubs by their contracts
// (each writes exactly its page's card bytes: gen-glue-cards, job 3): they
// record the pages. The properties (one group each):
//   split_when: the split applies exactly when the percentage is positive,
//     at least one page was kept and the last kept page's new top is below
//     that percentage of a page.
//   split_relink: the page list is the old pages, unchanged and in their
//     order, then the kept pages 0 .. tn-2 in table order, then kept page
//     tn-1; no kept page is freed; every young page from tn on is freed
//     exactly once, in table order; the heap never grows.
//   split_old: the old records are the old ones, unchanged, then the kept
//     pages 0 .. tn-2 with their new tops as used words (gpart::
//     split_relinked's oend), the old bytes grown by their new tops.
//   split_window: the allocation window is kept page tn-1's tail from its
//     new top to its end, no current chunk, no reopened tail, the old
//     pages' bytes closed, one young page.
//   promo_cards: every promoted page's card bytes are set (with job 3:
//     every card byte NEW_SPACE_POINTERS, which gpart::promo_cards needs
//     non-zero).
//   split_cards_ok: no card byte of an old page whose keep byte is non-zero
//     is written (with job 2: gpart::split_cards_ok, a non-zero card byte of
//     a page with a qualifying gathered slot stays non-zero).
//   split_clear: an old page whose keep byte is zero has its card bytes
//     cleared if one was dirty (the glue's own behaviour: the cards of the
//     old pages cleared where the clause allows).
//   split_frame: no other page's card bytes are cleared or set (the page
//     kept young, the freed pages, another heap's).
//
// 2 KEEP (gen-glue-split-keep). The old pages are two pages of this
// harness's memory (their starts sorted, as osorted); the slot buffer holds
// up to three entries, each an address of a word of an old page with ANY
// contents (gscan::bufs_ok: the gathered slots lie on old pages), or zero
// (the end: the glue zeroes the buffer before the call); the young page's
// range [low, high) any. The properties:
//   keep_ok: for each entry before the first zero (and within room) whose
//     word is tagged (w % 4 == 1) with w - 1 in [low, high) (gpart::
//     young_word), the keep byte of its page is non-zero;
//   keep_exact: a keep byte is non-zero only for a page with such an entry;
//   keep_reads: the function stores only into its keep bytes (any word of
//     the old pages, the slot buffer and the sorted starts unchanged).
//
// 3 SET CARDS (gen-glue-split-set-cards). rust_gen_set_cards on one of three
// pages of a card table (the metadata bias set as gen_glue.cc's job 5 sets
// it), one byte of the table symbolic: set_cards: every card byte of the
// page is NEW_SPACE_POINTERS (1) afterwards (gnext::lemma_cards01: every
// card writer writes 0 or 1), no other byte is written.
//
// Stubs, outside the properties: Chunk's constructor (a descriptor),
// ObjectMemory::free_chunk (records), the metadata bias, rust_gen_split_pct,
// the heap object (declared, not constructed: arbitrary contents, the
// members used set here).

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

namespace toit {
Chunk::Chunk(Space* owner, uword start, uword size)
    : owner_(owner), start_(start), end_(start + size), scavenge_pointer_(start) {}
Chunk::~Chunk() {}
void ObjectMemory::free_chunk(Chunk* chunk) {
  CXXV_ASSERT(nfreed < 4, "split_relink: a bounded number of pages is freed");
  freed[nfreed++] = chunk;
}
// TOIT_SANDBOX_GC_SPLIT (a knob read from the environment, capped at 50):
// any value in [0, 100] (a superset).
static word cxxv_split_pct;
static word rust_gen_split_pct() { return cxxv_split_pct; }
#if CXXV_SPLIT_JOB == 3
#include "gen_split_cards.inc"
#else
// The card writers by their contracts (job 3 checks rust_gen_set_cards,
// gen-glue-cards rust_gen_clear_cards: each writes exactly its page's card
// bytes, set non-zero, or cleared (with [only_if_dirty]: when one was
// dirty, else they were all zero; it returns whether one was)): the stubs
// record the pages.
static unsigned ncleared;
static Chunk* cleared[4];
static bool cleared_if_dirty[4];
static unsigned nset;
static Chunk* set[4];
bool TwoSpaceHeap::rust_gen_clear_cards(Chunk* chunk, bool only_if_dirty) {
  CXXV_ASSERT(ncleared < 4, "split_frame: a bounded number of pages is cleared");
  cleared_if_dirty[ncleared] = only_if_dirty;
  cleared[ncleared++] = chunk;
  return only_if_dirty ? nondet_bool() : true;
}
void TwoSpaceHeap::rust_gen_set_cards(Chunk* chunk) {
  CXXV_ASSERT(nset < 4, "split_frame: a bounded number of pages is set");
  set[nset++] = chunk;
}
#include "gen_split.inc"
#endif
}  // namespace toit

static const uword PAGE = TOIT_PAGE_SIZE;
static const uword PW = TOIT_PAGE_SIZE / WORD_SIZE;

static uword nondet_upto(uword n) {
  uword v = nondet_ulong();
  CXXV_ASSUME(v <= n);
  return v;
}

#ifndef CXXV_SPLIT_JOB
#error "CXXV_SPLIT_JOB must be 1, 2 or 3"
#endif

#if CXXV_SPLIT_JOB == 1

extern TwoSpaceHeap heap_under_test;

static const uword NPAGES = 5;  // Pages 0 and 1 old (when there), 2 .. 4 young.
static const uword FIRST = 16 * PAGE;  // Page k starts at FIRST + k * PAGE.

static bool in(Chunk* const* a, unsigned n, Chunk* c) {
  for (unsigned i = 0; i < n; i++) {
    if (a[i] == c) return true;
  }
  return false;
}

int main() {
  TwoSpaceHeap* heap = &heap_under_test;
  Chunk* pages[NPAGES];
  for (uword k = 0; k < NPAGES; k++) pages[k] = new Chunk(nullptr, FIRST + k * PAGE, PAGE);

  // The old pages and their records, as collect_minor hands them over: in
  // any protocol order (pages kept by a full collection, then promoted
  // ones: not address order in general), their starts sorted in osorted.
  uword no = nondet_upto(2);
  uword nf = nondet_upto(3);
  CXXV_ASSUME(nf >= 1);
  uword tn = nondet_upto(nf);
  CXXV_ASSUME(tn >= 1);
  bool swap = no == 2 && nondet_bool();
  static Chunk* old[NPAGES];
  static uword used[NPAGES];
  uword used0[2];
  uword bytes = 0;
  ChunkList* list = &heap->semi_space_.chunk_list_;
  list->anchor_.next_ = list->anchor_.prev_ = &list->anchor_;
  uword osorted[2];
  for (uword p = 0; p < no; p++) {
    old[p] = pages[swap ? 1 - p : p];
    osorted[p] = pages[p]->start();
    used[p] = used0[p] = nondet_upto(PW - 1);
    bytes += used[p] * WORD_SIZE;
    list->append(old[p]);
  }
  heap->rust_gen_old_ = old;
  heap->rust_gen_used_ = used;
  heap->rust_gen_old_count_ = no;
  heap->rust_gen_old_bytes_ = bytes;
  // The keep bytes, one per sorted old page: any.
  uint8 keep[2];
  for (uword p = 0; p < 2; p++) keep[p] = static_cast<uint8>(nondet_ulong());
  // The young pages in table order (the list holds them after the old ones;
  // the collection did not relink it) with the collection's new tops.
  Chunk* young[3];
  uword tused[3];
  for (uword i = 0; i < nf; i++) {
    young[i] = pages[2 + i];
    tused[i] = nondet_upto(PW - 1);
    list->append(young[i]);
  }
  cxxv_split_pct = static_cast<word>(nondet_upto(100));
  // The allocation state the collection left (any).
  heap->semi_space_.top_ = nondet_ulong();
  heap->semi_space_.limit_ = nondet_ulong();
  heap->copying_closed_used_ = nondet_ulong();
  heap->copying_pages_since_gc_ = nondet_ulong();
  heap->copying_current_ = nondet_bool() ? pages[0] : nullptr;
  heap->rust_tail_chunk_ = nondet_bool() ? pages[0] : nullptr;

  bool wanted = TwoSpaceHeap::rust_gen_split_wanted(tn, tused[tn - 1]);
  bool expected = cxxv_split_pct > 0 && tused[tn - 1] * WORD_SIZE * 100 < static_cast<uword>(cxxv_split_pct) * PAGE;
  CXXV_ASSERT(wanted == expected,
              "split_when: the split applies exactly when the last kept page is filled below the percentage");
  if (!wanted) return 0;

  uword dirty = 0;
  uword promoted = heap->rust_gen_split(young, tused, nf, tn, osorted, keep, &dirty);
  uword m = tn - 1;

  // The cards: the writers' calls (their contracts: job 3, gen-glue-cards).
  for (uword p = 0; p < no; p++) {
    uword s = swap ? 1 - p : p;  // Old page p's index among the sorted starts.
    if (keep[s] != 0) {
      CXXV_ASSERT(!in(cleared, ncleared, old[p]), "split_cards_ok: a kept old page's card bytes are not written");
    } else {
      bool found = false;
      for (unsigned i = 0; i < ncleared; i++) found = found || (cleared[i] == old[p] && cleared_if_dirty[i]);
      CXXV_ASSERT(found, "split_clear: an old page's card bytes are cleared unless the page is kept");
    }
  }
  for (uword i = 0; i < m; i++) {
    CXXV_ASSERT(in(set, nset, young[i]), "promo_cards: every card byte of a promoted page is set");
  }
  for (unsigned i = 0; i < ncleared; i++) {
    CXXV_ASSERT(in(old, no, cleared[i]), "split_frame: only old pages' card bytes are cleared");
  }
  for (unsigned i = 0; i < nset; i++) {
    CXXV_ASSERT(in(young, m, set[i]), "split_frame: only promoted pages' card bytes are set");
  }

  // The page list.
  uword n = 0;
  for (auto chunk : *list) {
    CXXV_ASSERT(n <= no + m, "split_relink: the list holds the old pages, the promoted pages and the young one only");
    Chunk* want = n < no ? old[n] : young[n - no];
    CXXV_ASSERT(chunk == want, "split_relink: the old pages in their order, the promoted ones, then the young one");
    n++;
  }
  CXXV_ASSERT(n == no + m + 1, "split_relink: the old pages in their order, the promoted ones, then the young one");
  for (uword i = 0; i < nfreed; i++) {
    for (uword j = 0; j < tn; j++) CXXV_ASSERT(freed[i] != young[j], "split_relink: no kept page is freed");
  }
  CXXV_ASSERT(nfreed == nf - tn, "split_relink: every young page from tn on is freed once");
  for (uword i = 0; i < nfreed; i++) {
    CXXV_ASSERT(freed[i] == young[tn + i], "split_relink: every young page from tn on is freed once");
  }
  CXXV_ASSERT(n + nfreed == no + nf, "split_relink: the heap never grows");

  // The old records.
  uword pbytes = 0;
  for (uword i = 0; i < m; i++) pbytes += tused[i] * WORD_SIZE;
  CXXV_ASSERT(heap->rust_gen_old_ == old && heap->rust_gen_used_ == used && heap->rust_gen_old_count_ == no + m &&
              heap->rust_gen_old_bytes_ == bytes + pbytes && promoted == pbytes,
              "split_old: the old records grow by the promoted pages with their new tops");
  for (uword p = 0; p < no; p++) {
    CXXV_ASSERT(old[p] == pages[swap ? 1 - p : p] && used[p] == used0[p], "split_old: the old records are unchanged");
  }
  for (uword i = 0; i < m; i++) {
    CXXV_ASSERT(old[no + i] == young[i] && used[no + i] == tused[i],
                "split_old: the old records grow by the promoted pages with their new tops");
  }

  // The window.
  CXXV_ASSERT(heap->semi_space_.top_ == young[m]->start() + tused[m] * WORD_SIZE && heap->semi_space_.limit_ == young[m]->end(),
              "split_window: the window is the young page's tail from its new top");
  CXXV_ASSERT(heap->copying_current_ == nullptr && heap->rust_tail_chunk_ == nullptr,
              "split_window: no current chunk and no reopened tail");
  CXXV_ASSERT(heap->copying_closed_used_ == bytes + pbytes && heap->copying_pages_since_gc_ == 1,
              "split_window: the old pages closed, the young page the only young one");
  USE(dirty);
  return 0;
}

#elif CXXV_SPLIT_JOB == 2

// Two old pages of real memory, their starts sorted.
static uword mem[2 * PW];

int main() {
  uword no = nondet_upto(2);
  uword osorted[2] = { reinterpret_cast<uword>(&mem[0]), reinterpret_cast<uword>(&mem[PW]) };
  uword room = nondet_upto(3);
  uword sbuf[3];
  uword where[3];
  for (uword i = 0; i < 3; i++) {
    where[i] = 0;
    sbuf[i] = 0;
    if (no > 0 && nondet_bool()) {
      where[i] = nondet_upto(no * PW - 1);
      sbuf[i] = reinterpret_cast<uword>(&mem[where[i]]);
      mem[where[i]] = nondet_ulong();
    }
  }
  uword low = nondet_ulong();
  uword high = nondet_ulong();
  CXXV_ASSUME(low <= high);
  uint8 keep[2] = { 7, 7 };  // Anything before: the function writes every byte it hands back.
  // The words the function may only read: the entries' words (as the
  // properties below read them), any one word of the old pages, the buffer,
  // the sorted starts.
  uword w0[3];
  for (uword i = 0; i < 3; i++) w0[i] = mem[where[i]];
  uword j = nondet_upto(2 * PW - 1);
  uword mj = mem[j];
  uword sbuf0[3] = { sbuf[0], sbuf[1], sbuf[2] };
  uword os0[2] = { osorted[0], osorted[1] };

  rust_gen_split_keep(osorted, no, sbuf, room, low, high, keep);

  CXXV_ASSERT(mem[j] == mj && sbuf[0] == sbuf0[0] && sbuf[1] == sbuf0[1] && sbuf[2] == sbuf0[2] &&
              osorted[0] == os0[0] && osorted[1] == os0[1],
              "keep_reads: the function stores only into its keep bytes");

  // The entries the glue counts: up to the first zero word, within room.
  bool qualifies[2] = { false, false };
  bool live = true;
  for (uword i = 0; i < 3; i++) {
    if (i >= room || sbuf[i] == 0) live = false;
    if (!live) continue;
    uword w = w0[i];
    bool young = (w & 3) == 1 && low <= w - 1 && w - 1 < high;
    uword page = where[i] / PW;
    if (young) {
      qualifies[page] = true;
      CXXV_ASSERT(keep[page] != 0, "keep_ok: the page of a gathered slot that refers to the young page keeps its cards");
    }
  }
  for (uword p = 0; p < no; p++) {
    CXXV_ASSERT(keep[p] == 0 || qualifies[p], "keep_exact: only a page with such a slot keeps its cards");
  }
  return 0;
}

#elif CXXV_SPLIT_JOB == 3

static const uword CARD_WORDS = (uword(1) << GcMetadata::CARD_SIZE_LOG_2) / WORD_SIZE;
static const uword CARDS = PW / CARD_WORDS;  // A page's card bytes.
static const uword FIRST = 16 * PAGE;
// The card bytes of three pages, one more on either side: page k's first
// card byte is table[1 + k * CARDS].
static uint8 table[3 * CARDS + 2];

int main() {
  GcMetadata::singleton_.remembered_set_bias_ =
      reinterpret_cast<uword>(&table[1]) - (FIRST >> GcMetadata::CARD_SIZE_LOG_2);
  uword k = nondet_upto(2);
  Chunk* page = new Chunk(nullptr, FIRST + k * PAGE, PAGE);
  // Any byte of the table, made symbolic.
  uword q = nondet_upto(3 * CARDS + 1);
  table[q] = static_cast<uint8>(nondet_ulong());
  uint8 before = table[q];
  TwoSpaceHeap::rust_gen_set_cards(page);
  if (q >= 1 + k * CARDS && q < 1 + (k + 1) * CARDS) {
    CXXV_ASSERT(table[q] == GcMetadata::NEW_SPACE_POINTERS, "set_cards: every card byte of the page is set to NEW_SPACE_POINTERS");
  } else {
    CXXV_ASSERT(table[q] == before, "set_cards: no other page's card byte is written");
  }
  return 0;
}

#else
#error "CXXV_SPLIT_JOB must be 1, 2 or 3"
#endif
