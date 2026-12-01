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

//! Work between repeat points (docs/sandbox-guarantee.md, "CPU: work
//! between repeat points").
//!
//! A run of the core is a sequence of steps of `step::advances` (the
//! relation `run_loop`'s invariant and every handler's `step_post` use).
//! Code runs again only through a few kinds of steps, the repeat points:
//! a step that pushes a frame (every call), a tail call (the top frame is
//! replaced), a step of a backward-jumping instruction that keeps the
//! frames (BRANCH_BACK*, LOOP_REPEAT, LOOP_ARRAY, UNWIND), and the task
//! primitive `core.task_transfer` (the machine continues in another task).
//! Every other step moves the top frame forward or pops frames, and so
//! strictly decreases `work` (the frames' remaining positions, a frame
//! weighing more than any move inside a method); collections keep it.
//!
//! * `theorem_cpu_step`: every transition of a well-formed state of an
//!   accepted program is a repeat point or strictly decreases `work`.
//! * `theorem_cpu_quiet`: along any sequence of the run relation without a
//!   repeat point (`quiet` steps, collections allowed), at most
//!   `work(tr[0]) <= frames * (2C + 1)` steps execute an instruction
//!   (`C` the length of the program's bytecodes).
//! * Since branch fix/loop-preemption, `theorem_cpu_step_checked` /
//!   `theorem_cpu_quiet_checked` (the loop steps call), and since branch
//!   proofs/cpu-gaps `theorem_cpu_step_bounded` / `theorem_cpu_quiet_bounded`
//!   (a backward UNWIND consumes an own token, `cpu_tokens.rs`: the only
//!   unchecked point left is the task transfer) and `theorem_transfer_step`
//!   (a transfer saves the running task and resumes a task below the
//!   measure of its saved state).
//!
//! Which repeat points the core checks the preemption flag at is a fact
//! about its handlers, not stated here (the flag has no contract,
//! `view::Preemption`): calls and tail calls (`calls::push_call`,
//! `rcalls::call_fast`, `tail.rs`, `machine::preempt_point`) and the
//! BRANCH_BACK opcodes do; LOOP_REPEAT, LOOP_ARRAY, UNWIND and the task
//! primitives do not (docs/sandbox-guarantee.md lists the consequences).
//!
//! Proof only: no executable code, no assumption. This file is not an
//! input of the verification epoch (verified/verification-epoch.cmake),
//! like readonly.rs and process.rs.

use vstd::prelude::*;
use crate::step::*;
use toit_spec::types::{Value, Frame, Unwind};
use toit_spec::v2::types::{State2, Program2, Outcome2, Halt2};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::spec as sp;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::types::p1;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::bytecodes::*;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::sound::{wf, fbci, cur_op};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::verifier::{accepts, Cert, PRIM_TASK_TRANSFER};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::theorem::{completion, continues, outcome};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim::{completes, raised, raised_gc, raised_now, with_heap2, resource_throw,
    resource_state, prim_returns, prim_complete, prim_success, prim_failure, task_step, task_new_step,
    machine_completed, prim_missing, prim_denied};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::gc::{gc_steps, gc_shape, lemma_gc_steps_shape, lemma_gc_steps_trans};

verus! {

// ---------------------------------------------------------------------------
// The statement.

/// The first `n` frames of `a` and `b` agree.
pub open spec fn same_upto(a: Seq<Frame>, b: Seq<Frame>, n: int) -> bool {
    forall|i: int| 0 <= i < n ==> #[trigger] a[i] == b[i]
}

/// The top frame moves forward: same frames, a larger bci.
pub open spec fn forward(s: State2, s2: State2) -> bool {
    &&& s2.frames.len() == s.frames.len()
    &&& same_upto(s2.frames, s.frames, s.frames.len() as int)
    &&& s2.bci > s.bci
}

/// Frames are popped: the frames of `s2` are a strict prefix of those of
/// `s` (returns, unwinding, the end of a try block).
pub open spec fn pops(s: State2, s2: State2) -> bool {
    &&& s2.frames.len() < s.frames.len()
    &&& same_upto(s2.frames, s.frames, s2.frames.len() as int)
}

/// A frame is pushed (a call, a block call, a try block, a lazy global's
/// initializer).
pub open spec fn pushes(s: State2, s2: State2) -> bool {
    &&& s2.frames.len() == s.frames.len() + 1
    &&& same_upto(s2.frames, s.frames, s.frames.len() as int)
}

/// The tail calls: INVOKE_STATIC_TAIL, INVOKE_LAMBDA_TAIL,
/// INVOKE_INITIALIZER_TAIL.
pub open spec fn tail_op(op: u8) -> bool {
    op == INVOKE_STATIC_TAIL || op == INVOKE_LAMBDA_TAIL || op == INVOKE_INITIALIZER_TAIL
}

/// The instructions that may move their frame backward: the BRANCH_BACK
/// opcodes, the loop steps, and UNWIND (a pending branch to its own frame).
pub open spec fn back_op(op: u8) -> bool {
    ||| (BRANCH_BACK <= op && op <= BRANCH_BACK_IF_NOT_NULL)
    ||| op == BRANCH_BACK_S
    ||| op == LOOP_REPEAT
    ||| op == LOOP_ARRAY
    ||| op == UNWIND
}

/// The step from `s` is the task primitive `core.task_transfer`.
pub open spec fn transfer(p: Program2, s: State2) -> bool {
    sp::step(p, s) == Outcome2::Primitive(s, 0u8, PRIM_TASK_TRANSFER as u16)
}

/// A repeat point: a step after which code that already ran may run
/// again. A frame push, a tail call (the top frame replaced), a
/// backward-jumping instruction that keeps the frames, or a task transfer.
pub open spec fn repeat_point(p: Program2, s: State2, s2: State2) -> bool {
    ||| pushes(s, s2)
    ||| (tail_op(cur_op(p, s)) && s2.frames.len() == s.frames.len()
            && same_upto(s2.frames, s.frames, s.frames.len() - 1))
    ||| (back_op(cur_op(p, s)) && s2.frames.len() == s.frames.len()
            && same_upto(s2.frames, s.frames, s.frames.len() as int))
    ||| transfer(p, s)
}

/// The length of the program's bytecodes.
pub open spec fn code_len(p: Program2) -> int {
    p.bytecodes.len() as int
}

/// The position frame `fi` continues at (`v2::sound::fbci`: the top
/// frame's bci, else the return address of the frame above), clamped to
/// `0..=C`.
pub open spec fn wpos(p: Program2, s: State2, fi: int) -> int {
    let b = fbci(s, fi);
    if b < 0 { 0 } else if b > code_len(p) { code_len(p) } else { b }
}

/// The weight of frame `fi`: `C + 1` for the frame, plus what remains of
/// the code after its position. A frame outweighs any move inside one.
pub open spec fn fwork(p: Program2, s: State2, fi: int) -> int {
    code_len(p) + 1 + (code_len(p) - wpos(p, s, fi))
}

/// The weights of the first `n` frames.
pub open spec fn work_upto(p: Program2, s: State2, n: int) -> int
    decreases n,
{
    if n <= 0 { 0 } else { work_upto(p, s, n - 1) + fwork(p, s, n - 1) }
}

/// The work measure: the weights of all frames.
pub open spec fn work(p: Program2, s: State2) -> int {
    work_upto(p, s, s.frames.len() as int)
}

// ---------------------------------------------------------------------------
// The measure.

proof fn lemma_fwork_range(p: Program2, s: State2, fi: int)
    ensures code_len(p) + 1 <= fwork(p, s, fi) <= 2 * code_len(p) + 1,
{
}

proof fn lemma_work_upto_range(p: Program2, s: State2, n: int)
    requires n >= 0,
    ensures n * (code_len(p) + 1) <= work_upto(p, s, n) <= n * (2 * code_len(p) + 1),
    decreases n,
{
    if n > 0 {
        lemma_work_upto_range(p, s, n - 1);
        lemma_fwork_range(p, s, n - 1);
        assert(n * (code_len(p) + 1) == (n - 1) * (code_len(p) + 1) + (code_len(p) + 1)) by (nonlinear_arith);
        assert(n * (2 * code_len(p) + 1) == (n - 1) * (2 * code_len(p) + 1) + (2 * code_len(p) + 1))
            by (nonlinear_arith);
    }
}

/// The bound: `work(s) <= frames * (2C + 1)`.
pub proof fn lemma_work_bound(p: Program2, s: State2)
    ensures 0 <= work(p, s) <= s.frames.len() * (2 * code_len(p) + 1),
{
    lemma_work_upto_range(p, s, s.frames.len() as int);
    assert(0 <= s.frames.len() * (code_len(p) + 1)) by (nonlinear_arith);
}

/// Frames with the same position have the same weights.
proof fn lemma_work_upto_eq(p: Program2, s: State2, s2: State2, n: int)
    requires forall|fi: int| 0 <= fi < n ==> #[trigger] wpos(p, s, fi) == wpos(p, s2, fi),
    ensures work_upto(p, s, n) == work_upto(p, s2, n),
    decreases n,
{
    if n > 0 {
        lemma_work_upto_eq(p, s, s2, n - 1);
        assert(wpos(p, s, n - 1) == wpos(p, s2, n - 1));
    }
}

/// Moving the top frame forward from a bci inside the code decreases the
/// work.
pub proof fn lemma_forward_work(p: Program2, s: State2, s2: State2)
    requires forward(s, s2), s.frames.len() > 0, (s.bci as int) < code_len(p),
    ensures work(p, s2) < work(p, s),
{
    let n = s.frames.len() as int;
    assert forall|fi: int| 0 <= fi < n - 1 implies #[trigger] wpos(p, s, fi) == wpos(p, s2, fi) by {
        assert(s2.frames[fi + 1] == s.frames[fi + 1]);
    }
    lemma_work_upto_eq(p, s, s2, n - 1);
    assert(wpos(p, s, n - 1) == s.bci as int);
    assert(wpos(p, s2, n - 1) > wpos(p, s, n - 1));
}

