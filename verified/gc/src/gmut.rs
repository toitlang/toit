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

//! The VM's mutator between two minor collections, and the two chains
//! (SMALLHEAPS.md section 5.10; the independent review of the aging delta,
//! findings 1 and 2). Proof only; nothing here changes a proved statement
//! or a trusted text.
//!
//! `gage::mstep` (one object's words changed with its layout kept and its
//! header card marked; allocation; a task switch) does not admit what the
//! VM does between two collections: a stack's top moves, and old objects
//! change without a card mark in words that hold no young reference (byte
//! and string contents, Smi stores, a string's hash code, the finalizer
//! bit, an external byte array's word 1). `vstep` admits all of it. One
//! step may change any number of objects:
//!
//! - (a) any word of any object may change without a card mark when the
//!   object then holds no young reference in a reference slot, or held one
//!   before (such stores: `wr_noyoung`, every young reference afterwards
//!   was in a reference slot before; `wr_raw`, the reference slots keep
//!   their words or get raw words, a Smi);
//! - (b) THE BARRIER: an old object (other than the running stack) that the
//!   step changed and that now holds a young reference has its header's
//!   card marked, unless it held a young reference before (then the card
//!   was marked already: the invariant). The VM's barriers mark the
//!   header's card on every reference store into the object, young or old
//!   (`GcMetadata::insert_into_remembered_set(this)` in `Array::at_put`,
//!   `Instance::at_put`, `Array::fill`; the core's `Heap::set_field`,
//!   `set_element`, `array_copy`, `set_word`: `card_marked(obj)`, the card
//!   of the tagged address, the header's): `wr_marked`;
//! - (c) the running stack changes freely (its top, its words): no card;
//!   a task switch marks the card of the stack that stops running;
//! - (d) allocation appends young objects; no object changes generation;
//! - (e) no located old object changes its size;
//! - no card byte is cleared (`gage::marks_kept`);
//! - a changed old object refers to objects of the heap only;
//! - the running stack is young or a located old object.
//!
//! With `vframe` (the mutator writes no word of an old page, below its used
//! words, that is no located object's), a run of `vstep`s keeps the
//! invariant `vinv` (T1's E7 but for the running stack) and the tiling.
//!
//! The two chains, each from a minor collection's precondition and its
//! result (`gmin::minor_done`) to the next minor collection's E7
//! (`entry::entry_minor_ok`'s `rs_ok_but`), `gmin::minor_collect`'s `rs_ok`
//! after `grun::mark_running`, and E6's tiling (`otiled`, with `obounds`,
//! `oapart`):
//!
//! - `theorem_minor_chain`: the collection promoted its kept pages (no
//!   aging): nothing is young after it, any card bytes (through
//!   `theorem_chain_nothing_young`, which also covers the time after a
//!   full collection from its own start state);
//! - `theorem_minor_chain_aging`: the collection kept its page young: the
//!   card bytes the scan read, none cleared since.
//!
//! The run starts from a heap DEFINED from the collection's result
//! (`aged_heap`, `promoted_heap`: the old objects as before, the survivors
//! as copied, the new address map `st.addr2`), and the theorems prove that
//! the memory after the collection holds it (finding 2: the start state
//! was a free hypothesis of `gage::theorem_aging_chain`). The heap after
//! weak processing that it is built from exists (`lemma_minor_after`).
//! What stays outside: the steps are the VM's (H-CARDS-U/T, E1, the
//! mapping of SMALLHEAPS.md 5.10), and that the chain's last state and the
//! next derivation describe the same memory (`gnext::embeds`; given it,
//! `gnext::theorem_next_derivation` carries the conclusions into the next
//! derivation's index space). The chains after a full collection, from
//! its result: `gnext::theorem_chain_after_compaction`, `_sweep`,
//! `_evacuation`.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::cheney::*;
use crate::statement::*;
use crate::shrink::*;
use crate::fin::*;
use crate::weak::*;
use crate::inplace::*;
use crate::icollect::*;
use crate::gen::*;
use crate::gscan::*;
use crate::gmin::*;
use crate::grun::*;
use crate::tiling::*;
use crate::gage::*;

