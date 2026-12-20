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

// The sweep policy with the old pages' free tails counted as waste
// (TOIT_SANDBOX_GC_WASTE_TAILS=1, a policy knob of the combined modes;
// CMake TOIT_SANDBOX_RUST_GC_SWEEP, _EVACUATE and _GEN, hosts only;
// verified/gc/SMALLHEAPS.md sections 5.1 and 5.10). The function under test
// is the VM's TwoSpaceHeap::rust_sweep_decide and its reasons, extracted
// from src/sandbox_gc.cc by run.sh (sweep_tails_inc, mc-mutants/
// sweep-tails.sh) with all three options defined, so its
// TOIT_SANDBOX_RUST_GC_GEN block (the tails' waste) is compiled; the
// gc-rebuild jobs compile it without that block.
//
// The heap's state, every knob and every input are any values: the same
// state is decided twice, with the knob off and on. The knob's effects: the
// tails' bytes added to the waste, and for the system process's heap, when
// its tails count, the bound rule (review of the bound rule, A6: the system
// process keeps every bound, rule 0, unless the waste rule counts its
// tails: the knob on, the tails counted for this heap, generations active
// for it; since 2026-12-20 not the knob alone); the first two properties
// are about the heaps where only the first applies.
// Properties (each with a mutant, mc-mutants/sweep-tails.sh):
//   tails_late: whenever the decision with the knob off is not one of the
//     waste rule's (the try-hard, other-process, bound, quota, forced and
//     small-heap branches, and a sweep the force knob chose), the decision
//     with it on is the same, reason and result;
//   tails_only_more: otherwise the knob can only turn a sweep into a
//     compaction or an evacuation, or a compaction into an evacuation
//     (more waste: never the other way);
//   tails_system_rule: unless the waste rule counts its tails (the knob on,
//     counted for this heap, generations active), a collection of the
//     system process's heap that neither tries hard nor is for another
//     process compacts at the growth mark and at a refused page (rule 0),
//     whatever the bound rule's value: with the knob off, and with it on
//     when the tails are not counted for this heap or generations are
//     inactive.
// The environment is a stand-in (not the VM's classes): a TwoSpaceHeap with
// exactly the members the function reads, an ObjectHeap and a Process with
// the methods it calls, all returning values fixed per run.

#include "prelude.h"
#include "utils.h"

namespace toit {

enum { WHY_NONE, WHY_LIMIT, WHY_FLOOR, WHY_GROWTH, WHY_SOFT, WHY_NOPAGE, WHY_OOM };

static bool refused_h, has_max_h, suspended_h, owner_h, tails_h, gen_h, active_h, evac_h, untrusted_h, counted_h;
static word max_h, floor_h, free_h, headroom_h;
static uword external_h, size_h, min_h, div_h, ediv_h, room_h;
static int force_h, step_h, rule_h, kind_h;

class ObjectHeap {
 public:
  bool system_refused_memory() const { return refused_h; }
  bool has_max_heap_size() const { return has_max_h; }
  word max_heap_size() const { return max_h; }
  uword external_memory() const { return external_h; }
};

class PrimitivePolicy {
 public:
  enum Kind { SYSTEM, TRUSTED, UNTRUSTED };
  bool is_untrusted() const { return untrusted_h; }
};

static PrimitivePolicy the_policy;

class Process {
 public:
  const PrimitivePolicy* policy() const { return &the_policy; }
  bool is_suspended() const { return suspended_h; }
  static word sandbox_heap_floor() { return floor_h; }
  static word system_free_bytes() { return free_h; }
  static word sandbox_growth_headroom() { return headroom_h; }
};

static ObjectHeap the_object_heap;
static Process the_process;

// The knobs of the policy (sandbox_gc.cc; the bound rule 0 .. 2, any trust
// kind): any values, fixed per run.
static int rust_sweep_force() { return force_h; }
static int rust_sweep_cycle_next() { return step_h; }
static uword rust_sweep_min_bytes() { return min_h; }
static uword rust_sweep_waste_div() { return div_h; }
static uword rust_evac_div() { return ediv_h; }
static bool rust_sweep_waste_tails() { return tails_h; }
static int rust_sweep_bound_rule() { return rule_h; }
// Whether the tails count for this heap (TOIT_SANDBOX_GC_WASTE_TAILS=2: the
// system process's heap only): any value, fixed per run.
static bool rust_sweep_tails_counted(Process*) { return counted_h; }
// The owner's kind (sandbox_gc.cc: 0 the system process, 1 a trusted
// container, 2 a sandboxed one; consistent with is_untrusted): any, fixed
// per run.
static int rust_gc_kind(Process*) { return kind_h; }

class TwoSpaceHeap {
 public:
  bool rust_sweep_decide(bool try_hard, int why);
  uword size() const { return size_h; }
  Process* process() { return owner_h ? &the_process : null; }
  bool rust_gen_active() const { return active_h; }
  word rust_evac_room() { return static_cast<word>(room_h); }

  ObjectHeap* process_heap_ = &the_object_heap;
  uword copying_waste_ = 0;
  bool rust_gen_ = false;
  uword rust_gen_old_count_ = 0;
  uword rust_gen_old_bytes_ = 0;
  uword rust_sweep_kept_ = 0;
  bool rust_evac_ = false;
  uint8 rust_sweep_reason_ = 0;
  uint8 rust_sweep_relaxed_ = 0;
};

#include "sweep_tails.inc"

}  // namespace toit