/// Popping frames decreases the work (whatever the new top's position).
pub proof fn lemma_pops_work(p: Program2, s: State2, s2: State2)
    requires pops(s, s2),
    ensures work(p, s2) < work(p, s),
{
    let n = s.frames.len() as int;
    let m = s2.frames.len() as int;
    lemma_work_upto_range(p, s, n);
    if m == 0 {
        assert(n * (code_len(p) + 1) >= code_len(p) + 1) by (nonlinear_arith) requires n >= 1, code_len(p) >= 0;
    } else {
        assert forall|fi: int| 0 <= fi < m - 1 implies #[trigger] wpos(p, s, fi) == wpos(p, s2, fi) by {
            assert(s2.frames[fi + 1] == s.frames[fi + 1]);
        }
        lemma_work_upto_eq(p, s, s2, m - 1);
        lemma_fwork_range(p, s2, m - 1);
        lemma_fwork_range(p, s, m - 1);
        lemma_fwork_range(p, s, m);
        lemma_work_upto_mono(p, s, m + 1, n);
        assert(work_upto(p, s2, m) == work_upto(p, s2, m - 1) + fwork(p, s2, m - 1));
        assert(work_upto(p, s, m + 1) == work_upto(p, s, m) + fwork(p, s, m));
        assert(work_upto(p, s, m) == work_upto(p, s, m - 1) + fwork(p, s, m - 1));
    }
}

proof fn lemma_work_upto_mono(p: Program2, s: State2, a: int, b: int)
    requires 0 <= a <= b,
    ensures work_upto(p, s, a) <= work_upto(p, s, b),
    decreases b - a,
{
    if a < b {
        lemma_work_upto_mono(p, s, a, b - 1);
        lemma_fwork_range(p, s, b - 1);
    }
}

/// Collections keep the work (they keep the frames and the bci).
pub proof fn lemma_gc_work(p: Program2, s: State2, s2: State2)
    requires gc_steps(p, s, s2),
    ensures work(p, s2) == work(p, s), s2.frames == s.frames, s2.bci == s.bci,
{
    lemma_gc_steps_shape(p, s, s2);
    lemma_work_upto_eq(p, s, s2, s.frames.len() as int);
}

// ---------------------------------------------------------------------------
// The classification of a step.

/// Where a continuing state of a step from `s` can be.
pub open spec fn moves(p: Program2, s: State2, s2: State2) -> bool {
    forward(s, s2) || pops(s, s2) || repeat_point(p, s, s2)
}

/// The step's outcome `o` from `s`: a continuing state moves; a raise is
/// in the instruction's frames (its completion unwinds from there); a
/// PRIMITIVE is in `s` itself.
pub open spec fn out_moves(p: Program2, s: State2, o: Outcome2) -> bool {
    match o {
        Outcome2::Next(s2) => moves(p, s, s2),
        Outcome2::Halt(s2, h) => h is Yield ==> moves(p, s, s2),
        Outcome2::Raise(s2, _) => s2.frames == s.frames,
        Outcome2::Primitive(s2, _, _) => s2 == s,
        Outcome2::Stuck(_) => true,
    }
}

/// What an unwinding from `s` continues in: frames popped, or (a pending
/// branch to the top frame itself) the same frames.
pub open spec fn unwinds_to(s: State2, u: Unwind, s2: State2) -> bool {
    ||| pops(s, s2)
    ||| (u is Branch && sp::unw_target(u) == sp::top_index(s) && s2.frames == s.frames)
}

pub open spec fn unwind_moves(p: Program2, s: State2, u: Unwind) -> bool {
    &&& sp::unwind(p, s, u) is Next ==> unwinds_to(s, u, sp::unwind(p, s, u)->Next_0)
    &&& !(sp::unwind(p, s, u) is Halt && sp::unwind(p, s, u)->Halt_1 is Yield)
}

/// An unwinding pops frames, unless it completes a branch in the top frame.
pub broadcast proof fn lemma_unwind_moves(p: Program2, s: State2, u: Unwind)
    ensures
        #[trigger] sp::unwind(p, s, u) is Next ==> unwinds_to(s, u, sp::unwind(p, s, u)->Next_0),
        !(sp::unwind(p, s, u) is Halt && sp::unwind(p, s, u)->Halt_1 is Yield),
        !(sp::unwind(p, s, u) is Raise), !(sp::unwind(p, s, u) is Primitive),
    decreases s.frames.len(),
{
    if s.frames.len() > 0 && !(sp::top(s).base as int > s.stack.len()) && sp::unw_target(u) != sp::top_index(s)
        && !sp::top(s).handler {
        lemma_unwind_moves(p, sp::pop_frame(s), u);
    }
}

/// The instruction facts the classification needs (all about the frames,
/// the bci and the program, so collections keep them): the instruction
/// lies in its method, and HASH_FIND's miss target is ahead.
pub open spec fn instr_facts(p: Program2, s: State2) -> bool {
    &&& sp::instruction_ok(p, s)
    &&& !is_twin(cur_op(p, s))
    &&& p.bytecodes.len() < 0x1000_0000
    &&& (cur_op(p, s) == HASH_FIND ==> toit_spec::spec_common::u16_at(p1(p), s.bci + 1) > 0)
    &&& (toit_spec::v2::verifier::is_loop(cur_op(p, s)) ==> loop_target_call(p, s))
}

/// The target of the loop step at the bci: the distance is its first operand.
pub open spec fn loop_target(p: Program2, s: State2) -> int {
    s.bci - toit_spec::spec_common::u16_at(p1(p), s.bci + 1)
}

/// The loop step's target lies in its method and is an INVOKE_BLOCK
/// (`verifier::loop_calls`, checked by the verifier since branch
/// fix/loop-preemption).
pub open spec fn loop_target_call(p: Program2, s: State2) -> bool {
    let t = loop_target(p, s);
    &&& sp::info(p, sp::top(s).method as int).entry <= t
    &&& base_op(p.bytecodes[t]) == INVOKE_BLOCK
}

