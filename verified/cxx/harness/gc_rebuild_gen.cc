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

// The combined modes' handover (CMake TOIT_SANDBOX_RUST_GC_GEN with
// TOIT_SANDBOX_RUST_GC_SWEEP, and with TOIT_SANDBOX_RUST_GC_EVACUATE; the
// selections rust-minor-sweep[-all] and rust-minor-evacuate[-all]; hosts
// only): verified/gc/GENSWEEP.md 7.1 clauses 3 and 5, in force since
// 2026-12-19 as part of T2 and SWEEP.md 6.1 / EVACUATE.md 9.8, the job
// variants of GENSWEEP.md 7.2, docs/sandbox-guarantee.md 2.8 list item (c).
// The harness is gc_rebuild.cc, included whole and unchanged: its set-up
// (main), its stubs and its properties (the groups table, results, pages,
// window, accounting, failure, policy and, in the evacuation mode, admit,
// quota, waste, moved, nodes: SWEEP.md 6.1's S1-S6 and EVACUATE.md 9.8's
// deltas, here with generations compiled in). The extraction
// (mc-mutants/gen-sweep.sh, gen_sweep_inc) renames the VM's
// TwoSpaceHeap::collect to TwoSpaceHeap::collect_old_space (a member the
// header declares and no extracted function calls) and adds the
// generational glue the collection calls (rust_gen_after_full,
// rust_gen_active, rust_gen_minor_allowed, rust_gen_take_test_skip,
// rust_gen_old_reserve, rust_gen_fresh_page: the VM's). This file's
// TwoSpaceHeap::collect, which gc_rebuild.cc's main calls, gives the heap any
// generational state, runs the VM's collection, and checks the group
// `handover`:
//   a heap without generations gets none;
//   a skipped full collection (its tables refused, the test knob's skip)
//     changes no generational state: the old pages' records, their count,
//     bytes and capacity, the full collection owed, the pages taken since
//     the last collection (T2, the fallback; with the sweep's policy, 7.2's
//     `gen-glue-skipped` variant);
//   the heap's first page is young (no old page, one page taken);
//   a full collection that ran pays the full collection owed;
//   without room for the records generations go off (no old page);
//   THE OLD PAGES (7.1 clause 3; T1 E6's records for the next minor
//     collection): after a sweep or an evacuation, the pages with a non-zero
//     new top in table order with their new tops (the table's pages that
//     are not a prefix of it included: apply_sweep's compaction of the
//     tables, gen_kept()); after a compaction, the first tn pages of the
//     table with their new tops; their bytes the sum of the tops;
//   the card bytes cleared are exactly the old pages' and, with
//     generations active, the kept page of top 0's (the stub below records
//     them: rust_gen_clear_cards by its contract, gen-glue-cards);
//   THE WINDOW (7.1 clause 5, SWEEP.md 6.1 (S4) with generations active):
//     with the kept page of top 0 and a page with a live object, the young
//     space is that page: the window over it from its start, one page
//     taken; otherwise the window is closed at the last old page's top (top
//     and limit there, no page taken, the closed bytes the old pages' less
//     the last one's), so that the next allocation takes a fresh page in
//     copying_allocate_slow; either way no current page and no reopenable
//     tail; with generations off (the old space under the minimum, or no
//     page with a live object) the window as the collector left it
//     (gc_rebuild.cc's group window: (S4) without generations).
// gc_rebuild.cc's window properties state (S4) as SWEEP.md 6.1 has it
// without generations; where 7.1 clause 5 changes it (the closed window),
// this file checks the closed window first and then reopens the limit to
// the page's end, so that gc_rebuild.cc's properties check the rest of the
// state (the top at the last kept page's top, the page, the tail, the pages
// taken, the accounting) as (S4) has it. Nothing else of the state is
// changed after the collection.
// Stubs, outside the properties (in addition to gc_rebuild.cc's): the minor
// collection (SandboxRustCollector::collect_minor) falls back (its fallback
// changes nothing: gen-glue-reserve, -old-reserve; a minor collection is
// gen-glue's), so a collection of a heap with generations is a full one
// whatever the policy decided; TwoSpaceHeap::max_external_allocation, the
// knobs TOIT_SANDBOX_GC_GEN_MIN_KB (fixed per run), _GEN_FREED_PCT,
// _GEN_FULL_EVERY and _GEN_TAIL_SKIP: any value; the tails-as-waste knob off
// (below); rust_gen_clear_cards by its contract (it
// writes exactly the page's card bytes: gen-glue-cards), recording the
// pages. The generational state before the collection: generations on or
// off, records of any count up to their capacity (any pages: the
// collection only copies them), any old bytes, a full collection owed or
// not with any reason, the test knob's flags, the counters any value.
// Bounds: gc_rebuild.cc's (the job list's CXXV_NF, CXXV_NP, ...); the old
// records before: none with room for none, or any count with room for
// CXXV_NP + 1 pages (every table fits).

#include "gc_rebuild.cc"

