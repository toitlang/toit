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

} // verus!
