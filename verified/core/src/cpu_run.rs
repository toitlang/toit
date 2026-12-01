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

//! The run-level CPU statement (docs/sandbox-guarantee.md, clause 8;
//! roadmap 14c): the spec-level side.
//!
//! `cpu.rs` bounds the instructions between checked points (a frame push,
//! a tail call, a BRANCH_BACK keeping the frames) and task transfers by
//! `psi`. The run loop's side (`step.rs`) says, for every iteration, that
//! a checked point is accompanied by a read of the preemption word that
//! found no request (`step::read_post`), and otherwise the iteration is
//! `step::calm`: the stack grew (the instruction runs again, with room),
//! or an instruction ran that is not a checked point. This file provides
//! the facts that turn `calm` into a decrease of `psi`:
//!
//! * `lemma_nonread_outcome`: the instructions whose handlers never read
//!   the word (`nonread_op`: no call, tail call or BRANCH_BACK) have no
//!   transition that is a checked point, except the task transfer;
//! * `lemma_calm_psi`: an iteration that is calm and not a task transfer
//!   strictly decreases `psi`, or keeps it and gains the room it lacked.
//! * since branch proofs/cpu-transfers, `lemma_calm_gmu`: the same for the
//!   measure of all tasks (`cpu_tasks::gpsi`), task transfers included;
//!   `run_inv_tasks` and `theorem_run_bounded_tasks` /
//!   `theorem_run_preempted_tasks` drop the transfer exception.
//!
//! Proof only: no executable code, no assumption. Not an input of the
//! verification epoch (verified/verification-epoch.cmake).

use vstd::prelude::*;
use crate::step::*;
use crate::cpu::*;
use crate::exec::*;
use toit_spec::types::{Value, Frame, Unwind};
use toit_spec::v2::types::{State2, Program2, Outcome2, Halt2};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::spec as sp;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::bytecodes::*;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::sound::{wf, cur_op};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::verifier::{accepts, Cert, PRIM_TASK_TRANSFER};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::theorem::{completion, continues, outcome};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim::{completes, raised, raised_gc, raised_now, resource_throw, resource_state,
    prim_returns, prim_complete, task_step, machine_completed, prim_missing, prim_denied};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::gc::{gc_steps, lemma_gc_steps_shape};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::sound_instr::{fam_local, fam_field, fam_block, fam_call, fam_virtual, fam_tail, fam_unwind, fam_prim};

