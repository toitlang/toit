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

//! The bridge from the minor statement to the spec (GENERATIONAL.md,
//! stage B'; verified with the spec and core crates, `toit_gc_bridge`).
//!
//! `lemma_bridge_minor` is `bridge::lemma_bridge` for a minor collection:
//! from `gen::minor_objs` for a minor heap that represents the spec state
//! `s1` (after weak processing), it gives the core's `gcbridge::collected`
//! for the live set "outside from-space or copied", which keeps every old
//! object, garbage included. The only hypothesis that differs from
//! `lemma_bridge`'s: from-space is INSIDE the non-program heap (`from(h, i)
//! ==> i >= n0`) instead of equal to it. `lemma_spec_minor` composes it with
//! the core's `gcbridge::lemma_collected`: the minor collection is a
//! `toit_spec::v2::gc::collection`, hence a `gc_steps` step, with the spec
//! as it stands. `lemma_old_model`: every word the core models of every old
//! object is, after the write-back, the core's word of it under the new
//! address map.

use vstd::prelude::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::cheney::*;
use crate::statement::*;
use crate::bridge::*;
use crate::gen::*;
use crate::gscan::*;
use toit_spec::types::{Value, HeapObj, Body};
use toit_spec::v2::types::{State2, Program2};
use toit_spec::v2::gc::{obj_vals, zapped, collection, renamed, gc_steps, gc_chain};
use toit_verified_core::abs::{obj_model_ok, heap_model_ok};
use toit_verified_core::view::{word_val, is_word};
use toit_verified_core::gcbridge;