#ifndef TOIT_SANDBOX_RUST_GC_GEN
#error "gc_rebuild_gen is the TOIT_SANDBOX_RUST_GC_GEN configuration"
#endif
#ifndef TOIT_SANDBOX_RUST_GC_SWEEP
#error "gc_rebuild_gen is a combined mode: generations with the sweep (and maybe the evacuation)"
#endif

namespace toit {

// The statistics array the extraction puts in place of the heap's member
// (mc-mutants/gen-sweep.sh, gen_sweep_inc).
static_assert(sizeof(cxxv_gen_full_why) == sizeof(TwoSpaceHeap::rust_gen_full_why_), "the counter has one entry per reason");

// The knobs (src/sandbox_gc.cc reads the environment once): fixed per run
// where a property names them.
static uword gen_min_h;
static uword rust_gen_min_old_bytes() { return gen_min_h; }
static word rust_gen_freed_pct() {
  word pct = nondet_word();
  CXXV_ASSUME(0 <= pct && pct <= 100);
  return pct;
}
static bool rust_gen_full_every_due() { return nondet_bool(); }
static bool rust_gen_tail_skip_mode() { return nondet_bool(); }
// The tails-as-waste knob off (TOIT_SANDBOX_GC_WASTE_TAILS: the sweep policy
// with the old pages' tails counted is gc-sweep-tails's, and gc_rebuild.cc's
// bound-rule property states the knob off).
static bool rust_sweep_waste_tails() { return false; }
static bool rust_sweep_tails_counted(Process*) { return false; }

word TwoSpaceHeap::max_external_allocation() { return nondet_word(); }

// The minor collection falls back (nothing changed; a full collection runs).
static bool minor_tried;
SandboxRustCollector::MinorResult SandboxRustCollector::collect_minor() {
  minor_tried = true;
  return MINOR_FALLBACK;
}

// rust_gen_clear_cards by its contract (gen-glue-cards checks the VM's): it
// writes exactly the card bytes of [chunk]; called with only_if_dirty
// false here (rust_gen_after_full), it clears them all and returns true.
static int ncleared;
static Chunk* cleared[CXXV_NP + 2];
bool TwoSpaceHeap::rust_gen_clear_cards(Chunk* chunk, bool only_if_dirty) {
  bool result = only_if_dirty ? nondet_bool() : true;
  if (result) {
    CXXV_ASSERT(ncleared < CXXV_NP + 2, "handover: a bounded number of pages is cleared");
    if (ncleared < CXXV_NP + 2) cleared[ncleared++] = chunk;
  }
  return result;
}

}  // namespace toit

static bool was_cleared(const Chunk* chunk) {
  bool found = false;
  for (int k = 0; k < ncleared; k++) found = found || cleared[k] == chunk;
  return found;
}

// The generational state before the collection.
static bool gen_before, owed_before;
static Chunk** old_before;
static uword* used_before;
static uword count_before, capacity_before, bytes_before, since_before;
static Chunk* old0_before;
static uword used0_before;

static void gen_set_up(TwoSpaceHeap* h) {
  h->rust_gen_ = nondet_bool();
  // The records: none with room for none (the first full collection's
  // growth, which may fail), or any count with room for every page (no
  // growth); their pages any (the glue only copies them: page 0 here).
  static Chunk* old_store[CXXV_NP + 1];
  static uword used_store[CXXV_NP + 1];
  bool room = nondet_bool();
  uword capacity = room ? CXXV_NP + 1 : 0;
  Chunk** old = room ? old_store : nullptr;
  uword* used = room ? used_store : nullptr;
  uword count = nondet_ulong();
  CXXV_ASSUME(count <= capacity);
  for (uword p = 0; p < count; p++) {
    old[p] = page[0];
    used[p] = nondet_ulong();
  }
  h->rust_gen_old_ = old;
  h->rust_gen_used_ = used;
  h->rust_gen_old_capacity_ = capacity;
  h->rust_gen_old_count_ = count;
  h->rust_gen_old_bytes_ = nondet_ulong();
  h->rust_gen_full_next_ = nondet_bool();
  int why = nondet_int();
  CXXV_ASSUME(RUST_GEN_WHY_OFF <= why && why <= RUST_GEN_WHY_FALLBACK);
  h->rust_gen_next_why_ = why;
  h->rust_gen_test_limit_ = nondet_bool();
  h->rust_gen_test_skip_ = nondet_bool();
  h->rust_gen_pid_ = 1;  // Recorded (diagnostics only).
  gen_min_h = nondet_ulong();
  gen_before = h->rust_gen_;
  owed_before = h->rust_gen_full_next_;
  old_before = old;
  used_before = used;
  count_before = count;
  capacity_before = capacity;
  bytes_before = h->rust_gen_old_bytes_;
  since_before = h->copying_pages_since_gc_;
  old0_before = count > 0 ? old[0] : nullptr;
  used0_before = count > 0 ? used[0] : 0;
}