/// A well-formed state of an accepted program has the instruction facts.
pub proof fn lemma_instr_facts(p: Program2, c: Cert, trusted: bool, s: State2)
    requires accepts(p, c, trusted), wf(p, c, s),
    ensures instr_facts(p, s),
{
    toit_spec::v2::sound_instr::lemma_instr(p, c, trusted, s);
    toit_spec::v2::sound_instr::lemma_instr_twin(p, c, trusted, s);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_step_local(p: Program2, s: State2)
    requires instr_facts(p, s), toit_spec::v2::sound_instr::fam_local(cur_op(p, s)),
    ensures out_moves(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_step_field(p: Program2, s: State2)
    requires instr_facts(p, s), toit_spec::v2::sound_instr::fam_field(cur_op(p, s)),
    ensures out_moves(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_step_block(p: Program2, s: State2)
    requires instr_facts(p, s), toit_spec::v2::sound_instr::fam_block(cur_op(p, s)),
    ensures out_moves(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_step_call(p: Program2, s: State2)
    requires instr_facts(p, s), toit_spec::v2::sound_instr::fam_call(cur_op(p, s)),
    ensures out_moves(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_step_virtual(p: Program2, s: State2)
    requires instr_facts(p, s), toit_spec::v2::sound_instr::fam_virtual(cur_op(p, s)),
    ensures out_moves(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_step_tail(p: Program2, s: State2)
    requires instr_facts(p, s), toit_spec::v2::sound_instr::fam_tail(cur_op(p, s)),
    ensures out_moves(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_step_unwind(p: Program2, s: State2)
    requires instr_facts(p, s), toit_spec::v2::sound_instr::fam_unwind(cur_op(p, s)),
    ensures out_moves(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_step_prim(p: Program2, s: State2)
    requires instr_facts(p, s), toit_spec::v2::sound_instr::fam_prim(cur_op(p, s)),
    ensures out_moves(p, s, sp::step(p, s)),
{
    broadcast use lemma_unwind_moves;
    reveal(sp::step);
}

/// Every outcome of the step function moves (`out_moves`).
pub proof fn lemma_step_moves(p: Program2, s: State2)
    requires instr_facts(p, s),
    ensures out_moves(p, s, sp::step(p, s)),
{
    let op = cur_op(p, s);
    toit_spec::v2::sound_instr::lemma_families(op);
    if toit_spec::v2::sound_instr::fam_local(op) { lemma_step_local(p, s); }
    else if toit_spec::v2::sound_instr::fam_field(op) { lemma_step_field(p, s); }
    else if toit_spec::v2::sound_instr::fam_block(op) { lemma_step_block(p, s); }
    else if toit_spec::v2::sound_instr::fam_call(op) { lemma_step_call(p, s); }
    else if toit_spec::v2::sound_instr::fam_virtual(op) { lemma_step_virtual(p, s); }
    else if toit_spec::v2::sound_instr::fam_tail(op) { lemma_step_tail(p, s); }
    else if toit_spec::v2::sound_instr::fam_unwind(op) { lemma_step_unwind(p, s); }
    else { lemma_step_prim(p, s); }
}

// ---------------------------------------------------------------------------
// The completions: raises, primitive calls, resource throws.

/// A raise from a state with the frames of `s` (completed by `raised`: the
/// exception is thrown) continues with frames popped.
pub proof fn lemma_raised_pops(p: Program2, s: State2, s1: State2, v: Value, o: Outcome2)
    requires s1.frames == s.frames, raised(p, s1, v, o),
    ensures
        o is Next ==> pops(s, o->Next_0),
        !(o is Halt && o->Halt_1 is Yield),
{
    broadcast use lemma_unwind_moves;
    if raised_gc(p, s1, v, o) {
        reveal(raised_gc);
        let s3 = choose|s3: State2| #[trigger] gc_steps(p, s1, s3) && toit_spec::v2::gc::kept(s1.heap, v)
            && raised_now(p, s3, v, o);
        lemma_gc_steps_shape(p, s1, s3);
    }
}

/// Unwinding past a try block (the top frame, flagged) that is not the
/// unwinding's target enters the finally code of the frame below at the
/// try block's return address.
pub broadcast proof fn lemma_try_unwind(p: Program2, s0: State2, u: Unwind)
    requires s0.frames.len() > 0, sp::top(s0).handler, sp::unw_target(u) != sp::top_index(s0),
    ensures
        #[trigger] sp::unwind(p, s0, u) is Next ==> {
            let s2 = sp::unwind(p, s0, u)->Next_0;
            &&& s2.frames == sp::pop_frame(s0).frames
            &&& s2.bci == sp::top(s0).ret
        },
{
}

/// A resource throw (`resource_throw`) continues with frames popped, in
/// the TRY's frame after the TRY (at a TRY: the error is thrown in the try
/// block, whose finally code then runs), or with a call (the fallback of a
/// double operator).
proof fn lemma_resource_moves(p: Program2, s: State2, o1: Outcome2, o: Outcome2, s2: State2)
    requires instr_facts(p, s), resource_throw(p, s, o1), completes(p, o1, o), continues(o, s2),
    ensures moves(p, s, s2),
{
    broadcast use lemma_unwind_moves, lemma_try_unwind;
    let s0 = resource_state(p, s);
    let b = s.bci as int;
    if 0 <= b < p.bytecodes.len() && base_op(p.bytecodes[b]) == TRY && sp::op_try(p, s) is Next
        && (sp::op_try(p, s)->Next_0).stack.len() < 0x4000_0000 && (sp::op_try(p, s)->Next_0).frames.len() < 0x4000_0000 {
        // The try block's frame, flagged, returning after the TRY.
        assert(s0.frames.len() == s.frames.len() + 1);
        assert(same_upto(s0.frames, s.frames, s.frames.len() as int));
        assert(sp::top(s0).handler && sp::top(s0).ret == s.bci + 1);
        let n = s.frames.len() as int;
        assert(sp::pop_frame(s0).frames.len() == n);
        assert(same_upto(sp::pop_frame(s0).frames, s.frames, n));
        match o1 {
            Outcome2::Raise(s1, v) => {
                if raised_gc(p, s1, v, o) {
                    reveal(raised_gc);
                    let s3 = choose|s3: State2| #[trigger] gc_steps(p, s1, s3) && toit_spec::v2::gc::kept(s1.heap, v)
                        && raised_now(p, s3, v, o);
                    lemma_gc_steps_shape(p, s1, s3);
                }
            },
            _ => {},
        }
    } else {
        assert(s0 == s);
        match o1 {
            Outcome2::Raise(s1, v) => { lemma_raised_pops(p, s, s1, v, o); },
            _ => {},
        }
    }
}

/// A completion of a PRIMITIVE step (in `s`) continues after the
/// instruction (a failure), with frames popped (a return or a thrown
/// error), or, for `core.task_transfer`, in another task.
proof fn lemma_completion_moves(p: Program2, s: State2, module: u8, index: u16, o1: Outcome2, o: Outcome2,
    s2: State2)
    requires
        instr_facts(p, s),
        sp::step(p, s) == Outcome2::Primitive(s, module, index),
        completion(p, s, module, index, o1),
        completes(p, o1, o),
        continues(o, s2),
    ensures moves(p, s, s2) || transfer(p, s),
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
                assert(moves(p, s, s2));
            } else if exists|h2: Seq<toit_spec::types::HeapObj>, r: toit_spec::v2::prim::PrimRet|
                #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r) {
                let (h2, r) = choose|h2: Seq<toit_spec::types::HeapObj>, r: toit_spec::v2::prim::PrimRet|
                    #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r);
                assert(moves(p, s, s2));
            } else {
                assert(machine_completed(module, index) && o1 == task_step(p, s, index));
                if index as int != toit_spec::v2::verifier::PRIM_TASK_NEW {
                    assert(index == PRIM_TASK_TRANSFER as u16);
                    assert(transfer(p, s));
                } else {
                    assert(moves(p, s, s2));
                }
            }
        },
    }
}

/// Every transition from a state with the instruction facts moves, or the
/// step is a task transfer.
pub proof fn lemma_outcome_moves(p: Program2, s: State2, o: Outcome2, s2: State2)
    requires instr_facts(p, s), outcome(p, s, o), continues(o, s2),
    ensures moves(p, s, s2) || transfer(p, s),
{
    lemma_step_moves(p, s);
    if completes(p, sp::step(p, s), o) {
        match sp::step(p, s) {
            Outcome2::Raise(s1, v) => { lemma_raised_pops(p, s, s1, v, o); },
            _ => {},
        }
    } else if exists|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o) {
        let o1 = choose|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o);
        lemma_resource_moves(p, s, o1, o, s2);
    } else {
        match sp::step(p, s) {
            Outcome2::Primitive(s1, module, index) => {
                let o1 = choose|o1: Outcome2| #[trigger] completion(p, s1, module, index, o1) && completes(p, o1, o);
                lemma_completion_moves(p, s, module, index, o1, o, s2);
            },
            _ => {},
        }
    }
}

// ---------------------------------------------------------------------------
// The theorems.

/// THEOREM (work between repeat points, one step). Every transition of a
/// well-formed state of an accepted program is a repeat point
/// (`repeat_point`: a frame push, a tail call, a BRANCH_BACK, LOOP_REPEAT,
/// LOOP_ARRAY or UNWIND that keeps the frames, or `core.task_transfer`) or
/// moves the top frame forward or pops frames, and then strictly decreases
/// `work`.
pub proof fn theorem_cpu_step(p: Program2, c: Cert, trusted: bool, s: State2, o: Outcome2, s2: State2)
    requires accepts(p, c, trusted), wf(p, c, s), outcome(p, s, o), continues(o, s2),
    ensures
        repeat_point(p, s, s2) || forward(s, s2) || pops(s, s2),
        repeat_point(p, s, s2) || work(p, s2) < work(p, s),
{
    lemma_instr_facts(p, c, trusted, s);
    lemma_outcome_moves(p, s, o, s2);
    if !repeat_point(p, s, s2) {
        if forward(s, s2) {
            lemma_forward_work(p, s, s2);
        } else {
            lemma_pops_work(p, s, s2);
        }
    }
}

/// The transition `ga -> gb` around collections from `s` to `s2`, without
/// a repeat point.
pub open spec fn quiet_around(p: Program2, s: State2, ga: State2, gb: State2, s2: State2) -> bool {
    &&& gc_steps(p, s, ga)
    &&& exists|o: Outcome2| #[trigger] outcome(p, ga, o) && continues(o, gb)
    &&& !repeat_point(p, ga, gb)
    &&& gc_steps(p, gb, s2)
}

/// A step of the run relation without a repeat point: collections only
/// (or nothing), or a transition that is not a repeat point with
/// collections before and after it (`lemma_quiet_advances`: every quiet
/// step is a step of `step::advances`).
pub open spec fn quiet(p: Program2, s: State2, s2: State2) -> bool {
    ||| gc_steps(p, s, s2)
    ||| exists|ga: State2, gb: State2| #[trigger] quiet_around(p, s, ga, gb, s2)
}

/// The transition `ga -> gb` around collections from `s` to `s2` is a
/// repeat point.
pub open spec fn repeat_around(p: Program2, s: State2, ga: State2, gb: State2, s2: State2) -> bool {
    &&& gc_steps(p, s, ga)
    &&& exists|o: Outcome2| #[trigger] outcome(p, ga, o) && continues(o, gb)
    &&& repeat_point(p, ga, gb)
    &&& gc_steps(p, gb, s2)
}

/// A quiet step is a step of the run relation.
pub proof fn lemma_quiet_advances(p: Program2, s: State2, s2: State2)
    requires quiet(p, s, s2),
    ensures advances(p, s, s2),
{
    if gc_steps(p, s, s2) {
        lemma_advances_gc_only(p, s, s2);
    } else {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] quiet_around(p, s, ga, gb, s2);
        assert(advances_now(p, ga, gb));
        assert(gc_around(p, s, ga, gb, s2));
    }
}

/// Every step of the run relation from a well-formed state of an accepted
/// program is quiet, or its transition (between collections) is a repeat
/// point.
pub proof fn lemma_advances_quiet(p: Program2, c: Cert, trusted: bool, s: State2, s2: State2)
    requires accepts(p, c, trusted), wf(p, c, s), advances(p, s, s2),
    ensures
        quiet(p, s, s2) || exists|ga: State2, gb: State2| #[trigger] repeat_around(p, s, ga, gb, s2),
{
    toit_spec::v2::gc::lemma_gc_steps_refl(p, s);
    toit_spec::v2::gc::lemma_gc_steps_refl(p, s2);
    if s2 == s {
    } else if exists|o: Outcome2| #[trigger] outcome(p, s, o) && continues(o, s2) {
        if !repeat_point(p, s, s2) {
            assert(quiet_around(p, s, s, s2, s2));
        } else {
            assert(repeat_around(p, s, s, s2, s2));
        }
    } else {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] gc_around(p, s, ga, gb, s2);
        if gb == ga {
            lemma_gc_steps_trans(p, s, ga, s2);
        } else if !repeat_point(p, ga, gb) {
            assert(quiet_around(p, s, ga, gb, s2));
        } else {
            assert(repeat_around(p, s, ga, gb, s2));
        }
    }
}

