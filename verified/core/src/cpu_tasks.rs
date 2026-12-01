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

//! The work of all tasks (docs/sandbox-guarantee.md, clause 8): the task
//! transfer is not an exception of the CPU bound.
//!
//! `cpu.rs` bounds the instructions between checked points by `psi`, but
//! `core.task_transfer` switches to another task, whose `psi` is unrelated
//! to the running one's. Here the measure counts every task:
//!
//! * a task's measure `chi` is its `psi` plus `fw = 2 * (4C + 3) + 1` for
//!   every frame (above the bottom one) of a method of arity 1, the frames
//!   that may still create a task (`core.task_new` has arity 1 and its
//!   success returns from its frame; the verifier gives the PRIMITIVE the
//!   method's arity, `verifier::post`);
//! * a stack object of the heap (`Body::Stack2`, a suspended task) weighs
//!   `chi` of its saved state if it has frames, `fw` if not (a task that
//!   never ran: resuming it gives two frames whose `psi` is at most
//!   `2 * (4C + 3)`, and neither may create a task: the bottom frame does
//!   not count, the other is the transferring method, of arity 2);
//! * `gpsi(s)`: `chi` of the running task plus the weights of all stack
//!   objects but the running task's own (its field 0, `rid`), whose
//!   contents are stale while it runs.
//!
//! A transfer saves the running task (its stack object then weighs exactly
//! `chi(s)`) and resumes a task strictly below the weight of its stack
//! object (`cpu::theorem_transfer_step`'s resume bound). `core.task_new`
//! adds a stack object of weight `fw` and returns from a frame of arity 1,
//! which pays `fw`. Every other transition keeps the stack objects
//! (`hkeep`: the program cannot write them, a primitive does not touch
//! them, `prim_heap_ok`), and a collection only renames them and drops
//! garbage (`lemma_gc_hs`, a sum over the collector's bijection).
//!
//! * `theorem_cpu_step_tasks`: every transition of a well-formed state of
//!   an accepted program is a checked point or strictly decreases `gpsi`,
//!   the task transfer and task creation included; collections do not
//!   increase it (`theorem_gc_tasks`).
//! * `theorem_cpu_quiet_tasks`: along steps of the run relation without a
//!   checked point (transfers allowed) at most `gpsi(tr[0])` steps execute
//!   an instruction, and `gpsi(s) <= tasks_bound(s)` (`lemma_gpsi_bound`).
//!
//! Proof only: no executable code, no assumption. Not an input of the
//! verification epoch (like cpu.rs).

use vstd::prelude::*;
use crate::cpu::*;
use toit_spec::types::{Value, Frame, HeapObj, Body};
use toit_spec::v2::types::{State2, Program2, Outcome2, Halt2};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::spec as sp;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::sound::{wf, cur_op, task_class, task_fields_kept, prim_heap_ok};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::gc::{collection, gc_by, gc_chain, gc_steps, weak_change, ren_obj, ren_val, ren_vals, live,
    obj_vals, refs_live};

verus! {

// ---------------------------------------------------------------------------
// Sums.

/// `g(0) + ... + g(n - 1)`.
pub open spec fn isum(g: spec_fn(int) -> int, n: int) -> int
    decreases n,
{
    if n <= 0 { 0 } else { isum(g, n - 1) + g(n - 1) }
}

/// `g(b[0]) + ... + g(b[len - 1])`.
pub open spec fn ssum(g: spec_fn(int) -> int, b: Seq<int>) -> int
    decreases b.len(),
{
    if b.len() == 0 { 0 } else { ssum(g, b.drop_last()) + g(b.last()) }
}

/// `b` has no repeated element.
pub open spec fn inj(b: Seq<int>) -> bool {
    forall|i: int, j: int| 0 <= i < b.len() && 0 <= j < b.len() && #[trigger] b[i] == #[trigger] b[j] ==> i == j
}

proof fn lemma_ssum_remove(g: spec_fn(int) -> int, b: Seq<int>, k: int)
    requires 0 <= k < b.len(),
    ensures ssum(g, b) == ssum(g, b.remove(k)) + g(b[k]),
    decreases b.len(),
{
    if k == b.len() - 1 {
        assert(b.remove(k) =~= b.drop_last());
    } else {
        let b1 = b.drop_last();
        lemma_ssum_remove(g, b1, k);
        let r = b.remove(k);
        assert(r.drop_last() =~= b1.remove(k));
        assert(r.last() == b.last());
        assert(b1[k] == b[k]);
    }
}

/// A sum over distinct indices below `n` of a non-negative function is at
/// most the sum over all indices below `n`.
pub proof fn lemma_ssum_le(g: spec_fn(int) -> int, b: Seq<int>, n: int)
    requires
        inj(b),
        forall|k: int| 0 <= k < b.len() ==> 0 <= #[trigger] b[k] < n,
        forall|i: int| 0 <= i < n ==> #[trigger] g(i) >= 0,
    ensures ssum(g, b) <= isum(g, n),
    decreases n,
{
    if n <= 0 {
        if b.len() > 0 { assert(0 <= b[0] < n); }
    } else if exists|k: int| 0 <= k < b.len() && b[k] == n - 1 {
        let k = choose|k: int| 0 <= k < b.len() && b[k] == n - 1;
        lemma_ssum_remove(g, b, k);
        let r = b.remove(k);
        assert forall|j: int| 0 <= j < r.len() implies 0 <= #[trigger] r[j] < n - 1 by {
            let jj = if j < k { j } else { j + 1 };
            assert(r[j] == b[jj]);
            if b[jj] == n - 1 { assert(b[jj] == b[k]); }
        }
        assert(inj(r)) by {
            assert forall|i: int, j: int| 0 <= i < r.len() && 0 <= j < r.len() && #[trigger] r[i] == #[trigger] r[j]
                implies i == j by {
                let ii = if i < k { i } else { i + 1 };
                let jj = if j < k { j } else { j + 1 };
                assert(r[i] == b[ii] && r[j] == b[jj]);
                assert(b[ii] == b[jj]);
            }
        }
        lemma_ssum_le(g, r, n - 1);
    } else {
        assert forall|k: int| 0 <= k < b.len() implies 0 <= #[trigger] b[k] < n - 1 by {
            assert(b[k] != n - 1);
        }
        lemma_ssum_le(g, b, n - 1);
    }
}

// ---------------------------------------------------------------------------
// The measure.

/// The weight of a task that never ran, and of a frame that may create a
/// task: more than the measure of a resumed new task (`2 * (4C + 3)`).
pub open spec fn fw(p: Program2) -> int {
    2 * (4 * code_len(p) + 3) + 1
}

/// The frames among the first `n` of `fr`, the bottom one excluded, whose
/// method has arity 1 (the frames in which `core.task_new` may succeed).
pub open spec fn nfr(p: Program2, fr: Seq<Frame>, n: int) -> int
    decreases n,
{
    if n <= 1 { 0 } else { nfr(p, fr, n - 1) + if sp::arity(p, fr[n - 1].method as int) == 1 { 1int } else { 0int } }
}

/// A task's measure: `psi` and the frames that may create a task.
pub open spec fn chi(p: Program2, s: State2) -> int {
    psi(p, s) + fw(p) * nfr(p, s.frames, s.frames.len() as int)
}

/// The weight of a heap object: a suspended task (`Stack2`) weighs `chi` of
/// its saved state, or `fw` if it never ran; other objects nothing.
pub open spec fn sw(p: Program2, o: HeapObj) -> int {
    match o.body {
        Body::Stack2(w, fr, b) => if fr.len() > 0 { chi(p, saved_state(w, fr, b)) } else { fw(p) },
        _ => 0,
    }
}

/// The id of the running task's stack object (field 0 of the task), -1 if
/// there is none.
pub open spec fn rid(s: State2) -> int {
    if (s.task as int) < s.heap.len() {
        match s.heap[s.task as int].body {
            Body::Instance(f) => if f.len() >= 2 {
                match f[0] {
                    Value::Obj(id) => id as int,
                    _ => -1,
                }
            } else { -1 },
            _ => -1,
        }
    } else {
        -1
    }
}

/// Object `i` of `h` in the sum without object `ex`.
pub open spec fn hterm(p: Program2, h: Seq<HeapObj>, ex: int, i: int) -> int {
    if i == ex { 0 } else { sw(p, h[i]) }
}

/// The weights of the first `n` objects of `h`, object `ex` excluded.
pub open spec fn hsum(p: Program2, h: Seq<HeapObj>, n: int, ex: int) -> int
    decreases n,
{
    if n <= 0 { 0 } else { hsum(p, h, n - 1, ex) + hterm(p, h, ex, n - 1) }
}

/// The suspended tasks' weights: all stack objects but the running task's.
pub open spec fn hs(p: Program2, s: State2) -> int {
    hsum(p, s.heap, s.heap.len() as int, rid(s))
}

/// THE MEASURE OF ALL TASKS: the running task's `chi` and the weights of
/// the suspended tasks.
pub open spec fn gpsi(p: Program2, s: State2) -> int {
    chi(p, s) + hs(p, s)
}

/// The running task is a task instance with its two machine-owned fields
/// (and the heap is far from the word size).
pub open spec fn rtask(p: Program2, s: State2) -> bool {
    &&& s.heap.len() < 0x8000_0000
    &&& (s.task as int) < s.heap.len()
    &&& s.heap[s.task as int].class_id as int == task_class(p)
    &&& s.heap[s.task as int].body is Instance
    &&& s.heap[s.task as int].body->Instance_0.len() >= 2
}