verus! {

// ---------------------------------------------------------------------------
// 1. The step model.

/// Object `o` holds, in one of its reference slots, a reference to an
/// object that is young in `h`.
pub open spec fn holds_young(h: H, o: AObj) -> bool {
    exists|k: int| is_ref(o, k) && #[trigger] yref(h, o.words[k])
}

/// Object `o`'s reference slots refer to objects `0 .. n` only.
pub open spec fn refs_below(o: AObj, n: int) -> bool {
    forall|k: int| is_ref(o, k) ==> (#[trigger] o.words[k] matches AVal::Ref(i) ==> 0 <= i < n)
}

/// ONE STEP OF THE VM'S MUTATOR (any number of objects changed), from heap
/// `h0`, card bytes `cp0` and running stack `x0` to `h1`, `cp1`, `x1`, for
/// the located old objects `ol`.
pub open spec fn vstep(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                       h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int) -> bool {
    let n0 = h0.objs.len() as int;
    // (d) Allocation appends young objects; no object changes generation.
    &&& n0 <= h1.objs.len()
    &&& forall|j: int| 0 <= j < n0 ==> (#[trigger] from(h1, j) <==> from(h0, j))
    &&& forall|j: int| n0 <= j < h1.objs.len() ==> #[trigger] from(h1, j)
    // No card byte is cleared.
    &&& marks_kept(cp0, cp1)
    // (e) No located old object changes its size.
    &&& forall|j: int| #[trigger] ol.contains_key(j) && 0 <= j < n0 ==> size(h1, j) == size(h0, j)
    // A changed old object refers to objects of the heap.
    &&& forall|j: int| 0 <= j < n0 && !from(h0, j) && #[trigger] obj(h1, j) != obj(h0, j)
            ==> refs_below(obj(h1, j), h1.objs.len() as int)
    // (a), (b) THE BARRIER: a changed old object other than the running
    // stack that holds a young reference has its header's card marked, or
    // held a young reference before.
    &&& forall|j: int| 0 <= j < n0 && !from(h0, j) && j != x0 && #[trigger] obj(h1, j) != obj(h0, j)
            && holds_young(h1, obj(h1, j)) ==> rem_bytes(ol, cp1)(j) || holds_young(h1, obj(h0, j))
    // (c), (f) A task switch marks the card of the stack that stops running;
    // the running stack is young or a located old object.
    &&& x1 != x0 && ol.contains_key(x0) ==> rem_bytes(ol, cp1)(x0)
    &&& old_obj(h1, x1) ==> ol.contains_key(x1)
}

/// A run of the mutator: states `0 .. hs.len()`, each step a `vstep`.
pub open spec fn vrun(ol: Map<int, (int, int)>, hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>) -> bool {
    &&& hs.len() >= 1 && cps.len() == hs.len() && xs.len() == hs.len()
    &&& forall|i: int| 0 <= i < hs.len() - 1 ==> #[trigger] vstep(ol, hs[i], cps[i], xs[i], hs[i + 1], cps[i + 1], xs[i + 1])
}

/// The old pages' words along a run (`oms[i]` in state `i`): no step writes
/// a word of an old page of `oc`, below its used words, that starts no
/// located object and lies inside none (a filler).
pub open spec fn vframe(oc: OCtx, ol: Map<int, (int, int)>, hs: Seq<H>, oms: Seq<Map<(int, int), PointsTo<usize>>>) -> bool {
    &&& oms.len() == hs.len()
    &&& forall|i: int, p: int, o: int| 0 <= i < hs.len() - 1 && 0 <= p < oc.no && 0 <= o < oend(oc, p)
            && !oobj_at(ol, p, o) && !oinside(hs[i], ol, p, o) ==> #[trigger] oms[i + 1][(p, o)] == oms[i][(p, o)]
}

/// THE INVARIANT: T1's E7 but for the running stack (`grun::rs_ok_but`),
/// the running stack young or located, the old objects' references inside
/// the heap.
pub open spec fn vinv(ol: Map<int, (int, int)>, h: H, cp: Map<(int, int), PointsTo<u8>>, x: int) -> bool {
    &&& rs_ok_but(h, rem_bytes(ol, cp), x)
    &&& old_obj(h, x) ==> ol.contains_key(x)
    &&& forall|j: int| #[trigger] old_obj(h, j) ==> refs_below(obj(h, j), h.objs.len() as int)
}

// ---------------------------------------------------------------------------
// 2. The real store paths, as step shapes (SMALLHEAPS.md 5.10 maps each
// path of the VM to one of them).

/// A store with the barrier: the object's header card is marked when it is
/// a located old object, and an old object written is a located one (the
/// process heap; the program heap is not written).
pub open spec fn wr_marked(ol: Map<int, (int, int)>, h0: H, cp1: Map<(int, int), PointsTo<u8>>, j: int) -> bool {
    &&& ol.contains_key(j) ==> rem_bytes(ol, cp1)(j)
    &&& old_obj(h0, j) ==> ol.contains_key(j)
}

/// A store without the barrier that adds no young reference: every young
/// reference in a reference slot of the new object was in a reference slot
/// of the old one (a raw store; a reference to an old object, such as null;
/// a copy within the object, `array_replace` with `dest == source`).
pub open spec fn wr_noyoung(h1: H, o0: AObj, o1: AObj) -> bool {
    forall|k: int| is_ref(o1, k) && #[trigger] yref(h1, o1.words[k]) ==>
        exists|k0: int| is_ref(o0, k0) && #[trigger] o0.words[k0] == o1.words[k]
}

/// A raw store: the reference slots stay where they are and each keeps its
/// word or gets a raw word (a Smi; for objects without reference slots,
/// any word: bytes, string contents, a string's hash code, the finalizer
/// bit, an external byte array's word 1, when the layout stays).
pub open spec fn wr_raw(o0: AObj, o1: AObj) -> bool {
    &&& lay(o1).lo == lay(o0).lo && lay(o1).hi == lay(o0).hi
    &&& forall|k: int| lay(o1).lo <= k < lay(o1).hi ==> #[trigger] o1.words[k] == o0.words[k] || o1.words[k] is Raw
}

/// A store with the barrier meets the barrier clause.
pub proof fn lemma_wr_marked(ol: Map<int, (int, int)>, h0: H, h1: H, cp1: Map<(int, int), PointsTo<u8>>, j: int)
    requires wr_marked(ol, h0, cp1, j), old_obj(h0, j),
    ensures rem_bytes(ol, cp1)(j),
{
}

/// A store that adds no young reference meets the barrier clause.
pub proof fn lemma_wr_noyoung(h1: H, o0: AObj, o1: AObj)
    requires wr_noyoung(h1, o0, o1), holds_young(h1, o1),
    ensures holds_young(h1, o0),
{
    let k = choose|k: int| is_ref(o1, k) && #[trigger] yref(h1, o1.words[k]);
    let k0 = choose|k0: int| is_ref(o0, k0) && #[trigger] o0.words[k0] == o1.words[k];
    assert(yref(h1, o0.words[k0]));
}

/// A raw store adds no young reference.
pub proof fn lemma_wr_raw(h1: H, o0: AObj, o1: AObj)
    requires wr_raw(o0, o1),
    ensures wr_noyoung(h1, o0, o1),
{
    assert forall|k: int| is_ref(o1, k) && #[trigger] yref(h1, o1.words[k]) implies
        exists|k0: int| is_ref(o0, k0) && #[trigger] o0.words[k0] == o1.words[k] by {
        assert(o1.words[k] == o0.words[k] || o1.words[k] is Raw);
        assert(is_ref(o0, k) && o0.words[k] == o1.words[k]);
    }
}

/// `gage::mstep` (with the running stack young or located) is a `vstep`:
/// the new model only admits more.
pub proof fn lemma_mstep_vstep(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                               h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int)
    requires mstep(ol, h0, cp0, x0, h1, cp1, x1), old_obj(h0, x0) ==> ol.contains_key(x0),
    ensures vstep(ol, h0, cp0, x0, h1, cp1, x1),
{
    let n0 = h0.objs.len() as int;
    if exists|j: int| #[trigger] mstore(ol, h0, cp0, x0, h1, cp1, x1, j) {
        let j = choose|j: int| #[trigger] mstore(ol, h0, cp0, x0, h1, cp1, x1, j);
        assert forall|j2: int| #[trigger] ol.contains_key(j2) && 0 <= j2 < n0 implies size(h1, j2) == size(h0, j2) by {
            if j2 != j {
                assert(obj(h1, j2) == obj(h0, j2));
            }
        }
        assert forall|j2: int| 0 <= j2 < n0 && !from(h0, j2) && #[trigger] obj(h1, j2) != obj(h0, j2)
            implies refs_below(obj(h1, j2), h1.objs.len() as int) by {
            assert(j2 == j);
        }
        assert forall|j2: int| 0 <= j2 < n0 && !from(h0, j2) && j2 != x0 && #[trigger] obj(h1, j2) != obj(h0, j2)
            && holds_young(h1, obj(h1, j2)) implies rem_bytes(ol, cp1)(j2) || holds_young(h1, obj(h0, j2)) by {
            assert(j2 == j);
            assert(ol.contains_key(j));
        }
        assert forall|j2: int| 0 <= j2 < n0 implies (#[trigger] from(h1, j2) <==> from(h0, j2)) by {}
        if old_obj(h1, x1) {
            assert(old_obj(h0, x0));
        }
    } else if malloc(h0, cp0, x0, h1, cp1, x1) {
        assert forall|j2: int| #[trigger] ol.contains_key(j2) && 0 <= j2 < n0 implies size(h1, j2) == size(h0, j2) by {
            assert(obj(h1, j2) == obj(h0, j2));
        }
        assert forall|j2: int| 0 <= j2 < n0 implies (#[trigger] from(h1, j2) <==> from(h0, j2)) by {
            assert(obj(h1, j2) == obj(h0, j2));
        }
        assert forall|j2: int| 0 <= j2 < n0 && !from(h0, j2) && #[trigger] obj(h1, j2) != obj(h0, j2)
            implies refs_below(obj(h1, j2), h1.objs.len() as int) by {
            assert(obj(h1, j2) == obj(h0, j2));
        }
        assert forall|j2: int| 0 <= j2 < n0 && !from(h0, j2) && j2 != x0 && #[trigger] obj(h1, j2) != obj(h0, j2)
            && holds_young(h1, obj(h1, j2)) implies rem_bytes(ol, cp1)(j2) || holds_young(h1, obj(h0, j2)) by {
            assert(obj(h1, j2) == obj(h0, j2));
        }
        if old_obj(h1, x1) {
            if x1 >= n0 {
                assert(from(h1, x1));
            }
            assert(from(h1, x1) == from(h0, x1));
        }
    } else {
        assert(mswitch(ol, h0, cp0, x0, h1, cp1, x1));
    }
}