/// The steps of `tr` (the first `n`) that execute an instruction: not
/// collections only.
pub open spec fn instr_steps(p: Program2, tr: Seq<State2>, n: int) -> int
    decreases n,
{
    if n <= 0 { 0 } else { instr_steps(p, tr, n - 1) + if gc_steps(p, tr[n - 1], tr[n]) { 0int } else { 1int } }
}

proof fn lemma_quiet_chain(p: Program2, c: Cert, trusted: bool, tr: Seq<State2>, n: int)
    requires
        accepts(p, c, trusted),
        1 <= n < tr.len(),
        forall|i: int| 0 <= i < tr.len() ==> #[trigger] wf(p, c, tr[i]),
        forall|i: int| 0 <= i < tr.len() - 1 ==> #[trigger] quiet(p, tr[i], tr[i + 1]),
    ensures instr_steps(p, tr, n) + work(p, tr[n]) <= work(p, tr[0]),
    decreases n,
{
    if n > 1 {
        lemma_quiet_chain(p, c, trusted, tr, n - 1);
    }
    let i = n - 1;
    let a = tr[i];
    let b = tr[i + 1];
    assert(quiet(p, tr[i], tr[i + 1]));
    assert(wf(p, c, tr[i]));
    assert(i + 1 == n);
    if gc_steps(p, a, b) {
        lemma_gc_work(p, a, b);
    } else {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] quiet_around(p, a, ga, gb, b);
        let o = choose|o: Outcome2| #[trigger] outcome(p, ga, o) && continues(o, gb);
        lemma_gc_work(p, a, ga);
        lemma_gc_work(p, gb, b);
        // The instruction facts depend on the frames, the bci and the
        // program only: collections keep them.
        lemma_instr_facts(p, c, trusted, a);
        assert(instr_facts(p, ga));
        lemma_outcome_moves(p, ga, o, gb);
        if forward(ga, gb) {
            lemma_forward_work(p, ga, gb);
        } else {
            lemma_pops_work(p, ga, gb);
        }
        assert(work(p, b) < work(p, a));
    }
    assert(instr_steps(p, tr, n) == instr_steps(p, tr, n - 1) + if gc_steps(p, a, b) { 0int } else { 1int });
    if n == 1 { assert(instr_steps(p, tr, 0) == 0); }
}

/// THEOREM (work between repeat points). Along a sequence of steps of the
/// run relation through well-formed states of an accepted program in which
/// no transition is a repeat point (`quiet`), the steps that execute an
/// instruction number at most `work(tr[0])`, which is at most
/// `frames * (2C + 1)` (`C` the length of the bytecodes, `frames` the
/// frames of `tr[0]`). Every step of the run relation is quiet or passes a
/// repeat point (`lemma_advances_quiet`).
pub proof fn theorem_cpu_quiet(p: Program2, c: Cert, trusted: bool, tr: Seq<State2>)
    requires
        accepts(p, c, trusted),
        tr.len() >= 1,
        forall|i: int| 0 <= i < tr.len() ==> #[trigger] wf(p, c, tr[i]),
        forall|i: int| 0 <= i < tr.len() - 1 ==> #[trigger] quiet(p, tr[i], tr[i + 1]),
    ensures
        instr_steps(p, tr, tr.len() - 1) <= work(p, tr[0]),
        work(p, tr[0]) <= tr[0].frames.len() * (2 * code_len(p) + 1),
{
    lemma_work_bound(p, tr[0]);
    lemma_work_bound(p, tr.last());
    if tr.len() > 1 {
        lemma_quiet_chain(p, c, trusted, tr, tr.len() - 1);
    }
}

// ---------------------------------------------------------------------------
// The loop steps call (branch fix/loop-preemption): with the verifier's rule
// `verifier::loop_calls` (a loop step's target is an INVOKE_BLOCK), a taken
// loop step is no longer a repeat point of its own: the step right after it
// is the block call, which pushes a frame (where the machine checks for
// preemption) or raises, which pops the loop's frame. The measure `phi`
// gives a frame more weight (2C + 2) and credits a state at an INVOKE_BLOCK
// with C + 1, so that the taken loop step decreases it too.

/// The repeat points at which the core reads the preemption word (by
/// inspection of its handlers, docs/sandbox-guarantee.md 1.2): a frame
/// push, a tail call, a BRANCH_BACK opcode keeping the frames.
pub open spec fn checked_point(p: Program2, s: State2, s2: State2) -> bool {
    ||| pushes(s, s2)
    ||| (tail_op(cur_op(p, s)) && s2.frames.len() == s.frames.len()
            && same_upto(s2.frames, s.frames, s.frames.len() - 1))
    ||| (branch_back_op(cur_op(p, s)) && s2.frames.len() == s.frames.len()
            && same_upto(s2.frames, s.frames, s.frames.len() as int))
}

/// The BRANCH_BACK opcodes.
pub open spec fn branch_back_op(op: u8) -> bool {
    (BRANCH_BACK <= op && op <= BRANCH_BACK_IF_NOT_NULL) || op == BRANCH_BACK_S
}

/// The repeat points at which the core reads no preemption word: an UNWIND
/// keeping the frames (a pending branch to its own frame), and the task
/// transfer.
pub open spec fn unchecked_point(p: Program2, s: State2, s2: State2) -> bool {
    ||| (cur_op(p, s) == UNWIND && s2.frames.len() == s.frames.len()
            && same_upto(s2.frames, s.frames, s.frames.len() as int))
    ||| transfer(p, s)
}

/// A frame's weight with the given base `w`.
pub open spec fn fwork_w(p: Program2, s: State2, fi: int, w: int) -> int {
    w + (code_len(p) - wpos(p, s, fi))
}

pub open spec fn work_w_upto(p: Program2, s: State2, n: int, w: int) -> int
    decreases n,
{
    if n <= 0 { 0 } else { work_w_upto(p, s, n - 1, w) + fwork_w(p, s, n - 1, w) }
}

/// The frame weight of `phi`: more than two moves inside a method.
pub open spec fn weight2(p: Program2) -> int {
    2 * code_len(p) + 2
}

pub open spec fn work2(p: Program2, s: State2) -> int {
    work_w_upto(p, s, s.frames.len() as int, weight2(p))
}

/// The state is at an INVOKE_BLOCK.
pub open spec fn at_call(p: Program2, s: State2) -> bool {
    &&& s.frames.len() > 0
    &&& (s.bci as int) < code_len(p)
    &&& cur_op(p, s) == INVOKE_BLOCK
}

/// The measure of the loop-aware theorems.
pub open spec fn phi(p: Program2, s: State2) -> int {
    work2(p, s) - if at_call(p, s) { code_len(p) + 1 } else { 0 }
}

pub proof fn lemma_w_range(p: Program2, s: State2, n: int, w: int)
    requires n >= 0, w >= 0,
    ensures n * w <= work_w_upto(p, s, n, w) <= n * (w + code_len(p)),
    decreases n,
{
    if n > 0 {
        lemma_w_range(p, s, n - 1, w);
        assert(n * w == (n - 1) * w + w) by (nonlinear_arith);
        assert(n * (w + code_len(p)) == (n - 1) * (w + code_len(p)) + (w + code_len(p))) by (nonlinear_arith);
    }
}

pub proof fn lemma_w_eq(p: Program2, s: State2, s2: State2, n: int, w: int)
    requires forall|fi: int| 0 <= fi < n ==> #[trigger] wpos(p, s, fi) == wpos(p, s2, fi),
    ensures work_w_upto(p, s, n, w) == work_w_upto(p, s2, n, w),
    decreases n,
{
    if n > 0 {
        lemma_w_eq(p, s, s2, n - 1, w);
        assert(wpos(p, s, n - 1) == wpos(p, s2, n - 1));
    }
}

proof fn lemma_w_mono(p: Program2, s: State2, a: int, b: int, w: int)
    requires 0 <= a <= b, w >= 0,
    ensures work_w_upto(p, s, a, w) <= work_w_upto(p, s, b, w),
    decreases b - a,
{
    if a < b {
        lemma_w_mono(p, s, a, b - 1, w);
    }
}

/// The bound: `0 <= phi(s) <= frames * (3C + 2)`.
pub proof fn lemma_phi_bound(p: Program2, s: State2)
    ensures 0 <= phi(p, s) <= s.frames.len() * (3 * code_len(p) + 2),
{
    lemma_w_range(p, s, s.frames.len() as int, weight2(p));
    if s.frames.len() > 0 {
        assert(s.frames.len() * weight2(p) >= weight2(p)) by (nonlinear_arith)
            requires s.frames.len() >= 1, weight2(p) >= 0;
    }
}

/// The top frame forward: `work2` decreases.
proof fn lemma_forward_w(p: Program2, s: State2, s2: State2)
    requires forward(s, s2), s.frames.len() > 0, (s.bci as int) < code_len(p),
    ensures work2(p, s2) < work2(p, s),
{
    let n = s.frames.len() as int;
    assert forall|fi: int| 0 <= fi < n - 1 implies #[trigger] wpos(p, s, fi) == wpos(p, s2, fi) by {
        assert(s2.frames[fi + 1] == s.frames[fi + 1]);
    }
    lemma_w_eq(p, s, s2, n - 1, weight2(p));
    assert(wpos(p, s, n - 1) == s.bci as int);
}

/// The same frames, the top frame anywhere: `work2` grows by at most C.
proof fn lemma_moved_w(p: Program2, s: State2, s2: State2)
    requires s2.frames.len() == s.frames.len(), same_upto(s2.frames, s.frames, s.frames.len() as int),
        s.frames.len() > 0,
    ensures work2(p, s2) <= work2(p, s) + code_len(p),
{
    let n = s.frames.len() as int;
    assert forall|fi: int| 0 <= fi < n - 1 implies #[trigger] wpos(p, s, fi) == wpos(p, s2, fi) by {
        assert(s2.frames[fi + 1] == s.frames[fi + 1]);
    }
    lemma_w_eq(p, s, s2, n - 1, weight2(p));
}