// ---------------------------------------------------------------------------
// Facts about the measure.

pub proof fn lemma_nfr_range(p: Program2, fr: Seq<Frame>, n: int)
    ensures 0 <= nfr(p, fr, n), nfr(p, fr, n) <= if n > 1 { n - 1 } else { 0 },
    decreases n,
{
    if n > 1 { lemma_nfr_range(p, fr, n - 1); }
}

/// The same first `n` frames, the same count.
pub proof fn lemma_nfr_same(p: Program2, fr: Seq<Frame>, fr2: Seq<Frame>, n: int)
    requires n <= fr.len(), n <= fr2.len(), forall|i: int| 0 <= i < n ==> #[trigger] fr2[i] == fr[i],
    ensures nfr(p, fr2, n) == nfr(p, fr, n),
    decreases n,
{
    if n > 1 { lemma_nfr_same(p, fr, fr2, n - 1); }
}

pub proof fn lemma_nfr_mono(p: Program2, fr: Seq<Frame>, a: int, b: int)
    requires a <= b,
    ensures nfr(p, fr, a) <= nfr(p, fr, b),
    decreases b - a,
{
    if a < b {
        lemma_nfr_mono(p, fr, a, b - 1);
        if b - 1 <= 1 {
            lemma_nfr_range(p, fr, a);
            lemma_nfr_range(p, fr, b);
        }
    }
}

/// The frames of `s2` are a prefix of those of `s`.
pub open spec fn fprefix(s: State2, s2: State2) -> bool {
    &&& s2.frames.len() <= s.frames.len()
    &&& same_upto(s2.frames, s.frames, s2.frames.len() as int)
}

/// A prefix of the frames counts no more; without the top frame of a
/// method of arity 1 (not the bottom frame) one less.
pub proof fn lemma_nfr_prefix(p: Program2, s: State2, s2: State2)
    requires fprefix(s, s2),
    ensures
        nfr(p, s2.frames, s2.frames.len() as int) <= nfr(p, s.frames, s.frames.len() as int),
        s2.frames.len() < s.frames.len() && s.frames.len() >= 2
            && sp::arity(p, s.frames[s.frames.len() - 1].method as int) == 1 ==>
            nfr(p, s2.frames, s2.frames.len() as int) + 1 <= nfr(p, s.frames, s.frames.len() as int),
{
    let n = s.frames.len() as int;
    let m = s2.frames.len() as int;
    lemma_nfr_same(p, s.frames, s2.frames, m);
    if m < n {
        lemma_nfr_mono(p, s.frames, m, n - 1);
    } else {
        lemma_nfr_mono(p, s.frames, m, n);
    }
}

/// `psi` and `chi` depend on the stack's tokens, the frames and the bci.
pub proof fn lemma_chi_same(p: Program2, s: State2, s2: State2)
    requires
        s2.frames == s.frames, s2.bci == s.bci,
        crate::cpu_tokens::tok_same(s.stack, s2.stack),
    ensures psi(p, s2) == psi(p, s), chi(p, s2) == chi(p, s),
{
    lemma_w_eq(p, s, s2, s.frames.len() as int, weight3(p));
    crate::cpu_tokens::lemma_cnt_same(s.stack, s2.stack, s.stack.len() as int);
}

pub proof fn lemma_chi_nonneg(p: Program2, s: State2)
    ensures 0 <= psi(p, s), 0 <= chi(p, s),
{
    lemma_psi_bound(p, s);
    lemma_nfr_range(p, s.frames, s.frames.len() as int);
    let k = nfr(p, s.frames, s.frames.len() as int);
    assert(0 <= fw(p) * k) by (nonlinear_arith) requires fw(p) >= 0, k >= 0;
}

pub proof fn lemma_sw_nonneg(p: Program2, o: HeapObj)
    ensures sw(p, o) >= 0,
{
    match o.body {
        Body::Stack2(w, fr, b) => { lemma_chi_nonneg(p, saved_state(w, fr, b)); },
        _ => {},
    }
}

pub proof fn lemma_hsum_nonneg(p: Program2, h: Seq<HeapObj>, n: int, ex: int)
    requires n <= h.len(),
    ensures hsum(p, h, n, ex) >= 0,
    decreases n,
{
    if n > 0 {
        lemma_hsum_nonneg(p, h, n - 1, ex);
        lemma_sw_nonneg(p, h[n - 1]);
    }
}

/// Sums with the same terms are equal.
pub proof fn lemma_hsum_ext(p: Program2, h: Seq<HeapObj>, ex: int, h2: Seq<HeapObj>, ex2: int, n: int)
    requires forall|i: int| 0 <= i < n ==> #[trigger] hterm(p, h2, ex2, i) == hterm(p, h, ex, i),
    ensures hsum(p, h2, n, ex2) == hsum(p, h, n, ex),
    decreases n,
{
    if n > 0 {
        lemma_hsum_ext(p, h, ex, h2, ex2, n - 1);
        assert(hterm(p, h2, ex2, n - 1) == hterm(p, h, ex, n - 1));
    }
}

/// Terms that are zero add nothing.
pub proof fn lemma_hsum_tail(p: Program2, h: Seq<HeapObj>, ex: int, a: int, n: int)
    requires 0 <= a <= n, forall|i: int| a <= i < n ==> #[trigger] hterm(p, h, ex, i) == 0,
    ensures hsum(p, h, n, ex) == hsum(p, h, a, ex),
    decreases n,
{
    if n > a {
        lemma_hsum_tail(p, h, ex, a, n - 1);
        assert(hterm(p, h, ex, n - 1) == 0);
    }
}

/// The sum without object `a` and object `a`'s weight make the whole sum.
pub proof fn lemma_hsum_out(p: Program2, h: Seq<HeapObj>, n: int, a: int)
    requires 0 <= a < n,
    ensures hsum(p, h, n, -1) == hsum(p, h, n, a) + sw(p, h[a]),
    decreases n,
{
    if n - 1 > a {
        lemma_hsum_out(p, h, n - 1, a);
    } else {
        lemma_hsum_ext(p, h, -1, h, a, n - 1);
    }
}

proof fn lemma_hsum_isum(p: Program2, h: Seq<HeapObj>, ex: int, n: int)
    ensures hsum(p, h, n, ex) == isum(|i: int| hterm(p, h, ex, i), n),
    decreases n,
{
    if n > 0 { lemma_hsum_isum(p, h, ex, n - 1); }
}

// ---------------------------------------------------------------------------
// Collections: they keep the stack objects (renamed) and drop garbage.