verus! {

// ---------------------------------------------------------------------------
// The instructions that never read the preemption word.

/// The (base) opcodes whose handlers never read the preemption word: not a
/// call (lazy globals, INVOKE_STATIC, INVOKE_BLOCK, TRY, the virtual calls
/// and operators), not a tail call, not a BRANCH_BACK.
pub open spec fn nonread_op(op: u8) -> bool {
    &&& !fam_call(op)
    &&& !fam_virtual(op)
    &&& !fam_tail(op)
    &&& !branch_back_op(op)
}

/// An outcome of the step function that does not push a frame.
pub open spec fn flat_out(s: State2, o: Outcome2) -> bool {
    match o {
        Outcome2::Next(s2) => s2.frames.len() <= s.frames.len(),
        Outcome2::Halt(s2, h) => h is Yield ==> s2.frames.len() <= s.frames.len(),
        Outcome2::Raise(s2, _) => s2.frames == s.frames,
        Outcome2::Primitive(s2, _, _) => s2 == s,
        Outcome2::Stuck(_) => true,
    }
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_flat_local(p: Program2, s: State2)
    requires instr_facts(p, s), fam_local(cur_op(p, s)), nonread_op(cur_op(p, s)),
    ensures flat_out(s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_flat_field(p: Program2, s: State2)
    requires instr_facts(p, s), fam_field(cur_op(p, s)),
    ensures flat_out(s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_flat_block(p: Program2, s: State2)
    requires instr_facts(p, s), fam_block(cur_op(p, s)),
    ensures flat_out(s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_flat_unwind(p: Program2, s: State2)
    requires instr_facts(p, s), fam_unwind(cur_op(p, s)),
    ensures flat_out(s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_flat_prim(p: Program2, s: State2)
    requires instr_facts(p, s), fam_prim(cur_op(p, s)),
    ensures flat_out(s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

/// The step function of an instruction that never reads the word pushes no
/// frame.
pub proof fn lemma_step_flat(p: Program2, s: State2)
    requires instr_facts(p, s), nonread_op(cur_op(p, s)),
    ensures flat_out(s, sp::step(p, s)),
{
    let op = cur_op(p, s);
    toit_spec::v2::sound_instr::lemma_families(op);
    if fam_local(op) { lemma_flat_local(p, s); }
    else if fam_field(op) { lemma_flat_field(p, s); }
    else if fam_block(op) { lemma_flat_block(p, s); }
    else if fam_unwind(op) { lemma_flat_unwind(p, s); }
    else { lemma_flat_prim(p, s); }
}

/// A completion of a PRIMITIVE step pushes no frame, unless the primitive
/// is the task transfer.
proof fn lemma_completion_flat(p: Program2, s: State2, module: u8, index: u16, o1: Outcome2, o: Outcome2,
    s2: State2)
    requires
        instr_facts(p, s),
        sp::step(p, s) == Outcome2::Primitive(s, module, index),
        completion(p, s, module, index, o1),
        completes(p, o1, o),
        continues(o, s2),
    ensures !pushes(s, s2) || transfer(p, s),
{
    broadcast use lemma_unwind_moves;
    match o1 {
        Outcome2::Raise(s1, v) => {
            if o1 == prim_missing(p, s) {
            } else if machine_completed(module, index) && o1 == task_step(p, s, index) {
                assert(index as int == toit_spec::v2::verifier::PRIM_TASK_NEW);
            } else {
                let (h2, r) = choose|h2: Seq<toit_spec::types::HeapObj>, r: toit_spec::v2::prim::PrimRet|
                    #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r);
            }
            lemma_raised_pops(p, s, s1, v, o);
        },
        _ => {
            if o1 == prim_missing(p, s) || o1 == prim_denied(p, s) {
            } else if exists|h2: Seq<toit_spec::types::HeapObj>, r: toit_spec::v2::prim::PrimRet|
                #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r) {
                let (h2, r) = choose|h2: Seq<toit_spec::types::HeapObj>, r: toit_spec::v2::prim::PrimRet|
                    #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r);
            } else {
                assert(machine_completed(module, index) && o1 == task_step(p, s, index));
                if index as int != toit_spec::v2::verifier::PRIM_TASK_NEW {
                    assert(index == PRIM_TASK_TRANSFER as u16);
                    assert(transfer(p, s));
                }
            }
        },
    }
}

/// THEOREM-LEVEL FACT (no checked point without a read). Every transition
/// of an instruction whose handler never reads the preemption word
/// (`nonread_op`) is not a checked point, unless it is the task transfer.
pub proof fn lemma_nonread_outcome(p: Program2, s: State2, o: Outcome2, s2: State2)
    requires instr_facts(p, s), nonread_op(cur_op(p, s)), outcome(p, s, o), continues(o, s2),
    ensures !checked_point(p, s, s2) || transfer(p, s),
{
    broadcast use lemma_unwind_moves;
    lemma_step_flat(p, s);
    if completes(p, sp::step(p, s), o) {
        match sp::step(p, s) {
            Outcome2::Raise(s1, v) => { lemma_raised_pops(p, s, s1, v, o); },
            _ => {},
        }
    } else if exists|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o) {
        let o1 = choose|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o);
        // No call: only ALLOCATE's out-of-memory throw, from `s` itself.
        assert(resource_state(p, s) == s);
    } else {
        match sp::step(p, s) {
            Outcome2::Primitive(s1, module, index) => {
                let o1 = choose|o1: Outcome2| #[trigger] completion(p, s1, module, index, o1) && completes(p, o1, o);
                lemma_completion_flat(p, s, module, index, o1, o, s2);
            },
            _ => {},
        }
    }
}

// ---------------------------------------------------------------------------
// One iteration of the run loop.

/// The run loop's measure: twice `psi`, plus one while the machine lacks
/// the room its instruction checks (`step::retry_room`; growing the stack
/// gains it, `step::grew`).
pub open spec fn mu(p: &Program, m: Machine) -> int {
    2 * psi(p.ap@, m.g@) + if retry_room(p, m) { 0int } else { 1int }
}

/// The instruction that ran from `g0` to `g1` (between collections) was a
/// task transfer (`cpu::transfer`).
pub open spec fn transferred(ap: Program2, g0: State2, g1: State2) -> bool {
    exists|ga: State2, gb: State2| #[trigger] ran_around(ap, g0, ga, gb, g1) && transfer(ap, ga)
}

/// A calm iteration (`step::calm`) from a machine with the invariant: a task
/// transfer ran; or only collections (and stack growth) happened, `psi` is
/// the same and `mu` decreases, except for a double operator's retry
/// (`step::dretry`), which does not increase it; or an instruction ran and
/// `psi` strictly decreases.
pub proof fn lemma_calm_mu(p: &Program, m0: Machine, m1: Machine)
    requires m0.inv(p), calm(p, m0, m1),
    ensures
        transferred(p.ap@, m0.g@, m1.g@)
        || (gc_steps(p.ap@, m0.g@, m1.g@) && psi(p.ap@, m1.g@) == psi(p.ap@, m0.g@)
            && mu(p, m1) <= mu(p, m0) && (mu(p, m1) < mu(p, m0) || dretry(p, m0, m1)))
        || (!gc_steps(p.ap@, m0.g@, m1.g@) && psi(p.ap@, m1.g@) < psi(p.ap@, m0.g@)),
{
    let ap = p.ap@;
    let c = p.cert@;
    let t = p.trusted@;
    let g0 = m0.g@;
    let g1 = m1.g@;
    lemma_small(p, &m0);
    if grew(p, m0, m1) || dretry(p, m0, m1) {
        lemma_gc_psi(ap, g0, g1);
    } else if !transferred(ap, g0, g1) {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] ran_around(ap, g0, ga, gb, g1);
        let o = choose|o: Outcome2| #[trigger] outcome(ap, ga, o) && continues(o, gb);
        toit_spec::v2::gc::lemma_gc_steps_wf(ap, c, g0, ga);
        lemma_gc_psi(ap, g0, ga);
        lemma_gc_psi(ap, gb, g1);
        assert(!transfer(ap, ga));
        assert(cur_op(ap, ga) == cur_op(ap, g0));
        if nonread_op(cur_op(ap, g0)) {
            lemma_instr_facts(ap, c, t, ga);
            lemma_nonread_outcome(ap, ga, o, gb);
        }
        assert(!checked_point(ap, ga, gb));
        theorem_cpu_step_bounded(ap, c, t, ga, o, gb);
        if gc_steps(ap, g0, g1) { lemma_gc_psi(ap, g0, g1); }
    }
}

// ---------------------------------------------------------------------------
// The run loop's invariant and the theorem.

/// The index of the last read below `hi` that found no request, or -1.
pub open spec fn last_false(l: Seq<bool>, hi: int) -> int
    decreases hi,
{
    if hi <= 0 { -1 } else if !l[hi - 1] { hi - 1 } else { last_false(l, hi - 1) }
}

proof fn lemma_last_false(l: Seq<bool>, hi: int, lo: int)
    requires 0 <= lo <= hi <= l.len(), exists|i: int| lo <= i < hi && !#[trigger] l[i],
    ensures
        lo <= last_false(l, hi) < hi,
        !l[last_false(l, hi)],
        forall|i: int| last_false(l, hi) < i < hi ==> #[trigger] l[i],
    decreases hi,
{
    if l[hi - 1] {
        lemma_last_false(l, hi - 1, lo);
    }
}

/// The run loop's invariant at the head of every iteration (roadmap 14c
/// (iii); `step::run_loop` keeps it, and Verus checks it there at every
/// iteration). `log` is the reads of the preemption word so far
/// (`view::ReadLog`), `lf` the index of the last read that found no
/// request (-1: none), `tm` the machine the iteration of that read left
/// (the machine the run started from if none), `tr` the states at the
/// heads of the iterations since then (`tr[0]` is `tm`'s, the last the
/// current machine `m`'s, consecutive ones a step of `step::advances`),
/// `nd` the double operators' retries among those iterations
/// (`step::dretry`), `xf` whether one of them ran a task transfer. Unless a
/// transfer ran: the instructions those iterations executed and the current
/// `psi` add up to at most `psi` of `tm`, and the iterations and the
/// current `mu` to at most `mu` of `tm` plus the retries.
pub open spec fn run_inv(p: &Program, log: Seq<bool>, lf: int, tr: Seq<State2>, tm: Machine, nd: int, xf: bool,
    m: Machine) -> bool
{
    let ap = p.ap@;
    &&& -1 <= lf < log.len()
    &&& lf >= 0 ==> !log[lf]
    &&& forall|i: int| lf < i < log.len() ==> #[trigger] log[i]
    &&& tm.inv(p)
    &&& tr.len() >= 1
    &&& tr[0] == tm.g@
    &&& tr.last() == m.g@
    &&& forall|i: int| 0 <= i < tr.len() - 1 ==> #[trigger] advances(ap, tr[i], tr[i + 1])
    &&& 0 <= nd <= tr.len() - 1
    &&& !xf ==> instr_steps(ap, tr, tr.len() - 1) + psi(ap, m.g@) <= psi(ap, tm.g@)
    &&& !xf ==> tr.len() - 1 + mu(p, m) <= mu(p, tm) + nd
    &&& run_inv_tasks(p, tr, tm, nd, m)
}

/// The run loop's measure over all tasks: twice `cpu_tasks::gpsi`, plus
/// one while the machine lacks the room its instruction checks.
pub open spec fn gmu(p: &Program, m: Machine) -> int {
    2 * crate::cpu_tasks::gpsi(p.ap@, m.g@) + if retry_room(p, m) { 0int } else { 1int }
}

/// The part of `run_inv` over all tasks (branch proofs/cpu-transfers; no
/// task-transfer exception): the instructions the iterations since `tm`
/// executed and the current `gpsi` add up to at most `gpsi` of `tm`, and
/// the iterations and the current `gmu` to at most `gmu` of `tm` plus the
/// retries. Opaque: the run loop only passes it on.
#[verifier::opaque]
pub open spec fn run_inv_tasks(p: &Program, tr: Seq<State2>, tm: Machine, nd: int, m: Machine) -> bool {
    let ap = p.ap@;
    &&& instr_steps(ap, tr, tr.len() - 1) + crate::cpu_tasks::gpsi(ap, m.g@) <= crate::cpu_tasks::gpsi(ap, tm.g@)
    &&& tr.len() - 1 + gmu(p, m) <= gmu(p, tm) + nd
}

/// A calm iteration from a machine with the invariant (task transfers
/// included): only collections (and stack growth) happened and `gmu`
/// decreases, except for a double operator's retry, which does not
/// increase it; or an instruction ran and `gpsi` strictly decreases.
pub proof fn lemma_calm_gmu(p: &Program, m0: Machine, m1: Machine)
    requires m0.inv(p), calm(p, m0, m1),
    ensures
        crate::cpu_tasks::gpsi(p.ap@, m1.g@) <= crate::cpu_tasks::gpsi(p.ap@, m0.g@),
        gc_steps(p.ap@, m0.g@, m1.g@)
            || crate::cpu_tasks::gpsi(p.ap@, m1.g@) < crate::cpu_tasks::gpsi(p.ap@, m0.g@),
        gmu(p, m1) <= gmu(p, m0),
        gmu(p, m1) < gmu(p, m0) || dretry(p, m0, m1),
{
    let ap = p.ap@;
    let c = p.cert@;
    let t = p.trusted@;
    let g0 = m0.g@;
    let g1 = m1.g@;
    lemma_small(p, &m0);
    crate::cpu_tasks::lemma_wf_rtask(ap, c, g0);
    if grew(p, m0, m1) || dretry(p, m0, m1) {
        crate::cpu_tasks::lemma_gc_tasks(ap, g0, g1);
    } else {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] ran_around(ap, g0, ga, gb, g1);
        let o = choose|o: Outcome2| #[trigger] outcome(ap, ga, o) && continues(o, gb);
        assert(toit_spec::v2::sound::accepted(ap, c));
        toit_spec::v2::gc::lemma_gc_steps_wf(ap, c, g0, ga);
        crate::cpu_tasks::lemma_gc_tasks(ap, g0, ga);
        lemma_gc_psi(ap, g0, ga);
        lemma_gc_psi(ap, gb, g1);
        assert(cur_op(ap, ga) == cur_op(ap, g0));
        if transfer(ap, ga) {
            crate::cpu_tasks::lemma_transfer_tasks(ap, c, t, ga, o, gb);
        } else {
            if nonread_op(cur_op(ap, g0)) {
                lemma_instr_facts(ap, c, t, ga);
                lemma_nonread_outcome(ap, ga, o, gb);
            }
            assert(!checked_point(ap, ga, gb));
            crate::cpu_tasks::lemma_step_tasks(ap, c, t, ga, o, gb);
        }
        crate::cpu_tasks::lemma_gc_tasks(ap, gb, g1);
    }
}

/// The start of a run.
pub proof fn lemma_run_init(p: &Program, log: Seq<bool>, m: Machine)
    requires m.inv(p), log.len() == 0,
    ensures run_inv(p, log, -1, seq![m.g@], m, 0, false, m),
{
    assert(instr_steps(p.ap@, seq![m.g@], 0) == 0);
    assert(run_inv_tasks(p, seq![m.g@], m, 0, m)) by { reveal(run_inv_tasks); }
}

proof fn lemma_instr_steps_push(ap: Program2, tr: Seq<State2>, s: State2, n: int)
    requires 0 <= n < tr.len(),
    ensures instr_steps(ap, tr.push(s), n) == instr_steps(ap, tr, n),
    decreases n,
{
    if n > 0 {
        lemma_instr_steps_push(ap, tr, s, n - 1);
        assert(tr.push(s)[n - 1] == tr[n - 1] && tr.push(s)[n] == tr[n]);
    }
}

proof fn lemma_instr_steps_nonneg(ap: Program2, tr: Seq<State2>, n: int)
    ensures instr_steps(ap, tr, n) >= 0,
    decreases n,
{
    if n > 0 { lemma_instr_steps_nonneg(ap, tr, n - 1); }
}

/// One iteration of the run loop that continues (`Next`) keeps `run_inv`:
/// a read found no request (the count starts again from the machine it
/// leaves), or it is calm (`step::read_post`).
pub proof fn lemma_run_step(p: &Program, l0: Seq<bool>, lf: int, tr: Seq<State2>, tm: Machine, nd: int, xf: bool,
    m0: Machine, l1: Seq<bool>, m1: Machine) -> (res: (int, Seq<State2>, Machine, int, bool))
    requires
        run_inv(p, l0, lf, tr, tm, nd, xf, m0),
        m0.inv(p),
        step_post(p, m0, m1, Ctl::Next),
        read_post(p, m0, m1, l0, l1, Ctl::Next),
    ensures run_inv(p, l1, res.0, res.1, res.2, res.3, res.4, m1),
{
    let ap = p.ap@;
    if new_false(l0, l1) {
        lemma_last_false(l1, l1.len() as int, l0.len() as int);
        let lf2 = last_false(l1, l1.len() as int);
        assert(instr_steps(ap, seq![m1.g@], 0) == 0);
        assert(run_inv_tasks(p, seq![m1.g@], m1, 0, m1)) by { reveal(run_inv_tasks); }
        (lf2, seq![m1.g@], m1, 0, false)
    } else {
        assert forall|i: int| lf < i < l1.len() implies #[trigger] l1[i] by {
            if i < l0.len() { assert(l1[i] == l0[i]); }
        }
        if lf >= 0 { assert(l1[lf] == l0[lf]); }
        lemma_calm_mu(p, m0, m1);
        let tr2 = tr.push(m1.g@);
        let n = tr.len() - 1;
        lemma_instr_steps_push(ap, tr, m1.g@, n);
        assert(tr2[n] == m0.g@ && tr2[n + 1] == m1.g@);
        assert(instr_steps(ap, tr2, n + 1) == instr_steps(ap, tr, n)
            + if gc_steps(ap, m0.g@, m1.g@) { 0int } else { 1int });
        assert forall|i: int| 0 <= i < tr2.len() - 1 implies #[trigger] advances(ap, tr2[i], tr2[i + 1]) by {
            if i < n { assert(tr2[i] == tr[i] && tr2[i + 1] == tr[i + 1]); }
        }
        let xf2 = xf || transferred(ap, m0.g@, m1.g@);
        let nd2 = if dretry(p, m0, m1) { nd + 1 } else { nd };
        assert(run_inv_tasks(p, tr2, tm, nd2, m1)) by {
            reveal(run_inv_tasks);
            lemma_calm_gmu(p, m0, m1);
        }
        (lf, tr2, tm, nd2, xf2)
    }
}

