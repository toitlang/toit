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

//! The heap quota over whole runs (docs/sandbox-guarantee.md clause 10).
//!
//! The process heap's accounting lives in C++ (`ObjectHeap`,
//! `TwoSpaceHeap`): the bytes of the old space's and the new (or copying)
//! space's pages, the external bytes charged to the heap, the limits and
//! the quota `max_heap_bytes`. The core never writes them: it holds no
//! permission for those words (clause 3), and its inline allocation
//! (`ffi::Runtime::bump`) moves the new space's top inside the page it
//! already has. They change only inside the C++ calls that allocate or
//! collect, and between runs. The heap view carries them as ghost state
//! (`view::Heap::acct`), and the contracts of those calls state the
//! accounting clause: the C++ keeps the invariant `acct_ok` (in
//! `Machine::refines`, so every call whose contract ensures the views
//! refine a state keeps it, and in `prims::heap_inv` for the allocator of
//! the Rust primitives, `ffi::Allocator`). The clause is backed by the C++
//! jobs, not assumed alone: the ESBMC jobs `heap-quota-*` (the default
//! build: every entry point that changes a counter, from any state with
//! the invariant, and the base case of a new process) and
//! `heap-quota-rust-*` (TOIT_SANDBOX_RUST_GC: the copying mode's growth,
//! external allocation, refund and limit) prove that each C++ entry point
//! keeps it, under the collectors' contracts H-GC (the generational one)
//! and H-GC-R (the proved one's glue; in a VM built with
//! TOIT_SANDBOX_RUST_GC_EVACUATE its evacuation variant)
//! (docs/sandbox-guarantee.md 1.2, "Heap jobs").
//!
//! The run-level statement (`theorem_process_heap_bound`): in every state
//! of every run of an untrusted program, and inside a run after every
//! instruction (the run loop's invariant includes `Machine::inv`), the heap
//! is within its quota up to the slack `max(0, 1 page - M)`.

use vstd::prelude::*;
use crate::exec::*;
use crate::process::*;
use crate::step::*;

verus! {

/// The C++ heap's accounting counters (heap_quota.h's names): `old` and
/// `new` the bytes of the old and the new (copying) space's pages (`O`,
/// `N`: `Space::size`), `ext` the external bytes charged to the heap
/// (`E`: `ObjectHeap::external_memory_`), `reg` the sum of the accounting
/// sizes of the live registrations (the external objects with an active VM
/// finalizer and an `AllocationManager` buffer in flight), `limit` and
/// `pending` the limit and the pending limit (`L`, `P`), `max` the quota
/// (`M`: `max_heap_size_`, the policy's `max_heap_bytes`; 0 for no quota),
/// `page` the page size (`TOIT_PAGE_SIZE`).
pub ghost struct HeapAcct {
    pub old: int,
    pub new: int,
    pub ext: int,
    pub reg: int,
    pub limit: int,
    pub pending: int,
    pub max: int,
    pub page: int,
}

/// The counters a heap view starts with (`view::Heap::new`, at the run's
/// entry): some value, with no property; that they satisfy `acct_ok` is part
/// of the run loop's precondition (`Machine::refines`), which the trusted
/// inter-run contract states (`theorem::loaded`, `theorem::resumed`).
pub fn counters() -> (r: Ghost<HeapAcct>) {
    Ghost(arbitrary())
}

/// The bound: the quota, or the initial page for a quota below one page
/// (the slack `max(0, page - max)`).
pub open spec fn quota_bound(a: HeapAcct) -> int {
    if a.max >= a.page { a.max } else { a.page }
}

/// The accounting invariant (heap_quota.h (A) to (D)), for a heap with a
/// quota: the external counter is the sum of the live registrations, the
/// limits are within the quota, the pages and the external bytes are
/// within the bound, the pages are whole pages.
pub open spec fn acct_ok(a: HeapAcct) -> bool {
    &&& a.page > 0
    &&& a.max > 0 ==> {
        &&& a.ext == a.reg
        &&& a.pending <= a.max && a.limit <= a.max
        &&& 0 <= a.old && 0 <= a.new && 0 <= a.ext
        &&& a.old + a.new + a.ext <= quota_bound(a)
        &&& whole_pages(a)
    }
}

/// (D) The page counters count whole pages (opaque: the modulus is
/// nonlinear arithmetic, which every unfolding of `refines` would carry).
#[verifier::opaque]
pub open spec fn whole_pages(a: HeapAcct) -> bool {
    a.old % a.page == 0 && a.new % a.page == 0
}

/// THE HEAP BOUND: a heap with a quota `M > 0` holds at most
/// `max(M, 1 page)` bytes of pages and external memory; at most `M` when
/// `M` is at least a page (the defaults: 64 MB on hosts, 128 KB on devices).
pub open spec fn heap_bounded(a: HeapAcct) -> bool {
    a.max > 0 ==> {
        &&& a.old + a.new + a.ext <= quota_bound(a)
        &&& a.max >= a.page ==> a.old + a.new + a.ext <= a.max
    }
}

pub proof fn lemma_acct_bounded(a: HeapAcct)
    requires acct_ok(a),
    ensures heap_bounded(a),
{
}

/// A machine that satisfies the run loop's invariant has its heap within
/// the quota (inside a run: after every instruction).
pub proof fn lemma_inv_heap_bound(p: &Program, m: Machine)
    requires m.inv(p),
    ensures heap_bounded(m.heap.acct()),
{
    lemma_acct_bounded(m.heap.acct());
}

/// THE HEAP QUOTA OVER WHOLE RUNS. For a program the loader established,
/// not in the unchecked mode, in every scheduled run `i` (any number of
/// steps, task switches, primitive calls, retries and collections, and the
/// scheduler and the collector between runs), the heap of the machine the
/// run starts with, and of the machine it saves when it is preempted or
/// yields, is within its quota: at most `max(M, 1 page)` bytes of pages
/// and external memory, at most `M` for a quota of at least a page. The
/// hypotheses of `theorem_process`, whose run loop invariant carries the
/// accounting invariant: the accounting clause of the C++ calls' contracts
/// (above) and of the inter-run contract `theorem::resumed` (refines).
#[verifier::spinoff_prover]
pub proof fn theorem_process_heap_bound(p: &Program, heap0: Seq<toit_spec::types::HeapObj>,
    globals0: Seq<toit_spec::types::Value>, ms: Seq<Machine>, es: Seq<Machine>, rs: Seq<(usize, i64)>, i: int)
    requires
        scheduled(p, ms, es, rs),
        crate::theorem::loaded(p, &ms[0], heap0, globals0),
        !p.ap@.unchecked,
        0 <= i < ms.len(),
    ensures
        heap_bounded(ms[i].heap.acct()),
        i < es.len() ==> heap_bounded(es[i].heap.acct()),
{
    theorem_process(p, heap0, globals0, ms, es, rs, i);
    lemma_inv_heap_bound(p, ms[i]);
    if i < es.len() {
        assert(run_ok(p, ms[i], es[i], rs[i], ms[i + 1]));
        assert(run_states(p, ms[i], es[i], rs[i]));
        lemma_inv_heap_bound(p, es[i]);
    }
}

} // verus!