/// Renaming an object's references keeps its weight.
pub proof fn lemma_sw_ren(p: Program2, ren: Seq<int>, o: HeapObj)
    ensures sw(p, ren_obj(ren, o)) == sw(p, o),
{
    match o.body {
        Body::Stack2(w, fr, b) => {
            if fr.len() > 0 {
                let w2 = ren_vals(ren, w);
                assert(crate::cpu_tokens::tok_same(w, w2)) by {
                    assert forall|x: int| 0 <= x < w.len() && ((#[trigger] w[x]) is Token || w2[x] is Token)
                        implies w[x] == w2[x] by {
                        assert(w2[x] == ren_val(ren, w[x]));
                    }
                }
                lemma_chi_same(p, saved_state(w, fr, b), saved_state(w2, fr, b));
            }
        },
        _ => {},
    }
}

/// The renamed heap's sum is a sum over the collector's live ids.
proof fn lemma_hs_renamed(p: Program2, h1: Seq<HeapObj>, ren: Seq<int>, back: Seq<int>, r1: int, r2: int, k: int)
    requires
        0 <= k <= back.len(),
        forall|j: int| 0 <= j < back.len() ==> live(ren, #[trigger] back[j]) && ren[back[j]] == j,
        forall|i: int| #[trigger] live(ren, i) ==> ren[i] < back.len() && back[ren[i]] == i,
        ren.len() == h1.len(),
        r1 >= 0 ==> live(ren, r1) && r2 == ren[r1],
        r1 < 0 ==> r2 == -1,
    ensures
        hsum(p, Seq::new(back.len(), |j: int| ren_obj(ren, h1[back[j]])), k, r2)
            == ssum(|i: int| hterm(p, h1, r1, i), back.subrange(0, k)),
    decreases k,
{
    let h2 = Seq::new(back.len(), |j: int| ren_obj(ren, h1[back[j]]));
    let g = |i: int| hterm(p, h1, r1, i);
    if k > 0 {
        lemma_hs_renamed(p, h1, ren, back, r1, r2, k - 1);
        let b = back.subrange(0, k);
        assert(b.drop_last() =~= back.subrange(0, k - 1));
        assert(b.last() == back[k - 1]);
        let j = k - 1;
        lemma_sw_ren(p, ren, h1[back[j]]);
        assert(live(ren, back[j]) && ren[back[j]] == j);
        if r1 >= 0 {
            assert((j == r2) == (back[j] == r1));
        }
        assert(hterm(p, h2, r2, j) == g(back[j]));
    }
}

/// One collection does not increase the suspended tasks' weights and keeps
/// the running task.
pub proof fn lemma_collection_hs(p: Program2, s: State2, s2: State2)
    requires collection(p, s, s2), rtask(p, s),
    ensures hs(p, s2) <= hs(p, s), rtask(p, s2),
{
    let (s1, ren, back) = choose|s1: State2, ren: Seq<int>, back: Seq<int>| #[trigger] gc_by(p, s, s1, ren, back, s2);
    let h = s.heap;
    let h1 = s1.heap;
    let n = h.len() as int;
    let t = s.task as int;
    // Weak processing changes maps and arrays only.
    assert(s1.task == s.task && h1.len() == n);
    assert(weak_change(p, h, t, h1[t]));
    assert(h1[t] == h[t]);
    assert(rid(s1) == rid(s));
    let r1 = rid(s);
    assert forall|i: int| 0 <= i < n implies #[trigger] hterm(p, h1, r1, i) == hterm(p, h, r1, i) by {
        assert(weak_change(p, h, i, h1[i]));
    }
    lemma_hsum_ext(p, h, r1, h1, r1, n);
    // Compaction: a sum over the live ids.
    assert(toit_spec::v2::gc::ren_ok(p, s1, ren, back));
    assert(live(ren, t));
    let k = ren[t];
    assert(0 <= k < back.len() && back[k] == t);
    let h2 = s2.heap;
    assert(h2 =~= Seq::new(back.len(), |j: int| ren_obj(ren, h1[back[j]])));
    assert(s2.task == k as usize);
    assert(h2[k] == ren_obj(ren, h1[t]));
    let f = h1[t].body->Instance_0;
    assert(h2[k].body == Body::Instance(ren_vals(ren, f)));
    assert(ren_vals(ren, f)[0] == ren_val(ren, f[0]));
    let r2 = rid(s2);
    match f[0] {
        Value::Obj(id) => {
            assert(refs_live(ren, h1, t));
            assert(obj_vals(h1[t]) == f);
            assert(toit_spec::v2::gc::val_live(ren, obj_vals(h1[t])[0]));
            assert(live(ren, id as int));
            assert(ren[id as int] < back.len());
            assert(r1 == id as int);
            assert(r2 == ren[r1]);
        },
        _ => {},
    }
    assert(rtask(p, s2));
    lemma_hs_renamed(p, h1, ren, back, r1, r2, back.len() as int);
    assert(back.subrange(0, back.len() as int) =~= back);
    let g = |i: int| hterm(p, h1, r1, i);
    assert(inj(back)) by {
        assert forall|i: int, j: int| 0 <= i < back.len() && 0 <= j < back.len() && #[trigger] back[i] == #[trigger] back[j]
            implies i == j by {
            assert(ren[back[i]] == i && ren[back[j]] == j);
        }
    }
    assert forall|j: int| 0 <= j < back.len() implies 0 <= #[trigger] back[j] < n by {
        assert(live(ren, back[j]));
    }
    assert forall|i: int| 0 <= i < n implies #[trigger] g(i) >= 0 by {
        lemma_sw_nonneg(p, h1[i]);
    }
    lemma_ssum_le(g, back, n);
    lemma_hsum_isum(p, h1, r1, n);
}

proof fn lemma_chain_hs(p: Program2, tr: Seq<State2>, n: int)
    requires gc_chain(p, tr), 1 <= n <= tr.len(), rtask(p, tr[0]),
    ensures hs(p, tr[n - 1]) <= hs(p, tr[0]), rtask(p, tr[n - 1]),
    decreases n,
{
    if n > 1 {
        lemma_chain_hs(p, tr, n - 1);
        let i = n - 2;
        assert(collection(p, tr[i], tr[i + 1]));
        lemma_collection_hs(p, tr[i], tr[i + 1]);
    }
}

/// Collections do not increase the suspended tasks' weights.
pub proof fn lemma_gc_hs(p: Program2, s: State2, s2: State2)
    requires gc_steps(p, s, s2), rtask(p, s),
    ensures hs(p, s2) <= hs(p, s), rtask(p, s2),
{
    let tr = choose|tr: Seq<State2>| #[trigger] gc_chain(p, tr) && tr.len() >= 1 && tr[0] == s && tr.last() == s2;
    lemma_chain_hs(p, tr, tr.len() as int);
}

// ---------------------------------------------------------------------------
// The steps: no stack object changes, none is created, the running task
// keeps its stack (the program cannot write a task's machine-owned fields,
// `spec::field_writable`; stack objects are not instances or arrays).

/// Object `o2` (after a step) keeps `o`'s suspended task, and is none if
/// `o` was none.
pub open spec fn skept(o: HeapObj, o2: HeapObj) -> bool {
    &&& o.body is Stack2 ==> o2.body == o.body
    &&& !(o.body is Stack2) ==> !(o2.body is Stack2)
}

/// The running task's object keeps its class and machine-owned fields.
pub open spec fn tkept(h: Seq<HeapObj>, h2: Seq<HeapObj>, t: usize) -> bool {
    (t as int) < h.len() ==> (t as int) < h2.len() && h2[t as int].class_id == h[t as int].class_id
        && task_fields_kept(h[t as int], h2[t as int])
}