/// The step model is not empty: a step that changes nothing is a `vstep`
/// (so is every `gage::mstep`, `lemma_mstep_vstep`).
pub proof fn lemma_vstep_refl(ol: Map<int, (int, int)>, h: H, cp: Map<(int, int), PointsTo<u8>>, x: int)
    requires old_obj(h, x) ==> ol.contains_key(x),
    ensures vstep(ol, h, cp, x, h, cp, x),
{
}

// ---------------------------------------------------------------------------
// 3. A step keeps the invariant; a run keeps it, the sizes and the fillers.

/// A remembered object stays remembered when no card byte is cleared.
proof fn lemma_rem_stays(ol: Map<int, (int, int)>, cp0: Map<(int, int), PointsTo<u8>>, cp1: Map<(int, int), PointsTo<u8>>, j: int)
    requires marks_kept(cp0, cp1), rem_bytes(ol, cp0)(j),
    ensures rem_bytes(ol, cp1)(j),
{
    let key = (opg(ol, j), ooff(ol, j) / (CARD_WORDS as int));
    assert(cp0[key].value() != 0u8);
}

/// A STEP OF THE VM'S MUTATOR KEEPS THE INVARIANT.
pub proof fn lemma_vstep_inv(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                             h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int)
    requires vinv(ol, h0, cp0, x0), vstep(ol, h0, cp0, x0, h1, cp1, x1),
    ensures vinv(ol, h1, cp1, x1),
{
    let n0 = h0.objs.len() as int;
    assert forall|j: int| #[trigger] old_obj(h1, j) implies refs_below(obj(h1, j), h1.objs.len() as int) by {
        if j >= n0 {
            assert(from(h1, j));
        }
        assert(old_obj(h0, j));
        if obj(h1, j) == obj(h0, j) {
            assert(refs_below(obj(h0, j), n0));
            assert forall|k: int| is_ref(obj(h1, j), k) implies
                (#[trigger] obj(h1, j).words[k] matches AVal::Ref(i) ==> 0 <= i < h1.objs.len()) by {
                assert(obj(h0, j).words[k] == obj(h1, j).words[k]);
            }
        }
    }
    assert forall|j: int, k: int| old_obj(h1, j) && j != x1 && is_ref(obj(h1, j), k) && #[trigger] yref(h1, obj(h1, j).words[k])
        implies rem_bytes(ol, cp1)(j) by {
        if j >= n0 {
            assert(from(h1, j));
        }
        assert(old_obj(h0, j));
        if j == x0 {
            assert(ol.contains_key(x0));
        } else {
            assert(holds_young(h1, obj(h1, j)));
            if !rem_bytes(ol, cp1)(j) {
                // Then j held a young reference before: the invariant.
                if obj(h1, j) == obj(h0, j) {
                    assert(holds_young(h1, obj(h0, j)));
                }
                assert(holds_young(h1, obj(h0, j)));
                let k0 = choose|k0: int| is_ref(obj(h0, j), k0) && #[trigger] yref(h1, obj(h0, j).words[k0]);
                assert(refs_below(obj(h0, j), n0));
                let i = obj(h0, j).words[k0]->Ref_0;
                assert(0 <= i < n0);
                assert(from(h0, i));
                assert(yref(h0, obj(h0, j).words[k0]));
                assert(rem_bytes(ol, cp0)(j));
                lemma_rem_stays(ol, cp0, cp1, j);
            }
        }
    }
}

/// THE INVARIANT HOLDS ALONG A RUN.
pub proof fn lemma_vrun_inv(ol: Map<int, (int, int)>, hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>, n: int)
    requires vrun(ol, hs, cps, xs), vinv(ol, hs[0], cps[0], xs[0]), 0 <= n < hs.len(),
    ensures vinv(ol, hs[n], cps[n], xs[n]),
    decreases n,
{
    if n > 0 {
        lemma_vrun_inv(ol, hs, cps, xs, n - 1);
        let i = n - 1;
        assert(vstep(ol, hs[i], cps[i], xs[i], hs[i + 1], cps[i + 1], xs[i + 1]));
        lemma_vstep_inv(ol, hs[i], cps[i], xs[i], hs[i + 1], cps[i + 1], xs[i + 1]);
    }
}

/// Along a run the heap only grows and the located old objects keep their
/// sizes.
pub proof fn lemma_vrun_sizes(ol: Map<int, (int, int)>, hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>, n: int)
    requires vrun(ol, hs, cps, xs), 0 <= n < hs.len(),
    ensures
        hs[0].objs.len() <= hs[n].objs.len(),
        forall|j: int| #[trigger] ol.contains_key(j) && 0 <= j < hs[0].objs.len() ==> size(hs[n], j) == size(hs[0], j),
    decreases n,
{
    if n > 0 {
        lemma_vrun_sizes(ol, hs, cps, xs, n - 1);
        let i = n - 1;
        assert(vstep(ol, hs[i], cps[i], xs[i], hs[i + 1], cps[i + 1], xs[i + 1]));
        assert(hs[i + 1] == hs[n]);
        assert forall|j: int| #[trigger] ol.contains_key(j) && 0 <= j < hs[0].objs.len() implies size(hs[n], j) == size(hs[0], j) by {
            assert(size(hs[i], j) == size(hs[0], j));
            assert(0 <= j < hs[i].objs.len());
        }
    }
}

/// Located old objects of the first state: their extents are the same in
/// every state with their sizes.
proof fn lemma_inside_same(ol: Map<int, (int, int)>, h0: H, h1: H, p: int, o: int)
    requires forall|j: int| #[trigger] ol.contains_key(j) ==> 0 <= j < h0.objs.len() && size(h1, j) == size(h0, j),
    ensures oinside(h1, ol, p, o) <==> oinside(h0, ol, p, o),
{
    if oinside(h0, ol, p, o) {
        let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o < ooff(ol, j) + size(h0, j);
        assert(size(h1, j) == size(h0, j));
    }
    if oinside(h1, ol, p, o) {
        let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o < ooff(ol, j) + size(h1, j);
        assert(size(h1, j) == size(h0, j));
    }
}

