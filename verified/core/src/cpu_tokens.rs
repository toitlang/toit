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

//! Where the tokens of a step come from (docs/sandbox-guarantee.md, clause
//! 8): the step-level facts the UNWIND amortization of `cpu.rs` needs.
//!
//! A finally code's token (format note 23) is made only by `enter_finally`,
//! when a frame is popped. A well-formed state keeps every token in its
//! *home* slot (the first word right above the value slot, `h + 1`, the
//! second word above it). Every other value a step writes into the stack
//! is a constant, a value from the heap or the globals (never a token), or
//! a copy of a stack slot inside a live frame; a copy of a token is at its
//! home only where the original is. So an *own* token (a pending branch to
//! its own frame, the only token whose UNWIND keeps the frames) at home in
//! the state after a step is the token at the same slot before it, except
//! for the one token a popping step's `enter_finally` makes (`prov`,
//! `out_prov`).
//!
//! Proof only: no executable code, no assumption; not an input of the
//! verification epoch (like cpu.rs).

use vstd::prelude::*;
use toit_spec::types::{Value, Frame, Unwind, Pending, HeapObj, Body};
use toit_spec::v2::types::{State2, Program2, Outcome2, Halt2};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::spec as sp;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::bytecodes::*;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::sound::{cur_op, good, heap_ok, wf, wf_task, frame_ok, frame_conf, conf, kinds_of, fbase, limit, obj_ok};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::verifier::{accepts, post, pop_push, is_val, top_kind, Kind};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::sound_frames::lemma_bases_mono;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::gc::{collection, gc_by, gc_chain, gc_steps, ren_val};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim::{raised, raised_gc, raised_now, with_heap2, out_of_memory, completes, prim_missing,
    prim_denied, machine_completed, task_step, prim_returns, prim_complete, PrimRet, resource_state, resource_throw,
    allocates_double};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::theorem::{completion, continues, outcome};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::verifier::Cert;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::types::{p1, as1};
#[cfg(verus_keep_ghost)]
use toit_spec::spec_helpers::{fast_at, FastAt, FAST_AT_FUEL};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::spec::Probe;
#[cfg(verus_keep_ghost)]
use crate::cpu::instr_facts;