/// The heap facts of a step from `s` to `s2`.
pub open spec fn hkeep(s: State2, s2: State2) -> bool {
    &&& s2.task == s.task
    &&& s.heap.len() <= s2.heap.len()
    &&& s2.heap.len() < 0x8000_0000
    &&& forall|i: int| 0 <= i < s.heap.len() ==> skept(s.heap[i], #[trigger] s2.heap[i])
    &&& forall|i: int| s.heap.len() <= i < s2.heap.len() ==> !((#[trigger] s2.heap[i]).body is Stack2)
    &&& tkept(s.heap, s2.heap, s.task)
}

/// A step that keeps the heap facts keeps the suspended tasks' weights.
pub proof fn lemma_hkeep_hs(p: Program2, s: State2, s2: State2)
    requires hkeep(s, s2), rtask(p, s),
    ensures hs(p, s2) == hs(p, s), rtask(p, s2),
{
    let h = s.heap;
    let h2 = s2.heap;
    let t = s.task as int;
    assert(task_fields_kept(h[t], h2[t]));
    match (h[t].body, h2[t].body) {
        (Body::Instance(f), Body::Instance(f2)) => { assert(f2[0] == f[0]); },
        _ => {},
    }
    assert(rid(s2) == rid(s));
    let r = rid(s);
    let n = h.len() as int;
    assert forall|i: int| n <= i < h2.len() implies #[trigger] hterm(p, h2, r, i) == 0 by {
        assert(!(h2[i].body is Stack2));
    }
    lemma_hsum_tail(p, h2, r, n, h2.len() as int);
    assert forall|i: int| 0 <= i < n implies #[trigger] hterm(p, h2, r, i) == hterm(p, h, r, i) by {
        assert(skept(h[i], h2[i]));
    }
    lemma_hsum_ext(p, h, r, h2, r, n);
}

/// The heap facts of an outcome of the step function.
pub open spec fn out_heap(p: Program2, s: State2, o: Outcome2) -> bool {
    match o {
        Outcome2::Next(s2) => hkeep(s, s2),
        Outcome2::Halt(s2, h) => h is Yield ==> hkeep(s, s2),
        Outcome2::Raise(s2, _) => hkeep(s, s2),
        Outcome2::Primitive(s2, _, _) => s2 == s && cur_op(p, s) == toit_spec::v2::bytecodes::PRIMITIVE,
        Outcome2::Stuck(_) => true,
    }
}

/// What the step needs: the running task, and room for an allocation.
pub open spec fn heap_pre(p: Program2, s: State2) -> bool {
    &&& crate::cpu::instr_facts(p, s)
    &&& rtask(p, s)
    &&& s.heap.len() < 0x4000_0000
}

/// An unwinding keeps the heap and the running task.
pub broadcast proof fn lemma_unwind_heap(p: Program2, s: State2, u: toit_spec::types::Unwind)
    ensures
        #[trigger] sp::unwind(p, s, u) is Next ==> (sp::unwind(p, s, u)->Next_0).heap == s.heap
            && (sp::unwind(p, s, u)->Next_0).task == s.task,
    decreases s.frames.len(),
{
    if s.frames.len() > 0 && !(sp::top(s).base as int > s.stack.len()) && sp::unw_target(u) != sp::top_index(s)
        && !sp::top(s).handler {
        lemma_unwind_heap(p, sp::pop_frame(s), u);
    }
}

/// A fast-path store replaces an array or byte array by another.
pub open spec fn put_inert(h: Seq<HeapObj>, h2: Seq<HeapObj>) -> bool {
    &&& h2.len() == h.len()
    &&& forall|i: int| 0 <= i < h.len() ==> #[trigger] h2[i] == h[i]
            || ((h[i].body is Array || h[i].body is Bytes) && (h2[i].body is Array || h2[i].body is Bytes))
}

pub proof fn lemma_fast_at_inert(p: toit_spec::types::Program, s: toit_spec::types::State, recv: Value, arg: Value,
    is_put: bool, value: Value, fuel: nat)
    ensures
        match toit_spec::spec_helpers::fast_at(p, s, recv, arg, is_put, value, fuel) {
            toit_spec::spec_helpers::FastAt::Put(s1, _) => is_put && put_inert(s.heap, s1.heap),
            _ => true,
        },
    decreases fuel,
{
    use toit_spec::spec_common::{is_instance, class_of_obj, fields, builtin, LARGE_ARRAY_CLASS, LIST_CLASS};
    use toit_spec::spec_helpers::{fast_at, FastAt};
    use toit_spec::spec_common::ARRAYLET_SIZE;
    match arg {
        Value::Smi(a) => {
            let n = a as int;
            if n >= 0 && is_instance(s, recv) {
                let cid = class_of_obj(s, recv);
                let f = fields(s, recv);
                if (cid == builtin(p, LARGE_ARRAY_CLASS) || cid == builtin(p, LIST_CLASS)) && f.len() >= 2 && fuel > 0 {
                    let la = if cid == builtin(p, LARGE_ARRAY_CLASS) { recv } else { f[0] };
                    if is_instance(s, la) && fields(s, la).len() >= 2 {
                        let vector = fields(s, la)[1];
                        lemma_fast_at_inert(p, s, vector, toit_spec::spec_common::smi(n / ARRAYLET_SIZE), false, value,
                            (fuel - 1) as nat);
                        match fast_at(p, s, vector, toit_spec::spec_common::smi(n / ARRAYLET_SIZE), false, value,
                            (fuel - 1) as nat) {
                            FastAt::Get(arraylet) => {
                                lemma_fast_at_inert(p, s, arraylet, toit_spec::spec_common::smi(n % ARRAYLET_SIZE), is_put,
                                    value, (fuel - 1) as nat);
                            },
                            _ => {},
                        }
                    }
                }
            }
        },
        _ => {},
    }
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_heap_at_put(p: Program2, s: State2)
    requires heap_pre(p, s), cur_op(p, s) == toit_spec::v2::bytecodes::INVOKE_AT_PUT,
    ensures out_heap(p, s, sp::step(p, s)),
{
    reveal(sp::step);
    if sp::has_slot(s, 2) {
        lemma_fast_at_inert(toit_spec::v2::types::p1(p), toit_spec::v2::types::as1(s), sp::at(s, 2), sp::at(s, 1), true,
            sp::at(s, 0), toit_spec::spec_helpers::FAST_AT_FUEL);
    }
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_heap_r0(p: Program2, s: State2)
    requires heap_pre(p, s), cur_op(p, s) <= 13,
    ensures out_heap(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_heap_r1(p: Program2, s: State2)
    requires heap_pre(p, s), 14 <= cur_op(p, s) <= 31,
    ensures out_heap(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_heap_r2(p: Program2, s: State2)
    requires heap_pre(p, s), 32 <= cur_op(p, s) <= 52,
    ensures out_heap(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_heap_r3(p: Program2, s: State2)
    requires heap_pre(p, s), 53 <= cur_op(p, s) <= 61,
    ensures out_heap(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_heap_r4(p: Program2, s: State2)
    requires heap_pre(p, s), 62 <= cur_op(p, s) <= 77, cur_op(p, s) != toit_spec::v2::bytecodes::INVOKE_AT_PUT,
    ensures out_heap(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_heap_r5(p: Program2, s: State2)
    requires heap_pre(p, s), 78 <= cur_op(p, s) <= 89, cur_op(p, s) != toit_spec::v2::bytecodes::INVOKE_AT_PUT,
    ensures out_heap(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_heap_r6(p: Program2, s: State2)
    requires heap_pre(p, s), 90 <= cur_op(p, s) <= 96,
    ensures out_heap(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_heap_r7(p: Program2, s: State2)
    requires heap_pre(p, s), 97 <= cur_op(p, s) <= 100,
    ensures out_heap(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_heap_r8(p: Program2, s: State2)
    requires heap_pre(p, s), 101 <= cur_op(p, s),
    ensures out_heap(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    reveal(sp::step);
}

/// THE STEP'S HEAP: every outcome of the step function keeps the heap
/// facts (`hkeep`).
pub proof fn lemma_out_heap(p: Program2, s: State2)
    requires heap_pre(p, s),
    ensures out_heap(p, s, sp::step(p, s)),
{
    let op = cur_op(p, s);
    if op == toit_spec::v2::bytecodes::INVOKE_AT_PUT { lemma_heap_at_put(p, s); }
    else if op <= 13 { lemma_heap_r0(p, s); }
    else if op <= 31 { lemma_heap_r1(p, s); }
    else if op <= 52 { lemma_heap_r2(p, s); }
    else if op <= 61 { lemma_heap_r3(p, s); }
    else if op <= 77 { lemma_heap_r4(p, s); }
    else if op <= 89 { lemma_heap_r5(p, s); }
    else if op <= 96 { lemma_heap_r6(p, s); }
    else if op <= 100 { lemma_heap_r7(p, s); }
    else { lemma_heap_r8(p, s); }
}

// ---------------------------------------------------------------------------
// The completions: raises, primitive calls, resource throws.

/// A heap grown as `prim::heap_extended` allows, with one more object that
/// is not a stack: the heap facts.
proof fn lemma_extended_hkeep(p: Program2, s: State2, h2: Seq<HeapObj>, extra: bool, e: HeapObj, s4: State2)
    requires
        toit_spec::v2::prim::heap_extended(p, s.heap, h2),
        s4.task == s.task,
        !extra ==> s4.heap == h2,
        extra ==> s4.heap == h2.push(e) && !(e.body is Stack2),
    ensures hkeep(s, s4),
{
    let h = s.heap;
    assert forall|i: int| 0 <= i < h.len() implies skept(h[i], #[trigger] s4.heap[i]) by {
        assert(h2.subrange(0, h.len() as int)[i] == h[i]);
        assert(s4.heap[i] == h2[i]);
    }
    assert forall|i: int| h.len() <= i < s4.heap.len() implies !((#[trigger] s4.heap[i]).body is Stack2) by {
        if i < h2.len() { assert(s4.heap[i] == h2[i]); }
    }
    if (s.task as int) < h.len() {
        let t = s.task as int;
        assert(h2.subrange(0, h.len() as int)[t] == h[t]);
        assert(s4.heap[t] == h[t]);
        toit_spec::v2::sound_frames::lemma_kept_refl(h[t]);
    }
}

/// A completed raise does not increase the suspended tasks' weights.
proof fn lemma_raised_now_hs(p: Program2, s1: State2, v: Value, o: Outcome2)
    requires toit_spec::v2::prim::raised_now(p, s1, v, o), rtask(p, s1),
    ensures
        o is Next ==> hs(p, o->Next_0) <= hs(p, s1) && rtask(p, o->Next_0),
        !(o is Halt && o->Halt_1 is Yield),
{
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    use toit_spec::v2::prim::{heap_extended, with_heap2, out_of_memory};
    if exists|h2: Seq<HeapObj>, trace: Value| heap_extended(p, s1.heap, h2) && toit_spec::v2::sound::good(h2, trace)
        && o == #[trigger] sp::throw_exception(p, with_heap2(s1, h2), v, trace) {
        let (h2, trace) = choose|h2: Seq<HeapObj>, trace: Value| heap_extended(p, s1.heap, h2)
            && toit_spec::v2::sound::good(h2, trace) && o == #[trigger] sp::throw_exception(p, with_heap2(s1, h2), v, trace);
        let s3 = with_heap2(s1, h2);
        let e = sp::exception_obj2(p, v, trace);
        let s4 = sp::alloc2(s3, e);
        if o is Next {
            assert(o == sp::unwind(p, s4, toit_spec::types::Unwind::Throw(sp::new_ref2(s3))));
            assert(s4.heap == h2.push(e));
            lemma_extended_hkeep(p, s1, h2, true, e, o->Next_0);
            lemma_hkeep_hs(p, s1, o->Next_0);
        }
    } else {
        let h2 = choose|h2: Seq<HeapObj>| heap_extended(p, s1.heap, h2)
            && o == #[trigger] sp::unwind(p, with_heap2(s1, h2), toit_spec::types::Unwind::Throw(out_of_memory(p)));
        if o is Next {
            lemma_extended_hkeep(p, s1, h2, false, s1.heap[0], o->Next_0);
            lemma_hkeep_hs(p, s1, o->Next_0);
        }
    }
}

pub proof fn lemma_raised_hs(p: Program2, s1: State2, v: Value, o: Outcome2)
    requires toit_spec::v2::prim::raised(p, s1, v, o), rtask(p, s1),
    ensures
        o is Next ==> hs(p, o->Next_0) <= hs(p, s1) && rtask(p, o->Next_0),
        !(o is Halt && o->Halt_1 is Yield),
{
    use toit_spec::v2::prim::{raised_gc, raised_now};
    if raised_gc(p, s1, v, o) {
        reveal(raised_gc);
        let s3 = choose|s3: State2| #[trigger] gc_steps(p, s1, s3) && toit_spec::v2::gc::kept(s1.heap, v)
            && raised_now(p, s3, v, o);
        lemma_gc_hs(p, s1, s3);
        lemma_raised_now_hs(p, s3, v, o);
    } else {
        lemma_raised_now_hs(p, s1, v, o);
    }
}

/// The step is `core.task_new`, which returns from a frame (not the
/// bottom one) and adds one task that never ran.
pub open spec fn newtask(p: Program2, s: State2, s2: State2) -> bool {
    &&& sp::step(p, s) == Outcome2::Primitive(s, 0u8, toit_spec::v2::verifier::PRIM_TASK_NEW as u16)
    &&& s.frames.len() >= 2
    &&& s2.frames.len() < s.frames.len()
    &&& hs(p, s2) <= hs(p, s) + fw(p)
}

/// `core.task_new`'s completion: a failure keeps the heap; a success
/// returns from the frame (not the bottom one: returning from it ends the
/// task) and appends a stack object of weight `fw` and a task.
proof fn lemma_task_new_hs(p: Program2, s: State2, s2: State2)
    requires
        rtask(p, s), s.heap.len() < 0x4000_0000,
        toit_spec::v2::prim::task_step(p, s, toit_spec::v2::verifier::PRIM_TASK_NEW as u16) == Outcome2::Next(s2),
    ensures
        rtask(p, s2),
        hs(p, s2) <= hs(p, s)
            || (s.frames.len() >= 2 && s2.frames.len() < s.frames.len() && hs(p, s2) <= hs(p, s) + fw(p)),
{
    use toit_spec::spec_common::{is_instance, builtin, instance_field_count, TASK_CLASS, ENTRY_TASK};
    let code = s.stack[sp::base(s)];
    let cid = builtin(toit_spec::v2::types::p1(p), TASK_CLASS);
    if !is_instance(toit_spec::v2::types::as1(s), code) {
        assert(hkeep(s, s2)) by { toit_spec::v2::sound_frames::lemma_kept_refl(s.heap[s.task as int]); }
        lemma_hkeep_hs(p, s, s2);
    } else {
        let n = s.heap.len() as int;
        let stack_id = n;
        let so = toit_spec::v2::prim::stack_obj2(p, seq![code], Seq::empty(), 0);
        let to = toit_spec::v2::prim::new_task_obj2(p, stack_id, s.next_task_id as int);
        let h2 = s.heap.push(so).push(to);
        let s1 = State2 { next_task_id: (s.next_task_id + 1) as i64, ..s };
        assert(sp::return_from(p, State2 { heap: h2, ..s1 }, Value::Obj((stack_id + 1) as usize)) == Outcome2::Next(s2));
        assert(s2.heap == h2 && s2.task == s.task);
        let t = s.task as int;
        assert(h2[t] == s.heap[t]);
        assert(rid(s2) == rid(s));
        let r = rid(s);
        assert forall|i: int| 0 <= i < n implies #[trigger] hterm(p, h2, r, i) == hterm(p, s.heap, r, i) by {
            assert(h2[i] == s.heap[i]);
        }
        lemma_hsum_ext(p, s.heap, r, h2, r, n);
        assert(h2[n] == so && h2[n + 1] == to);
        assert(sw(p, so) == fw(p));
        assert(sw(p, to) == 0);
        assert(hsum(p, h2, n + 1, r) == hsum(p, h2, n, r) + hterm(p, h2, r, n));
        assert(hsum(p, h2, n + 2, r) == hsum(p, h2, n + 1, r) + hterm(p, h2, r, n + 1));
        lemma_sw_nonneg(p, so);
    }
}

/// A completion of a PRIMITIVE step other than the task transfer.
proof fn lemma_completion_hs(p: Program2, s: State2, module: u8, index: u16, o1: Outcome2, o: Outcome2, s2: State2)
    requires
        rtask(p, s), s.heap.len() < 0x4000_0000,
        sp::step(p, s) == Outcome2::Primitive(s, module, index),
        !crate::cpu::transfer(p, s),
        toit_spec::v2::theorem::completion(p, s, module, index, o1),
        toit_spec::v2::prim::completes(p, o1, o),
        toit_spec::v2::theorem::continues(o, s2),
    ensures rtask(p, s2), hs(p, s2) <= hs(p, s) || newtask(p, s, s2),
{
    use toit_spec::v2::prim::{prim_missing, prim_denied, prim_returns, prim_complete, machine_completed, task_step,
        PrimRet, with_heap2};
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    match o1 {
        Outcome2::Raise(s1, v) => {
            if o1 == prim_missing(p, s) {
                assert(s1 == s);
            } else if machine_completed(module, index) && o1 == task_step(p, s, index) {
                assert(index as int == toit_spec::v2::verifier::PRIM_TASK_NEW);
            } else {
                let (h2, r) = choose|h2: Seq<HeapObj>, r: PrimRet|
                    #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r);
                toit_spec::v2::prim::lemma_prim_spec_default(p, module, index, toit_spec::v2::prim::prim_args(p, s),
                    s.heap, h2, r);
                assert(prim_heap_ok(p, s.heap, h2));
                assert(s1 == with_heap2(s, h2));
                lemma_prim_hkeep(p, s, h2, s1);
                lemma_hkeep_hs(p, s, s1);
            }
            lemma_raised_hs(p, s1, v, o);
        },
        _ => {
            assert(o == o1);
            if o1 == prim_missing(p, s) || o1 == prim_denied(p, s) {
                assert(hkeep(s, s2)) by { toit_spec::v2::sound_frames::lemma_kept_refl(s.heap[s.task as int]); }
                lemma_hkeep_hs(p, s, s2);
            } else if exists|h2: Seq<HeapObj>, r: PrimRet|
                #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r) {
                let (h2, r) = choose|h2: Seq<HeapObj>, r: PrimRet|
                    #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r);
                toit_spec::v2::prim::lemma_prim_spec_default(p, module, index, toit_spec::v2::prim::prim_args(p, s),
                    s.heap, h2, r);
                assert(s2.heap == h2 && s2.task == s.task);
                lemma_prim_hkeep(p, s, h2, s2);
                lemma_hkeep_hs(p, s, s2);
            } else {
                assert(machine_completed(module, index) && o1 == task_step(p, s, index));
                assert(index as int == toit_spec::v2::verifier::PRIM_TASK_NEW);
                assert(module == 0u8);
                lemma_task_new_hs(p, s, s2);
            }
        },
    }
}

/// A primitive's heap (`prim_heap_ok`) keeps the heap facts.
proof fn lemma_prim_hkeep(p: Program2, s: State2, h2: Seq<HeapObj>, s2: State2)
    requires prim_heap_ok(p, s.heap, h2), s2.heap == h2, s2.task == s.task, rtask(p, s),
    ensures hkeep(s, s2),
{
    let t = s.task as int;
    assert(h2[t].class_id == s.heap[t].class_id);
    assert forall|i: int| 0 <= i < s.heap.len() implies skept(s.heap[i], #[trigger] s2.heap[i]) by {
        assert(h2[i].class_id == s.heap[i].class_id);
    }
}

proof fn lemma_fallback_heap(p: Program2, s: State2, op: u8)
    requires heap_pre(p, s), toit_spec::v2::bytecodes::INVOKE_ADD <= op <= toit_spec::v2::bytecodes::INVOKE_MUL,
    ensures out_heap(p, s, sp::operator_fallback(p, s, op)),
{
}

/// A resource throw: an unwinding or a raise of an exception from `s` (or
/// from the try block's frame at a TRY), or a double operator's call.
proof fn lemma_resource_hs(p: Program2, s: State2, o1: Outcome2, o: Outcome2, s2: State2)
    requires heap_pre(p, s), toit_spec::v2::prim::resource_throw(p, s, o1), toit_spec::v2::prim::completes(p, o1, o),
        toit_spec::v2::theorem::continues(o, s2),
    ensures rtask(p, s2), hs(p, s2) <= hs(p, s),
{
    use toit_spec::v2::prim::{resource_state, allocates_double};
    broadcast use lemma_unwind_heap, crate::cpu::lemma_unwind_moves;
    let s0 = resource_state(p, s);
    assert(hkeep(s, s0)) by { toit_spec::v2::sound_frames::lemma_kept_refl(s.heap[s.task as int]); }
    lemma_hkeep_hs(p, s, s0);
    let op = toit_spec::v2::bytecodes::base_op(p.bytecodes[s.bci as int]);
    if allocates_double(p, s, op) && o1 == sp::operator_fallback(p, s, op) {
        lemma_fallback_heap(p, s, op);
        match o1 {
            Outcome2::Raise(s1, v) => {
                lemma_hkeep_hs(p, s, s1);
                lemma_raised_hs(p, s1, v, o);
            },
            _ => { lemma_hkeep_hs(p, s, s2); },
        }
    } else {
        match o1 {
            Outcome2::Raise(s1, v) => {
                assert(s1 == s0);
                lemma_raised_hs(p, s1, v, o);
            },
            _ => {
                assert(hkeep(s0, s2)) by { toit_spec::v2::sound_frames::lemma_kept_refl(s0.heap[s0.task as int]); }
                lemma_hkeep_hs(p, s0, s2);
            },
        }
    }
}

/// A well-formed state has the running task.
pub proof fn lemma_wf_rtask(p: Program2, c: toit_spec::v2::verifier::Cert, s: State2)
    requires wf(p, c, s), toit_spec::v2::sound::small(s),
    ensures rtask(p, s), rid(s) >= 0, rid(s) < s.heap.len(), s.heap[rid(s)].body is Stack2,
{
    reveal(wf);
}

/// THE TRANSITION'S HEAP. Every transition from a well-formed state of an
/// accepted program but the task transfer does not increase the suspended
/// tasks' weights, or is `core.task_new` (`newtask`: it adds `fw`).
pub proof fn lemma_trans_hs(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, s: State2, o: Outcome2,
    s2: State2)
    requires
        toit_spec::v2::verifier::accepts(p, c, trusted), wf(p, c, s), toit_spec::v2::sound::small(s),
        toit_spec::v2::theorem::outcome(p, s, o), toit_spec::v2::theorem::continues(o, s2),
        !crate::cpu::transfer(p, s),
    ensures rtask(p, s2), hs(p, s2) <= hs(p, s) || newtask(p, s, s2),
{
    use toit_spec::v2::prim::{completes, resource_throw};
    use toit_spec::v2::theorem::completion;
    lemma_wf_rtask(p, c, s);
    lemma_instr_facts(p, c, trusted, s);
    lemma_out_heap(p, s);
    if completes(p, sp::step(p, s), o) {
        match sp::step(p, s) {
            Outcome2::Raise(s1, v) => {
                lemma_hkeep_hs(p, s, s1);
                lemma_raised_hs(p, s1, v, o);
            },
            _ => {
                assert(o == sp::step(p, s));
                lemma_hkeep_hs(p, s, s2);
            },
        }
    } else if exists|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o) {
        let o1 = choose|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o);
        lemma_resource_hs(p, s, o1, o, s2);
    } else {
        match sp::step(p, s) {
            Outcome2::Primitive(s1, module, index) => {
                let o1 = choose|o1: Outcome2| #[trigger] completion(p, s1, module, index, o1) && completes(p, o1, o);
                lemma_completion_hs(p, s, module, index, o1, o, s2);
            },
            _ => {},
        }
    }
}

// ---------------------------------------------------------------------------
// The task transfer.

/// A PRIMITIVE step to `(module, index)` is at a PRIMITIVE.
proof fn lemma_prim_op(p: Program2, s: State2, module: u8, index: u16)
    requires heap_pre(p, s), sp::step(p, s) == Outcome2::Primitive(s, module, index),
    ensures cur_op(p, s) == toit_spec::v2::bytecodes::PRIMITIVE,
{
    lemma_out_heap(p, s);
}

/// The step at a PRIMITIVE names its module and index by its operand
/// bytes.
#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_prim_operands(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, s: State2)
    requires toit_spec::v2::verifier::accepts(p, c, trusted), wf(p, c, s),
        cur_op(p, s) == toit_spec::v2::bytecodes::PRIMITIVE,
    ensures
        sp::step(p, s) == Outcome2::Primitive(s, p.bytecodes[s.bci + 1],
            toit_spec::spec_common::u16_at(toit_spec::v2::types::p1(p), s.bci + 2) as u16),
{
    toit_spec::v2::sound_instr::lemma_instr(p, c, trusted, s);
    toit_spec::v2::sound_prim::lemma_prim_facts(p, c, trusted, s);
    assert(sp::frame_height(s) == sp::arity(p, sp::top(s).method as int));
    reveal(sp::step);
}

/// The method of the top frame at a task primitive has the primitive's
/// arity (1 for `core.task_new`, 2 for `core.task_transfer`).
pub proof fn lemma_task_arity(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, s: State2, index: u16)
    requires
        toit_spec::v2::verifier::accepts(p, c, trusted), wf(p, c, s), toit_spec::v2::sound::small(s),
        sp::step(p, s) == Outcome2::Primitive(s, 0u8, index),
    ensures
        s.frames.len() > 0,
        cur_op(p, s) == toit_spec::v2::bytecodes::PRIMITIVE,
        index as int == toit_spec::v2::verifier::PRIM_TASK_NEW ==> sp::arity(p, sp::top(s).method as int) == 1,
        index as int == toit_spec::v2::verifier::PRIM_TASK_TRANSFER ==> sp::arity(p, sp::top(s).method as int) == 2,
{
    lemma_instr_facts(p, c, trusted, s);
    lemma_wf_rtask(p, c, s);
    lemma_prim_op(p, s, 0u8, index);
    lemma_prim_operands(p, c, trusted, s);
    toit_spec::v2::sound_instr::lemma_instr(p, c, trusted, s);
    toit_spec::v2::sound_prim::lemma_prim_facts(p, c, trusted, s);
    let ix = toit_spec::spec_common::u16_at(toit_spec::v2::types::p1(p), s.bci + 2);
    assert(0 <= ix < 0x10000);
    assert(ix as u16 == index);
    assert(ix == index as int);
}

/// The machine's completion of `core.task_transfer`: a failure (the heap
/// and the task unchanged, the top frame forward), or the running task
/// saved (its stack object then weighs `chi(s)`) and a task resumed below
/// the weight of its stack object.
proof fn lemma_task_transfer_gpsi(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, s: State2, s2: State2)
    requires
        toit_spec::v2::verifier::accepts(p, c, trusted), wf(p, c, s), toit_spec::v2::sound::small(s),
        crate::cpu::instr_facts(p, s), !at_call(p, s), crate::cpu_tokens::croots(p),
        transfer(p, s),
        toit_spec::v2::prim::task_step(p, s, toit_spec::v2::verifier::PRIM_TASK_TRANSFER as u16) == Outcome2::Next(s2),
    ensures gpsi(p, s2) < gpsi(p, s), rtask(p, s2),
{
    use toit_spec::spec_common::{obj, obj_id, set_field, smi};
    lemma_wf_rtask(p, c, s);
    lemma_task_arity(p, c, trusted, s, toit_spec::v2::verifier::PRIM_TASK_TRANSFER as u16);
    reveal(wf);
    let a = sp::base(s);
    let to = s.stack[a];
    let detach = s.stack[a + 1];
    let from = Value::Obj(s.task);
    let s1a = toit_spec::v2::types::as1(s);
    let h = s.heap;
    let n = h.len() as int;
    if !toit_spec::v2::prim::is_task(p, s, to) || !(detach == sp::true2(p) || detach == sp::false2(p)) || from == to
        || !toit_spec::v2::prim::has_stack2(s, to) || !toit_spec::v2::prim::resumable(s, to) {
        lemma_failure_psi(p, s, s2);
        assert(hkeep(s, s2)) by { toit_spec::v2::sound_frames::lemma_kept_refl(h[s.task as int]); }
        lemma_hkeep_hs(p, s, s2);
    } else {
        let from_stack = toit_spec::v2::prim::task_stack_ref(s, from);
        let fid = obj_id(from_stack);
        assert(rid(s) == fid);
        let saved = HeapObj { body: Body::Stack2(s.stack, s.frames, s.bci), ..obj(s1a, from_stack) };
        let s1 = State2 { heap: h.update(fid, saved), ..s };
        let s3 = if detach == sp::true2(p) {
            State2 { heap: set_field(toit_spec::v2::types::as1(s1), from, 0, smi(0)).heap, ..s1 }
        } else { s1 };
        let h3 = s3.heap;
        let tref = toit_spec::v2::prim::task_stack_ref(s, to);
        let tid = obj_id(tref);
        let bid = obj_id(to);
        assert(toit_spec::v2::prim::task_stack_ref(s3, to) == tref);
        assert(s2.heap == h3);
        assert(s2.task == bid as usize);
        assert(h3.len() == n);
        // The other objects keep their weights (the detached task is an
        // instance).
        assert forall|i: int| 0 <= i < n && i != fid implies #[trigger] sw(p, h3[i]) == sw(p, h[i]) by {
            if i != s.task as int { assert(h3[i] == h[i]); }
        }
        assert(h3[bid] == h[bid]);
        assert(rid(s2) == tid);
        assert(rtask(p, s2));
        // The saved task weighs `chi(s)`.
        assert(h3[fid].body == Body::Stack2(s.stack, s.frames, s.bci));
        lemma_chi_same(p, s, saved_state(s.stack, s.frames, s.bci));
        assert(sw(p, h3[fid]) == chi(p, s));
        assert forall|i: int| 0 <= i < n implies #[trigger] hterm(p, h3, fid, i) == hterm(p, h, fid, i) by {}
        lemma_hsum_ext(p, h, fid, h3, fid, n);
        if tid == fid {
            assert(forward(s, s2));
            lemma_failure_psi(p, s, s2);
            assert(hs(p, s2) == hs(p, s));
        } else {
            assert(h3[tid] == h[tid]);
            lemma_hsum_out(p, h3, n, fid);
            lemma_hsum_out(p, h3, n, tid);
            assert(hs(p, s2) == hs(p, s) + chi(p, s) - sw(p, h[tid]));
            match h[tid].body {
                Body::Stack2(w, fr, b) => {
                    reveal(toit_spec::v2::sound::heap_ok);
                    assert(toit_spec::v2::sound::obj_ok(p, c, h, h[tid]));
                    if fr.len() > 0 {
                        lemma_resume_psi(p, w, fr, b, s2, to);
                        assert(s2.frames == fr);
                        assert(chi(p, s2) < sw(p, h[tid]));
                    } else {
                        lemma_fresh_psi(p, s2);
                        assert(s2.frames[1].method == sp::top(s).method);
                        assert(nfr(p, s2.frames, 2) == nfr(p, s2.frames, 1) + 0);
                        assert(nfr(p, s2.frames, s2.frames.len() as int) == 0);
                        assert(fw(p) * 0 == 0);
                        assert(chi(p, s2) == psi(p, s2));
                        assert(sw(p, h[tid]) == fw(p));
                        assert(chi(p, s2) < sw(p, h[tid]));
                    }
                },
                _ => {},
            }
        }
    }
}

/// The task transfer decreases `gpsi` (`theorem_transfer_tasks`).
pub proof fn lemma_transfer_tasks(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, s: State2, o: Outcome2,
    s2: State2)
    requires
        toit_spec::v2::verifier::accepts(p, c, trusted), wf(p, c, s), toit_spec::v2::sound::small(s),
        transfer(p, s), toit_spec::v2::theorem::outcome(p, s, o), toit_spec::v2::theorem::continues(o, s2),
    ensures gpsi(p, s2) < gpsi(p, s), rtask(p, s2),
{
    use toit_spec::v2::prim::{completes, resource_throw, prim_missing, prim_denied, prim_returns, prim_complete,
        machine_completed, task_step, PrimRet, with_heap2};
    use toit_spec::v2::theorem::completion;
    broadcast use crate::cpu::lemma_unwind_moves;
    lemma_instr_facts(p, c, trusted, s);
    crate::cpu_tokens::lemma_tok_pre(p, c, trusted, s);
    lemma_wf_rtask(p, c, s);
    let module = 0u8;
    let index = toit_spec::v2::verifier::PRIM_TASK_TRANSFER as u16;
    lemma_prim_op(p, s, module, index);
    assert(!(exists|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o)));
    let o1 = choose|o1: Outcome2| #[trigger] completion(p, s, module, index, o1) && completes(p, o1, o);
    assert(!at_call(p, s));
    match o1 {
        Outcome2::Raise(s1, v) => {
            if o1 == prim_missing(p, s) {
                assert(s1 == s);
                toit_spec::v2::sound_frames::lemma_kept_refl(s.heap[s.task as int]);
                lemma_hkeep_hs(p, s, s1);
            } else if machine_completed(module, index) && o1 == task_step(p, s, index) {
                lemma_task_transfer_not_raise(p, s);
            } else {
                let (h2, r) = choose|h2: Seq<HeapObj>, r: PrimRet|
                    #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r);
                toit_spec::v2::prim::lemma_prim_spec_default(p, module, index, toit_spec::v2::prim::prim_args(p, s),
                    s.heap, h2, r);
                assert(s1 == with_heap2(s, h2));
                lemma_prim_hkeep(p, s, h2, s1);
                lemma_hkeep_hs(p, s, s1);
            }
            lemma_raised_hs(p, s1, v, o);
            lemma_raised_pops(p, s, s1, v, o);
            assert(crate::cpu_tokens::tok_prefix(s1.stack, s.stack));
            crate::cpu_tokens::lemma_raised_prov(p, s.stack, s1, v, o);
            lemma_pops_w3(p, s, s2);
            lemma_tb_step(s, s2);
            let t1 = crate::cpu_tokens::tb(s);
            let t2 = crate::cpu_tokens::tb(s2);
            lemma_mul_le(tok_weight(p), t2, t1 + 1);
            assert(tok_weight(p) * (t1 + 1) == tok_weight(p) * t1 + tok_weight(p)) by (nonlinear_arith);
            assert(psi(p, s2) < psi(p, s));
            lemma_nfr_prefix(p, s, s2);
            let k1 = nfr(p, s.frames, s.frames.len() as int);
            let k2 = nfr(p, s2.frames, s2.frames.len() as int);
            lemma_mul_le(fw(p), k2, k1);
        },
        _ => {
            assert(o == o1);
            if o1 == prim_denied(p, s) || (exists|h2: Seq<HeapObj>, r: PrimRet|
                #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r)) {
                if o1 != prim_denied(p, s) {
                    let (h2, r) = choose|h2: Seq<HeapObj>, r: PrimRet|
                        #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r);
                    assert(r is OutOfMemory);
                }
                lemma_failure_psi(p, s, s2);
                assert(hkeep(s, s2)) by { toit_spec::v2::sound_frames::lemma_kept_refl(s.heap[s.task as int]); }
                lemma_hkeep_hs(p, s, s2);
            } else {
                assert(o1 == task_step(p, s, index));
                lemma_task_transfer_gpsi(p, c, trusted, s, s2);
            }
        },
    }
}

// ---------------------------------------------------------------------------
// The theorems.

/// The frames after a transition that is not a checked point or a task
/// transfer are a prefix of the frames before it.
proof fn lemma_trans_prefix(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, s: State2, o: Outcome2,
    s2: State2)
    requires
        toit_spec::v2::verifier::accepts(p, c, trusted), wf(p, c, s),
        toit_spec::v2::theorem::outcome(p, s, o), toit_spec::v2::theorem::continues(o, s2),
        !checked_point(p, s, s2), !transfer(p, s),
    ensures fprefix(s, s2),
{
    lemma_instr_facts(p, c, trusted, s);
    lemma_outcome_moves(p, s, o, s2);
}

/// Every transition is a checked point or decreases `gpsi`
/// (`theorem_cpu_step_tasks`).
pub proof fn lemma_step_tasks(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, s: State2, o: Outcome2,
    s2: State2)
    requires
        toit_spec::v2::verifier::accepts(p, c, trusted), wf(p, c, s), toit_spec::v2::sound::small(s),
        toit_spec::v2::theorem::outcome(p, s, o), toit_spec::v2::theorem::continues(o, s2),
    ensures
        checked_point(p, s, s2) || gpsi(p, s2) < gpsi(p, s),
        rtask(p, s2),
{
    if transfer(p, s) {
        lemma_transfer_tasks(p, c, trusted, s, o, s2);
        return;
    }
    lemma_trans_hs(p, c, trusted, s, o, s2);
    if checked_point(p, s, s2) {
        return;
    }
    theorem_cpu_step_bounded(p, c, trusted, s, o, s2);
    lemma_trans_prefix(p, c, trusted, s, o, s2);
    lemma_nfr_prefix(p, s, s2);
    let k1 = nfr(p, s.frames, s.frames.len() as int);
    let k2 = nfr(p, s2.frames, s2.frames.len() as int);
    if newtask(p, s, s2) {
        lemma_task_arity(p, c, trusted, s, toit_spec::v2::verifier::PRIM_TASK_NEW as u16);
        assert(sp::top(s) == s.frames[s.frames.len() - 1]);
        assert(k2 + 1 <= k1);
        lemma_mul_le(fw(p), k2, k1 - 1);
        assert(fw(p) * (k1 - 1) == fw(p) * k1 - fw(p)) by (nonlinear_arith);
    } else {
        lemma_mul_le(fw(p), k2, k1);
    }
}

/// The transition `ga -> gb` around collections from `s` to `s2` is not a
/// checked point (task transfers allowed).
pub open spec fn quiet4_around(p: Program2, s: State2, ga: State2, gb: State2, s2: State2) -> bool {
    &&& gc_steps(p, s, ga)
    &&& exists|o: Outcome2| #[trigger] toit_spec::v2::theorem::outcome(p, ga, o) && toit_spec::v2::theorem::continues(o, gb)
    &&& !checked_point(p, ga, gb)
    &&& gc_steps(p, gb, s2)
}

/// A step of the run relation without a checked point: collections only
/// (or nothing), or a transition that is not a checked point, with
/// collections before and after it. Task transfers, task creation, loop
/// steps and UNWINDs included.
pub open spec fn quiet4(p: Program2, s: State2, s2: State2) -> bool {
    ||| gc_steps(p, s, s2)
    ||| exists|ga: State2, gb: State2| #[trigger] quiet4_around(p, s, ga, gb, s2)
}

/// A quiet4 step is a step of the run relation.
pub proof fn lemma_quiet4_advances(p: Program2, s: State2, s2: State2)
    requires quiet4(p, s, s2),
    ensures crate::step::advances(p, s, s2),
{
    if gc_steps(p, s, s2) {
        crate::step::lemma_advances_gc_only(p, s, s2);
    } else {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] quiet4_around(p, s, ga, gb, s2);
        assert(crate::step::advances_now(p, ga, gb));
        assert(crate::step::gc_around(p, s, ga, gb, s2));
    }
}

/// One step of the run relation from a well-formed (small) state: the
/// measure of all tasks does not grow over collections, and strictly
/// decreases over a transition that is not a checked point.
pub proof fn lemma_quiet4_step(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, a: State2, b: State2)
    requires
        toit_spec::v2::verifier::accepts(p, c, trusted), wf(p, c, a), toit_spec::v2::sound::small(a), quiet4(p, a, b),
    ensures
        gpsi(p, b) <= gpsi(p, a),
        !gc_steps(p, a, b) ==> gpsi(p, b) < gpsi(p, a),
{
    lemma_wf_rtask(p, c, a);
    assert(toit_spec::v2::sound::accepted(p, c));
    if gc_steps(p, a, b) {
        lemma_gc_tasks(p, a, b);
    } else {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] quiet4_around(p, a, ga, gb, b);
        let o = choose|o: Outcome2| #[trigger] toit_spec::v2::theorem::outcome(p, ga, o)
            && toit_spec::v2::theorem::continues(o, gb);
        lemma_gc_tasks(p, a, ga);
        toit_spec::v2::gc::lemma_gc_steps_wf(p, c, a, ga);
        lemma_step_tasks(p, c, trusted, ga, o, gb);
        lemma_gc_tasks(p, gb, b);
    }
}

proof fn lemma_quiet4_chain(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, tr: Seq<State2>, n: int)
    requires
        toit_spec::v2::verifier::accepts(p, c, trusted),
        1 <= n < tr.len(),
        forall|i: int| 0 <= i < tr.len() ==> #[trigger] wf(p, c, tr[i]),
        forall|i: int| 0 <= i < tr.len() ==> toit_spec::v2::sound::small(#[trigger] tr[i]),
        forall|i: int| 0 <= i < tr.len() - 1 ==> #[trigger] quiet4(p, tr[i], tr[i + 1]),
    ensures instr_steps(p, tr, n) + gpsi(p, tr[n]) <= gpsi(p, tr[0]),
    decreases n,
{
    if n > 1 {
        lemma_quiet4_chain(p, c, trusted, tr, n - 1);
    }
    let i = n - 1;
    assert(quiet4(p, tr[i], tr[i + 1]));
    assert(wf(p, c, tr[i]));
    assert(toit_spec::v2::sound::small(tr[i]));
    assert(i + 1 == n);
    lemma_quiet4_step(p, c, trusted, tr[i], tr[i + 1]);
    assert(instr_steps(p, tr, n) == instr_steps(p, tr, n - 1)
        + if gc_steps(p, tr[n - 1], tr[n]) { 0int } else { 1int });
    if n == 1 { assert(instr_steps(p, tr, 0) == 0); }
}

/// The bound of a task's measure: `F * (4C + 3 + fw) + (C + 1) * W` for a
/// task of `F` frames and `W` stack words.
pub open spec fn cbound(p: Program2, f: int, w: int) -> int {
    f * (4 * code_len(p) + 3 + fw(p)) + tok_weight(p) * w
}

/// The bound of an object's weight: a suspended task's `cbound`, `fw` for
/// a task that never ran.
pub open spec fn obound(p: Program2, o: HeapObj) -> int {
    match o.body {
        Body::Stack2(w, fr, b) => if fr.len() > 0 { cbound(p, fr.len() as int, w.len() as int) } else { fw(p) },
        _ => 0,
    }
}

pub open spec fn osum(p: Program2, h: Seq<HeapObj>, n: int, ex: int) -> int
    decreases n,
{
    if n <= 0 { 0 } else { osum(p, h, n - 1, ex) + if n - 1 == ex { 0 } else { obound(p, h[n - 1]) } }
}

/// THE BOUND IN TERMS OF THE STATE: the running task's `cbound` and the
/// bounds of the other stack objects (`fw` for each task that never ran).
pub open spec fn tasks_bound(p: Program2, s: State2) -> int {
    cbound(p, s.frames.len() as int, s.stack.len() as int) + osum(p, s.heap, s.heap.len() as int, rid(s))
}

proof fn lemma_chi_bound(p: Program2, s: State2)
    ensures chi(p, s) <= cbound(p, s.frames.len() as int, s.stack.len() as int),
{
    lemma_psi_bound(p, s);
    let f = s.frames.len() as int;
    lemma_nfr_range(p, s.frames, f);
    let k = nfr(p, s.frames, f);
    lemma_mul_le(fw(p), k, f);
    assert(f * (4 * code_len(p) + 3 + fw(p)) == f * (4 * code_len(p) + 3) + fw(p) * f) by (nonlinear_arith);
}

proof fn lemma_osum(p: Program2, h: Seq<HeapObj>, n: int, ex: int)
    ensures hsum(p, h, n, ex) <= osum(p, h, n, ex),
    decreases n,
{
    if n > 0 {
        lemma_osum(p, h, n - 1, ex);
        match h[n - 1].body {
            Body::Stack2(w, fr, b) => { lemma_chi_bound(p, saved_state(w, fr, b)); },
            _ => {},
        }
    }
}

/// The measure of all tasks is at most `tasks_bound`.
pub proof fn lemma_gpsi_bound(p: Program2, s: State2)
    ensures 0 <= gpsi(p, s) <= tasks_bound(p, s),
{
    lemma_chi_bound(p, s);
    lemma_chi_nonneg(p, s);
    lemma_osum(p, s.heap, s.heap.len() as int, rid(s));
    lemma_hsum_nonneg(p, s.heap, s.heap.len() as int, rid(s));
}

/// THEOREM (the work of all tasks between checked points). Along a sequence
/// of steps of the run relation through well-formed (and `small`: every
/// state of a run is) states of an accepted program in which no transition
/// is a checked point (where the core reads the preemption word), task
/// transfers, task creation, loop steps and UNWINDs included, the steps
/// that execute an instruction number at most `gpsi(tr[0])`, which is at
/// most `tasks_bound(tr[0])`: `(4C + 3 + fw) * F + (C + 1) * W + fw * T`
/// with `fw = 8C + 7`, `F` and `W` the frames and stack words of the
/// running task and of every suspended task with frames (every stack object
/// of the heap but the running task's), `T` the stack objects without
/// frames (tasks that never ran). (Strengthens
/// `cpu::theorem_cpu_quiet_bounded`: no task-transfer exception.)
pub proof fn theorem_cpu_quiet_tasks(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, tr: Seq<State2>)
    requires
        toit_spec::v2::verifier::accepts(p, c, trusted),
        tr.len() >= 1,
        forall|i: int| 0 <= i < tr.len() ==> #[trigger] wf(p, c, tr[i]),
        forall|i: int| 0 <= i < tr.len() ==> toit_spec::v2::sound::small(#[trigger] tr[i]),
        forall|i: int| 0 <= i < tr.len() - 1 ==> #[trigger] quiet4(p, tr[i], tr[i + 1]),
    ensures
        instr_steps(p, tr, tr.len() - 1) <= gpsi(p, tr[0]),
        gpsi(p, tr[0]) <= tasks_bound(p, tr[0]),
{
    lemma_gpsi_bound(p, tr[0]);
    lemma_gpsi_bound(p, tr.last());
    if tr.len() > 1 {
        lemma_quiet4_chain(p, c, trusted, tr, tr.len() - 1);
    }
}

/// Collections do not increase `gpsi` (`theorem_gc_tasks`).
pub proof fn lemma_gc_tasks(p: Program2, s: State2, s2: State2)
    requires gc_steps(p, s, s2), rtask(p, s),
    ensures gpsi(p, s2) <= gpsi(p, s), rtask(p, s2),
{
    lemma_gc_hs(p, s, s2);
    lemma_gc_psi(p, s, s2);
}

/// THEOREM (collections and the measure of all tasks). Collections do not
/// increase `gpsi` of a well-formed state: they keep the running task's
/// `chi` (frames, bci, tokens), rename the stack objects (the sum over the
/// collector's bijection of live ids) and drop garbage.
pub proof fn theorem_gc_tasks(p: Program2, c: toit_spec::v2::verifier::Cert, s: State2, s2: State2)
    requires wf(p, c, s), toit_spec::v2::sound::small(s), gc_steps(p, s, s2),
    ensures gpsi(p, s2) <= gpsi(p, s),
{
    lemma_wf_rtask(p, c, s);
    lemma_gc_tasks(p, s, s2);
}

/// THEOREM (the task transfer and the measure of all tasks). Every
/// transition of the task transfer from a well-formed state of an accepted
/// program strictly decreases `gpsi`: a failure moves the top frame
/// forward, a raise pops it, a successful transfer saves the running task
/// (its stack object then weighs its `chi`) and resumes a task strictly
/// below the weight of its stack object (`cpu::theorem_transfer_step`'s
/// resume bound; a task that never ran weighs `fw`, more than the
/// `2 * (4C + 3)` it resumes with, and its two frames cannot create a
/// task). (Strengthens `cpu::theorem_transfer_step`.)
pub proof fn theorem_transfer_tasks(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, s: State2, o: Outcome2,
    s2: State2)
    requires
        toit_spec::v2::verifier::accepts(p, c, trusted), wf(p, c, s), toit_spec::v2::sound::small(s),
        transfer(p, s), toit_spec::v2::theorem::outcome(p, s, o), toit_spec::v2::theorem::continues(o, s2),
    ensures gpsi(p, s2) < gpsi(p, s),
{
    lemma_transfer_tasks(p, c, trusted, s, o, s2);
}

/// THEOREM (the measure of all tasks, one step). Every transition of a
/// well-formed state of an accepted program is a checked point (a frame
/// push, a tail call, a BRANCH_BACK keeping the frames: where the core
/// reads the preemption word) or strictly decreases `gpsi`, the measure of
/// the running task and of every suspended task. The task transfer and
/// task creation (`core.task_new`: it adds a task of weight `fw` and
/// returns from a frame of arity 1 above the bottom one, which weighed `fw`
/// in `chi`) are no exceptions. (Strengthens
/// `cpu::theorem_cpu_step_bounded`: no task-transfer exception.)
pub proof fn theorem_cpu_step_tasks(p: Program2, c: toit_spec::v2::verifier::Cert, trusted: bool, s: State2, o: Outcome2,
    s2: State2)
    requires
        toit_spec::v2::verifier::accepts(p, c, trusted), wf(p, c, s), toit_spec::v2::sound::small(s),
        toit_spec::v2::theorem::outcome(p, s, o), toit_spec::v2::theorem::continues(o, s2),
    ensures checked_point(p, s, s2) || gpsi(p, s2) < gpsi(p, s),
{
    lemma_step_tasks(p, c, trusted, s, o, s2);
}

} // verus!