/// THEOREM (the run loop's preemption bound; docs/sandbox-guarantee.md,
/// clause 8, roadmap 14c). At the head of every iteration of
/// `step::run_loop`, for an accepted program, its invariant `run_inv`
/// holds (Verus checks the loop invariant), so: every read of the
/// preemption word after the last one that found no request (index `lf`)
/// found a request; and unless a task transfer ran since, the iterations
/// since the one that made that read (they start at machine `tm`) executed
/// at most `psi(tm) <= frames * (4C + 3) + (C + 1) * stack` instructions
/// (`cpu::instr_steps`: steps that are not collections only; `C` the
/// bytecodes' length, `frames`, `stack` those of `tm`), and number at most
/// `2 * psi(tm) + 1` plus the double operators' retries (`step::dretry`).
/// The iteration that made the read executes at most one instruction after
/// it (every iteration executes at most one: `step::step_post`).
pub proof fn theorem_run_bounded(p: &Program, log: Seq<bool>, lf: int, tr: Seq<State2>, tm: Machine, nd: int,
    xf: bool, m: Machine)
    requires run_inv(p, log, lf, tr, tm, nd, xf, m),
    ensures
        forall|i: int| lf < i < log.len() ==> #[trigger] log[i],
        !xf ==> instr_steps(p.ap@, tr, tr.len() - 1) <= psi(p.ap@, tm.g@),
        !xf ==> tr.len() - 1 <= 2 * psi(p.ap@, tm.g@) + 1 + nd,
        psi(p.ap@, tm.g@) <= tm.g@.frames.len() * (4 * code_len(p.ap@) + 3) + tok_weight(p.ap@) * tm.g@.stack.len(),
{
    lemma_run_bounded(p, log, lf, tr, tm, nd, xf, m);
}

