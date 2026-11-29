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

//! The read-only program heap over whole runs (docs/sandbox-guarantee.md,
//! "Read-only data").
//!
//! The per-step facts were: the spec's stores fail on read-only objects
//! (`v2::spec::field_writable`, `is_ro`, `fast_at`'s `ReadOnly`), and a
//! primitive's contract keeps every read-only object (`v2::sound::
//! prim_heap_ok`). Here they become a theorem over the run relation the
//! process theorems use (`step::reaches`: steps with their completions,
//! task switches, primitive calls and their retries, raises, resource
//! throws, collections before and after a step and between runs): in every
//! state a process of an image-loaded program reaches, the objects of the
//! program heap (the loader's `heap0`, the first `heap0.len()` objects of
//! the initial state) are exactly as loaded, and they refer only to
//! program-heap objects, which are read-only.
//!
//! The invariant (`keeps`) is "the heap starts with `heap0`", for a
//! `heap0` whose objects are read-only, refer only to `heap0`'s objects and
//! are neither suspended stacks nor tasks (`program_heap_ok`, what the
//! image check and `loaded_ok` give, `lemma_program_heap_ok`). Each kind of
//! transition keeps it:
//! * the step (`lemma_step_ro`): every heap change of `v2::spec::step` is an
//!   allocation (`alloc2`) or a store into an object that is not read-only
//!   (`set_field2` behind `field_writable`/`is_ro`, `fast_at`'s stores
//!   behind its `ro` checks);
//! * a primitive's return (`prim_returns`): `prim_heap_ok`'s clause
//!   `h[i].ro ==> h2[i] == h[i]` and `h.len() <= h2.len()`; the task
//!   primitives (`task_step`): they write a suspended stack and the running
//!   task, which the program heap does not contain;
//! * a raise (`raised`): `heap_extended` keeps the old heap as a prefix;
//! * resource throws (`resource_throw`): no heap change;
//! * a collection (`v2::gc::collection`): weak processing changes only
//!   mutable objects (`weak_change`), and the compaction keeps the ids of
//!   read-only objects (`ren_ok`); a program-heap object refers only to
//!   such ids, so its renaming is itself.
//!
//! This file is not an input of the verification epoch
//! (verified/verification-epoch.cmake), like process.rs: it adds no
//! assumption about a verified program, only a consequence of the existing
//! ones.

use vstd::prelude::*;
use crate::exec::*;
use crate::step::*;
use crate::theorem::*;
use crate::process::*;
use toit_spec::types::{Value, HeapObj, Body, Unwind, State};
use toit_spec::types::Program as Program1;
use toit_spec::v2::types::{State2, Program2, Outcome2};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::spec as sp;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::types::{as1, p1};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::sound::{good, task_class, prim_heap_ok, loaded_ok, loaded_heap_ok, loaded_obj_ok, basic_obj_ok};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::theorem::{completion, continues, outcome};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim::{completes, raised, raised_gc, raised_now, heap_extended, with_heap2, resource_throw,
    resource_state, prim_returns, prim_complete, prim_spec, prim_default, task_step, task_new_step,
    task_transfer_step, machine_completed, initial_state, prim_missing, prim_denied, is_task, has_stack2,
    task_stack_ref, resume};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::gc::{gc_steps, gc_chain, collection, gc_by, zapped, weak_change, ren_ok, renamed, ren_obj,
    ren_vals, ren_val, obj_vals, live, is_map};
#[cfg(verus_keep_ghost)]
use toit_spec::spec_helpers::{fast_at, FastAt, array_at, bytes_at, cow_at};
#[cfg(verus_keep_ghost)]
use toit_spec::spec_common::{obj, obj_id, obj_ok, set_field, set_obj, is_instance, is_array, is_bytes, fields,
    elements, class_of_obj, builtin, TASK_CLASS};