verus! {

/// THE MINOR BRIDGE: the minor statement, for a minor heap that represents
/// the spec state `s1` and whose from-space (the young objects) lies in
/// the non-program heap, implies the core's `gcbridge::collected` with the
/// live set "outside from-space or copied" and the new address map.
pub proof fn lemma_bridge_minor(ap: Program2, cb: Seq<u16>, s1: State2, n0: int,
                                c: Ctx, h: H, rem: spec_fn(int) -> bool, st: St, rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>)
    requires
        mheap_ok(c, h),
        minor_objs(h, rem, st, rptr, rv, rvp),
        rep(s1.heap, h, cb),
        heap_model_ok(s1.heap, h.addr, cb),
        0 <= n0 <= s1.heap.len(),
        forall|i: int| 0 <= i < s1.heap.len() ==> (#[trigger] s1.heap[i].ro <==> i < n0),
        forall|i: int| 0 <= i < s1.heap.len() && #[trigger] from(h, i) ==> i >= n0,
        forall|i: int| 0 <= i < ap.roots.len() ==> gcbridge::ro_const(s1.heap, #[trigger] ap.roots[i]),
        forall|i: int| 0 <= i < ap.literals.len() ==> gcbridge::ro_const(s1.heap, #[trigger] ap.literals[i]),
        state_live(s1, h, st),
    ensures
        gcbridge::collected(ap, cb, s1, live_seq(h, st), st.addr2, n0),
{
    let sh = s1.heap;
    let n = sh.len() as int;
    let lv = live_seq(h, st);
    assert forall|i: int| 0 <= i < n0 implies #[trigger] lv[i] by {
        if from(h, i) { assert(i >= n0); }
    }
    assert forall|j: int| 0 <= j < s1.stack.len() implies gcbridge::val_live_in(lv, #[trigger] s1.stack[j]) by {
        if s1.stack[j] is Obj { assert(val_live(h, st, aval(s1.stack[j]))); }
    }
    assert forall|j: int| 0 <= j < s1.globals.len() implies gcbridge::val_live_in(lv, #[trigger] s1.globals[j]) by {
        if s1.globals[j] is Obj { assert(val_live(h, st, aval(s1.globals[j]))); }
    }
    assert(val_live(h, st, AVal::Ref(s1.task as int)));
    assert forall|i: int, j: int| 0 <= i < n && lv[i] && 0 <= j < obj_vals(sh[i]).len()
        implies gcbridge::val_live_in(lv, #[trigger] obj_vals(sh[i])[j]) by {
        assert(obj_rep(sh[i], h.objs[i], cb, n));
        let v = obj_vals(sh[i])[j];
        if v is Obj {
            let k = choose|k: int| is_ref(h.objs[i], k) && #[trigger] h.objs[i].words[k] == AVal::Ref(v->Obj_0 as int);
            assert(live(h, st, i));
            assert(val_live(h, st, obj(h, i).words[k]));
        }
    }
    assert forall|i: int| 0 <= i < n && #[trigger] lv[i] implies st.addr2[i] & 3 == 1 && obj_model_ok(sh[i], cb, st.addr2) by {
        assert(live(h, st, i));
        assert(st.addr2[i] % 4 == 1);
        let a = st.addr2[i];
        assert(a % 4 == 1 ==> a & 3 == 1) by (bit_vector);
        assert(obj_model_ok(sh[i], cb, h.addr));
        lemma_obj_model_addr(sh[i], cb, h.addr, st.addr2);
    }
    assert forall|i: int, j: int| 0 <= i < n && 0 <= j < n && lv[i] && lv[j] && i != j
        implies #[trigger] st.addr2[i] != #[trigger] st.addr2[j] by {
        assert(live(h, st, i) && live(h, st, j));
    }
}

/// A MINOR COLLECTION IS A COLLECTION OF THE SPEC, and so a `gc_steps`
/// step: with `s1` the state after weak processing (`zapped(ap, s, s1)`)
/// represented by the minor heap, renumbering the live objects (every old
/// object, the copied young ones) gives a state the core's heap model
/// represents at the collector's addresses.
pub proof fn lemma_spec_minor(ap: Program2, cb: Seq<u16>, s: State2, s1: State2, n0: int,
                              c: Ctx, h: H, rem: spec_fn(int) -> bool, st: St, rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>)
    requires
        zapped(ap, s, s1),
        mheap_ok(c, h),
        minor_objs(h, rem, st, rptr, rv, rvp),
        rep(s1.heap, h, cb),
        heap_model_ok(s1.heap, h.addr, cb),
        0 <= n0 <= s1.heap.len(),
        forall|i: int| 0 <= i < s1.heap.len() ==> (#[trigger] s1.heap[i].ro <==> i < n0),
        forall|i: int| 0 <= i < s1.heap.len() && #[trigger] from(h, i) ==> i >= n0,
        forall|i: int| 0 <= i < ap.roots.len() ==> gcbridge::ro_const(s1.heap, #[trigger] ap.roots[i]),
        forall|i: int| 0 <= i < ap.literals.len() ==> gcbridge::ro_const(s1.heap, #[trigger] ap.literals[i]),
        state_live(s1, h, st),
    ensures ({
        let live = live_seq(h, st);
        let s2 = renamed(s1, gcbridge::ren_of(live), gcbridge::back_of(live));
        &&& collection(ap, s, s2)
        &&& gc_steps(ap, s, s2)
        &&& heap_model_ok(s2.heap, Seq::new(gcbridge::back_of(live).len(), |k: int| st.addr2[gcbridge::back_of(live)[k]]), cb)
    }),
{
    let live = live_seq(h, st);
    lemma_bridge_minor(ap, cb, s1, n0, c, h, rem, st, rptr, rv, rvp);
    gcbridge::lemma_collected(ap, cb, s, s1, live, st.addr2, n0);
    let s2 = renamed(s1, gcbridge::ren_of(live), gcbridge::back_of(live));
    let tr = seq![s, s2];
    assert(gc_chain(ap, tr)) by {
        assert forall|i: int| 0 <= i < tr.len() - 1 implies #[trigger] collection(ap, tr[i], tr[i + 1]) by {
            assert(i == 0);
        }
    }
    assert(tr[0] == s && tr.last() == s2);
}

/// The old objects in memory represent the spec's objects under the new
/// address map: every word the core models of a located old object is
/// the core's word of it (after the write-back, `gscan::old_words_ok`).
pub proof fn lemma_old_model(c: Ctx, cb: Seq<u16>, s1: State2, oc: OCtx, h: H, ol: Map<int, (int, int)>,
                             op: Map<(int, int), PointsTo<usize>>, a2: Seq<usize>)
    requires
        mheap_ok(c, h), rep(s1.heap, h, cb), old_words_ok(oc, h, ol, op, a2), a2.len() == s1.heap.len(),
    ensures
        forall|i: int, k: int| #[trigger] ol.contains_key(i) && 0 <= i < s1.heap.len() && #[trigger] is_word(s1.heap[i], k) ==>
            0 <= k < size(h, i) && word_val(s1.heap[i], cb, a2, k, op[(opg(ol, i), ooff(ol, i) + k)].value()),
{
    let n = s1.heap.len() as int;
    assert forall|i: int, k: int| #[trigger] ol.contains_key(i) && 0 <= i < s1.heap.len() && #[trigger] is_word(s1.heap[i], k) implies
        0 <= k < size(h, i) && word_val(s1.heap[i], cb, a2, k, op[(opg(ol, i), ooff(ol, i) + k)].value()) by {
        assert(obj_rep(s1.heap[i], h.objs[i], cb, n));
        assert(0 <= k < h.objs[i].words.len() && word_rep(s1.heap[i], h.objs[i], cb, n, k));
        assert(word_val(s1.heap[i], cb, a2, k, wval(h.objs[i], a2, k)));
        assert(obj_ok(obj(h, i)));
    }
}

} // verus!