proof fn lemma_run_bounded(p: &Program, log: Seq<bool>, lf: int, tr: Seq<State2>, tm: Machine, nd: int,
    xf: bool, m: Machine)
    requires run_inv(p, log, lf, tr, tm, nd, xf, m),
    ensures
        !xf ==> instr_steps(p.ap@, tr, tr.len() - 1) <= psi(p.ap@, tm.g@),
        !xf ==> tr.len() - 1 <= 2 * psi(p.ap@, tm.g@) + 1 + nd,
        psi(p.ap@, tm.g@) <= tm.g@.frames.len() * (4 * code_len(p.ap@) + 3) + tok_weight(p.ap@) * tm.g@.stack.len(),
{
    lemma_psi_bound(p.ap@, tm.g@);
    lemma_psi_bound(p.ap@, m.g@);
}

/// COROLLARY (preemption, with its hypothesis about the C++). Hypothesis:
/// the scheduler stored the preemption marker when the core had made `j`
/// reads, and every read from then on returns it (the reads at index `j`
/// and later found a request: the store becomes visible to the core's
/// relaxed loads, and nothing clears the word while the core runs; the
/// core itself clears it only right before it returns `RESULT_PREEMPTED`).
/// Then at the head of every later iteration of `step::run_loop` the last
/// read that found no request is before the store (`lf < j`), and unless a
/// task transfer ran, the run has executed at most `psi(tm) <= frames *
/// (4C + 3) + (C + 1) * stack` instructions in at most `2 * psi(tm) + 1 +
/// nd` iterations since the iteration of that read (which executes at most
/// one instruction after the read), where `tm`, the machine that iteration
/// left, is at or before the store: the loop returns before it could run
/// longer. Each instruction makes at most one primitive call.
pub proof fn theorem_run_preempted(p: &Program, log: Seq<bool>, lf: int, tr: Seq<State2>, tm: Machine, nd: int,
    xf: bool, m: Machine, j: int)
    requires
        run_inv(p, log, lf, tr, tm, nd, xf, m),
        0 <= j,
        forall|i: int| j <= i < log.len() ==> #[trigger] log[i],
    ensures
        lf < j,
        !xf ==> instr_steps(p.ap@, tr, tr.len() - 1) <= psi(p.ap@, tm.g@),
        !xf ==> tr.len() - 1 <= 2 * psi(p.ap@, tm.g@) + 1 + nd,
        psi(p.ap@, tm.g@) <= tm.g@.frames.len() * (4 * code_len(p.ap@) + 3) + tok_weight(p.ap@) * tm.g@.stack.len(),
{
    lemma_run_bounded(p, log, lf, tr, tm, nd, xf, m);
    if lf >= j {
        assert(log[lf]);
    }
}