// The group handover after the collection (the header).
static void gen_check(TwoSpaceHeap* h) {
  SemiSpace& space = h->semi_space_;
  if (!gen_before) {
    CXXV_ASSERT(!h->rust_gen_ && !minor_tried && ncleared == 0, "handover: a heap without generations gets none");
    return;
  }
  bool first = nf_h == 0 && !space.chunk_list_.is_empty();
  if (calls == 0 && !first) {
    // Skipped: the tables refused (or the heap's first page), or the test
    // knob's skip.
    bool same = h->rust_gen_ && h->rust_gen_old_ == old_before && h->rust_gen_used_ == used_before &&
                h->rust_gen_old_count_ == count_before && h->rust_gen_old_capacity_ == capacity_before &&
                h->rust_gen_old_bytes_ == bytes_before && h->rust_gen_full_next_ == owed_before &&
                h->copying_pages_since_gc_ == since_before && ncleared == 0;
    if (count_before > 0) same = same && old_before[0] == old0_before && used_before[0] == used0_before;
    CXXV_ASSERT(same, "handover: a skipped full collection changes no generational state");
    return;
  }
  CXXV_ASSERT(!h->rust_gen_full_next_, "handover: a full collection that ran pays the one owed");
  if (first) {
    CXXV_ASSERT(h->rust_gen_ && h->rust_gen_old_count_ == 0 && h->copying_pages_since_gc_ == 1,
                "handover: the heap's first page is young");
    return;
  }
  if (!h->rust_gen_) {
    CXXV_ASSERT(h->rust_gen_old_count_ == 0 && !h->rust_gen_minor_allowed(),
                "handover: without room for the records generations go off");
    return;
  }
  // The pages the texts name: after a sweep or an evacuation the pages with
  // a non-zero new top in table order (the first of top 0 kept when no page
  // has a live object or keep_spare_page agreed); after a compaction the
  // first tn pages (page tn kept when keep_spare_page agreed).
  bool swept = sweep_called;
#ifdef TOIT_SANDBOX_RUST_GC_EVACUATE
  swept = swept || evac_called;
#endif
  int seq[CXXV_NP];
  int n = 0;
  int zero = -1;
  uword sum = 0;
  for (int r = 0; r < nf_t; r++) {
    bool old = swept ? tused_h[r] != 0 : static_cast<uword>(r) < tn_h;
    if (old) {
      seq[n++] = r;
      sum += tused_h[r];
    } else if (zero < 0) {
      zero = r;
    }
  }
  bool spare = swept ? zero >= 0 && (n == 0 || (keep_called && keep_answer)) : keep_called && keep_answer;
  bool ok = h->rust_gen_old_count_ == static_cast<uword>(n) && h->rust_gen_old_bytes_ == (sum << WORD_SHIFT);
  for (int i = 0; i < n && i < static_cast<int>(h->rust_gen_old_count_); i++) {
    ok = ok && h->rust_gen_old_[i] == page[rank_slot[seq[i]]] && h->rust_gen_used_[i] == tused_h[seq[i]];
  }
  CXXV_ASSERT(ok, "handover: the old pages are the pages with a non-zero new top in table order with their new tops (after a compaction the first tn pages)");
  bool active = h->rust_gen_active();
  Chunk* young = spare && n > 0 && active ? page[rank_slot[zero]] : nullptr;
  bool cards = true;
  for (int i = 0; i < n; i++) cards = cards && was_cleared(page[rank_slot[seq[i]]]);
  if (young != nullptr) cards = cards && was_cleared(young);
  for (int k = 0; k < ncleared; k++) {
    bool own = young != nullptr && cleared[k] == young;
    for (int i = 0; i < n; i++) own = own || cleared[k] == page[rank_slot[seq[i]]];
    cards = cards && own;
  }
  CXXV_ASSERT(cards, "handover: the card bytes cleared are the old pages' and, with generations active, the kept page of top 0's");
  if (!active) return;  // Generations off: the window is gc_rebuild.cc's (S4).
  CXXV_ASSERT(h->copying_current_ == null && h->rust_tail_chunk_ == null,
              "handover: with generations active no current page and no reopenable tail");
  if (young != nullptr) {
    CXXV_ASSERT(space.top_ == young->start() && space.top_ < space.limit_ && space.limit_ <= young->end() &&
                h->copying_current_chunk() == young && h->copying_pages_since_gc_ == 1,
                "handover: with generations active the kept page of top 0 is the young space, the window from its start");
    return;
  }
  Chunk* last = page[rank_slot[seq[n - 1]]];
  uword top = last->start() + (tused_h[seq[n - 1]] << WORD_SHIFT);
  CXXV_ASSERT(h->copying_current_chunk() == last && space.top_ == top && space.limit_ == top &&
              h->copying_pages_since_gc_ == 0 &&
              h->copying_closed_used_ == (sum << WORD_SHIFT) - (tused_h[seq[n - 1]] << WORD_SHIFT),
              "handover: with generations active and no kept page of top 0 the window is closed at the last old page's top");
  // gc_rebuild.cc's group window then checks the rest as (S4) has it.
  space.limit_ = last->end();
}

namespace toit {
// The collection gc_rebuild.cc's main runs: the VM's (collect_old_space,
// the extraction's renaming), between the generational state's set-up and
// the group handover.
GcType TwoSpaceHeap::collect(bool try_hard) {
  gen_set_up(this);
  GcType type = collect_old_space(try_hard);
  gen_check(this);
  return type;
}
}  // namespace toit
