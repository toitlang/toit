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

// The aging glue of the proved minor collection (CMake
// TOIT_SANDBOX_RUST_GC_GEN, hosts only; TOIT_SANDBOX_GC_AGE_PCT, off by
// default; verified/gc/SMALLHEAPS.md sections 5.2 and 5.8: the amended T1
// and T2 are PROPOSED, awaiting the owner). The functions under test are
// the VM's, extracted from src/sandbox_gc.cc by run.sh (gen_age_inc,
// mc-mutants/gen-age.sh) into gen_age.inc: TwoSpaceHeap::{rust_gen_age,
// rust_gen_age_wanted, rust_gen_age_page}.
// collect_minor calls rust_gen_age once per minor collection that returned
// MINOR_DONE, after the write-back (what runs in between: SMALLHEAPS.md
// 5.8).
//
// The collector's result, constrained only by what the proofs and the
// glue's own checks give:
//   - 1 <= tn <= nf kept pages of nf >= 1 young pages (collect_minor: no
//     young page, no call; a result of 0 or above nf never reaches here);
//   - new tops tused[i] < PW (collect_minor's check before the call; gmin::
//     minor_collect's ip_done);
//   - the old pages: no <= 2 of them, distinct from the young ones, with used
//     words < PW (E6's records; a page's card bytes at remembered_set_for of
//     its start: gen-glue-old-tables' cdtab);
//   - a gathered slot q: on an old page (gage::age_cards_ok's gslot(ol, gk,
//     q).0 < oc.no: gmin::lemma_ol_inj), its word after the write-back ANY
//     word (gage::theorem_aging_remembered: each is a survivor's new
//     address on the kept page; the property is checked whatever it is),
//     the card bytes as the card scan read them ANY bytes (cp0);
//   - the aging percentage: any value in [0, 100] (rust_gen_age_pct caps
//     it at 50; a stub, more general than the VM).
// The pages are integer addresses with no memory behind them (page k at
// (16 + k) * PAGE): a read or write of any page word by the code under test
// is an invalid-pointer dereference, which ESBMC's pointer checks report;
// so the verdict also says that the glue reads and writes no old-space
// word (and no slot: the debug-mode stack shrink of SMALLHEAPS.md 5.6 cannot
// mislead it). Their card bytes are this harness's table (the metadata
// bias set as gen_glue.cc's job 5 sets it), zero but for the bytes made
// symbolic below.
// The properties (one group each):
//   age_cards_ok: gage::age_cards_ok, literally: for the gathered slot q and
//     a card index b < c.pw / CARD_WORDS, when the slot's word is kept_word
//     (tagged, its address on a kept page p < tn below its new top) and the
//     card byte (gslot(ol, gk, q).0, b) was non-zero, it is non-zero after
//     the glue. No card byte of a page without a qualifying slot is
//     required to stay (the clause's own scope; the next group is the
//     glue's stronger behaviour, a separate sentence of T2).
//   aging_cards: the glue writes no card byte (of any page: the old pages,
//     the kept page, the freed pages and their neighbours).
//   aging_old: the old records (rust_gen_old_ and its entries, rust_gen_used_
//     and its entries, rust_gen_old_count_, rust_gen_old_bytes_) are
//     unchanged.
//   aging_when: the page is kept young exactly when the percentage is
//     positive, the collection kept exactly one page and its new top is at
//     most that percentage of a page; otherwise nothing changes (list,
//     frees, window).
//   aging_relink: when it ages, the page list is the old pages, unchanged
//     and in their order, then the kept page; the kept page is not freed;
//     every other young page is freed exactly once; the heap never grows.
//   aging_window: when it ages, the allocation window is the kept page's
//     tail from its new top to its end, with no current chunk and no
//     reopened tail, the old pages' bytes closed, one young page.
// Stubs, outside the properties: Chunk's constructor (a descriptor),
// ObjectMemory::free_chunk (records), the metadata bias, rust_gen_age_pct,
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
  CXXV_ASSERT(nfreed < 4, "aging_relink: a bounded number of pages is freed");
  freed[nfreed++] = chunk;
}
// TOIT_SANDBOX_GC_AGE_PCT (a knob read from the environment, capped at
// 50): any value in [0, 100], a superset of what the VM uses.
static word cxxv_age_pct;
static word rust_gen_age_pct() { return cxxv_age_pct; }
#include "gen_age.inc"
}  // namespace toit