proof fn lemma_run_bounded_tasks(p: &Program, log: Seq<bool>, lf: int, tr: Seq<State2>, tm: Machine, nd: int,
    xf: bool, m: Machine)
    requires run_inv(p, log, lf, tr, tm, nd, xf, m),
    ensures
        instr_steps(p.ap@, tr, tr.len() - 1) <= crate::cpu_tasks::gpsi(p.ap@, tm.g@),
        tr.len() - 1 <= 2 * crate::cpu_tasks::gpsi(p.ap@, tm.g@) + 1 + nd,
        crate::cpu_tasks::gpsi(p.ap@, tm.g@) <= crate::cpu_tasks::tasks_bound(p.ap@, tm.g@),
{
    reveal(run_inv_tasks);
    crate::cpu_tasks::lemma_gpsi_bound(p.ap@, tm.g@);
    crate::cpu_tasks::lemma_gpsi_bound(p.ap@, m.g@);
}

/// THEOREM (the run loop's preemption bound over all tasks; no task-transfer
/// exception). At the head of every iteration of `step::run_loop`, for an
/// accepted program, its invariant `run_inv` holds, so: every read of the
/// preemption word after the last one that found no request (index `lf`)
/// found a request; the iterations since the one that made that read (they
/// start at machine `tm`) executed at most `gpsi(tm)` instructions, task
/// transfers and task creation included, and number at most
/// `2 * gpsi(tm) + 1` plus the double operators' retries (`nd`); and
/// `gpsi(tm) <= tasks_bound(tm) = (4C + 3 + fw) * F + (C + 1) * W + fw * T`
/// (`fw = 8C + 7`; `F`, `W` the frames and stack words of `tm`'s running
/// task and of every suspended task with frames in `tm`'s heap, `T` the
/// stack objects without frames: tasks that never ran). Tasks created after
/// `tm` need no term: `core.task_new` succeeds only in a frame of arity 1
/// above the bottom frame and returns from it, which pays the new task's
/// `fw`. (Strengthens `theorem_run_bounded`.)
pub proof fn theorem_run_bounded_tasks(p: &Program, log: Seq<bool>, lf: int, tr: Seq<State2>, tm: Machine, nd: int,
    xf: bool, m: Machine)
    requires run_inv(p, log, lf, tr, tm, nd, xf, m),
    ensures
        forall|i: int| lf < i < log.len() ==> #[trigger] log[i],
        instr_steps(p.ap@, tr, tr.len() - 1) <= crate::cpu_tasks::gpsi(p.ap@, tm.g@),
        tr.len() - 1 <= 2 * crate::cpu_tasks::gpsi(p.ap@, tm.g@) + 1 + nd,
        crate::cpu_tasks::gpsi(p.ap@, tm.g@) <= crate::cpu_tasks::tasks_bound(p.ap@, tm.g@),
{
    lemma_run_bounded_tasks(p, log, lf, tr, tm, nd, xf, m);
}