verus! {

// ---------------------------------------------------------------------------
// Tokens at home.

/// The slot a well-formed state keeps token `v` in (`v2::sound::conf`):
/// the first word at `h + 1`, the second at `h + 2`; -1 for other values.
pub open spec fn home(v: Value) -> int {
    match v {
        Value::Token(second, _, _, h) => h as int + 1 + if second { 1int } else { 0int },
        _ => -1,
    }
}

/// The first word of a token of frame `g` whose pending unwinding is a
/// branch to frame `g` itself: the only tokens whose UNWIND keeps the
/// frames.
pub open spec fn own_tok(v: Value) -> bool {
    match v {
        Value::Token(second, d, g, _) => !second && match d {
            Pending::Branch(f, _, _) => f == g,
            _ => false,
        },
        _ => false,
    }
}

/// Slot `x` of `st` holds an own token at its home.
pub open spec fn own_at(st: Seq<Value>, x: int) -> bool {
    own_tok(st[x]) && home(st[x]) == x
}

/// The tokens in slots `lo..` of `st` are at home.
pub open spec fn homes(st: Seq<Value>, lo: int) -> bool {
    forall|x: int| lo <= x < st.len() && (#[trigger] st[x]) is Token ==> home(st[x]) == x
}

/// Value `v` written into a stack whose original is `st`: an own token
/// only if it is the original's token at its home.
pub open spec fn vok(st: Seq<Value>, v: Value) -> bool {
    own_tok(v) ==> 0 <= home(v) < st.len() && st[home(v)] == v
}

/// Every own token at home in `st2` (but in slot `e`) is the one of `st`
/// in the same slot.
pub open spec fn prov(st: Seq<Value>, st2: Seq<Value>, e: int) -> bool {
    forall|x: int| 0 <= x < st2.len() && x != e && #[trigger] own_at(st2, x) ==> x < st.len() && st[x] == st2[x]
}

/// No value of the heap's instances and arrays, of the globals, the
/// literals and the roots is a token.
pub open spec fn notok(v: Value) -> bool {
    !(v is Token)
}

pub open spec fn clean_obj(o: HeapObj) -> bool {
    match o.body {
        Body::Instance(f) => forall|j: int| 0 <= j < f.len() ==> notok(#[trigger] f[j]),
        Body::Array(e) => forall|j: int| 0 <= j < e.len() ==> notok(#[trigger] e[j]),
        _ => true,
    }
}

/// The roots (null, true, false, the errors) are not tokens.
pub open spec fn croots(p: Program2) -> bool {
    &&& p.roots.len() == 35
    &&& p.literals.len() >= 7
    &&& forall|i: int| 0 <= i < p.roots.len() ==> notok(#[trigger] p.roots[i])
    &&& forall|i: int| 0 <= i < p.literals.len() ==> notok(#[trigger] p.literals[i])
}

pub open spec fn clean(p: Program2, s: State2) -> bool {
    &&& forall|i: int| 0 <= i < s.heap.len() ==> clean_obj(#[trigger] s.heap[i])
    &&& forall|g: int| 0 <= g < s.globals.len() ==> notok(#[trigger] s.globals[g])
    &&& forall|i: int| 0 <= i < p.literals.len() ==> notok(#[trigger] p.literals[i])
    &&& croots(p)
}

/// The lowest frame base: every frame's base and the top frame's are at
/// or above `lo`.
pub open spec fn bases_from(s: State2, lo: int) -> bool {
    &&& 0 <= lo
    &&& lo <= sp::base(s)
    &&& forall|f: int| 0 <= f < s.frames.len() ==> lo <= (#[trigger] s.frames[f]).base
}

/// What a step needs: tokens at home above the frames' bases, clean heap
/// and globals.
pub open spec fn tok_pre(p: Program2, s: State2, lo: int) -> bool {
    &&& instr_facts(p, s)
    &&& homes(s.stack, lo)
    &&& bases_from(s, lo)
    &&& clean(p, s)
}

/// The step's outcome `o` from `s`, for the stack: a popping step's next
/// state has no own token at home but the original's and the one in slot
/// `len - 3` (made by `enter_finally`); a next state with the same frames
/// (or a yield's) has none but the original's.
pub open spec fn out_prov(p: Program2, s: State2, o: Outcome2) -> bool {
    match o {
        Outcome2::Next(s2) =>
            if s2.frames.len() < s.frames.len() {
                prov(s.stack, s2.stack, s2.stack.len() - 3)
            } else if s2.frames == s.frames {
                prov(s.stack, s2.stack, -1)
            } else {
                true
            },
        Outcome2::Halt(s2, h) => h is Yield ==> s2.frames == s.frames && prov(s.stack, s2.stack, -1),
        Outcome2::Raise(s2, v) => tok_prefix(s2.stack, s.stack) && vok(s.stack, v),
        _ => true,
    }
}

// ---------------------------------------------------------------------------
// The count of own tokens at home.

/// The own tokens at home in the first `n` slots of `st`.
pub open spec fn cnt(st: Seq<Value>, n: int) -> int
    decreases n,
{
    if n <= 0 { 0 } else { cnt(st, n - 1) + if n - 1 < st.len() && own_at(st, n - 1) { 1int } else { 0int } }
}

/// The own tokens at home in the stack.
pub open spec fn tb(s: State2) -> int {
    cnt(s.stack, s.stack.len() as int)
}

pub proof fn lemma_cnt_mono(st: Seq<Value>, a: int, b: int)
    requires a <= b,
    ensures 0 <= cnt(st, a) <= cnt(st, b), cnt(st, b) <= cnt(st, a) + (if b > 0 { b } else { 0 }) - (if a > 0 { a } else { 0 }),
    decreases b - a,
{
    if a < b {
        lemma_cnt_mono(st, a, b - 1);
    } else if a > 0 {
        lemma_cnt_nonneg(st, a);
    }
}

pub proof fn lemma_cnt_nonneg(st: Seq<Value>, n: int)
    ensures 0 <= cnt(st, n) <= if n > 0 { n } else { 0 },
    decreases n,
{
    if n > 0 { lemma_cnt_nonneg(st, n - 1); }
}

/// Beyond the stack the count does not grow.
pub proof fn lemma_cnt_beyond(st: Seq<Value>, n: int)
    requires n >= st.len(),
    ensures cnt(st, n) == cnt(st, st.len() as int),
    decreases n,
{
    if n > st.len() { lemma_cnt_beyond(st, n - 1); }
}

/// The count of a prefix.
pub proof fn lemma_cnt_prefix(st: Seq<Value>, st2: Seq<Value>, n: int)
    requires n <= st2.len(), n <= st.len(), forall|x: int| 0 <= x < n ==> #[trigger] st2[x] == st[x],
    ensures cnt(st2, n) == cnt(st, n),
    decreases n,
{
    if n > 0 { lemma_cnt_prefix(st, st2, n - 1); }
}

proof fn lemma_cnt_prov(st: Seq<Value>, st2: Seq<Value>, e: int, n: int)
    requires prov(st, st2, e), n <= st2.len(),
    ensures cnt(st2, n) <= cnt(st, n) + if 0 <= e < n { 1int } else { 0int },
    decreases n,
{
    if n > 0 {
        lemma_cnt_prov(st, st2, e, n - 1);
        let x = n - 1;
        if own_at(st2, x) && x != e {
            assert(x < st.len() && st[x] == st2[x]);
            assert(own_at(st, x));
        }
    }
}

/// THE COUNT AFTER A STEP: no own token at home appears but the one in slot
/// `e`.
pub proof fn lemma_tb_prov(st: Seq<Value>, st2: Seq<Value>, e: int)
    requires prov(st, st2, e),
    ensures cnt(st2, st2.len() as int) <= cnt(st, st.len() as int) + if 0 <= e < st2.len() { 1int } else { 0int },
{
    lemma_cnt_prov(st, st2, e, st2.len() as int);
    if st2.len() <= st.len() {
        lemma_cnt_mono(st, st2.len() as int, st.len() as int);
    } else {
        lemma_cnt_beyond(st, st2.len() as int);
    }
}

/// Cutting the stack below an own token at home removes it from the count.
pub proof fn lemma_tb_cut(st: Seq<Value>, n: int, x: int)
    requires 0 <= n <= x < st.len(), own_at(st, x),
    ensures cnt(st.subrange(0, n), n) + 1 <= cnt(st, st.len() as int),
{
    lemma_cnt_prefix(st, st.subrange(0, n), n);
    lemma_cnt_mono(st, n, x);
    lemma_cnt_mono(st, x + 1, st.len() as int);
    assert(cnt(st, x + 1) == cnt(st, x) + 1);
}

// ---------------------------------------------------------------------------
// Unwinding.

/// The value an unwinding carries is written only where `vok` allows.
pub open spec fn uvok(st: Seq<Value>, u: Unwind) -> bool {
    match u {
        Unwind::Throw(v) => vok(st, v),
        Unwind::Return(_, v) => vok(st, v),
        _ => true,
    }
}

/// Every token of `st2` is the token of `st` in the same slot (a prefix of
/// `st` with other values above it or renamed objects in it).
pub open spec fn tok_prefix(st2: Seq<Value>, st: Seq<Value>) -> bool {
    forall|x: int| 0 <= x < st2.len() && (#[trigger] st2[x]) is Token ==> x < st.len() && st2[x] == st[x]
}

proof fn lemma_tok_prefix_prov(st2: Seq<Value>, st: Seq<Value>)
    requires tok_prefix(st2, st),
    ensures prov(st, st2, -1),
{
    assert forall|x: int| 0 <= x < st2.len() && x != -1 && #[trigger] own_at(st2, x) implies
        x < st.len() && st[x] == st2[x] by {
        assert(st2[x] is Token);
    }
}

/// An unwinding from a state whose tokens are those of the stack `st`: its
/// next state has no own token at home but `st`'s and the one
/// `enter_finally` makes, and none but `st`'s if it keeps the frames.
pub proof fn lemma_unwind_prov(p: Program2, st: Seq<Value>, s: State2, u: Unwind)
    requires tok_prefix(s.stack, st), uvok(st, u), croots(p),
    ensures
        sp::unwind(p, s, u) is Next ==> {
            let s2 = sp::unwind(p, s, u)->Next_0;
            &&& prov(st, s2.stack, s2.stack.len() - 3)
            &&& s2.frames.len() <= s.frames.len()
            &&& (s2.frames.len() == s.frames.len() ==> prov(st, s2.stack, -1) && tok_prefix(s2.stack, st))
            &&& (!(u is Branch) ==> prov(st, s2.stack, -1))
        },
    decreases s.frames.len(),
{
    if s.frames.len() > 0 && !(sp::top(s).base as int > s.stack.len()) && sp::unw_target(u) != sp::top_index(s)
        && !sp::top(s).handler {
        lemma_unwind_prov(p, st, sp::pop_frame(s), u);
    } else if sp::unwind(p, s, u) is Next {
        let s2 = sp::unwind(p, s, u)->Next_0;
        if s2.frames.len() == s.frames.len() {
            lemma_tok_prefix_prov(s2.stack, st);
        }
    }
}

/// The return of `v` from a state whose tokens are those of `st`.
pub proof fn lemma_return_prov(p: Program2, st: Seq<Value>, s: State2, v: Value)
    requires tok_prefix(s.stack, st), vok(st, v), croots(p),
    ensures
        sp::return_from(p, s, v) is Next ==> {
            let s2 = sp::return_from(p, s, v)->Next_0;
            &&& prov(st, s2.stack, -1)
            &&& s2.frames.len() < s.frames.len()
        },
        !(sp::return_from(p, s, v) is Raise), !(sp::return_from(p, s, v) is Primitive),
        sp::return_from(p, s, v) is Halt ==> !(sp::return_from(p, s, v)->Halt_1 is Yield),
{
}

/// The return of a value that is not a token.
pub broadcast proof fn lemma_return_notok(p: Program2, s: State2, v: Value)
    requires croots(p), notok(v),
    ensures
        #[trigger] sp::return_from(p, s, v) is Next ==> prov(s.stack, sp::return_from(p, s, v)->Next_0.stack, -1),
        !(sp::return_from(p, s, v) is Raise), !(sp::return_from(p, s, v) is Primitive),
        sp::return_from(p, s, v) is Halt ==> !(sp::return_from(p, s, v)->Halt_1 is Yield),
{
    assert(tok_prefix(s.stack, s.stack));
    lemma_return_prov(p, s.stack, s, v);
}

// ---------------------------------------------------------------------------
// The unwinding instructions.

/// A value in slot `n` of the top frame is written only where `vok` allows.
proof fn lemma_at_vok(p: Program2, s: State2, lo: int, n: int)
    requires tok_pre(p, s, lo), sp::has_slot(s, n),
    ensures vok(s.stack, sp::at(s, n)),
{
    let x = s.stack.len() - 1 - n;
    assert(s.stack[x] == sp::at(s, n));
}

proof fn lemma_unwind_out(p: Program2, st: Seq<Value>, s: State2, u: Unwind)
    requires tok_prefix(s.stack, st), uvok(st, u), croots(p),
    ensures
        match sp::unwind(p, s, u) {
            Outcome2::Next(s2) =>
                (s2.frames.len() < s.frames.len() ==> prov(st, s2.stack, s2.stack.len() - 3))
                && (s2.frames.len() == s.frames.len() ==> prov(st, s2.stack, -1))
                && s2.frames.len() <= s.frames.len(),
            Outcome2::Raise(_, _) => false,
            Outcome2::Primitive(_, _, _) => false,
            Outcome2::Halt(_, h) => !(h is Yield),
            _ => true,
        },
{
    broadcast use crate::cpu::lemma_unwind_moves;
    lemma_unwind_prov(p, st, s, u);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(100)]
proof fn lemma_prov_throw(p: Program2, s: State2, lo: int)
    requires tok_pre(p, s, lo), cur_op(p, s) == THROW,
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
    if sp::has_slot(s, 0) {
        lemma_at_vok(p, s, lo, 0);
        lemma_unwind_out(p, s.stack, s, Unwind::Throw(sp::at(s, 0)));
        assert(sp::step(p, s) == sp::unwind(p, s, Unwind::Throw(sp::at(s, 0))));
        assert(uvok(s.stack, Unwind::Throw(sp::at(s, 0))));
        assert(tok_prefix(s.stack, s.stack));
    }
}

#[verifier::spinoff_prover]
#[verifier::rlimit(100)]
proof fn lemma_prov_non_local_return(p: Program2, s: State2, lo: int)
    requires tok_pre(p, s, lo), cur_op(p, s) == NON_LOCAL_RETURN,
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
    if sp::has_slot(s, 1) {
        lemma_at_vok(p, s, lo, 1);
        match sp::block_ref(s, sp::at(s, 0)) {
            Some((f, slot)) => {
                lemma_unwind_out(p, s.stack, s, Unwind::Return(f as usize, sp::at(s, 1)));
            },
            None => {},
        }
    }
}

#[verifier::spinoff_prover]
#[verifier::rlimit(100)]
proof fn lemma_prov_non_local_branch(p: Program2, s: State2, lo: int)
    requires tok_pre(p, s, lo), cur_op(p, s) == NON_LOCAL_BRANCH,
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
    if sp::has_slot(s, 0) {
        match sp::block_ref(s, sp::at(s, 0)) {
            Some((f, slot)) => {
                let bci = s.bci as int;
                let hd = sp::byte2(p, bci + 1);
                let off = toit_spec::spec_common::u32_at(toit_spec::v2::types::p1(p), bci + 2);
                let m = s.frames[f].method as int;
                let u = Unwind::Branch(f as usize, (sp::info(p, m).entry + off) as usize, (slot + 1 - hd) as usize);
                lemma_unwind_out(p, s.stack, s, u);
            },
            None => {},
        }
    }
}

#[verifier::spinoff_prover]
#[verifier::rlimit(100)]
proof fn lemma_prov_unwind(p: Program2, s: State2, lo: int)
    requires tok_pre(p, s, lo), cur_op(p, s) == UNWIND,
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
    if sp::has_slot(s, 3) {
        let s1 = sp::drop(s, 4);
        let v = sp::at(s, 3);
        lemma_at_vok(p, s, lo, 3);
        assert(tok_prefix(s1.stack, s.stack));
        match sp::token_at(s) {
            Some(Pending::Throw) => { lemma_unwind_out(p, s.stack, s1, Unwind::Throw(v)); },
            Some(Pending::Return(f)) => { lemma_unwind_out(p, s.stack, s1, Unwind::Return(f, v)); },
            Some(Pending::Branch(f, bci, h)) => { lemma_unwind_out(p, s.stack, s1, Unwind::Branch(f, bci, h)); },
            Some(Pending::Normal) => { lemma_tok_prefix_prov(s1.stack, s.stack); },
            None => {},
        }
    }
}

// ---------------------------------------------------------------------------
// The instructions that read heap elements (the fast paths of INVOKE_AT,
// INVOKE_AT_PUT, and HASH_FIND's keys): the elements are values.

proof fn lemma_good_notok(h: Seq<HeapObj>, v: Value)
    requires good(h, v),
    ensures notok(v), !own_tok(v),
{
}

#[verifier::spinoff_prover]
#[verifier::rlimit(100)]
proof fn lemma_prov_at(p: Program2, c: Cert, s: State2, lo: int)
    requires tok_pre(p, s, lo), cur_op(p, s) == INVOKE_AT, heap_ok(p, c, s.heap), good(s.heap, sp::null2(p)),
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
    let r = fast_at(p1(p), as1(s), sp::at(s, 1), sp::at(s, 0), false, sp::null2(p), FAST_AT_FUEL);
    toit_spec::v2::sound_virtual::lemma_fast_at(p, c, s, sp::at(s, 1), sp::at(s, 0), false, sp::null2(p), FAST_AT_FUEL);
    match r {
        FastAt::Get(v) => { lemma_good_notok(s.heap, v); },
        _ => {},
    }
}

#[verifier::spinoff_prover]
#[verifier::rlimit(100)]
proof fn lemma_prov_at_put(p: Program2, c: Cert, s: State2, lo: int)
    requires tok_pre(p, s, lo), cur_op(p, s) == INVOKE_AT_PUT, heap_ok(p, c, s.heap),
        sp::has_slot(s, 2) ==> good(s.heap, sp::at(s, 0)),
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
    if sp::has_slot(s, 2) {
        let r = fast_at(p1(p), as1(s), sp::at(s, 2), sp::at(s, 1), true, sp::at(s, 0), FAST_AT_FUEL);
        toit_spec::v2::sound_virtual::lemma_fast_at(p, c, s, sp::at(s, 2), sp::at(s, 1), true, sp::at(s, 0), FAST_AT_FUEL);
        match r {
            FastAt::Put(s1, v) => { lemma_good_notok(s.heap, v); },
            _ => {},
        }
    }
}

#[verifier::spinoff_prover]
#[verifier::rlimit(100)]
proof fn lemma_prov_hash_find(p: Program2, c: Cert, s: State2, lo: int)
    requires tok_pre(p, s, lo), cur_op(p, s) == HASH_FIND, heap_ok(p, c, s.heap), good(s.heap, sp::null2(p)),
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
    let bci = s.bci as int;
    let n = sp::byte2(p, bci + 3);
    let m = sp::byte2(p, bci + 4);
    if 0 <= n && 0 <= m && sp::has_slot(s, n + 2) && sp::has_slot(s, m + 2) {
        toit_spec::v2::sound_hash::lemma_hf_find_good(p, c, s, sp::at(s, m + 2), sp::at(s, m), sp::at(s, n),
            sp::at(s, n + 1), sp::at(s, n + 2));
        match sp::hf_find(p, s, sp::at(s, m + 2), sp::at(s, m), sp::at(s, n), sp::at(s, n + 1), sp::at(s, n + 2)) {
            Probe::Cand(k, pos, slot, step, d) => { lemma_good_notok(s.heap, k); },
            _ => {},
        }
    }
}

// ---------------------------------------------------------------------------
// The other instructions, by opcode range (one `reveal(step)` each).

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_prov_r0(p: Program2, s: State2, lo: int)
    requires tok_pre(p, s, lo), cur_op(p, s) <= 13,
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_prov_r1(p: Program2, s: State2, lo: int)
    requires tok_pre(p, s, lo), 14 <= cur_op(p, s) <= 31,
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_prov_r2(p: Program2, s: State2, lo: int)
    requires tok_pre(p, s, lo), 32 <= cur_op(p, s) <= 52,
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_prov_r3(p: Program2, s: State2, lo: int)
    requires tok_pre(p, s, lo), 53 <= cur_op(p, s) <= 61,
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_prov_r4(p: Program2, s: State2, lo: int)
    requires tok_pre(p, s, lo), 62 <= cur_op(p, s) <= 77,
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_prov_r5(p: Program2, s: State2, lo: int)
    requires tok_pre(p, s, lo), 80 <= cur_op(p, s) <= 89,
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_prov_r6(p: Program2, s: State2, lo: int)
    requires tok_pre(p, s, lo),
        cur_op(p, s) == RETURN || cur_op(p, s) == RETURN_NULL || cur_op(p, s) == STORE_FIELD_THIS
        || (IDENTICAL <= cur_op(p, s) <= LOAD_FIELD_THIS) || (HALT <= cur_op(p, s) <= LOOP_ARRAY)
        || (BRANCH_S <= cur_op(p, s) <= BRANCH_BACK_S),
    ensures out_prov(p, s, sp::step(p, s)),
{
    reveal(sp::step);
}

/// What the step needs of the heap: its elements are values.
pub open spec fn heap_pre(p: Program2, c: Cert, s: State2) -> bool {
    &&& heap_ok(p, c, s.heap)
    &&& good(s.heap, sp::null2(p))
    &&& (cur_op(p, s) == INVOKE_AT_PUT && sp::has_slot(s, 2) ==> good(s.heap, sp::at(s, 0)))
}

/// THE STEP'S TOKENS: every outcome of the step function satisfies
/// `out_prov`.
pub proof fn lemma_out_prov(p: Program2, c: Cert, s: State2, lo: int)
    requires tok_pre(p, s, lo), heap_pre(p, c, s),
    ensures out_prov(p, s, sp::step(p, s)),
{
    let op = cur_op(p, s);
    assert(op < OPCODE_COUNT2 && !is_twin(op));
    if op == THROW { lemma_prov_throw(p, s, lo); }
    else if op == NON_LOCAL_RETURN { lemma_prov_non_local_return(p, s, lo); }
    else if op == NON_LOCAL_BRANCH { lemma_prov_non_local_branch(p, s, lo); }
    else if op == UNWIND { lemma_prov_unwind(p, s, lo); }
    else if op == INVOKE_AT { lemma_prov_at(p, c, s, lo); }
    else if op == INVOKE_AT_PUT { lemma_prov_at_put(p, c, s, lo); }
    else if op == HASH_FIND { lemma_prov_hash_find(p, c, s, lo); }
    else if op <= 13 { lemma_prov_r0(p, s, lo); }
    else if op <= 31 { lemma_prov_r1(p, s, lo); }
    else if op <= 52 { lemma_prov_r2(p, s, lo); }
    else if op <= 61 { lemma_prov_r3(p, s, lo); }
    else if op <= 77 { lemma_prov_r4(p, s, lo); }
    else if op <= 89 { lemma_prov_r5(p, s, lo); }
    else { lemma_prov_r6(p, s, lo); }
}

// ---------------------------------------------------------------------------
// A well-formed state has what the step needs.

/// The frame whose slots hold stack slot `x`.
proof fn lemma_frame_of(s: State2, x: int, fi: int) -> (r: int)
    requires 0 <= fi < s.frames.len(), s.frames[0].base <= x < limit(s, fi),
    ensures 0 <= r <= fi, fbase(s, r) <= x < limit(s, r),
    decreases fi,
{
    if s.frames[fi].base <= x { fi } else { lemma_frame_of(s, x, fi - 1) }
}

/// A well-formed state of an accepted program keeps its tokens at home,
/// above its lowest frame base, and its heap, globals and constants hold
/// no token.
pub proof fn lemma_tok_pre(p: Program2, c: Cert, trusted: bool, s: State2)
    requires accepts(p, c, trusted), wf(p, c, s),
    ensures s.frames.len() > 0, tok_pre(p, s, s.frames[0].base as int), heap_pre(p, c, s),
{
    crate::cpu::lemma_instr_facts(p, c, trusted, s);
    reveal(wf);
    reveal(wf_task);
    let lo = s.frames[0].base as int;
    let t = s.frames.len() - 1;
    assert(bases_from(s, lo)) by {
        assert forall|f: int| 0 <= f < s.frames.len() implies lo <= (#[trigger] s.frames[f]).base by {
            lemma_bases_mono(s, 0, f);
        }
        lemma_bases_mono(s, 0, t);
    }
    assert(homes(s.stack, lo)) by {
        assert forall|x: int| lo <= x < s.stack.len() && (#[trigger] s.stack[x]) is Token implies home(s.stack[x]) == x by {
            let fi = lemma_frame_of(s, x, t);
            let j = x - fbase(s, fi);
            assert(frame_ok(p, c, s, fi));
            reveal(frame_ok);
            assert(frame_conf(p, c, s, fi));
            assert(conf(p, c, s, fi, kinds_of(p, c, s, fi), j, kinds_of(p, c, s, fi)[j], s.stack[fbase(s, fi) + j]));
            reveal(conf);
        }
    }
    assert(clean(p, s)) by {
        reveal(heap_ok);
        assert forall|i: int| 0 <= i < s.heap.len() implies clean_obj(#[trigger] s.heap[i]) by {
            assert(obj_ok(p, c, s.heap, s.heap[i]));
        }
        assert forall|g: int| 0 <= g < s.globals.len() implies notok(#[trigger] s.globals[g]) by {
            assert(good(s.heap, s.globals[g]));
        }
        assert forall|i: int| 0 <= i < p.literals.len() implies notok(#[trigger] p.literals[i]) by {
            assert(good(s.heap, p.literals[i]));
        }
        assert forall|i: int| 0 <= i < p.roots.len() implies notok(#[trigger] p.roots[i]) by {
            assert(good(s.heap, p.roots[i]));
        }
    }
    assert(good(s.heap, p.roots[0]));
    if cur_op(p, s) == INVOKE_AT_PUT && sp::has_slot(s, 2) {
        lemma_at_put_good(p, c, trusted, s);
    }
}

/// INVOKE_AT_PUT's value operand is a value.
proof fn lemma_at_put_good(p: Program2, c: Cert, trusted: bool, s: State2)
    requires accepts(p, c, trusted), wf(p, c, s), cur_op(p, s) == INVOKE_AT_PUT,
    ensures good(s.heap, sp::at(s, 0)),
{
    toit_spec::v2::sound_instr::lemma_instr(p, c, trusted, s);
    let m = toit_spec::v2::sound_instr::cur_m(s);
    let off = toit_spec::v2::sound_instr::cur_off(p, s);
    let k = toit_spec::v2::sound_instr::cur_k(p, c, s);
    assert(post(p, c, m, off, k, trusted) == Some(pop_push(k, 3, Some(Kind::Val))));
    assert(is_val(top_kind(k, 0)));
    toit_spec::v2::sound_instr::lemma_at_good(p, c, trusted, s, 0);
}

// ---------------------------------------------------------------------------
// Collections keep the tokens (they rename objects only).

/// `a` and `b` have the same length and the same tokens in the same slots.
pub open spec fn tok_same(a: Seq<Value>, b: Seq<Value>) -> bool {
    &&& a.len() == b.len()
    &&& forall|x: int| 0 <= x < a.len() && ((#[trigger] a[x]) is Token || b[x] is Token) ==> a[x] == b[x]
}

proof fn lemma_collection_tok(p: Program2, s: State2, s2: State2)
    requires collection(p, s, s2),
    ensures tok_same(s.stack, s2.stack),
{
    let (s1, ren, back) = choose|s1: State2, ren: Seq<int>, back: Seq<int>| #[trigger] gc_by(p, s, s1, ren, back, s2);
    assert(s1.stack == s.stack);
    assert forall|x: int| 0 <= x < s.stack.len() && ((#[trigger] s.stack[x]) is Token || s2.stack[x] is Token)
        implies s.stack[x] == s2.stack[x] by {
        assert(s2.stack[x] == ren_val(ren, s.stack[x]));
    }
}

proof fn lemma_chain_tok(p: Program2, tr: Seq<State2>, n: int)
    requires gc_chain(p, tr), 1 <= n <= tr.len(),
    ensures tok_same(tr[0].stack, tr[n - 1].stack),
    decreases n,
{
    if n > 1 {
        lemma_chain_tok(p, tr, n - 1);
        let i = n - 2;
        assert(collection(p, tr[i], tr[i + 1]));
        lemma_collection_tok(p, tr[i], tr[i + 1]);
    }
}

/// Collections keep the tokens, slot by slot.
pub proof fn lemma_gc_tok(p: Program2, s: State2, s2: State2)
    requires gc_steps(p, s, s2),
    ensures tok_same(s.stack, s2.stack),
{
    let tr = choose|tr: Seq<State2>| #[trigger] gc_chain(p, tr) && tr.len() >= 1 && tr[0] == s && tr.last() == s2;
    lemma_chain_tok(p, tr, tr.len() as int);
}

pub proof fn lemma_tok_same_prefix(a: Seq<Value>, b: Seq<Value>, st: Seq<Value>)
    requires tok_same(a, b), tok_prefix(a, st),
    ensures tok_prefix(b, st),
{
    assert forall|x: int| 0 <= x < b.len() && (#[trigger] b[x]) is Token implies x < st.len() && b[x] == st[x] by {
        assert(a[x] == b[x]);
    }
}

pub proof fn lemma_cnt_same(a: Seq<Value>, b: Seq<Value>, n: int)
    requires tok_same(a, b),
    ensures cnt(a, n) == cnt(b, n),
    decreases n,
{
    if n > 0 {
        lemma_cnt_same(a, b, n - 1);
        let x = n - 1;
        if x < a.len() && (own_at(a, x) || own_at(b, x)) {
            assert(a[x] == b[x]);
        }
    }
}

/// Collections keep the count of own tokens at home.
pub proof fn lemma_gc_tb(p: Program2, s: State2, s2: State2)
    requires gc_steps(p, s, s2),
    ensures tb(s2) == tb(s),
{
    lemma_gc_tok(p, s, s2);
    lemma_cnt_same(s.stack, s2.stack, s.stack.len() as int);
}

// ---------------------------------------------------------------------------
// The completions: raises, primitive calls, resource throws.

/// Where a transition from `s` to `s2` leaves the own tokens at home:
/// popping, none but `s`'s and the one in slot `len - 3`; keeping the
/// frames, none but `s`'s.
pub open spec fn trans_prov(s: State2, s2: State2) -> bool {
    &&& s2.frames.len() < s.frames.len() ==> prov(s.stack, s2.stack, s2.stack.len() - 3)
    &&& s2.frames == s.frames ==> prov(s.stack, s2.stack, -1)
}

/// A completed raise from a state whose tokens are `st`'s: an unwinding of
/// an exception, whose finally codes get no own token.
pub proof fn lemma_raised_prov(p: Program2, st: Seq<Value>, s1: State2, v: Value, o: Outcome2)
    requires tok_prefix(s1.stack, st), croots(p), raised(p, s1, v, o),
    ensures
        o is Next ==> prov(st, o->Next_0.stack, -1),
        !(o is Halt && o->Halt_1 is Yield),
{
    broadcast use crate::cpu::lemma_unwind_moves;
    if raised_gc(p, s1, v, o) {
        reveal(raised_gc);
        let s3 = choose|s3: State2| #[trigger] gc_steps(p, s1, s3) && toit_spec::v2::gc::kept(s1.heap, v)
            && raised_now(p, s3, v, o);
        lemma_gc_tok(p, s1, s3);
        lemma_tok_same_prefix(s1.stack, s3.stack, st);
        lemma_raised_now_prov(p, st, s3, v, o);
    } else {
        lemma_raised_now_prov(p, st, s1, v, o);
    }
}

proof fn lemma_raised_now_prov(p: Program2, st: Seq<Value>, s1: State2, v: Value, o: Outcome2)
    requires tok_prefix(s1.stack, st), croots(p), raised_now(p, s1, v, o),
    ensures
        o is Next ==> prov(st, o->Next_0.stack, -1),
        !(o is Halt && o->Halt_1 is Yield),
{
    broadcast use crate::cpu::lemma_unwind_moves;
    if exists|h2: Seq<HeapObj>, trace: Value| toit_spec::v2::prim::heap_extended(p, s1.heap, h2) && good(h2, trace)
        && o == #[trigger] sp::throw_exception(p, with_heap2(s1, h2), v, trace) {
        let (h2, trace) = choose|h2: Seq<HeapObj>, trace: Value| toit_spec::v2::prim::heap_extended(p, s1.heap, h2)
            && good(h2, trace) && o == #[trigger] sp::throw_exception(p, with_heap2(s1, h2), v, trace);
        let s3 = with_heap2(s1, h2);
        let e = sp::exception_obj2(p, v, trace);
        let s4 = sp::alloc2(s3, e);
        assert(s4.stack == s1.stack);
        lemma_unwind_prov(p, st, s4, Unwind::Throw(sp::new_ref2(s3)));
    } else {
        let h2 = choose|h2: Seq<HeapObj>| toit_spec::v2::prim::heap_extended(p, s1.heap, h2)
            && o == #[trigger] sp::unwind(p, with_heap2(s1, h2), Unwind::Throw(out_of_memory(p)));
        lemma_unwind_prov(p, st, with_heap2(s1, h2), Unwind::Throw(out_of_memory(p)));
    }
}

proof fn lemma_prov_weaken(st: Seq<Value>, st2: Seq<Value>, e: int)
    requires prov(st, st2, -1),
    ensures prov(st, st2, e),
{
    assert forall|x: int| 0 <= x < st2.len() && x != e && #[trigger] own_at(st2, x) implies
        x < st.len() && st[x] == st2[x] by {
        assert(x != -1);
    }
}

/// A completion of a PRIMITIVE step other than the task transfer: a
/// failure continues after the instruction, a return pops the frame, a
/// raise unwinds an exception; no own token appears.
proof fn lemma_completion_prov(p: Program2, s: State2, module: u8, index: u16, o1: Outcome2, o: Outcome2,
    s2: State2)
    requires
        croots(p),
        sp::step(p, s) == Outcome2::Primitive(s, module, index),
        !crate::cpu::transfer(p, s),
        completion(p, s, module, index, o1),
        completes(p, o1, o),
        continues(o, s2),
    ensures prov(s.stack, s2.stack, -1),
{
    broadcast use crate::cpu::lemma_unwind_moves;
    match o1 {
        Outcome2::Raise(s1, v) => {
            if o1 == prim_missing(p, s) {
            } else if machine_completed(module, index) && o1 == task_step(p, s, index) {
                assert(index as int == toit_spec::v2::verifier::PRIM_TASK_NEW);
            } else {
                let (h2, r) = choose|h2: Seq<HeapObj>, r: PrimRet|
                    #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r);
            }
            assert(tok_prefix(s1.stack, s.stack));
            lemma_raised_prov(p, s.stack, s1, v, o);
        },
        _ => {
            assert(o == o1);
            if o1 == prim_missing(p, s) || o1 == prim_denied(p, s) {
            } else if exists|h2: Seq<HeapObj>, r: PrimRet|
                #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r) {
                let (h2, r) = choose|h2: Seq<HeapObj>, r: PrimRet|
                    #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r);
                toit_spec::v2::prim::lemma_prim_spec_default(p, module, index, toit_spec::v2::prim::prim_args(p, s),
                    s.heap, h2, r);
                match r {
                    PrimRet::Success(v) => {
                        lemma_return_prov(p, s.stack, with_heap2(s, h2), v);
                    },
                    _ => {},
                }
            } else {
                assert(machine_completed(module, index) && o1 == task_step(p, s, index));
                assert(index as int == toit_spec::v2::verifier::PRIM_TASK_NEW);
                broadcast use lemma_return_notok;
            }
        },
    }
}

/// A completion of PRIMITIVE gives no own token.
proof fn lemma_fallback_prov(p: Program2, s: State2, lo: int, op: u8)
    requires tok_pre(p, s, lo), INVOKE_ADD <= op <= INVOKE_MUL,
    ensures out_prov(p, s, sp::operator_fallback(p, s, op)),
{
}

/// A resource throw: from `s` (or, at a TRY, from the try block's frame,
/// whose stack only has the block reference above `s`'s), an unwinding or
/// a raise of an exception (no own token appears), or the call of the
/// operator's method.
proof fn lemma_resource_prov(p: Program2, s: State2, lo: int, o1: Outcome2, o: Outcome2, s2: State2)
    requires tok_pre(p, s, lo), resource_throw(p, s, o1), completes(p, o1, o), continues(o, s2),
    ensures trans_prov(s, s2),
{
    broadcast use crate::cpu::lemma_unwind_moves;
    let s0 = resource_state(p, s);
    assert(tok_prefix(s0.stack, s.stack));
    let op = toit_spec::v2::bytecodes::base_op(p.bytecodes[s.bci as int]);
    if allocates_double(p, s, op) && o1 == sp::operator_fallback(p, s, op) {
        lemma_fallback_prov(p, s, lo, op);
        match o1 {
            Outcome2::Raise(s1, v) => {
                lemma_raised_prov(p, s.stack, s1, v, o);
                lemma_prov_weaken(s.stack, s2.stack, s2.stack.len() - 3);
            },
            _ => {},
        }
    } else {
        match o1 {
            Outcome2::Raise(s1, v) => {
                lemma_raised_prov(p, s.stack, s1, v, o);
            },
            _ => {
                lemma_unwind_prov(p, s.stack, s0, Unwind::Throw(out_of_memory(p)));
            },
        }
        lemma_prov_weaken(s.stack, s2.stack, s2.stack.len() - 3);
    }
}

/// THE BACKWARD UNWIND CONSUMES ITS TOKEN. A transition of an UNWIND that
/// keeps the frames and does not move forward resumes a pending branch to
/// its own frame: it consumes that own token (at home, in slot `len - 3`)
/// and cuts the stack below it, so the count of own tokens at home drops.
pub proof fn lemma_unwind_back(p: Program2, c: Cert, trusted: bool, s: State2, o: Outcome2, s2: State2)
    requires accepts(p, c, trusted), wf(p, c, s), cur_op(p, s) == UNWIND, outcome(p, s, o), continues(o, s2),
        s2.frames == s.frames, s2.bci <= s.bci,
    ensures tb(s2) + 1 <= tb(s),
{
    broadcast use crate::cpu::lemma_unwind_moves;
    crate::cpu::lemma_instr_facts(p, c, trusted, s);
    lemma_step_unwind_is(p, s);
    assert(!(exists|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o)));
    assert(o == sp::step(p, s));
    let s1 = sp::drop(s, 4);
    let n = s.stack.len();
    match sp::token_at(s) {
        Some(Pending::Branch(f, bci, h)) => {
            let u = Unwind::Branch(f, bci, h);
            assert(sp::unwind(p, s1, u) == o);
            assert(f as int == sp::top_index(s1));
            assert(s2.stack == s1.stack.subrange(0, h as int));
            assert(s2.stack =~= s.stack.subrange(0, h as int));
            assert(own_at(s.stack, n - 3));
            lemma_tb_cut(s.stack, h as int, n - 3);
        },
        _ => {},
    }
}

#[verifier::spinoff_prover]
#[verifier::rlimit(100)]
proof fn lemma_step_unwind_is(p: Program2, s: State2)
    requires instr_facts(p, s), cur_op(p, s) == UNWIND,
    ensures sp::step(p, s) == sp::op_unwind(p, s),
{
    reveal(sp::step);
}

/// THE TRANSITION'S TOKENS. Every transition from a well-formed state of an
/// accepted program but the task transfer leaves no own token at home but
/// the state's own, and, when it pops frames, the one `enter_finally`
/// makes in slot `len - 3`.
pub proof fn lemma_outcome_prov(p: Program2, c: Cert, trusted: bool, s: State2, o: Outcome2, s2: State2)
    requires accepts(p, c, trusted), wf(p, c, s), outcome(p, s, o), continues(o, s2), !crate::cpu::transfer(p, s),
    ensures trans_prov(s, s2),
{
    lemma_tok_pre(p, c, trusted, s);
    let lo = s.frames[0].base as int;
    lemma_out_prov(p, c, s, lo);
    crate::cpu::lemma_step_moves(p, s);
    if completes(p, sp::step(p, s), o) {
        match sp::step(p, s) {
            Outcome2::Raise(s1, v) => {
                lemma_raised_prov(p, s.stack, s1, v, o);
                lemma_prov_weaken(s.stack, s2.stack, s2.stack.len() - 3);
            },
            _ => {},
        }
    } else if exists|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o) {
        let o1 = choose|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o);
        lemma_resource_prov(p, s, lo, o1, o, s2);
    } else {
        match sp::step(p, s) {
            Outcome2::Primitive(s1, module, index) => {
                let o1 = choose|o1: Outcome2| #[trigger] completion(p, s1, module, index, o1) && completes(p, o1, o);
                lemma_completion_prov(p, s, module, index, o1, o, s2);
                lemma_prov_weaken(s.stack, s2.stack, s2.stack.len() - 3);
            },
            _ => {},
        }
    }
}

} // verus!