using namespace toit;

static bool waste_rule(int reason) {
  return reason == SWEEP_SWEEP || reason == SWEEP_WASTE || reason == SWEEP_EVAC;
}

int main() {
  refused_h = nondet_bool();
  has_max_h = nondet_bool();
  suspended_h = nondet_bool();
  owner_h = nondet_bool();
  gen_h = nondet_bool();
  active_h = nondet_bool();
  evac_h = nondet_bool();
  untrusted_h = nondet_bool();
  kind_h = nondet_int();
  CXXV_ASSUME(0 <= kind_h && kind_h <= 2 && untrusted_h == (kind_h == PrimitivePolicy::UNTRUSTED));
  counted_h = nondet_bool();
  rule_h = nondet_int();
  max_h = nondet_long();
  floor_h = nondet_long();
  free_h = nondet_long();
  headroom_h = nondet_long();
  external_h = nondet_ulong();
  size_h = nondet_ulong();
  min_h = nondet_ulong();
  div_h = nondet_ulong();
  ediv_h = nondet_ulong();
  room_h = nondet_ulong();
  force_h = nondet_int();
  step_h = nondet_int();
  // The knobs' ranges (sandbox_gc.cc: the force knob 0 .. 4, the cycle's
  // step 0 .. 2; the divisors at most 64, as gc_rebuild.cc).
  CXXV_ASSUME(0 <= force_h && force_h <= 4);
  CXXV_ASSUME(0 <= step_h && step_h <= 2);
  CXXV_ASSUME(0 <= rule_h && rule_h <= 2);
  CXXV_ASSUME(div_h <= 64 && ediv_h <= 64);
  // The system heap's floor, headroom and free bytes, the quota (as
  // gc_rebuild.cc: non-negative, the floor and headroom below 16 MB).
  CXXV_ASSUME(0 <= floor_h && floor_h < (1 << 24) && 0 <= headroom_h && headroom_h < (1 << 24) && 0 <= free_h);
  CXXV_ASSUME(0 <= max_h);
  // The old records: the old pages' used bytes at most their pages'
  // (rust_gen_old_bytes_ is the sum of the used words, each below a page).
  uword count = nondet_ulong();
  uword bytes = nondet_ulong();
  CXXV_ASSUME(count <= 0x10000 && bytes <= count * TOIT_PAGE_SIZE);
  // The fillers' bytes: bytes of the heap's pages, below a quarter of the
  // address space (the tails' bytes are below 2^31: their sum does not
  // wrap at either width).
  uword waste = nondet_ulong();
  CXXV_ASSUME(waste < (uword(1) << (WORD_BIT_SIZE - 2)));
  uword kept = nondet_ulong();
  CXXV_ASSUME(kept <= 0x10000);
  bool try_hard = nondet_bool();
  int why = nondet_int();

  static TwoSpaceHeap off, on;
  TwoSpaceHeap* heaps[2] = {&off, &on};
  bool results[2];
  for (int i = 0; i < 2; i++) {
    TwoSpaceHeap* h = heaps[i];
    h->copying_waste_ = waste;
    h->rust_gen_ = gen_h;
    h->rust_gen_old_count_ = count;
    h->rust_gen_old_bytes_ = bytes;
    h->rust_sweep_kept_ = kept;
    h->rust_evac_ = evac_h;
    tails_h = i == 1;
    results[i] = h->rust_sweep_decide(try_hard, why);
  }
  int r0 = off.rust_sweep_reason_;
  int r1 = on.rust_sweep_reason_;
  // A sweep the force knob chose (forces 2 and, without the evacuation, 3,
  // and the cycle's): with the knob off no waste rule ran when the force
  // knob was set.
  bool forced = force_h != 0;
  // The system process's heap whose tails the waste rule counts with the
  // knob on: the knob also switches the bound rule (rule 0 with it off, the
  // rule's value with it on).
  bool system = owner_h && kind_h == PrimitivePolicy::SYSTEM;
  bool counted = counted_h && gen_h && active_h;
  // (Only at the bounds the rule drops: the growth mark, a refused page.)
  bool below_mark = floor_h > 0 && free_h < floor_h + headroom_h;
  bool coupled = system && counted && rule_h > 0 && (below_mark || why == WHY_NOPAGE);
  CXXV_ASSERT(coupled || !(forced || !waste_rule(r0)) || (r1 == r0 && results[1] == results[0]),
              "tails_late: outside the waste rule the knob changes nothing");
  CXXV_ASSERT(coupled || r1 == r0 || (r0 == SWEEP_SWEEP && (r1 == SWEEP_WASTE || r1 == SWEEP_EVAC)) ||
              (r0 == SWEEP_WASTE && r1 == SWEEP_EVAC),
              "tails_only_more: the knob only turns a sweep into a compaction or an evacuation, or a compaction into an evacuation");
  bool system_bound = system && !try_hard && !suspended_h && (below_mark || why == WHY_NOPAGE);
  CXXV_ASSERT(!system_bound || ((r0 == SWEEP_BOUND && !results[0]) && (counted || (r1 == SWEEP_BOUND && !results[1]))),
              "tails_system_rule: without its tails counted the system process's heap compacts at the growth mark and at a refused page");
  return 0;
}