/// Frames popped: `work2` decreases by at least C + 2.
proof fn lemma_pops_w(p: Program2, s: State2, s2: State2)
    requires pops(s, s2),
    ensures work2(p, s2) + code_len(p) + 2 <= work2(p, s),
{
    let n = s.frames.len() as int;
    let m = s2.frames.len() as int;
    let w = weight2(p);
    lemma_w_range(p, s, n, w);
    if m == 0 {
        assert(n * w >= w) by (nonlinear_arith) requires n >= 1, w >= 0;
    } else {
        assert forall|fi: int| 0 <= fi < m - 1 implies #[trigger] wpos(p, s, fi) == wpos(p, s2, fi) by {
            assert(s2.frames[fi + 1] == s.frames[fi + 1]);
        }
        lemma_w_eq(p, s, s2, m - 1, w);
        lemma_w_mono(p, s, m + 1, n, w);
        assert(work_w_upto(p, s2, m, w) == work_w_upto(p, s2, m - 1, w) + fwork_w(p, s2, m - 1, w));
        assert(work_w_upto(p, s, m + 1, w) == work_w_upto(p, s, m, w) + fwork_w(p, s, m, w));
        assert(work_w_upto(p, s, m, w) == work_w_upto(p, s, m - 1, w) + fwork_w(p, s, m - 1, w));
    }
}

/// Collections keep `phi`.
pub proof fn lemma_gc_phi(p: Program2, s: State2, s2: State2)
    requires gc_steps(p, s, s2),
    ensures phi(p, s2) == phi(p, s), s2.frames == s.frames, s2.bci == s.bci,
{
    lemma_gc_steps_shape(p, s, s2);
    lemma_w_eq(p, s, s2, s.frames.len() as int, weight2(p));
}

/// The step of a loop step: the same frames, and the bci after the step
/// (not taken) or its target (taken). No raise, no primitive, no halt.
#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_loop_step(p: Program2, s: State2)
    requires instr_facts(p, s), toit_spec::v2::verifier::is_loop(cur_op(p, s)),
    ensures
        sp::step(p, s) is Next ==> {
            let s2 = sp::step(p, s)->Next_0;
            &&& s2.frames == s.frames
            &&& (s2.bci > s.bci || s2.bci as int == loop_target(p, s))
        },
        !(sp::step(p, s) is Raise), !(sp::step(p, s) is Primitive), !(sp::step(p, s) is Halt),
{
    reveal(sp::step);
}

/// Every transition of a loop step: the same frames, forward or to the
/// target.
proof fn lemma_loop_outcome(p: Program2, s: State2, o: Outcome2, s2: State2)
    requires instr_facts(p, s), toit_spec::v2::verifier::is_loop(cur_op(p, s)), outcome(p, s, o), continues(o, s2),
    ensures s2.frames == s.frames, s2.bci > s.bci || s2.bci as int == loop_target(p, s),
{
    lemma_loop_step(p, s);
    if exists|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o) {
        let o1 = choose|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o);
        assert(!toit_spec::v2::prim::grows_stack(p.bytecodes[s.bci as int]));
        assert(false);
    }
}

/// The step of an INVOKE_BLOCK: a frame pushed, or a raise in its frames.
#[verifier::spinoff_prover]
#[verifier::rlimit(200)]
proof fn lemma_block_step(p: Program2, s: State2)
    requires s.frames.len() > 0, (s.bci as int) < code_len(p), cur_op(p, s) == INVOKE_BLOCK,
    ensures
        sp::step(p, s) is Next ==> pushes(s, sp::step(p, s)->Next_0),
        sp::step(p, s) is Raise ==> (sp::step(p, s)->Raise_0).frames == s.frames,
        !(sp::step(p, s) is Primitive), !(sp::step(p, s) is Halt),
{
    reveal(sp::step);
}

/// Every transition of an INVOKE_BLOCK pushes a frame (the block's) or pops
/// frames (a raise: too few arguments, a broken block, stack overflow, out
/// of memory).
pub proof fn lemma_block_outcome(p: Program2, s: State2, o: Outcome2, s2: State2)
    requires s.frames.len() > 0, (s.bci as int) < code_len(p), cur_op(p, s) == INVOKE_BLOCK,
        outcome(p, s, o), continues(o, s2),
    ensures pushes(s, s2) || pops(s, s2),
{
    broadcast use lemma_unwind_moves;
    lemma_block_step(p, s);
    if completes(p, sp::step(p, s), o) {
        match sp::step(p, s) {
            Outcome2::Raise(s1, v) => { lemma_raised_pops(p, s, s1, v, o); },
            _ => {},
        }
    } else if exists|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o) {
        let o1 = choose|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o);
        assert(resource_state(p, s) == s);
        match o1 {
            Outcome2::Raise(s1, v) => { lemma_raised_pops(p, s, s1, v, o); },
            _ => {},
        }
    }
}

/// THEOREM (a loop step is followed by a frame push). For an accepted
/// program, a taken loop step (LOOP_REPEAT or LOOP_ARRAY, any transition
/// that does not move forward) from a well-formed state keeps the frames
/// and goes to an INVOKE_BLOCK, and every transition from there, also
/// after collections, pushes a frame or pops the loop's frame. So every
/// cycle through a loop step passes a frame push.
pub proof fn theorem_loop_calls(p: Program2, c: Cert, trusted: bool, s: State2, o: Outcome2, s2: State2,
    s3: State2, o2: Outcome2, s4: State2)
    requires
        accepts(p, c, trusted), wf(p, c, s),
        toit_spec::v2::verifier::is_loop(cur_op(p, s)),
        outcome(p, s, o), continues(o, s2), !forward(s, s2),
        gc_steps(p, s2, s3), outcome(p, s3, o2), continues(o2, s4),
    ensures
        s2.frames == s.frames, at_call(p, s2),
        pushes(s3, s4) || pops(s, s4),
{
    lemma_instr_facts(p, c, trusted, s);
    lemma_loop_outcome(p, s, o, s2);
    if s2.bci > s.bci {
        assert(same_upto(s2.frames, s.frames, s.frames.len() as int));
        assert(forward(s, s2));
    }
    lemma_gc_steps_shape(p, s2, s3);
    lemma_block_outcome(p, s3, o2, s4);
}

/// THEOREM (work between checked points, one step). Every transition of a
/// well-formed state of an accepted program is a checked point (a frame
/// push, a tail call, a BRANCH_BACK keeping the frames: where the core
/// reads the preemption word), an unchecked point (an UNWIND keeping the
/// frames, `core.task_transfer`), or strictly decreases `phi`. The loop
/// steps are none of these points.
pub proof fn theorem_cpu_step_checked(p: Program2, c: Cert, trusted: bool, s: State2, o: Outcome2, s2: State2)
    requires accepts(p, c, trusted), wf(p, c, s), outcome(p, s, o), continues(o, s2),
    ensures checked_point(p, s, s2) || unchecked_point(p, s, s2) || phi(p, s2) < phi(p, s),
{
    lemma_instr_facts(p, c, trusted, s);
    lemma_cpu_step_checked(p, s, o, s2);
}

proof fn lemma_cpu_step_checked(p: Program2, s: State2, o: Outcome2, s2: State2)
    requires instr_facts(p, s), outcome(p, s, o), continues(o, s2),
    ensures checked_point(p, s, s2) || unchecked_point(p, s, s2) || phi(p, s2) < phi(p, s),
{
    let op = cur_op(p, s);
    assert((s.bci as int) < code_len(p));
    if op == INVOKE_BLOCK {
        lemma_block_outcome(p, s, o, s2);
        if !pushes(s, s2) {
            lemma_pops_w(p, s, s2);
        }
    } else if toit_spec::v2::verifier::is_loop(op) {
        lemma_loop_outcome(p, s, o, s2);
        assert(same_upto(s2.frames, s.frames, s.frames.len() as int));
        if s2.bci > s.bci {
            lemma_forward_w(p, s, s2);
        } else {
            lemma_moved_w(p, s, s2);
            assert(at_call(p, s2));
        }
    } else {
        lemma_outcome_moves(p, s, o, s2);
        if !checked_point(p, s, s2) && !unchecked_point(p, s, s2) {
            assert(!at_call(p, s));
            if forward(s, s2) {
                lemma_forward_w(p, s, s2);
            } else {
                assert(pops(s, s2));
                lemma_pops_w(p, s, s2);
            }
        }
    }
}

/// The transition `ga -> gb` around collections from `s` to `s2` is not a
/// checked or unchecked point.
pub open spec fn quiet2_around(p: Program2, s: State2, ga: State2, gb: State2, s2: State2) -> bool {
    &&& gc_steps(p, s, ga)
    &&& exists|o: Outcome2| #[trigger] outcome(p, ga, o) && continues(o, gb)
    &&& !checked_point(p, ga, gb)
    &&& !unchecked_point(p, ga, gb)
    &&& gc_steps(p, gb, s2)
}

/// A step of the run relation without a checked or unchecked point (loop
/// steps allowed).
pub open spec fn quiet2(p: Program2, s: State2, s2: State2) -> bool {
    ||| gc_steps(p, s, s2)
    ||| exists|ga: State2, gb: State2| #[trigger] quiet2_around(p, s, ga, gb, s2)
}

/// A quiet2 step is a step of the run relation.
pub proof fn lemma_quiet2_advances(p: Program2, s: State2, s2: State2)
    requires quiet2(p, s, s2),
    ensures advances(p, s, s2),
{
    if gc_steps(p, s, s2) {
        lemma_advances_gc_only(p, s, s2);
    } else {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] quiet2_around(p, s, ga, gb, s2);
        assert(advances_now(p, ga, gb));
        assert(gc_around(p, s, ga, gb, s2));
    }
}