/// COROLLARY (preemption over all tasks, with the hypothesis about the C++
/// of `theorem_run_preempted`). If every read at index `j` or later found a
/// request, then at the head of every later iteration of `step::run_loop`
/// the last read that found no request is before the store (`lf < j`), and
/// the run has executed at most `gpsi(tm) <= tasks_bound(tm)` instructions
/// in at most `2 * gpsi(tm) + 1 + nd` iterations since the iteration of
/// that read, task transfers included. (Strengthens
/// `theorem_run_preempted`: no task-transfer exception.)
pub proof fn theorem_run_preempted_tasks(p: &Program, log: Seq<bool>, lf: int, tr: Seq<State2>, tm: Machine, nd: int,
    xf: bool, m: Machine, j: int)
    requires
        run_inv(p, log, lf, tr, tm, nd, xf, m),
        0 <= j,
        forall|i: int| j <= i < log.len() ==> #[trigger] log[i],
    ensures
        lf < j,
        instr_steps(p.ap@, tr, tr.len() - 1) <= crate::cpu_tasks::gpsi(p.ap@, tm.g@),
        tr.len() - 1 <= 2 * crate::cpu_tasks::gpsi(p.ap@, tm.g@) + 1 + nd,
        crate::cpu_tasks::gpsi(p.ap@, tm.g@) <= crate::cpu_tasks::tasks_bound(p.ap@, tm.g@),
{
    lemma_run_bounded_tasks(p, log, lf, tr, tm, nd, xf, m);
    if lf >= j {
        assert(log[lf]);
    }
}

} // verus!