/// THE FILLERS ALONG A RUN: no filler word of an old page changes.
pub proof fn lemma_vrun_frame(oc: OCtx, ol: Map<int, (int, int)>, hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                              oms: Seq<Map<(int, int), PointsTo<usize>>>, n: int)
    requires
        vrun(ol, hs, cps, xs), vframe(oc, ol, hs, oms), 0 <= n < hs.len(),
        forall|j: int| #[trigger] ol.contains_key(j) ==> 0 <= j < hs[0].objs.len(),
    ensures
        forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && !oobj_at(ol, p, o) && !oinside(hs[0], ol, p, o)
            ==> #[trigger] oms[n][(p, o)] == oms[0][(p, o)],
    decreases n,
{
    if n > 0 {
        lemma_vrun_frame(oc, ol, hs, cps, xs, oms, n - 1);
        let i = n - 1;
        lemma_vrun_sizes(ol, hs, cps, xs, i);
        assert forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && !oobj_at(ol, p, o) && !oinside(hs[0], ol, p, o)
            implies #[trigger] oms[n][(p, o)] == oms[0][(p, o)] by {
            lemma_inside_same(ol, hs[0], hs[i], p, o);
            assert(oms[i + 1][(p, o)] == oms[i][(p, o)]);
            assert(oms[i][(p, o)] == oms[0][(p, o)]);
        }
    }
}

/// TILING SURVIVES THE MUTATOR: a tiled, bounded, apart old space stays so
/// with the same pages and used words (`oc2` against `oc`), the same
/// located objects with the same sizes, and the same filler words.
pub proof fn lemma_tiled_same(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>,
                              oc2: OCtx, h2: H, op2: Map<(int, int), PointsTo<usize>>)
    requires
        otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol),
        oc2.no == oc.no, forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc2, p) == oend(oc, p),
        forall|j: int| #[trigger] ol.contains_key(j) ==> size(h2, j) == size(h, j),
        forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && !oobj_at(ol, p, o) && !oinside(h, ol, p, o)
            ==> #[trigger] op2[(p, o)] == op[(p, o)],
    ensures otiled(c, oc2, h2, ol, op2), obounds(oc2, h2, ol), oapart(h2, ol),
{
    assert forall|p: int, o: int| #[trigger] oinside(h2, ol, p, o) <==> oinside(h, ol, p, o) by {
        if oinside(h, ol, p, o) {
            let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o < ooff(ol, j) + size(h, j);
            assert(size(h2, j) == size(h, j));
        }
        if oinside(h2, ol, p, o) {
            let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o < ooff(ol, j) + size(h2, j);
            assert(size(h2, j) == size(h, j));
        }
    }
    // Offset 0 of a non-empty page is inside no object.
    assert forall|p: int| 0 <= p < oc2.no && oend(oc2, p) > 0 implies #[trigger] ostart_ok(ol, op2, p, 0) by {
        assert(ostart_ok(ol, op, p, 0));
        if oinside(h, ol, p, 0) {
            let k = choose|k: int| #[trigger] ol.contains_key(k) && opg(ol, k) == p && ooff(ol, k) < 0 < ooff(ol, k) + size(h, k);
        }
        if !oobj_at(ol, p, 0) {
            assert(op2[(p, 0int)] == op[(p, 0int)]);
        }
    }
    // An object's end, below the used words, is inside no other object.
    assert forall|j: int| #[trigger] ol.contains_key(j) implies
        ooff(ol, j) + size(h2, j) == oend(oc2, opg(ol, j)) || ostart_ok(ol, op2, opg(ol, j), ooff(ol, j) + size(h2, j)) by {
        let p = opg(ol, j);
        let e = ooff(ol, j) + size(h, j);
        assert(size(h2, j) == size(h, j));
        if e != oend(oc, p) {
            assert(0 <= p < oc.no && 0 <= ooff(ol, j) && e <= oend(oc, p));
            assert(ostart_ok(ol, op, p, e));
            if oinside(h, ol, p, e) {
                let k = choose|k: int| #[trigger] ol.contains_key(k) && opg(ol, k) == p && ooff(ol, k) < e < ooff(ol, k) + size(h, k);
                assert(k != j);
                assert(odisjoint(h, ol, j, k));
            }
            if !oobj_at(ol, p, e) {
                assert(op2[(p, e)] == op[(p, e)]);
            }
        }
    }
    // A filler is followed by the used words' end or a start.
    assert forall|p: int, o: int| 0 <= p < oc2.no && 0 <= o < oend(oc2, p) && #[trigger] ofiller(op2, p, o)
        && !oobj_at(ol, p, o) && !oinside(h2, ol, p, o) implies o + 1 == oend(oc2, p) || ostart_ok(ol, op2, p, o + 1) by {
        assert(!oinside(h, ol, p, o));
        assert(op2[(p, o)] == op[(p, o)]);
        assert(ofiller(op, p, o));
        if o + 1 != oend(oc, p) {
            assert(ostart_ok(ol, op, p, o + 1));
            if oinside(h, ol, p, o + 1) {
                let k = choose|k: int| #[trigger] ol.contains_key(k) && opg(ol, k) == p && ooff(ol, k) < o + 1 < ooff(ol, k) + size(h, k);
                if ooff(ol, k) == o {
                    assert(oobj_at(ol, p, o));
                } else {
                    assert(oinside(h, ol, p, o));
                }
            }
            if !oobj_at(ol, p, o + 1) {
                assert(op2[(p, o + 1)] == op[(p, o + 1)]);
            }
        }
    }
    assert forall|j: int| #[trigger] ol.contains_key(j) implies 0 <= opg(ol, j) < oc2.no && 0 <= ooff(ol, j) && 1 <= size(h2, j)
        && ooff(ol, j) + size(h2, j) <= oend(oc2, opg(ol, j)) by {
        assert(size(h2, j) == size(h, j));
    }
    assert forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 implies #[trigger] odisjoint(h2, ol, j1, j2) by {
        assert(size(h2, j1) == size(h, j1) && size(h2, j2) == size(h, j2));
        assert(odisjoint(h, ol, j1, j2));
    }
}

/// THE CHAIN'S RUN: from a state where the invariant holds, a run of the
/// VM's mutator ends in the next minor collection's E7 and, after
/// `grun::mark_running` (`cp3`), `minor_collect`'s `rs_ok`; a tiled old
/// space at the start (`oc`, `oms[0]`) is tiled at the end.
pub proof fn lemma_vrun_chain(c: Ctx, oc: OCtx, ol: Map<int, (int, int)>, hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>,
                              xs: Seq<int>, oms: Seq<Map<(int, int), PointsTo<usize>>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        vrun(ol, hs, cps, xs), vframe(oc, ol, hs, oms), vinv(ol, hs[0], cps[0], xs[0]),
        forall|j: int| #[trigger] ol.contains_key(j) ==> 0 <= j < hs[0].objs.len(),
        otiled(c, oc, hs[0], ol, oms[0]), obounds(oc, hs[0], ol), oapart(hs[0], ol),
        marks_kept(cps.last(), cp3), ol.contains_key(xs.last()) ==> rem_bytes(ol, cp3)(xs.last()),
    ensures
        rs_ok_but(hs.last(), rem_bytes(ol, cps.last()), xs.last()),
        rs_ok(hs.last(), rem_bytes(ol, cp3)),
        otiled(c, oc, hs.last(), ol, oms.last()), obounds(oc, hs.last(), ol), oapart(hs.last(), ol),
{
    let last = hs.len() - 1;
    lemma_vrun_inv(ol, hs, cps, xs, last);
    assert(hs.last() == hs[last] && xs.last() == xs[last] && cps.last() == cps[last] && oms.last() == oms[last]);
    assert forall|j: int| #[trigger] rem_bytes(ol, cps.last())(j) implies rem_bytes(ol, cp3)(j) by {
        lemma_rem_stays(ol, cps.last(), cp3, j);
    }
    lemma_rs_running(hs.last(), rem_bytes(ol, cps.last()), rem_bytes(ol, cp3), xs.last());
    lemma_vrun_sizes(ol, hs, cps, xs, last);
    lemma_vrun_frame(oc, ol, hs, cps, xs, oms, last);
    lemma_tiled_same(c, oc, hs[0], ol, oms[0], oc, hs.last(), oms.last());
}