proof fn lemma_quiet2_chain(p: Program2, c: Cert, trusted: bool, tr: Seq<State2>, n: int)
    requires
        accepts(p, c, trusted),
        1 <= n < tr.len(),
        forall|i: int| 0 <= i < tr.len() ==> #[trigger] wf(p, c, tr[i]),
        forall|i: int| 0 <= i < tr.len() - 1 ==> #[trigger] quiet2(p, tr[i], tr[i + 1]),
    ensures instr_steps(p, tr, n) + phi(p, tr[n]) <= phi(p, tr[0]),
    decreases n,
{
    if n > 1 {
        lemma_quiet2_chain(p, c, trusted, tr, n - 1);
    }
    let i = n - 1;
    let a = tr[i];
    let b = tr[i + 1];
    assert(quiet2(p, tr[i], tr[i + 1]));
    assert(wf(p, c, tr[i]));
    assert(i + 1 == n);
    if gc_steps(p, a, b) {
        lemma_gc_phi(p, a, b);
    } else {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] quiet2_around(p, a, ga, gb, b);
        let o = choose|o: Outcome2| #[trigger] outcome(p, ga, o) && continues(o, gb);
        lemma_gc_phi(p, a, ga);
        lemma_gc_phi(p, gb, b);
        lemma_instr_facts(p, c, trusted, a);
        assert(instr_facts(p, ga));
        lemma_cpu_step_checked(p, ga, o, gb);
        assert(phi(p, b) < phi(p, a));
    }
    assert(instr_steps(p, tr, n) == instr_steps(p, tr, n - 1) + if gc_steps(p, a, b) { 0int } else { 1int });
    if n == 1 { assert(instr_steps(p, tr, 0) == 0); }
}

/// THEOREM (work between checked points). Along a sequence of steps of the
/// run relation through well-formed states of an accepted program in which
/// no transition is a checked point (where the core reads the preemption
/// word) or an unchecked one (UNWIND keeping the frames, task transfer),
/// loop steps included, the steps that execute an instruction number at
/// most `phi(tr[0]) <= frames * (3C + 2)`.
pub proof fn theorem_cpu_quiet_checked(p: Program2, c: Cert, trusted: bool, tr: Seq<State2>)
    requires
        accepts(p, c, trusted),
        tr.len() >= 1,
        forall|i: int| 0 <= i < tr.len() ==> #[trigger] wf(p, c, tr[i]),
        forall|i: int| 0 <= i < tr.len() - 1 ==> #[trigger] quiet2(p, tr[i], tr[i + 1]),
    ensures
        instr_steps(p, tr, tr.len() - 1) <= phi(p, tr[0]),
        phi(p, tr[0]) <= tr[0].frames.len() * (3 * code_len(p) + 2),
{
    lemma_phi_bound(p, tr[0]);
    lemma_phi_bound(p, tr.last());
    if tr.len() > 1 {
        lemma_quiet2_chain(p, c, trusted, tr, tr.len() - 1);
    }
}

// ---------------------------------------------------------------------------
// The UNWIND amortization (branch proofs/cpu-gaps): an UNWIND that keeps the
// frames and moves backward resumes a pending branch to its own frame, and
// so consumes an own token at home (`cpu_tokens::lemma_unwind_back`). Such
// a token is made only by `enter_finally` when a step pops frames
// (`cpu_tokens::lemma_outcome_prov`: no other transition but the task
// transfer adds an own token at home). The measure `psi` gives each own
// token at home the weight `C + 1` (more than any move inside a method) and
// a frame the weight `3C + 3` (more than a move, the INVOKE_BLOCK credit and
// one token), so that the backward UNWIND decreases it too. The only
// unchecked point left is the task transfer.

/// The frame weight of `psi`.
pub open spec fn weight3(p: Program2) -> int {
    3 * code_len(p) + 3
}

pub open spec fn work3(p: Program2, s: State2) -> int {
    work_w_upto(p, s, s.frames.len() as int, weight3(p))
}

/// The weight of an own token at home.
pub open spec fn tok_weight(p: Program2) -> int {
    code_len(p) + 1
}

/// The measure of the UNWIND-aware theorems: the frames' weights and
/// positions, the INVOKE_BLOCK credit, and the own tokens at home.
pub open spec fn psi(p: Program2, s: State2) -> int {
    work3(p, s) - (if at_call(p, s) { code_len(p) + 1 } else { 0 }) + tok_weight(p) * crate::cpu_tokens::tb(s)
}

/// The bound: `0 <= psi(s) <= frames * (4C + 3) + (C + 1) * stack`.
pub proof fn lemma_psi_bound(p: Program2, s: State2)
    ensures 0 <= psi(p, s) <= s.frames.len() * (4 * code_len(p) + 3) + tok_weight(p) * s.stack.len(),
{
    lemma_w_range(p, s, s.frames.len() as int, weight3(p));
    if s.frames.len() > 0 {
        assert(s.frames.len() * weight3(p) >= weight3(p)) by (nonlinear_arith)
            requires s.frames.len() >= 1, weight3(p) >= 0;
    }
    crate::cpu_tokens::lemma_cnt_nonneg(s.stack, s.stack.len() as int);
    let t = crate::cpu_tokens::tb(s);
    assert(0 <= tok_weight(p) * t <= tok_weight(p) * s.stack.len()) by (nonlinear_arith)
        requires 0 <= t <= s.stack.len(), tok_weight(p) >= 1;
}

/// The top frame forward: `work3` decreases.
pub proof fn lemma_forward_w3(p: Program2, s: State2, s2: State2)
    requires forward(s, s2), s.frames.len() > 0, (s.bci as int) < code_len(p),
    ensures work3(p, s2) < work3(p, s),
{
    let n = s.frames.len() as int;
    assert forall|fi: int| 0 <= fi < n - 1 implies #[trigger] wpos(p, s, fi) == wpos(p, s2, fi) by {
        assert(s2.frames[fi + 1] == s.frames[fi + 1]);
    }
    lemma_w_eq(p, s, s2, n - 1, weight3(p));
    assert(wpos(p, s, n - 1) == s.bci as int);
}

/// The same frames, the top frame anywhere: `work3` grows by at most C.
pub proof fn lemma_moved_w3(p: Program2, s: State2, s2: State2)
    requires s2.frames.len() == s.frames.len(), same_upto(s2.frames, s.frames, s.frames.len() as int),
        s.frames.len() > 0,
    ensures work3(p, s2) <= work3(p, s) + code_len(p),
{
    let n = s.frames.len() as int;
    assert forall|fi: int| 0 <= fi < n - 1 implies #[trigger] wpos(p, s, fi) == wpos(p, s2, fi) by {
        assert(s2.frames[fi + 1] == s.frames[fi + 1]);
    }
    lemma_w_eq(p, s, s2, n - 1, weight3(p));
}

/// Frames popped: `work3` decreases by at least 2C + 3.
pub proof fn lemma_pops_w3(p: Program2, s: State2, s2: State2)
    requires pops(s, s2),
    ensures work3(p, s2) + 2 * code_len(p) + 3 <= work3(p, s),
{
    let n = s.frames.len() as int;
    let m = s2.frames.len() as int;
    let w = weight3(p);
    lemma_w_range(p, s, n, w);
    if m == 0 {
        assert(n * w >= w) by (nonlinear_arith) requires n >= 1, w >= 0;
    } else {
        assert forall|fi: int| 0 <= fi < m - 1 implies #[trigger] wpos(p, s, fi) == wpos(p, s2, fi) by {
            assert(s2.frames[fi + 1] == s.frames[fi + 1]);
        }
        lemma_w_eq(p, s, s2, m - 1, w);
        lemma_w_mono(p, s, m + 1, n, w);
        assert(work_w_upto(p, s2, m, w) == work_w_upto(p, s2, m - 1, w) + fwork_w(p, s2, m - 1, w));
        assert(work_w_upto(p, s, m + 1, w) == work_w_upto(p, s, m, w) + fwork_w(p, s, m, w));
        assert(work_w_upto(p, s, m, w) == work_w_upto(p, s, m - 1, w) + fwork_w(p, s, m - 1, w));
    }
}

/// Collections keep `psi`.
pub proof fn lemma_gc_psi(p: Program2, s: State2, s2: State2)
    requires gc_steps(p, s, s2),
    ensures psi(p, s2) == psi(p, s), s2.frames == s.frames, s2.bci == s.bci,
{
    lemma_gc_steps_shape(p, s, s2);
    lemma_w_eq(p, s, s2, s.frames.len() as int, weight3(p));
    crate::cpu_tokens::lemma_gc_tb(p, s, s2);
}

/// The own tokens after a transition, in `psi`'s terms.
pub proof fn lemma_tb_step(s: State2, s2: State2)
    requires crate::cpu_tokens::trans_prov(s, s2),
    ensures
        s2.frames == s.frames ==> crate::cpu_tokens::tb(s2) <= crate::cpu_tokens::tb(s),
        s2.frames.len() < s.frames.len() ==> crate::cpu_tokens::tb(s2) <= crate::cpu_tokens::tb(s) + 1,
{
    if s2.frames == s.frames {
        crate::cpu_tokens::lemma_tb_prov(s.stack, s2.stack, -1);
    }
    if s2.frames.len() < s.frames.len() {
        crate::cpu_tokens::lemma_tb_prov(s.stack, s2.stack, s2.stack.len() - 3);
    }
}

pub proof fn lemma_mul_le(k: int, a: int, b: int)
    requires k >= 0, a <= b,
    ensures k * a <= k * b,
{
    assert(k * a <= k * b) by (nonlinear_arith) requires k >= 0, a <= b;
}