extern TwoSpaceHeap heap_under_test;

static const uword PAGE = TOIT_PAGE_SIZE;
static const uword PW = TOIT_PAGE_SIZE / WORD_SIZE;
static const uword CARD_WORDS = (uword(1) << GcMetadata::CARD_SIZE_LOG_2) / WORD_SIZE;
static const uword CARDS = PW / CARD_WORDS;  // c.pw / CARD_WORDS: a page's card bytes.
static const uword NPAGES = 5;  // At most 2 old and 3 young pages.
static const uword FIRST = 16 * PAGE;  // Page k starts at FIRST + k * PAGE.

// The card bytes of the pages, one more on either side (another heap's):
// page k's first card byte is table[1 + k * CARDS].
static uint8 table[NPAGES * CARDS + 2];

static uword nondet_upto(uword n) {
  uword v = nondet_ulong();
  CXXV_ASSUME(v <= n);
  return v;
}

int main() {
  TwoSpaceHeap* heap = &heap_under_test;
  GcMetadata::singleton_.remembered_set_bias_ =
      reinterpret_cast<uword>(&table[1]) - (FIRST >> GcMetadata::CARD_SIZE_LOG_2);
  Chunk* pages[NPAGES];
  for (uword k = 0; k < NPAGES; k++) pages[k] = new Chunk(nullptr, FIRST + k * PAGE, PAGE);

  // The old pages and their records, as collect_minor hands them over.
  uword no = nondet_upto(2);
  uword nf = nondet_upto(3);
  CXXV_ASSUME(nf >= 1);
  uword tn = nondet_upto(nf);
  CXXV_ASSUME(tn >= 1);
  static Chunk* old[2];
  static uword used[2];
  uword used0[2];
  uword bytes = 0;
  ChunkList* list = &heap->semi_space_.chunk_list_;
  list->anchor_.next_ = list->anchor_.prev_ = &list->anchor_;
  for (uword p = 0; p < no; p++) {
    old[p] = pages[p];
    used[p] = used0[p] = nondet_upto(PW - 1);
    bytes += used[p] * WORD_SIZE;
    list->append(old[p]);
  }
  heap->rust_gen_old_ = old;
  heap->rust_gen_used_ = used;
  heap->rust_gen_old_count_ = no;
  heap->rust_gen_old_bytes_ = bytes;
  // The young pages in table order (the list holds them after the old ones;
  // the collection did not relink it) with the collection's new tops.
  Chunk* young[3];
  uword tused[3];
  for (uword i = 0; i < nf; i++) {
    young[i] = pages[no + i];
    tused[i] = nondet_upto(PW - 1);
    list->append(young[i]);
  }
  cxxv_age_pct = static_cast<word>(nondet_upto(100));
  // The allocation state the collection left (any).
  uword top0 = nondet_ulong(), limit0 = nondet_ulong(), closed0 = nondet_ulong(), since0 = nondet_ulong();
  Chunk* current0 = nondet_bool() ? pages[0] : nullptr;
  Chunk* tail0 = nondet_bool() ? pages[0] : nullptr;
  heap->semi_space_.top_ = top0;
  heap->semi_space_.limit_ = limit0;
  heap->copying_closed_used_ = closed0;
  heap->copying_pages_since_gc_ = since0;
  heap->copying_current_ = current0;
  heap->rust_tail_chunk_ = tail0;

  // A gathered slot q (on old page ps) with its word v after the
  // write-back, and a card index b of its page: cp0's byte there.
  bool slot = no > 0 && nondet_bool();
  uword ps = 0, b = 0, v = 0, q_index = 0;
  if (slot) {
    ps = nondet_upto(no - 1);
    b = nondet_upto(CARDS - 1);
    v = nondet_ulong();
    q_index = 1 + ps * CARDS + b;
    table[q_index] = static_cast<uint8>(nondet_ulong());
  }
  uint8 cp0_q = table[q_index];
  // Any card byte of the table.
  uword k = nondet_upto(NPAGES * CARDS + 1);
  if (!(slot && k == q_index)) table[k] = static_cast<uint8>(nondet_ulong());
  uint8 card_k = table[k];
  // kept_word(c, st, tn, v): v % 4 == 1 and v - 1 lies in [fs(p), fs(p) +
  // tus[p] * W) for a kept page p < tn.
  bool kept_word = false;
  for (uword p = 0; p < tn; p++) {
    kept_word = kept_word || (v % 4 == 1 && young[p]->start() <= v - 1 && v - 1 < young[p]->start() + tused[p] * WORD_SIZE);
  }

  bool aged = heap->rust_gen_age(young, tused, nf, tn);

  if (slot && kept_word && cp0_q != 0) {
    CXXV_ASSERT(table[q_index] != 0, "age_cards_ok: a non-zero card byte of a qualifying slot's page stays non-zero");
  }
  CXXV_ASSERT(table[k] == card_k, "aging_cards: no card byte is written");
  CXXV_ASSERT(heap->rust_gen_old_ == old && heap->rust_gen_used_ == used && heap->rust_gen_old_count_ == no &&
              heap->rust_gen_old_bytes_ == bytes, "aging_old: the old records are unchanged");
  for (uword p = 0; p < no; p++) {
    CXXV_ASSERT(old[p] == pages[p] && used[p] == used0[p], "aging_old: the old records are unchanged");
  }
  bool wanted = cxxv_age_pct > 0 && tn == 1 && tused[0] * WORD_SIZE * 100 <= static_cast<uword>(cxxv_age_pct) * PAGE;
  CXXV_ASSERT(aged == wanted, "aging_when: the page stays young exactly when one page was kept, filled to at most the percentage");
  if (!aged) {
    uword n = 0;
    for (auto chunk : *list) {
      CXXV_ASSERT(n < no + nf && chunk == (n < no ? old[n] : young[n - no]), "aging_when: otherwise nothing changes");
      n++;
    }
    CXXV_ASSERT(n == no + nf && nfreed == 0, "aging_when: otherwise nothing changes");
    CXXV_ASSERT(heap->semi_space_.top_ == top0 && heap->semi_space_.limit_ == limit0 &&
                heap->copying_closed_used_ == closed0 && heap->copying_pages_since_gc_ == since0 &&
                heap->copying_current_ == current0 && heap->rust_tail_chunk_ == tail0,
                "aging_when: otherwise nothing changes");
    return 0;
  }
  uword n = 0;
  for (auto chunk : *list) {
    CXXV_ASSERT(n <= no, "aging_relink: the list holds the old pages and the kept page only");
    CXXV_ASSERT(chunk == (n < no ? old[n] : young[0]), "aging_relink: the old pages in their order, then the kept page");
    n++;
  }
  CXXV_ASSERT(n == no + 1, "aging_relink: the old pages in their order, then the kept page");
  for (uword i = 0; i < nfreed; i++) {
    CXXV_ASSERT(freed[i] != young[0], "aging_relink: the kept page is not freed");
  }
  CXXV_ASSERT(nfreed == nf - 1, "aging_relink: every other young page is freed once");
  for (uword i = 0; i < nfreed; i++) {
    CXXV_ASSERT(freed[i] == young[i + 1], "aging_relink: every other young page is freed once");
  }
  CXXV_ASSERT(n + nfreed == no + nf, "aging_relink: the heap never grows");
  CXXV_ASSERT(heap->semi_space_.top_ == young[0]->start() + tused[0] * WORD_SIZE && heap->semi_space_.limit_ == young[0]->end(),
              "aging_window: the window is the kept page's tail from its new top");
  CXXV_ASSERT(heap->copying_current_ == nullptr && heap->rust_tail_chunk_ == nullptr,
              "aging_window: no current chunk and no reopened tail");
  CXXV_ASSERT(heap->copying_closed_used_ == bytes && heap->copying_pages_since_gc_ == 1,
              "aging_window: the old pages closed, the kept page the only young one");
}