/// THE CHAIN FROM A HEAP WITH NOTHING YOUNG (after a collection that left
/// no young object: a full collection, or a minor collection that promoted
/// its kept pages, `theorem_minor_chain`): with ANY card bytes at the
/// start, a run of the VM's mutator ends in the next minor collection's
/// E7, `minor_collect`'s `rs_ok` after `grun::mark_running` (`cp3`), and,
/// from a tiled old space at the start, E6's tiling. (T1's E7 argument
/// "no object was young, so any card state was a remembered set
/// (`gen::lemma_rs_empty_young`), and the barriers kept it", as one
/// statement.)
pub proof fn theorem_chain_nothing_young(c: Ctx, oc: OCtx, ol: Map<int, (int, int)>, hs: Seq<H>,
                                         cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                         oms: Seq<Map<(int, int), PointsTo<usize>>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        // The start: nothing young; the old objects refer to objects of
        // the heap; the running stack young or located; the old space
        // tiled, its located objects objects of the heap.
        forall|j: int| !(#[trigger] from(hs[0], j)),
        forall|j: int| #[trigger] old_obj(hs[0], j) ==> refs_below(obj(hs[0], j), hs[0].objs.len() as int),
        hs.len() >= 1, old_obj(hs[0], xs[0]) ==> ol.contains_key(xs[0]),
        forall|j: int| #[trigger] ol.contains_key(j) ==> 0 <= j < hs[0].objs.len(),
        otiled(c, oc, hs[0], ol, oms[0]), obounds(oc, hs[0], ol), oapart(hs[0], ol),
        // The mutator.
        vrun(ol, hs, cps, xs), vframe(oc, ol, hs, oms),
        // The next minor collection: mark_running's ensures for cp3.
        marks_kept(cps.last(), cp3), ol.contains_key(xs.last()) ==> rem_bytes(ol, cp3)(xs.last()),
    ensures
        rs_ok_but(hs.last(), rem_bytes(ol, cps.last()), xs.last()),
        rs_ok(hs.last(), rem_bytes(ol, cp3)),
        otiled(c, oc, hs.last(), ol, oms.last()), obounds(oc, hs.last(), ol), oapart(hs.last(), ol),
{
    let h0 = hs[0];
    assert forall|j: int, k: int| old_obj(h0, j) && j != xs[0] && is_ref(obj(h0, j), k) && #[trigger] yref(h0, obj(h0, j).words[k])
        implies rem_bytes(ol, cps[0])(j) by {
        assert(!from(h0, obj(h0, j).words[k]->Ref_0));
    }
    assert(vinv(ol, h0, cps[0], xs[0]));
    lemma_vrun_chain(c, oc, ol, hs, cps, xs, oms, cp3);
}

// ---------------------------------------------------------------------------
// 4. The heap after a minor collection, in its index space (finding 2).

/// The objects after a minor collection: the survivors as copied (shrunk
/// stacks: `shrink::cimg`) from the heap after weak processing `hf`, every
/// other object as in `h` (the old objects: their abstract words do not
/// change; the dead young objects: unreferenced, their pages freed or
/// reused).
pub open spec fn after_objs(c: Ctx, h: H, hf: H, st: St) -> Seq<AObj> {
    Seq::new(h.objs.len(), |j: int| if copied(st, j) { cimg(c, obj(hf, j)) } else { obj(h, j) })
}

/// The heap after a minor collection that kept its page young (aging): the
/// young objects are those of `h` (the survivors at their new places; the
/// dead ones are referred to by no live object), the address map the
/// collection's (`st.addr2`).
pub open spec fn aged_heap(c: Ctx, h: H, hf: H, st: St) -> H {
    H {
        objs: after_objs(c, h, hf, st),
        addr: st.addr2,
        loc: Map::new(h.loc.dom(), |j: int| if copied(st, j) { (cpg(st, j), coff(st, j)) } else { h.loc[j] }),
    }
}

/// The heap after a minor collection that promoted its kept pages: nothing
/// is young.
pub open spec fn promoted_heap(c: Ctx, h: H, hf: H, st: St) -> H {
    H { objs: after_objs(c, h, hf, st), addr: st.addr2, loc: Map::empty() }
}

/// Every old space described by `tiling::next_old` (the old pages after
/// the write-back, the kept pages appended) is tiled, bounded and apart.
pub open spec fn next_old_all(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, hf: H, st: St, tn: int,
                              op: Map<(int, int), PointsTo<usize>>) -> bool {
    forall|oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] next_old(c, oc, h, ol, hf, st, tn, op, oc2, h2, ol2, op2) ==>
            otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2)
}