/// THEOREM (work between checked points, UNWIND included, one step). Every
/// transition of a well-formed state of an accepted program is a checked
/// point (a frame push, a tail call, a BRANCH_BACK keeping the frames:
/// where the core reads the preemption word), the task transfer
/// `core.task_transfer`, or strictly decreases `psi`. UNWIND is no longer
/// an exception: a backward UNWIND consumes an own token at home, which only
/// a frame pop makes. (Strengthens `theorem_cpu_step_checked`.)
pub proof fn theorem_cpu_step_bounded(p: Program2, c: Cert, trusted: bool, s: State2, o: Outcome2, s2: State2)
    requires accepts(p, c, trusted), wf(p, c, s), outcome(p, s, o), continues(o, s2),
    ensures checked_point(p, s, s2) || transfer(p, s) || psi(p, s2) < psi(p, s),
{
    lemma_instr_facts(p, c, trusted, s);
    if transfer(p, s) || checked_point(p, s, s2) {
        return;
    }
    crate::cpu_tokens::lemma_outcome_prov(p, c, trusted, s, o, s2);
    let op = cur_op(p, s);
    let cl = code_len(p);
    let t1 = crate::cpu_tokens::tb(s);
    let t2 = crate::cpu_tokens::tb(s2);
    assert((s.bci as int) < cl);
    if op == INVOKE_BLOCK {
        lemma_block_outcome(p, s, o, s2);
        // Not a push (a checked point): a raise pops the frame.
        lemma_pops_w3(p, s, s2);
        lemma_tb_step(s, s2);
        lemma_mul_le(tok_weight(p), t2, t1 + 1);
        assert(tok_weight(p) * (t1 + 1) == tok_weight(p) * t1 + tok_weight(p)) by (nonlinear_arith);
        assert(psi(p, s2) < psi(p, s));
    } else if toit_spec::v2::verifier::is_loop(op) {
        lemma_loop_outcome(p, s, o, s2);
        assert(same_upto(s2.frames, s.frames, s.frames.len() as int));
        lemma_tb_step(s, s2);
        lemma_mul_le(tok_weight(p), t2, t1);
        if s2.bci > s.bci {
            lemma_forward_w3(p, s, s2);
        } else {
            lemma_moved_w3(p, s, s2);
            assert(at_call(p, s2));
        }
    } else {
        lemma_outcome_moves(p, s, o, s2);
        assert(!at_call(p, s));
        if forward(s, s2) {
            assert(s2.frames =~= s.frames);
            lemma_forward_w3(p, s, s2);
            lemma_tb_step(s, s2);
            lemma_mul_le(tok_weight(p), t2, t1);
            assert(psi(p, s2) < psi(p, s));
        } else if pops(s, s2) {
            lemma_pops_w3(p, s, s2);
            lemma_tb_step(s, s2);
            lemma_mul_le(tok_weight(p), t2, t1 + 1);
            assert(tok_weight(p) * (t1 + 1) == tok_weight(p) * t1 + tok_weight(p)) by (nonlinear_arith);
            assert(psi(p, s2) < psi(p, s));
        } else {
            // A backward UNWIND keeping the frames: it consumes its token.
            assert(op == UNWIND);
            assert(s2.frames =~= s.frames);
            crate::cpu_tokens::lemma_unwind_back(p, c, trusted, s, o, s2);
            lemma_moved_w3(p, s, s2);
            lemma_mul_le(tok_weight(p), t2, t1 - 1);
            assert(tok_weight(p) * (t1 - 1) == tok_weight(p) * t1 - tok_weight(p)) by (nonlinear_arith);
            assert(psi(p, s2) < psi(p, s));
        }
    }
}

/// The transition `ga -> gb` around collections from `s` to `s2` is not a
/// checked point and not a task transfer.
pub open spec fn quiet3_around(p: Program2, s: State2, ga: State2, gb: State2, s2: State2) -> bool {
    &&& gc_steps(p, s, ga)
    &&& exists|o: Outcome2| #[trigger] outcome(p, ga, o) && continues(o, gb)
    &&& !checked_point(p, ga, gb)
    &&& !transfer(p, ga)
    &&& gc_steps(p, gb, s2)
}

/// A step of the run relation without a checked point or a task transfer
/// (loop steps and UNWINDs allowed).
pub open spec fn quiet3(p: Program2, s: State2, s2: State2) -> bool {
    ||| gc_steps(p, s, s2)
    ||| exists|ga: State2, gb: State2| #[trigger] quiet3_around(p, s, ga, gb, s2)
}

/// A quiet3 step is a step of the run relation.
pub proof fn lemma_quiet3_advances(p: Program2, s: State2, s2: State2)
    requires quiet3(p, s, s2),
    ensures advances(p, s, s2),
{
    if gc_steps(p, s, s2) {
        lemma_advances_gc_only(p, s, s2);
    } else {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] quiet3_around(p, s, ga, gb, s2);
        assert(advances_now(p, ga, gb));
        assert(gc_around(p, s, ga, gb, s2));
    }
}

proof fn lemma_quiet3_chain(p: Program2, c: Cert, trusted: bool, tr: Seq<State2>, n: int)
    requires
        accepts(p, c, trusted),
        1 <= n < tr.len(),
        forall|i: int| 0 <= i < tr.len() ==> #[trigger] wf(p, c, tr[i]),
        forall|i: int| 0 <= i < tr.len() ==> toit_spec::v2::sound::small(#[trigger] tr[i]),
        forall|i: int| 0 <= i < tr.len() - 1 ==> #[trigger] quiet3(p, tr[i], tr[i + 1]),
    ensures instr_steps(p, tr, n) + psi(p, tr[n]) <= psi(p, tr[0]),
    decreases n,
{
    if n > 1 {
        lemma_quiet3_chain(p, c, trusted, tr, n - 1);
    }
    let i = n - 1;
    let a = tr[i];
    let b = tr[i + 1];
    assert(quiet3(p, tr[i], tr[i + 1]));
    assert(wf(p, c, tr[i]));
    assert(toit_spec::v2::sound::small(tr[i]));
    assert(i + 1 == n);
    if gc_steps(p, a, b) {
        lemma_gc_psi(p, a, b);
    } else {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] quiet3_around(p, a, ga, gb, b);
        let o = choose|o: Outcome2| #[trigger] outcome(p, ga, o) && continues(o, gb);
        lemma_gc_psi(p, a, ga);
        lemma_gc_psi(p, gb, b);
        toit_spec::v2::gc::lemma_gc_steps_wf(p, c, a, ga);
        theorem_cpu_step_bounded(p, c, trusted, ga, o, gb);
        assert(psi(p, b) < psi(p, a));
    }
    assert(instr_steps(p, tr, n) == instr_steps(p, tr, n - 1) + if gc_steps(p, a, b) { 0int } else { 1int });
    if n == 1 { assert(instr_steps(p, tr, 0) == 0); }
}