verus! {

// ---------------------------------------------------------------------------
// The statement.

/// `v` is a smi or refers to a read-only object of the program heap (the
/// first `n` objects of `h`).
pub open spec fn ph_ref(h: Seq<HeapObj>, n: int, v: Value) -> bool {
    match v {
        Value::Smi(_) => true,
        Value::Obj(id) => (id as int) < n && h[id as int].ro,
        _ => false,
    }
}

/// The program heap `h0` as the loader establishes it: its objects are
/// read-only, neither suspended stacks nor tasks, and every value they hold
/// is a smi or one of its objects (`lemma_program_heap_ok`).
pub open spec fn program_heap_ok(p: Program2, h0: Seq<HeapObj>) -> bool {
    &&& forall|k: int| 0 <= k < h0.len() ==> {
        &&& (#[trigger] h0[k]).ro
        &&& !(h0[k].body is Stack2)
        &&& !(h0[k].body is Stack)
        &&& h0[k].class_id as int != task_class(p)
    }
    &&& forall|k: int, j: int| 0 <= k < h0.len() && 0 <= j < obj_vals(h0[k]).len() ==>
            good(h0, #[trigger] obj_vals(h0[k])[j])
}

/// The heap of `s` starts with the program heap `h0`, unchanged.
pub open spec fn keeps(h0: Seq<HeapObj>, s: State2) -> bool {
    &&& h0.len() <= s.heap.len()
    &&& forall|k: int| 0 <= k < h0.len() ==> #[trigger] s.heap[k] == h0[k]
}

/// What the theorem says of a state `s` of a run of a program with
/// program heap `h0`: every program-heap object is in `s` what the loader
/// loaded (same id, class, read-only flag and contents), is read-only, and
/// holds only smis and references to program-heap objects, which are
/// read-only (no read-only object refers to a mutable one).
pub open spec fn program_heap_kept(h0: Seq<HeapObj>, s: State2) -> bool {
    &&& h0.len() <= s.heap.len()
    &&& forall|k: int| 0 <= k < h0.len() ==> #[trigger] s.heap[k] == h0[k] && s.heap[k].ro
    &&& forall|k: int, j: int| 0 <= k < h0.len() && 0 <= j < obj_vals(s.heap[k]).len() ==>
            ph_ref(s.heap, h0.len() as int, #[trigger] obj_vals(s.heap[k])[j])
}

// ---------------------------------------------------------------------------
// The step: heap changes only at objects that are not read-only.

/// `h2` has every object of `h` that is read-only at its index, unchanged.
pub open spec fn ro_kept(h: Seq<HeapObj>, h2: Seq<HeapObj>) -> bool {
    &&& h.len() <= h2.len()
    &&& forall|i: int| 0 <= i < h.len() && (#[trigger] h[i]).ro ==> h2[i] == h[i]
}

/// The heap of the state an outcome continues or stops in (`ro_kept` from
/// `h`; nothing for a stuck outcome).
pub open spec fn out_ro_kept(h: Seq<HeapObj>, o: Outcome2) -> bool {
    match o {
        Outcome2::Next(s2) => ro_kept(h, s2.heap),
        Outcome2::Primitive(s2, _, _) => ro_kept(h, s2.heap),
        Outcome2::Halt(s2, _) => ro_kept(h, s2.heap),
        Outcome2::Raise(s2, _) => ro_kept(h, s2.heap),
        Outcome2::Stuck(_) => true,
    }
}

/// The state of outcome `o` has heap `h` (or `o` is stuck).
pub open spec fn same_heap(h: Seq<HeapObj>, o: Outcome2) -> bool {
    match o {
        Outcome2::Next(s2) => s2.heap == h,
        Outcome2::Primitive(s2, _, _) => s2.heap == h,
        Outcome2::Halt(s2, _) => s2.heap == h,
        Outcome2::Raise(s2, _) => s2.heap == h,
        Outcome2::Stuck(_) => true,
    }
}

/// The state of outcome `o` keeps the program heap `h0` (nothing for a
/// stuck outcome).
pub open spec fn out_keeps(h0: Seq<HeapObj>, o: Outcome2) -> bool {
    match o {
        Outcome2::Next(s2) => keeps(h0, s2),
        Outcome2::Primitive(s2, _, _) => keeps(h0, s2),
        Outcome2::Halt(s2, _) => keeps(h0, s2),
        Outcome2::Raise(s2, _) => keeps(h0, s2),
        Outcome2::Stuck(_) => true,
    }
}

/// Unwinding (and the returns and finally entries it ends in) does not
/// touch the heap.
pub broadcast proof fn lemma_unwind_heap(p: Program2, s: State2, u: Unwind)
    ensures same_heap(s.heap, #[trigger] sp::unwind(p, s, u)),
    decreases s.frames.len(),
{
    if s.frames.len() == 0 {
    } else if sp::top(s).base as int > s.stack.len() {
    } else if sp::unw_target(u) == sp::top_index(s) {
    } else if sp::top(s).handler {
    } else {
        lemma_unwind_heap(p, sp::pop_frame(s), u);
    }
}

/// What a store of the fast element access leaves: `ro_kept`.
pub open spec fn fast_put_ok(s: State, r: FastAt) -> bool {
    match r {
        FastAt::Put(s1, _) => ro_kept(s.heap, s1.heap),
        _ => true,
    }
}

/// The fast element access stores only into objects that are not read-only
/// (`array_at`, `bytes_at` check `ro`).
pub broadcast proof fn lemma_fast_at_ro(p: Program1, s: State, recv: Value, arg: Value, is_put: bool, value: Value,
    fuel: nat)
    ensures fast_put_ok(s, #[trigger] fast_at(p, s, recv, arg, is_put, value, fuel)),
    decreases fuel,
{
    match arg {
        Value::Smi(a) => {
            let n = a as int;
            if n >= 0 && is_instance(s, recv) {
                let cid = class_of_obj(s, recv);
                let f = fields(s, recv);
                if cid == builtin(p, toit_spec::spec_common::LARGE_ARRAY_CLASS)
                    || cid == builtin(p, toit_spec::spec_common::LIST_CLASS) {
                    if f.len() >= 2 && fuel > 0 {
                        let la = if cid == builtin(p, toit_spec::spec_common::LARGE_ARRAY_CLASS) { recv } else { f[0] };
                        let vector = fields(s, la)[1];
                        let q = toit_spec::spec_common::ARRAYLET_SIZE;
                        lemma_fast_at_ro(p, s, vector, toit_spec::spec_common::smi(n / q), false, value,
                            (fuel - 1) as nat);
                        match fast_at(p, s, vector, toit_spec::spec_common::smi(n / q), false, value, (fuel - 1) as nat) {
                            FastAt::Get(arraylet) => {
                                lemma_fast_at_ro(p, s, arraylet, toit_spec::spec_common::smi(n % q), is_put, value,
                                    (fuel - 1) as nat);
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

/// Every heap change of a step keeps the read-only objects: allocations
/// add objects, and the stores (`set_field2`, `fast_at`) are guarded by
/// `field_writable`, `is_ro` or `fast_at`'s own `ro` checks.
#[verifier::spinoff_prover]
#[verifier::rlimit(60)]
pub proof fn lemma_step_ro(p: Program2, s: State2)
    ensures out_ro_kept(s.heap, sp::step(p, s)),
{
    broadcast use lemma_unwind_heap, lemma_fast_at_ro;
    reveal(sp::step);
}

/// A virtual call (the operators' fallback) does not touch the heap.
pub proof fn lemma_invoke_virtual_heap(p: Program2, s: State2, sel: int, n: int, len: int)
    ensures same_heap(s.heap, sp::invoke_virtual(p, s, sel, n, len)),
{
}

// ---------------------------------------------------------------------------
// From `ro_kept` to `keeps`.

pub proof fn lemma_keeps_ro_kept(p: Program2, h0: Seq<HeapObj>, s: State2, s2: State2)
    requires program_heap_ok(p, h0), keeps(h0, s), ro_kept(s.heap, s2.heap),
    ensures keeps(h0, s2),
{
    assert forall|k: int| 0 <= k < h0.len() implies #[trigger] s2.heap[k] == h0[k] by {
        assert(h0[k].ro);
        assert(s.heap[k] == h0[k]);
    }
}

pub proof fn lemma_out_keeps(p: Program2, h0: Seq<HeapObj>, s: State2, o: Outcome2)
    requires program_heap_ok(p, h0), keeps(h0, s), out_ro_kept(s.heap, o),
    ensures out_keeps(h0, o),
{
    match o {
        Outcome2::Next(s2) => lemma_keeps_ro_kept(p, h0, s, s2),
        Outcome2::Primitive(s2, _, _) => lemma_keeps_ro_kept(p, h0, s, s2),
        Outcome2::Halt(s2, _) => lemma_keeps_ro_kept(p, h0, s, s2),
        Outcome2::Raise(s2, _) => lemma_keeps_ro_kept(p, h0, s, s2),
        Outcome2::Stuck(_) => {},
    }
}

/// An outcome with the heap of a state that keeps the program heap, or that
/// heap with objects added, keeps it.
pub proof fn lemma_same_heap_keeps(h0: Seq<HeapObj>, s: State2, h: Seq<HeapObj>, o: Outcome2)
    requires keeps(h0, s), h.len() >= s.heap.len(), h.subrange(0, s.heap.len() as int) == s.heap,
        same_heap(h, o),
    ensures out_keeps(h0, o),
{
    assert forall|k: int| 0 <= k < h0.len() implies #[trigger] h[k] == h0[k] by {
        assert(h.subrange(0, s.heap.len() as int)[k] == h[k]);
    }
}

// ---------------------------------------------------------------------------
// Collections.

/// A program-heap object is its own renaming when the renaming fixes the
/// program heap's ids.
proof fn lemma_ren_obj_fixed(p: Program2, h0: Seq<HeapObj>, ren: Seq<int>, k: int)
    requires
        program_heap_ok(p, h0), 0 <= k < h0.len(),
        h0.len() <= ren.len(),
        forall|i: int| 0 <= i < h0.len() ==> #[trigger] ren[i] == i,
    ensures ren_obj(ren, h0[k]) == h0[k],
{
    let o = h0[k];
    let vs = obj_vals(o);
    assert forall|j: int| 0 <= j < vs.len() implies #[trigger] ren_val(ren, vs[j]) == vs[j] by {
        assert(good(h0, obj_vals(h0[k])[j]));
        match vs[j] {
            Value::Obj(id) => { assert(ren[id as int] == id as int); },
            _ => {},
        }
    }
    assert(ren_vals(ren, vs) =~= vs);
    assert(!(o.body is Stack2) && !(o.body is Stack));
    match o.body {
        Body::Instance(f) => { assert(ren_obj(ren, o).body == o.body); },
        Body::Array(e) => { assert(ren_obj(ren, o).body == o.body); },
        _ => {},
    }
}

/// One collection keeps the program heap.
pub proof fn lemma_collection_keeps(p: Program2, h0: Seq<HeapObj>, s: State2, s2: State2)
    requires program_heap_ok(p, h0), keeps(h0, s), collection(p, s, s2),
    ensures keeps(h0, s2),
{
    let (s1, ren, back) = choose|s1: State2, ren: Seq<int>, back: Seq<int>| #[trigger] gc_by(p, s, s1, ren, back, s2);
    // Weak processing changes no read-only object.
    assert forall|k: int| 0 <= k < h0.len() implies #[trigger] s1.heap[k] == h0[k] by {
        assert(weak_change(p, s.heap, k, s1.heap[k]));
        assert(s.heap[k] == h0[k]);
        assert(h0[k].ro);
        assert(!is_map(p, s.heap[k]));
    }
    // The compaction keeps their ids.
    assert forall|i: int| 0 <= i < h0.len() implies #[trigger] ren[i] == i by {
        assert(s1.heap[i] == h0[i]);
        assert(s1.heap[i].ro);
    }
    assert forall|i: int| 0 <= i < h0.len() implies i < back.len() && #[trigger] back[i] == i by {
        assert(ren[i] == i);
        assert(live(ren, i));
    }
    assert forall|k: int| 0 <= k < h0.len() implies #[trigger] s2.heap[k] == h0[k] by {
        assert(back[k] == k);
        assert(s2.heap[k] == ren_obj(ren, s1.heap[back[k]]));
        lemma_ren_obj_fixed(p, h0, ren, k);
    }
    if h0.len() > 0 {
        assert(back[h0.len() - 1] == h0.len() - 1);
    }
}

proof fn lemma_gc_chain_keeps(p: Program2, h0: Seq<HeapObj>, tr: Seq<State2>, i: int)
    requires program_heap_ok(p, h0), gc_chain(p, tr), 0 <= i < tr.len(), keeps(h0, tr[0]),
    ensures keeps(h0, tr[i]),
    decreases i,
{
    if i > 0 {
        lemma_gc_chain_keeps(p, h0, tr, i - 1);
        assert(collection(p, tr[i - 1], tr[i - 1 + 1]));
        lemma_collection_keeps(p, h0, tr[i - 1], tr[i]);
    }
}

/// Any number of collections keep the program heap.
pub proof fn lemma_gc_steps_keeps(p: Program2, h0: Seq<HeapObj>, s: State2, s2: State2)
    requires program_heap_ok(p, h0), keeps(h0, s), gc_steps(p, s, s2),
    ensures keeps(h0, s2),
{
    let tr = choose|tr: Seq<State2>| #[trigger] gc_chain(p, tr) && tr.len() >= 1 && tr[0] == s && tr.last() == s2;
    lemma_gc_chain_keeps(p, h0, tr, tr.len() - 1);
}

// ---------------------------------------------------------------------------
// Completions.

/// The heap a raise extends keeps the program heap.
proof fn lemma_extended_keeps(p: Program2, h0: Seq<HeapObj>, s: State2, h2: Seq<HeapObj>)
    requires keeps(h0, s), heap_extended(p, s.heap, h2),
    ensures keeps(h0, with_heap2(s, h2)),
{
    assert forall|k: int| 0 <= k < h0.len() implies #[trigger] h2[k] == h0[k] by {
        assert(h2.subrange(0, s.heap.len() as int)[k] == h2[k]);
    }
}

proof fn lemma_raised_now_keeps(p: Program2, h0: Seq<HeapObj>, s: State2, v: Value, o: Outcome2)
    requires keeps(h0, s), raised_now(p, s, v, o),
    ensures out_keeps(h0, o),
{
    if exists|h2: Seq<HeapObj>, trace: Value| heap_extended(p, s.heap, h2) && good(h2, trace)
            && o == #[trigger] sp::throw_exception(p, with_heap2(s, h2), v, trace) {
        let (h2, trace) = choose|h2: Seq<HeapObj>, trace: Value| heap_extended(p, s.heap, h2) && good(h2, trace)
            && o == #[trigger] sp::throw_exception(p, with_heap2(s, h2), v, trace);
        let s3 = with_heap2(s, h2);
        lemma_extended_keeps(p, h0, s, h2);
        let s4 = sp::alloc2(s3, sp::exception_obj2(p, v, trace));
        lemma_unwind_heap(p, s4, Unwind::Throw(sp::new_ref2(s3)));
        assert(s4.heap.subrange(0, s3.heap.len() as int) =~= s3.heap);
        lemma_same_heap_keeps(h0, s3, s4.heap, o);
    } else {
        let h2 = choose|h2: Seq<HeapObj>| heap_extended(p, s.heap, h2)
            && o == #[trigger] sp::unwind(p, with_heap2(s, h2), Unwind::Throw(toit_spec::v2::prim::out_of_memory(p)));
        let s3 = with_heap2(s, h2);
        lemma_extended_keeps(p, h0, s, h2);
        lemma_unwind_heap(p, s3, Unwind::Throw(toit_spec::v2::prim::out_of_memory(p)));
        assert(s3.heap.subrange(0, s3.heap.len() as int) =~= s3.heap);
        lemma_same_heap_keeps(h0, s3, s3.heap, o);
    }
}

/// Every completion of a raise keeps the program heap (with or without a
/// collection first).
pub proof fn lemma_raised_keeps(p: Program2, h0: Seq<HeapObj>, s: State2, v: Value, o: Outcome2)
    requires program_heap_ok(p, h0), keeps(h0, s), raised(p, s, v, o),
    ensures out_keeps(h0, o),
{
    if raised_now(p, s, v, o) {
        lemma_raised_now_keeps(p, h0, s, v, o);
    } else {
        assert(raised_gc(p, s, v, o));
        reveal(raised_gc);
        let s2 = choose|s2: State2| #[trigger] gc_steps(p, s, s2) && toit_spec::v2::gc::kept(s.heap, v)
            && raised_now(p, s2, v, o);
        lemma_gc_steps_keeps(p, h0, s, s2);
        lemma_raised_now_keeps(p, h0, s2, v, o);
    }
}

pub proof fn lemma_completes_keeps(p: Program2, h0: Seq<HeapObj>, o1: Outcome2, o: Outcome2)
    requires program_heap_ok(p, h0), out_keeps(h0, o1), completes(p, o1, o),
    ensures out_keeps(h0, o),
{
    match o1 {
        Outcome2::Raise(s1, v) => lemma_raised_keeps(p, h0, s1, v, o),
        _ => {},
    }
}

/// The task primitives write the running task's stack object and the
/// running task, neither of which is a program-heap object.
#[verifier::spinoff_prover]
proof fn lemma_task_step_keeps(p: Program2, h0: Seq<HeapObj>, s: State2, index: u16)
    requires program_heap_ok(p, h0), keeps(h0, s),
    ensures out_keeps(h0, task_step(p, s, index)),
{
    let a = sp::base(s);
    if index as int == toit_spec::v2::verifier::PRIM_TASK_NEW {
        let o = task_new_step(p, s, s.stack[a]);
        assert(task_step(p, s, index) == o);
        if !is_instance(as1(s), s.stack[a]) {
        } else if !sp::valid_method(p, sp::entry_method(p, toit_spec::spec_common::ENTRY_TASK))
            || !(0 <= builtin(p1(p), TASK_CLASS) < p.class_bits.len())
            || toit_spec::spec_common::instance_field_count(p1(p), builtin(p1(p), TASK_CLASS)) < 2 {
        } else {
            let stack_id = s.heap.len() as int;
            let heap = s.heap
                .push(toit_spec::v2::prim::stack_obj2(p, seq![s.stack[a]], Seq::empty(), 0))
                .push(toit_spec::v2::prim::new_task_obj2(p, stack_id, s.next_task_id as int));
            let s1 = State2 { next_task_id: (s.next_task_id + 1) as i64, ..s };
            let task = Value::Obj((stack_id + 1) as usize);
            assert(o == toit_spec::v2::prim::prim_success(p, s1, heap, task));
            assert(heap.subrange(0, s.heap.len() as int) =~= s.heap);
            assert(same_heap(heap, o));
            lemma_same_heap_keeps(h0, s, heap, o);
        }
    } else {
        let to = s.stack[a];
        let detach = s.stack[a + 1];
        let o = task_transfer_step(p, s, to, detach);
        assert(task_step(p, s, index) == o);
        let from = Value::Obj(s.task);
        if !is_task(p, s, to) || !(detach == sp::true2(p) || detach == sp::false2(p)) {
        } else if from == to {
        } else if !is_task(p, s, from) || !has_stack2(s, from) || s.frames.len() == 0 {
        } else if !has_stack2(s, to) || !toit_spec::v2::prim::resumable(s, to) {
        } else {
            let from_stack = task_stack_ref(s, from);
            let fs = obj_id(from_stack);
            // The running task's stack object is a suspended stack, the
            // running task a task: neither is in the program heap.
            assert(0 <= fs < s.heap.len() && s.heap[fs].body is Stack2);
            assert(fs >= h0.len()) by {
                if fs < h0.len() { assert(s.heap[fs] == h0[fs]); assert(!(h0[fs].body is Stack2)); }
            }
            let ft = s.task as int;
            assert(0 <= ft < s.heap.len() && s.heap[ft].class_id as int == task_class(p));
            assert(ft >= h0.len()) by {
                if ft < h0.len() { assert(s.heap[ft] == h0[ft]); assert(h0[ft].class_id as int != task_class(p)); }
            }
            let saved = HeapObj { body: Body::Stack2(s.stack, s.frames, s.bci), ..obj(as1(s), from_stack) };
            let s1 = State2 { heap: s.heap.update(fs, saved), ..s };
            let s2 = if detach == sp::true2(p) {
                State2 { heap: set_field(as1(s1), from, 0, toit_spec::spec_common::smi(0)).heap, ..s1 }
            } else { s1 };
            assert(keeps(h0, s1));
            assert(keeps(h0, s2));
            match obj(as1(s2), task_stack_ref(s2, to)).body {
                Body::Stack2(words, frames, bci) => {
                    assert(o == resume(p, s2, to, words, frames, bci as int));
                    assert(same_heap(s2.heap, o));
                    assert(s2.heap.subrange(0, s2.heap.len() as int) =~= s2.heap);
                    lemma_same_heap_keeps(h0, s2, s2.heap, o);
                },
                _ => {},
            }
        }
    }
}

/// Every completion of a PRIMITIVE step keeps the program heap: a missing
/// or denied primitive does not touch the heap; a primitive's return keeps
/// every read-only object (`prim_heap_ok`, the per-primitive fact the
/// theorem consumes); the task primitives write no program-heap object.
pub proof fn lemma_completion_keeps(p: Program2, h0: Seq<HeapObj>, s: State2, module: u8, index: u16, o: Outcome2)
    requires program_heap_ok(p, h0), keeps(h0, s), completion(p, s, module, index, o),
    ensures out_keeps(h0, o),
{
    if o == prim_missing(p, s) {
    } else if o == prim_denied(p, s) {
    } else if exists|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet| #[trigger] prim_returns(p, s, module, index, h2, r)
            && o == prim_complete(p, s, h2, r) {
        let (h2, r) = choose|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet|
            #[trigger] prim_returns(p, s, module, index, h2, r) && o == prim_complete(p, s, h2, r);
        assert(prim_default(p, s.heap, h2, r));
        assert(prim_heap_ok(p, s.heap, h2));
        // The clause of the primitive contract this theorem consumes.
        assert(ro_kept(s.heap, h2)) by {
            assert forall|i: int| 0 <= i < s.heap.len() && (#[trigger] s.heap[i]).ro implies h2[i] == s.heap[i] by {
                assert(h2[i].class_id == s.heap[i].class_id);
            }
        }
        let s3 = with_heap2(s, h2);
        lemma_keeps_ro_kept(p, h0, s, s3);
        match r {
            toit_spec::v2::prim::PrimRet::Success(v) => {
                assert(same_heap(h2, o));
            },
            toit_spec::v2::prim::PrimRet::Failure(v) => {
                assert(same_heap(h2, o));
            },
            toit_spec::v2::prim::PrimRet::OutOfMemory(v) => {
                assert(same_heap(h2, o));
            },
        }
        assert(h2.subrange(0, h2.len() as int) =~= h2);
        lemma_same_heap_keeps(h0, s3, h2, o);
    } else {
        assert(machine_completed(module, index) && o == task_step(p, s, index));
        lemma_task_step_keeps(p, h0, s, index);
    }
}

/// A resource throw starts from `s` (or the try block a TRY enters) and
/// does not touch the heap.
pub proof fn lemma_resource_keeps(p: Program2, h0: Seq<HeapObj>, s: State2, o1: Outcome2)
    requires program_heap_ok(p, h0), keeps(h0, s), resource_throw(p, s, o1),
    ensures out_keeps(h0, o1),
{
    let s0 = resource_state(p, s);
    assert(s0.heap == s.heap);
    lemma_unwind_heap(p, s0, Unwind::Throw(toit_spec::v2::prim::out_of_memory(p)));
    let b = s.bci as int;
    let op = toit_spec::v2::bytecodes::base_op(p.bytecodes[b]);
    lemma_invoke_virtual_heap(p, s, p.invoke_offsets[op - toit_spec::v2::bytecodes::INVOKE_EQ] as int,
        if op == toit_spec::v2::bytecodes::INVOKE_AT_PUT { 3int } else { 2int }, 1);
    assert(same_heap(s.heap, o1));
    assert(s.heap.subrange(0, s.heap.len() as int) =~= s.heap);
    lemma_same_heap_keeps(h0, s, s.heap, o1);
}

/// Every outcome of a state keeps the program heap.
pub proof fn lemma_outcome_keeps(p: Program2, h0: Seq<HeapObj>, s: State2, o: Outcome2)
    requires program_heap_ok(p, h0), keeps(h0, s), outcome(p, s, o),
    ensures out_keeps(h0, o),
{
    lemma_step_ro(p, s);
    lemma_out_keeps(p, h0, s, sp::step(p, s));
    if completes(p, sp::step(p, s), o) {
        lemma_completes_keeps(p, h0, sp::step(p, s), o);
    } else if exists|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o) {
        let o1 = choose|o1: Outcome2| #[trigger] resource_throw(p, s, o1) && completes(p, o1, o);
        lemma_resource_keeps(p, h0, s, o1);
        lemma_completes_keeps(p, h0, o1, o);
    } else {
        match sp::step(p, s) {
            Outcome2::Primitive(s1, module, index) => {
                let o1 = choose|o1: Outcome2| #[trigger] completion(p, s1, module, index, o1) && completes(p, o1, o);
                lemma_completion_keeps(p, h0, s1, module, index, o1);
                lemma_completes_keeps(p, h0, o1, o);
            },
            _ => {},
        }
    }
}

// ---------------------------------------------------------------------------
// Runs.

/// One `advances` (a step with its completions, collections around it)
/// keeps the program heap.
pub proof fn lemma_advances_keeps(p: Program2, h0: Seq<HeapObj>, g0: State2, g1: State2)
    requires program_heap_ok(p, h0), keeps(h0, g0), advances(p, g0, g1),
    ensures keeps(h0, g1),
{
    if g1 == g0 {
    } else if exists|o: Outcome2| #[trigger] outcome(p, g0, o) && continues(o, g1) {
        let o = choose|o: Outcome2| #[trigger] outcome(p, g0, o) && continues(o, g1);
        lemma_outcome_keeps(p, h0, g0, o);
    } else {
        let (ga, gb) = choose|ga: State2, gb: State2| #[trigger] gc_around(p, g0, ga, gb, g1);
        lemma_gc_steps_keeps(p, h0, g0, ga);
        if gb != ga {
            let o = choose|o: Outcome2| #[trigger] outcome(p, ga, o) && continues(o, gb);
            lemma_outcome_keeps(p, h0, ga, o);
        }
        lemma_gc_steps_keeps(p, h0, gb, g1);
    }
}

proof fn lemma_chain_keeps(p: Program2, h0: Seq<HeapObj>, tr: Seq<State2>, i: int)
    requires program_heap_ok(p, h0), chain(p, tr), 0 <= i < tr.len(), keeps(h0, tr[0]),
    ensures keeps(h0, tr[i]),
    decreases i,
{
    if i > 0 {
        lemma_chain_keeps(p, h0, tr, i - 1);
        assert(advances(p, tr[i - 1], tr[i - 1 + 1]));
        lemma_advances_keeps(p, h0, tr[i - 1], tr[i]);
    }
}

/// `reaches` keeps the program heap.
pub proof fn lemma_reaches_keeps(p: Program2, h0: Seq<HeapObj>, g0: State2, g1: State2)
    requires program_heap_ok(p, h0), keeps(h0, g0), reaches(p, g0, g1),
    ensures keeps(h0, g1),
{
    let tr = choose|tr: Seq<State2>| #[trigger] chain(p, tr) && tr.len() >= 1 && tr[0] == g0 && tr.last() == g1;
    lemma_chain_keeps(p, h0, tr, tr.len() - 1);
}

/// The invariant gives the statement.
pub proof fn lemma_kept(p: Program2, h0: Seq<HeapObj>, s: State2)
    requires program_heap_ok(p, h0), keeps(h0, s),
    ensures program_heap_kept(h0, s),
{
    assert forall|k: int| 0 <= k < h0.len() implies #[trigger] s.heap[k] == h0[k] && s.heap[k].ro by {
        assert(h0[k].ro);
    }
    assert forall|k: int, j: int| 0 <= k < h0.len() && 0 <= j < obj_vals(s.heap[k]).len() implies
        ph_ref(s.heap, h0.len() as int, #[trigger] obj_vals(s.heap[k])[j]) by {
        assert(s.heap[k] == h0[k]);
        let v = obj_vals(h0[k])[j];
        assert(good(h0, v));
        match v {
            Value::Obj(id) => {
                assert(s.heap[id as int] == h0[id as int]);
                assert(h0[id as int].ro);
            },
            _ => {},
        }
    }
}

/// The initial state starts with the program heap.
pub proof fn lemma_initial_keeps(p: Program2, h0: Seq<HeapObj>, globals0: Seq<Value>)
    ensures keeps(h0, initial_state(p, h0, globals0)),
{
    let s = initial_state(p, h0, globals0);
    assert forall|k: int| 0 <= k < h0.len() implies #[trigger] s.heap[k] == h0[k] by {}
}

/// The loader's program heap satisfies `program_heap_ok`: the image check
/// decodes every program-heap object as read-only (`image::obj_at`), and
/// `loaded_ok` gives the rest (`loaded_obj_ok`: no suspended stack or task,
/// its values are values of the program heap).
pub proof fn lemma_program_heap_ok(p: &Program)
    requires crate::loader::from_image(p),
    ensures program_heap_ok(p.ap@, p.wit@.heap0),
{
    let w = p.wit@;
    assert(toit_spec::v2::image::image_rel(p.ro_start, p.img@, p.trusted@, w));
    assert(loaded_ok(w.ap, w.c, w.heap0, w.globals0));
    assert(p.ap@ == w.ap);
    lemma_heap0_ok(w.ap, w.heap0, p.ro_start, p.img@, w.ap.class_bits, w.addrs);
}

/// `lemma_program_heap_ok` from the two facts it uses (a small context:
/// `from_image` unfolds to the whole image relation).
#[verifier::spinoff_prover]
proof fn lemma_heap0_ok(ap: Program2, h0: Seq<HeapObj>, start: usize, img: Seq<u8>, cb: Seq<u16>, addrs: Seq<usize>)
    requires
        loaded_heap_ok(ap, h0),
        addrs.len() == h0.len(),
        forall|i: int| 0 <= i < h0.len() ==> #[trigger] toit_spec::v2::image::obj_at(start, img, cb, addrs, addrs[i], h0[i]),
    ensures program_heap_ok(ap, h0),
{
    assert forall|k: int| 0 <= k < h0.len() implies {
        &&& (#[trigger] h0[k]).ro
        &&& !(h0[k].body is Stack2)
        &&& !(h0[k].body is Stack)
        &&& h0[k].class_id as int != task_class(ap)
    } by {
        assert(toit_spec::v2::image::obj_at(start, img, cb, addrs, addrs[k], h0[k]));
        reveal(toit_spec::v2::image::obj_at);
        assert(loaded_obj_ok(ap, h0, h0[k]));
        assert(basic_obj_ok(ap, h0, h0[k]));
    }
    assert forall|k: int, j: int| 0 <= k < h0.len() && 0 <= j < obj_vals(h0[k]).len() implies
        good(h0, #[trigger] obj_vals(h0[k])[j]) by {
        assert(loaded_obj_ok(ap, h0, h0[k]));
        assert(basic_obj_ok(ap, h0, h0[k]));
        match h0[k].body {
            Body::Instance(f) => { assert(good(h0, f[j])); },
            Body::Array(e) => { assert(good(h0, e[j])); },
            _ => {},
        }
    }
}

// ---------------------------------------------------------------------------
// The theorems.

/// The read-only program heap over a run, for the spec's run relation:
/// every state `g` the spec reaches from the initial state of a program
/// whose program heap `heap0` is as the loader establishes it
/// (`program_heap_ok`), by any number of steps (with their completions:
/// primitive calls, task switches, raises, resource throws) and
/// collections (`step::reaches`), has the program heap unchanged and
/// referring only to itself (`program_heap_kept`).
///
/// What it consumes of the primitives: only the clause of `prim_heap_ok`
/// (inside `completion`'s `prim_returns`) that a read-only object stays
/// as it was (`h[i].ro ==> h2[i] == h[i]`, with `h.len() <= h2.len()`).
/// `reaches` is the run relation of the process theorems; that the
/// machine's runs are in it is `step::run_loop`'s contract, which for C++
/// primitives rests on the trusted contract `primitive::gc_call_primitive`
/// (the C++ primitive returns one of the spec's completions:
/// TRUSTED.toml, CONTRACTS.toml bridge `primitive`), for the collections on
/// the collector's contract (`gc_steps`) and between runs on `resumed`.
pub proof fn theorem_program_heap_reached(p: Program2, heap0: Seq<HeapObj>, globals0: Seq<Value>, g: State2)
    requires
        program_heap_ok(p, heap0),
        reaches(p, initial_state(p, heap0, globals0), g),
    ensures
        program_heap_kept(heap0, g),
{
    lemma_initial_keeps(p, heap0, globals0);
    lemma_reaches_keeps(p, heap0, initial_state(p, heap0, globals0), g);
    lemma_kept(p, heap0, g);
}

/// The read-only program heap over the whole life of a process
/// (`theorem_process_image`'s hypotheses: a program the loader built from
/// an image accepted under the untrusted rules, a process the C++ started
/// and the scheduler drove through `ms.len()` runs with any number of
/// steps, task switches, primitive calls, retries and collections): at the
/// start of every run (`ms[i]`) and at the end of every run that the
/// process continues after (`es[i]`), every object of the program heap
/// (the image's objects, `p.wit@.heap0`, the first objects of the initial
/// state) has the id, class, read-only flag and contents it was loaded
/// with, lies in the program-heap address range, and refers only to
/// read-only program-heap objects.
///
/// Conditional on what the process theorem is: the C++ primitives satisfy
/// `prim_heap_ok`'s read-only clause (`h[i].ro ==> h2[i] == h[i]`; part of
/// the trusted contract of `primitive::gc_call_primitive`; proved for the
/// Rust ports), the collections are `gc_steps` (the in-place collector:
/// proved, `gcbridge::lemma_collected`; the generational one: trusted
/// through the GC assumptions), and `resumed` between runs.
#[verifier::spinoff_prover]
pub proof fn theorem_process_program_heap(p: &Program, ms: Seq<Machine>, es: Seq<Machine>, rs: Seq<(usize, i64)>,
    i: int)
    requires
        scheduled(p, ms, es, rs),
        crate::loader::from_image(p),
        crate::loader::started(p, &ms[0]),
        !p.trusted@,
        0 <= i < ms.len(),
    ensures
        program_heap_kept(p.wit@.heap0, ms[i].g@),
        forall|k: int| 0 <= k < p.wit@.heap0.len() ==> #[trigger] in_ro(p, ms[i].heap.addrs()[k]),
        i < es.len() ==> program_heap_kept(p.wit@.heap0, es[i].g@),
        i < es.len() ==> forall|k: int| 0 <= k < p.wit@.heap0.len() ==> #[trigger] in_ro(p, es[i].heap.addrs()[k]),
{
    let h0 = p.wit@.heap0;
    let s0 = initial_state(p.ap@, h0, p.wit@.globals0);
    // `theorem_process_image`'s steps (not called, so that it stays a
    // top-level theorem in THEOREMS.txt).
    crate::loader::theorem_loaded(p, &ms[0]);
    assert(p.ap@.unchecked == p.trusted@);
    theorem_process(p, h0, p.wit@.globals0, ms, es, rs, i);
    lemma_program_heap_ok(p);
    lemma_initial_keeps(p.ap@, h0, p.wit@.globals0);
    lemma_reaches_keeps(p.ap@, h0, s0, ms[i].g@);
    lemma_kept(p.ap@, h0, ms[i].g@);
    assert forall|k: int| 0 <= k < h0.len() implies #[trigger] in_ro(p, ms[i].heap.addrs()[k]) by {
        assert(ms[i].g@.heap[k].ro);
    }
    if i < es.len() {
        assert(run_ok(p, ms[i], es[i], rs[i], ms[i + 1]));
        assert(run_states(p, ms[i], es[i], rs[i]));
        lemma_reaches_keeps(p.ap@, h0, ms[i].g@, es[i].g@);
        lemma_kept(p.ap@, h0, es[i].g@);
        assert forall|k: int| 0 <= k < h0.len() implies #[trigger] in_ro(p, es[i].heap.addrs()[k]) by {
            assert(es[i].g@.heap[k].ro);
        }
    }
}

} // verus!