/// WHAT A MINOR COLLECTION LEAVES, with `hf` the heap after its weak and
/// finalizer processing: the survivors are young objects of `h` that refer
/// to objects of the heap, the kept pages hold them (shrunk) under the new
/// address map, the new address map keeps the old addresses and puts each
/// survivor on its kept page, and the next old space is tiled.
pub open spec fn minor_after(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St, tn: int,
                             op: Map<(int, int), PointsTo<usize>>, hf: H) -> bool {
    let n = h.objs.len() as int;
    &&& hf.objs.len() == n && hf.loc == h.loc
    &&& st.addr2.len() == n
    &&& 1 <= tn <= c.nf && st.tus.len() == tn
    &&& forall|j: int| 0 <= j < n && !from(h, j) ==> #[trigger] st.addr2[j] == h.addr[j]
    &&& forall|j: int| 0 <= j < n && #[trigger] copied(st, j) ==> from(h, j)
            && 0 <= cpg(st, j) < tn && 0 <= coff(st, j)
            && st.addr2[j] == fs(c, cpg(st, j)) + coff(st, j) * W + 1
            && refs_below(cimg(c, obj(hf, j)), n)
    &&& forall|j: int, k: int| 0 <= j < n && copied(st, j) && 0 <= k < size(hf, j) ==>
            (#[trigger] st.tp[(cpg(st, j), coff(st, j) + k)]).is_init()
            && st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(cimg(c, obj(hf, j)), st.addr2, k)
    &&& next_old_all(c, oc, h, ol, hf, st, tn, op)
}

/// A shrunk copy refers to what the object refers to.
pub proof fn lemma_cimg_refs(c: Ctx, o: AObj, n: int)
    requires obj_ok(o), forall|k: int| lay(o).lo <= k < lay(o).hi ==> #[trigger] slot_ok(c, n, o.words[k]),
    ensures refs_below(cimg(c, o), n),
{
    let o2 = cimg(c, o);
    let d = red(c, o);
    if d == 0 {
        assert forall|k: int| is_ref(o2, k) implies (#[trigger] o2.words[k] matches AVal::Ref(i) ==> 0 <= i < n) by {
            assert(slot_ok(c, n, o.words[k]));
        }
    } else {
        lemma_same_abstraction(c, o);
        assert(htag(hdr(o)) == STACK_TAG);
        assert(STACK_MIN_ARRAY_WORD <= o.sw);
        assert(o2.words[0] == o.words[0]);
        assert(lay(o2).lo == o.sw + stop(o) - d && lay(o2).hi == o.sw + slen(o) - d);
        assert forall|k: int| is_ref(o2, k) implies (#[trigger] o2.words[k] matches AVal::Ref(i) ==> 0 <= i < n) by {
            assert(o2.words[k] == o.words[k + d]);
            assert(slot_ok(c, n, o.words[k + d]));
        }
    }
}

/// THE HEAP AFTER A MINOR COLLECTION EXISTS: from the collection's result,
/// some heap after weak processing `hf` has `minor_after`.
pub proof fn lemma_minor_after(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                               rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                               nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                               op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
    ensures exists|hf: H| #[trigger] minor_after(c, oc, h, ol, st, tn, op, hf),
{
    let h1 = shadow(c, h);
    let rv2 = rv + g;
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv2, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h1, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf) && ip_collected(c, hf, st, rptr, rv2, fin_roots(rv2, nodesw), tused, tn)
        && fin_done(c, hw, hf, st, rv2, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && kept_dense(hf, st, tn);
    lemma_weak_young(c, h1, hs, nodes, nodes2, hw, nodesw, hf, st, rv2, nm, ncb, nn, main);
    let n = h.objs.len() as int;
    let rvp = fin_roots(rv2, nodesw);
    assert(hf.loc == h.loc && hf.addr == h.addr && hf.objs.len() == n);
    assert(collected_objs(c, hf, st, rptr, rv2, rvp, tn) && ip_pages(c, hf, st, tused, tn));
    assert forall|j: int| 0 <= j < n && !from(h, j) implies #[trigger] st.addr2[j] == h.addr[j] by {
        assert(!from(hf, j));
    }
    assert forall|j: int| 0 <= j < n && #[trigger] copied(st, j) implies from(h, j)
        && 0 <= cpg(st, j) < tn && 0 <= coff(st, j)
        && st.addr2[j] == fs(c, cpg(st, j)) + coff(st, j) * W + 1
        && refs_below(cimg(c, obj(hf, j)), n) by {
        assert(from(hf, j));
        assert(st.tss[cpg(st, j)] == fs(c, cpg(st, j)));
        assert(obj_ok(obj(hf, j)) && slots_ok(c, hf, j));
        lemma_cimg_refs(c, obj(hf, j), n);
    }
    // The next old space: the old part after the write-back, the kept part.
    lemma_old_tiled_scatter(c, oc, h, ol, rem, g, gk, op0, op);
    assert forall|oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] next_old(c, oc, h, ol, hf, st, tn, op, oc2, h2, ol2, op2) implies
            otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2) by {
        lemma_next_old_all_one(c, oc, h, ol, hf, st, rptr, rv2, rvp, tused, tn, op, oc2, h2, ol2, op2);
    }
    assert(minor_after(c, oc, h, ol, st, tn, op, hf));
}

/// One described next old space is tiled, bounded and apart
/// (`tiling::lemma_next_old_one`, with the bounds and the disjointness).
proof fn lemma_next_old_all_one(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, hf: H, st: St, rptr: *mut usize, rv: Seq<AVal>,
                                rvp: Seq<AVal>, tused: *mut usize, tn: int, op: Map<(int, int), PointsTo<usize>>,
                                oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol),
        heap_ok(c, hf), ip_collected(c, hf, st, rptr, rv, rvp, tused, tn), kept_dense(hf, st, tn), hf.loc == h.loc,
        next_old(c, oc, h, ol, hf, st, tn, op, oc2, h2, ol2, op2),
    ensures otiled(c, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
{
    let ock = kept_oc(oc, st, tn);
    let olk = kept_ol(hf, st);
    assert(1 <= tn <= c.nf);
    assert(ock.no == tn);
    assert forall|p: int| 0 <= p < tn implies #[trigger] oend(ock, p) == st.tus[p] by {
        assert(wperm_ok(st.tup, p, tused, p));
        assert(0 <= st.tus[p] <= c.pw - 1);
    }
    assert forall|j: int| #[trigger] olk.contains_key(j) implies olk[j] == (cpg(st, j), coff(st, j))
        && size(h2, j) == lay(cimg(c, obj(hf, j))).size by {
        assert(0 <= j < hf.objs.len() && copied(st, j));
    }
    assert forall|j: int| #[trigger] olk.contains_key(j) <==> 0 <= j < hf.objs.len() && copied(st, j) by {}
    assert forall|p: int, o: int| 0 <= p < tn && 0 <= o < st.tus[p] implies #[trigger] st.tp[(p, o)] == st.tp[(p, o)] by {}
    lemma_kept_otiled(c, hf, st, rptr, rv, rvp, tn, ock, h2, olk, st.tp);
    // Old objects are not copies (copies are young).
    assert forall|j: int| #[trigger] ol.contains_key(j) implies !olk.contains_key(j) by {
        assert(old_obj(h, j));
        if 0 <= j < hf.objs.len() && copied(st, j) {
            assert(from(hf, j));
        }
    }
    assert forall|j: int| #[trigger] ol2.contains_key(j) <==> ol.contains_key(j) || olk.contains_key(j) by {}
    assert forall|j: int| #[trigger] olk.contains_key(j) implies ol2[j] == (oc.no + olk[j].0, olk[j].1) && size(h2, j) == size(h2, j) by {}
    assert forall|p: int| 0 <= p < ock.no implies #[trigger] oend(oc2, oc.no + p) == oend(ock, p) by {}
    assert forall|p: int, o: int| 0 <= p < ock.no && 0 <= o < oend(ock, p) implies #[trigger] op2[(oc.no + p, o)] == st.tp[(p, o)] by {}
    lemma_otiled_append(c, oc, h, ol, op, ock, h2, olk, st.tp, oc2, h2, ol2, op2);
    // Apart: within a part, each part's; across, different pages.
    assert forall|j1: int, j2: int| ol2.contains_key(j1) && ol2.contains_key(j2) && j1 != j2 implies #[trigger] odisjoint(h2, ol2, j1, j2) by {
        if ol.contains_key(j1) && ol.contains_key(j2) {
            assert(odisjoint(h, ol, j1, j2));
        } else if olk.contains_key(j1) && olk.contains_key(j2) {
            assert(odisjoint(h2, olk, j1, j2));
        } else if ol.contains_key(j1) {
            assert(opg(ol, j1) < oc.no);
        } else {
            assert(opg(ol, j2) < oc.no);
        }
    }
}