/// THEOREM (work between checked points, UNWIND included). Along a sequence
/// of steps of the run relation through well-formed (and `small`: every
/// state of a run is) states of an accepted program in which no transition
/// is a checked point (where the core reads the preemption word) or the
/// task transfer, loop steps and UNWINDs included, the steps that execute
/// an instruction number at most `psi(tr[0]) <= frames * (4C + 3) +
/// (C + 1) * stack` (`frames`, `stack` the frame count and stack height of
/// `tr[0]`). The task transfer is the only unchecked point left.
pub proof fn theorem_cpu_quiet_bounded(p: Program2, c: Cert, trusted: bool, tr: Seq<State2>)
    requires
        accepts(p, c, trusted),
        tr.len() >= 1,
        forall|i: int| 0 <= i < tr.len() ==> #[trigger] wf(p, c, tr[i]),
        forall|i: int| 0 <= i < tr.len() ==> toit_spec::v2::sound::small(#[trigger] tr[i]),
        forall|i: int| 0 <= i < tr.len() - 1 ==> #[trigger] quiet3(p, tr[i], tr[i + 1]),
    ensures
        instr_steps(p, tr, tr.len() - 1) <= psi(p, tr[0]),
        psi(p, tr[0]) <= tr[0].frames.len() * (4 * code_len(p) + 3) + tok_weight(p) * tr[0].stack.len(),
{
    lemma_psi_bound(p, tr[0]);
    lemma_psi_bound(p, tr.last());
    if tr.len() > 1 {
        lemma_quiet3_chain(p, c, trusted, tr, tr.len() - 1);
    }
}

// ---------------------------------------------------------------------------
// The task transfer: it does not restart code of its own. A transfer that
// fails continues after the PRIMITIVE, a raise pops the frame (both
// decrease `psi`); a transfer that succeeds saves the running task exactly
// as it is (its `psi`) and resumes the target strictly beyond the measure
// of its saved state (after its own transfer PRIMITIVE), or a task that
// never ran with at most `2 * (4C + 3)`. So every task's measure, counted
// at its saved state while it is suspended, strictly decreases with every
// instruction it executes, the transfer included.

/// A suspended task's saved state as a machine state.
pub open spec fn saved_state(w: Seq<Value>, fr: Seq<Frame>, b: usize) -> State2 {
    toit_spec::v2::sound::susp_state(Seq::empty(), w, fr, b)
}

/// `s2` resumes the task saved as `(w, fr, b)`: below its saved measure,
/// or, for a task that never ran, at most two frames' worth.
pub open spec fn resume_bound(p: Program2, w: Seq<Value>, fr: Seq<Frame>, b: usize, s2: State2) -> bool {
    &&& fr.len() > 0 ==> psi(p, s2) < psi(p, saved_state(w, fr, b))
    &&& fr.len() == 0 ==> psi(p, s2) <= 2 * (4 * code_len(p) + 3)
}

/// `s2` resumes a task whose stack object is in `s2`'s heap.
pub open spec fn resumes(p: Program2, s2: State2) -> bool {
    exists|id: int| 0 <= id < s2.heap.len() && #[trigger] resumed_from(p, s2.heap[id], s2)
}

pub open spec fn resumed_from(p: Program2, o: toit_spec::types::HeapObj, s2: State2) -> bool {
    match o.body {
        toit_spec::types::Body::Stack2(w, fr, b) => resume_bound(p, w, fr, b, s2),
        _ => false,
    }
}

/// The running task of `s` is saved, as it is, in a stack object of `s2`.
pub open spec fn saves(s: State2, s2: State2) -> bool {
    exists|id: int| 0 <= id < s2.heap.len()
        && #[trigger] s2.heap[id].body == toit_spec::types::Body::Stack2(s.stack, s.frames, s.bci)
}

/// Resuming a task saved at a transfer PRIMITIVE: four bytes further, the
/// target task (not a token) pushed.
pub proof fn lemma_resume_psi(p: Program2, w: Seq<Value>, fr: Seq<Frame>, b: usize, s2: State2, to: Value)
    requires
        fr.len() > 0, b + 4 <= code_len(p), base_op(p.bytecodes[b as int]) == PRIMITIVE,
        s2.frames == fr, s2.bci == b + 4, s2.stack == w.push(to), !(to is Token),
    ensures psi(p, s2) < psi(p, saved_state(w, fr, b)),
{
    let s1 = saved_state(w, fr, b);
    assert(forward(s1, s2));
    lemma_forward_w3(p, s1, s2);
    assert(!at_call(p, s1));
    crate::cpu_tokens::lemma_cnt_prefix(w, s2.stack, w.len() as int);
    assert(crate::cpu_tokens::cnt(s2.stack, s2.stack.len() as int)
        == crate::cpu_tokens::cnt(s2.stack, w.len() as int) + 0);
}

/// A task that never ran starts with two frames, its code and the task
/// (no token).
pub proof fn lemma_fresh_psi(p: Program2, s2: State2)
    requires s2.frames.len() == 2, s2.stack.len() == 4, forall|i: int| 0 <= i < 4 ==> !(#[trigger] s2.stack[i] is Token),
    ensures psi(p, s2) <= 2 * (4 * code_len(p) + 3),
{
    lemma_w_range(p, s2, 2, weight3(p));
    assert(crate::cpu_tokens::cnt(s2.stack, 4) == 0) by {
        reveal_with_fuel(crate::cpu_tokens::cnt, 5);
    }
}

/// THEOREM (the task transfer, one step). A transition of the task transfer
/// from a well-formed state of an accepted program decreases `psi` (it
/// fails or raises), or saves the running task as it is and resumes a
/// task strictly below the measure of its saved state (or a task that
/// never ran, within `2 * (4C + 3)`).
pub proof fn theorem_transfer_step(p: Program2, c: Cert, trusted: bool, s: State2, o: Outcome2, s2: State2)
    requires accepts(p, c, trusted), wf(p, c, s), transfer(p, s), outcome(p, s, o), continues(o, s2),
    ensures psi(p, s2) < psi(p, s) || (resumes(p, s2) && saves(s, s2)),
{
    broadcast use lemma_unwind_moves;
    lemma_instr_facts(p, c, trusted, s);
    crate::cpu_tokens::lemma_tok_pre(p, c, trusted, s);
    let module = 0u8;
    let index = PRIM_TASK_TRANSFER as u16;
    assert(!(exists|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o))) by {
        assert(cur_op(p, s) == PRIMITIVE) by { reveal(sp::step); }
    }
    let o1 = choose|o1: Outcome2| #[trigger] completion(p, s, module, index, o1) && completes(p, o1, o);
    assert(cur_op(p, s) == PRIMITIVE) by { reveal(sp::step); }
    assert(!at_call(p, s));
    match o1 {
        Outcome2::Raise(s1, v) => {
            if o1 == prim_missing(p, s) {
            } else if machine_completed(module, index) && o1 == task_step(p, s, index) {
                lemma_task_transfer_not_raise(p, s);
            } else {
                let (h2, r) = choose|h2: Seq<toit_spec::types::HeapObj>, r: toit_spec::v2::prim::PrimRet|
                    #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r);
            }
            lemma_raised_pops(p, s, s1, v, o);
            assert(s1.stack == s.stack);
            assert(crate::cpu_tokens::tok_prefix(s1.stack, s.stack));
            crate::cpu_tokens::lemma_raised_prov(p, s.stack, s1, v, o);
            lemma_pops_w3(p, s, s2);
            lemma_tb_step(s, s2);
            let t1 = crate::cpu_tokens::tb(s);
            let t2 = crate::cpu_tokens::tb(s2);
            lemma_mul_le(tok_weight(p), t2, t1 + 1);
            assert(tok_weight(p) * (t1 + 1) == tok_weight(p) * t1 + tok_weight(p)) by (nonlinear_arith);
        },
        _ => {
            assert(o == o1);
            if o1 == prim_denied(p, s) || (exists|h2: Seq<toit_spec::types::HeapObj>, r: toit_spec::v2::prim::PrimRet|
                #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r)) {
                if o1 != prim_denied(p, s) {
                    let (h2, r) = choose|h2: Seq<toit_spec::types::HeapObj>, r: toit_spec::v2::prim::PrimRet|
                        #[trigger] prim_returns(p, s, module, index, h2, r) && o1 == prim_complete(p, s, h2, r);
                    assert(r is OutOfMemory);
                }
                lemma_failure_psi(p, s, s2);
            } else {
                assert(o1 == task_step(p, s, index));
                lemma_task_transfer_psi(p, c, s, s2);
            }
        },
    }
}

/// A primitive failure (the error pushed, four bytes further).
pub proof fn lemma_failure_psi(p: Program2, s: State2, s2: State2)
    requires
        instr_facts(p, s), !at_call(p, s), crate::cpu_tokens::croots(p),
        s2.frames == s.frames, s2.bci == s.bci + 4,
        exists|v: Value| s2.stack == s.stack.push(v) && !(v is Token),
    ensures psi(p, s2) < psi(p, s),
{
    let v = choose|v: Value| s2.stack == s.stack.push(v) && !(v is Token);
    assert(forward(s, s2));
    lemma_forward_w3(p, s, s2);
    crate::cpu_tokens::lemma_cnt_prefix(s.stack, s2.stack, s.stack.len() as int);
    assert(crate::cpu_tokens::cnt(s2.stack, s2.stack.len() as int)
        == crate::cpu_tokens::cnt(s2.stack, s.stack.len() as int) + 0);
}

pub proof fn lemma_task_transfer_not_raise(p: Program2, s: State2)
    ensures !(task_step(p, s, PRIM_TASK_TRANSFER as u16) is Raise),
{
}

/// The machine's completion of `core.task_transfer`: a failure, or the
/// resume of a task.
proof fn lemma_task_transfer_psi(p: Program2, c: Cert, s: State2, s2: State2)
    requires
        instr_facts(p, s), !at_call(p, s), crate::cpu_tokens::croots(p), toit_spec::v2::sound::heap_ok(p, c, s.heap),
        cur_op(p, s) == PRIMITIVE,
        task_step(p, s, PRIM_TASK_TRANSFER as u16) == Outcome2::Next(s2),
    ensures psi(p, s2) < psi(p, s) || (resumes(p, s2) && saves(s, s2)),
{
    let a = sp::base(s);
    let to = s.stack[a];
    let detach = s.stack[a + 1];
    let from = Value::Obj(s.task);
    let s1a = toit_spec::v2::types::as1(s);
    if !toit_spec::v2::prim::is_task(p, s, to) || !(detach == sp::true2(p) || detach == sp::false2(p)) || from == to
        || !toit_spec::v2::prim::has_stack2(s, to) || !toit_spec::v2::prim::resumable(s, to) {
        lemma_failure_psi(p, s, s2);
    } else {
        let from_stack = toit_spec::v2::prim::task_stack_ref(s, from);
        let fid = toit_spec::spec_common::obj_id(from_stack);
        let saved = toit_spec::types::HeapObj {
            body: toit_spec::types::Body::Stack2(s.stack, s.frames, s.bci), ..toit_spec::spec_common::obj(s1a, from_stack) };
        let s1 = State2 { heap: s.heap.update(fid, saved), ..s };
        let s3 = if detach == sp::true2(p) {
            State2 { heap: toit_spec::spec_common::set_field(toit_spec::v2::types::as1(s1), from, 0, toit_spec::spec_common::smi(0)).heap, ..s1 }
        } else { s1 };
        let tref = toit_spec::v2::prim::task_stack_ref(s, to);
        let tid = toit_spec::spec_common::obj_id(tref);
        assert(toit_spec::v2::prim::task_stack_ref(s3, to) == tref);
        assert(s2.heap == s3.heap);
        assert(s2.heap[fid].body == toit_spec::types::Body::Stack2(s.stack, s.frames, s.bci));
        assert(saves(s, s2));
        if tid == fid {
            assert(forward(s, s2));
            lemma_failure_psi(p, s, s2);
        } else {
            assert(s2.heap[tid] == s.heap[tid]);
            match s.heap[tid].body {
                toit_spec::types::Body::Stack2(w, fr, b) => {
                    reveal(toit_spec::v2::sound::heap_ok);
                    assert(toit_spec::v2::sound::obj_ok(p, c, s.heap, s.heap[tid]));
                    if fr.len() > 0 {
                        lemma_resume_psi(p, w, fr, b, s2, to);
                    } else {
                        lemma_fresh_psi(p, s2);
                    }
                    assert(resumed_from(p, s2.heap[tid], s2));
                },
                _ => {},
            }
        }
    }
}

} // verus!