/// The old space after a minor collection that promoted its kept pages
/// (T2's relinking): `oc2` the old pages, then the `tn` kept pages with
/// their new tops as used words; `ol2` the old objects at their places,
/// then the survivors at their copies' places; the old pages' words `om`
/// those after the write-back, the kept pages' those the collection left.
pub open spec fn relinked(oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St, tn: int, op: Map<(int, int), PointsTo<usize>>,
                          oc2: OCtx, ol2: Map<int, (int, int)>, om: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& oc2.no == oc.no + tn
    &&& forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc2, p) == oend(oc, p)
    &&& forall|p: int| 0 <= p < tn ==> #[trigger] oend(oc2, oc.no + p) == st.tus[p]
    &&& forall|j: int| #[trigger] ol2.contains_key(j) <==> ol.contains_key(j) || (0 <= j < h.objs.len() && copied(st, j))
    &&& forall|j: int| #[trigger] ol.contains_key(j) ==> ol2[j] == ol[j]
    &&& forall|j: int| 0 <= j < h.objs.len() && #[trigger] copied(st, j) ==> ol2[j] == (oc.no + cpg(st, j), coff(st, j))
    &&& forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) ==> #[trigger] om[(p, o)] == op[(p, o)]
    &&& forall|p: int, o: int| 0 <= p < tn && 0 <= o < st.tus[p] ==> #[trigger] om[(oc.no + p, o)] == st.tp[(p, o)]
}

// ---------------------------------------------------------------------------
// 5. The chains.

/// The start heap's old objects are `h`'s, and its memory link.
proof fn lemma_after_link(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St, tn: int,
                          op: Map<(int, int), PointsTo<usize>>, hf: H, h0: H)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), old_words_ok(oc, h, ol, op, st.addr2),
        minor_after(c, oc, h, ol, st, tn, op, hf),
        h0.objs == after_objs(c, h, hf, st), h0.addr == st.addr2,
    ensures
        h0.objs.len() == h.objs.len(),
        forall|j: int| 0 <= j < h.objs.len() && !from(h, j) ==> #[trigger] obj(h0, j) == obj(h, j),
        forall|j: int| 0 <= j < h.objs.len() && #[trigger] copied(st, j) ==> obj(h0, j) == cimg(c, obj(hf, j)),
        old_words_ok(oc, h0, ol, op, h0.addr),
        forall|j: int, k: int| 0 <= j < h.objs.len() && copied(st, j) && 0 <= k < size(hf, j) ==>
            (#[trigger] st.tp[(cpg(st, j), coff(st, j) + k)]).is_init()
            && st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(obj(h0, j), h0.addr, k),
        forall|j: int| 0 <= j < h.objs.len() && !from(h, j) ==> #[trigger] h0.addr[j] == h.addr[j],
        forall|j: int| 0 <= j < h.objs.len() && #[trigger] copied(st, j) ==> 0 <= cpg(st, j) < tn
            && h0.addr[j] == fs(c, cpg(st, j)) + coff(st, j) * W + 1,
        forall|j: int| 0 <= j < h.objs.len() ==> refs_below(#[trigger] obj(h0, j), h.objs.len() as int),
{
    let n = h.objs.len() as int;
    assert forall|j: int| 0 <= j < n && !from(h, j) implies #[trigger] obj(h0, j) == obj(h, j) by {
        if copied(st, j) {
            assert(from(h, j));
        }
    }
    assert forall|j: int, k: int| ol.contains_key(j) && 0 <= k < size(h0, j) implies
        (#[trigger] op[(opg(ol, j), ooff(ol, j) + k)]).is_init() && op[(opg(ol, j), ooff(ol, j) + k)].value() == wval(obj(h0, j), h0.addr, k) by {
        assert(old_obj(h, j));
        assert(obj(h0, j) == obj(h, j));
    }
    assert forall|j: int| 0 <= j < n implies refs_below(#[trigger] obj(h0, j), n) by {
        if !copied(st, j) {
            assert(slots_ok(c, h, j));
            assert forall|k: int| is_ref(obj(h0, j), k) implies (#[trigger] obj(h0, j).words[k] matches AVal::Ref(i) ==> 0 <= i < n) by {
                assert(slot_ok(c, n, obj(h, j).words[k]));
            }
        }
    }
}

/// THE CHAIN WITHOUT AGING: minor collection (its kept pages promoted) ->
/// the VM's mutator -> the next minor collection. From `minor_collect`'s
/// precondition (the old space; any remembered set within the old objects)
/// and its result on `MINOR_DONE` (`minor_done`, the write-back's frame),
/// with `hf` a heap after its weak processing (`lemma_minor_after`: one
/// exists): the run starts from `promoted_heap` (nothing young; the memory
/// after the collection holds it: the ensures' first part) with ANY card
/// bytes, on the next old space (`oc2`, `ol2`, `oms[0]`: the old pages,
/// then the kept pages with their new tops, `tiling::next_old`), and ends
/// in the next minor collection's E7, `minor_collect`'s `rs_ok` after
/// `grun::mark_running` (`cp3`), and E6's tiling.
pub proof fn theorem_minor_chain(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                                 rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                 nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                 op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>, hf: H,
                                 oc2: OCtx, ol2: Map<int, (int, int)>,
                                 hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                 oms: Seq<Map<(int, int), PointsTo<usize>>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        // The minor collection: minor_collect's precondition (old space)
        // and its result on MINOR_DONE.
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
        minor_after(c, oc, h, ol, st, tn, op, hf),
        // The relinked old space: the old pages, then the kept pages.
        relinked(oc, h, ol, st, tn, op, oc2, ol2, oms[0]),
        // The mutator: a run from the heap after the collection.
        vrun(ol2, hs, cps, xs), vframe(oc2, ol2, hs, oms),
        hs[0] == promoted_heap(c, h, hf, st),
        old_obj(hs[0], xs[0]) ==> ol2.contains_key(xs[0]),
        // The next minor collection: mark_running's ensures for cp3.
        marks_kept(cps.last(), cp3), ol2.contains_key(xs.last()) ==> rem_bytes(ol2, cp3)(xs.last()),
    ensures
        // The start: nothing young; the old pages after the write-back and
        // the kept pages hold its objects under its address map.
        forall|j: int| !(#[trigger] from(hs[0], j)),
        old_words_ok(oc, hs[0], ol, op, hs[0].addr),
        forall|j: int, k: int| 0 <= j < h.objs.len() && copied(st, j) && 0 <= k < size(hf, j) ==>
            (#[trigger] st.tp[(cpg(st, j), coff(st, j) + k)]).is_init()
            && st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(obj(hs[0], j), hs[0].addr, k),
        // E7 of the next minor collection, and minor_collect's rs_ok.
        rs_ok_but(hs.last(), rem_bytes(ol2, cps.last()), xs.last()),
        rs_ok(hs.last(), rem_bytes(ol2, cp3)),
        // E6's tiling.
        otiled(c, oc2, hs.last(), ol2, oms.last()), obounds(oc2, hs.last(), ol2), oapart(hs.last(), ol2),
{
    let n = h.objs.len() as int;
    let h0 = hs[0];
    assert(old_words_ok(oc, h, ol, op, st.addr2));
    lemma_after_link(c, oc, h, ol, st, tn, op, hf, h0);
    // The start: nothing young, the old objects' references in the heap.
    assert forall|j: int| #[trigger] old_obj(h0, j) implies refs_below(obj(h0, j), h0.objs.len() as int) by {}
    // The located objects of the next old space are objects of the heap.
    assert forall|j: int| #[trigger] ol2.contains_key(j) implies 0 <= j < h0.objs.len() by {
        if ol.contains_key(j) {
            assert(old_obj(h, j));
        }
    }
    // The next old space is tiled at the start (tiling::next_old with the
    // start heap's sizes).
    assert forall|j: int| #[trigger] ol.contains_key(j) implies ol2[j] == ol[j] && size(h0, j) == size(h, j) by {
        assert(old_obj(h, j));
    }
    assert forall|j: int| 0 <= j < hf.objs.len() && #[trigger] copied(st, j) implies ol2[j] == (oc.no + cpg(st, j), coff(st, j))
        && size(h0, j) == lay(cimg(c, obj(hf, j))).size by {
        assert(obj(h0, j) == cimg(c, obj(hf, j)));
    }
    assert forall|j: int| #[trigger] ol2.contains_key(j) <==> ol.contains_key(j) || (0 <= j < hf.objs.len() && copied(st, j)) by {}
    assert(next_old(c, oc, h, ol, hf, st, tn, op, oc2, h0, ol2, oms[0]));
    assert(otiled(c, oc2, h0, ol2, oms[0]) && obounds(oc2, h0, ol2) && oapart(h0, ol2));
    theorem_chain_nothing_young(c, oc2, ol2, hs, cps, xs, oms, cp3);
}

/// THE CHAIN WITH AGING: minor collection (its kept page stays young) ->
/// the VM's mutator -> the next minor collection. From `minor_collect`'s
/// precondition (the old space; the remembered-set invariant for the card
/// bytes `cp0` the card scan read, after `grun::mark_running`) and its
/// result on `MINOR_DONE`, with `hf` a heap after its weak processing
/// (`lemma_minor_after`): the run starts from `aged_heap` (the survivors
/// young at their new places; the memory after the collection holds it)
/// with card bytes from which none of `cp0`'s marks was cleared (the
/// glue's), on the same old pages (`oc2`: the same number and used words;
/// `oms[0]` the old pages' words after the write-back), and ends in the
/// next minor collection's E7, `minor_collect`'s `rs_ok` after
/// `grun::mark_running` (`cp3`), and E6's tiling. Supersedes
/// `gage::theorem_aging_chain` and `gagekept::theorem_aging_chain_kept`
/// (`lemma_mstep_vstep`: their steps are `vstep`s).
pub proof fn theorem_minor_chain_aging(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St,
                                       rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                       nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                       op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>,
                                       cp0: Map<(int, int), PointsTo<u8>>, hf: H, oc2: OCtx,
                                       hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                       oms: Seq<Map<(int, int), PointsTo<usize>>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        // The minor collection: minor_collect's precondition (old space,
        // invariant) and its result on MINOR_DONE.
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        rs_ok(h, rem_bytes(ol, cp0)),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
        minor_after(c, oc, h, ol, st, tn, op, hf),
        // The glue: it cleared no card byte the scan read.
        marks_kept(cp0, cps[0]),
        // The old pages: the same, with the same used words.
        oc2.no == oc.no, forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc2, p) == oend(oc, p),
        // The mutator: a run from the heap after the collection.
        vrun(ol, hs, cps, xs), vframe(oc2, ol, hs, oms),
        hs[0] == aged_heap(c, h, hf, st), oms[0] == op,
        old_obj(h, xs[0]) ==> ol.contains_key(xs[0]),
        // The next minor collection: mark_running's ensures for cp3.
        marks_kept(cps.last(), cp3), ol.contains_key(xs.last()) ==> rem_bytes(ol, cp3)(xs.last()),
    ensures
        // The start: the young objects are h's, the survivors at their new
        // places; the old pages after the write-back and the kept page hold
        // its objects under its address map.
        forall|j: int| #[trigger] from(hs[0], j) <==> from(h, j),
        forall|j: int| 0 <= j < h.objs.len() && #[trigger] copied(st, j) ==> 0 <= cpg(st, j) < tn
            && hs[0].addr[j] == fs(c, cpg(st, j)) + coff(st, j) * W + 1,
        old_words_ok(oc, hs[0], ol, op, hs[0].addr),
        forall|j: int, k: int| 0 <= j < h.objs.len() && copied(st, j) && 0 <= k < size(hf, j) ==>
            (#[trigger] st.tp[(cpg(st, j), coff(st, j) + k)]).is_init()
            && st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(obj(hs[0], j), hs[0].addr, k),
        // E7 of the next minor collection, and minor_collect's rs_ok.
        rs_ok_but(hs.last(), rem_bytes(ol, cps.last()), xs.last()),
        rs_ok(hs.last(), rem_bytes(ol, cp3)),
        // E6's tiling.
        otiled(c, oc2, hs.last(), ol, oms.last()), obounds(oc2, hs.last(), ol), oapart(hs.last(), ol),
{
    let n = h.objs.len() as int;
    let h0 = hs[0];
    assert(old_words_ok(oc, h, ol, op, st.addr2));
    lemma_after_link(c, oc, h, ol, st, tn, op, hf, h0);
    assert forall|j: int| #[trigger] from(h0, j) <==> from(h, j) by {}
    // The start: the old objects and the young set are h's, and the card
    // bytes keep the scan's marks, so the invariant holds.
    assert forall|j: int, k: int| old_obj(h0, j) && j != xs[0] && is_ref(obj(h0, j), k) && #[trigger] yref(h0, obj(h0, j).words[k])
        implies rem_bytes(ol, cps[0])(j) by {
        assert(obj(h0, j) == obj(h, j));
        assert(yref(h, obj(h, j).words[k]));
        assert(rem_bytes(ol, cp0)(j));
        lemma_rem_stays(ol, cp0, cps[0], j);
    }
    assert forall|j: int| #[trigger] old_obj(h0, j) implies refs_below(obj(h0, j), h0.objs.len() as int) by {}
    assert(vinv(ol, h0, cps[0], xs[0]));
    // The old space is tiled after the write-back, and at the start.
    lemma_old_tiled_scatter(c, oc, h, ol, rem_bytes(ol, cp0), g, gk, op0, op);
    assert forall|j: int| #[trigger] ol.contains_key(j) implies 0 <= j < h0.objs.len() && size(h0, j) == size(h, j) by {
        assert(old_obj(h, j));
    }
    lemma_tiled_same(c, oc, h, ol, op, oc2, h0, oms[0]);
    lemma_vrun_chain(c, oc2, ol, hs, cps, xs, oms, cp3);
}

} // verus!
