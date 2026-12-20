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

//! The minor collection after a sweeping or an evacuating full collection
//! (GENSWEEP.md, stage S3): the bridge from those collections' statements to
//! the old space the next minor collection's card scan walks.
//!
//! A sweep (`sweepst::sw_done`) and an evacuation (`evst::ev_done`) keep
//! every page in the table, each with its new top; the C++ glue
//! (`SandboxRustCollector::apply_sweep`, then
//! `TwoSpaceHeap::rust_gen_after_full`) hands the pages with a non-zero new
//! top over as the old pages, in table order, and frees the others (or
//! keeps one empty as the fresh page). The old space of the next minor
//! collection is therefore a SELECTION of the table's pages: old page `i` is
//! table page `pm[i]`.
//!
//! - `pm_ok`: the selection is of distinct pages of the table and contains
//!   every page with a non-zero new top (the glue's: those pages in table
//!   order).
//! - `lemma_otiled_select`: tiling (`gscan::otiled`), bounds and
//!   disjointness (`tiling::obounds`, `tiling::oapart`) of an old space
//!   carry over to any injective selection of its pages that keeps every
//!   located object (the dropped pages hold none).
//! - `theorem_sw_next_minor`: after a sweep, every old space described by
//!   `sw_next_old` (the marked objects at their unchanged places, used
//!   words the new tops, the pages' words after the sweep) is tiled, in
//!   bounds and apart: E6's tiling of T1 when the last collection that ran
//!   was a sweep (from `sweep::lemma_swept_otiled`).
//! - `theorem_ev_next_minor`: the same after an evacuation, with the
//!   evacuation's placement (`evst::lemma_ev_tiled`).
//!
//! Both also give the heap after the weak passes as well formed
//! (`heap_ok`; added for `gnext`, which starts the mutator's chain from it:
//! `gnext::theorem_chain_after_sweep`, `theorem_chain_after_evacuation`,
//! where no header, length or filler word of an old page changing and the
//! remembered set at the next minor collection are proved for runs of
//! `gmut::vstep`). The pages handed over in this order are T1's reviewed
//! part.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::cheney::*;
use crate::statement::*;
use crate::fin::*;
use crate::weak::*;
use crate::mark::*;
use crate::gscan::*;
use crate::tiling::*;
use crate::sweep::*;
use crate::swlive::*;
use crate::sweepst::*;
use crate::evplace::*;
use crate::evst::*;
use crate::inplace::*;

verus! {

// ---------------------------------------------------------------------------
// A selection of pages.

/// The selection `pm` of the table's `nf` pages: distinct pages, every page
/// with a non-zero new top among them.
pub open spec fn pm_ok(nf: int, tus: Seq<int>, pm: Seq<int>) -> bool {
    &&& forall|i: int| 0 <= i < pm.len() ==> 0 <= #[trigger] pm[i] < nf
    &&& forall|i1: int, i2: int| 0 <= i1 < pm.len() && 0 <= i2 < pm.len() && i1 != i2 ==> #[trigger] pm[i1] != #[trigger] pm[i2]
    &&& forall|p: int| 0 <= p < nf && #[trigger] tus[p] != 0 ==> exists|i: int| 0 <= i < pm.len() && #[trigger] pm[i] == p
}

/// The old space `(oc2, ol2, op2)` is the old space `(oc1, ol1, op1)`
/// restricted to the pages `pm`: old page `i` is page `pm[i]` with its used
/// words and its words, every located object on the selected page of its
/// page at its offset.
pub open spec fn selected(oc1: OCtx, ol1: Map<int, (int, int)>, op1: Map<(int, int), PointsTo<usize>>, pm: Seq<int>,
                          oc2: OCtx, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& oc2.no == pm.len()
    &&& forall|i: int| 0 <= i < pm.len() ==> #[trigger] oend(oc2, i) == oend(oc1, pm[i])
    &&& forall|j: int| #[trigger] ol2.contains_key(j) <==> ol1.contains_key(j)
    &&& forall|j: int| #[trigger] ol2.contains_key(j) ==> 0 <= opg(ol2, j) < pm.len() && pm[opg(ol2, j)] == opg(ol1, j)
            && ooff(ol2, j) == ooff(ol1, j)
    &&& forall|i: int, o: int| 0 <= i < pm.len() && 0 <= o < oend(oc2, i) ==> #[trigger] op2[(i, o)] == op1[(pm[i], o)]
}

/// The selection's pages are distinct pages of the table.
pub open spec fn pm_inj(nf: int, pm: Seq<int>) -> bool {
    &&& forall|i: int| 0 <= i < pm.len() ==> 0 <= #[trigger] pm[i] < nf
    &&& forall|i1: int, i2: int| 0 <= i1 < pm.len() && 0 <= i2 < pm.len() && i1 != i2 ==> #[trigger] pm[i1] != #[trigger] pm[i2]
}

/// An object start, a filler or an inner word at offset `o` of selected
/// page `i` is one at offset `o` of page `pm[i]`, and back.
proof fn lemma_select_at(oc1: OCtx, h: H, ol1: Map<int, (int, int)>, op1: Map<(int, int), PointsTo<usize>>, pm: Seq<int>,
                         oc2: OCtx, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>, i: int, o: int)
    requires
        pm_inj(oc1.no as int, pm), selected(oc1, ol1, op1, pm, oc2, ol2, op2), 0 <= i < pm.len(),
    ensures
        oobj_at(ol2, i, o) <==> oobj_at(ol1, pm[i], o),
        oinside(h, ol2, i, o) <==> oinside(h, ol1, pm[i], o),
        0 <= o < oend(oc2, i) ==> (ofiller(op2, i, o) <==> ofiller(op1, pm[i], o)),
        0 <= o < oend(oc2, i) ==> (ostart_ok(ol2, op2, i, o) <==> ostart_ok(ol1, op1, pm[i], o)),
{
    if oobj_at(ol1, pm[i], o) {
        let j = choose|j: int| #[trigger] ol1.contains_key(j) && opg(ol1, j) == pm[i] && ooff(ol1, j) == o;
        assert(ol2.contains_key(j));
        assert(pm[opg(ol2, j)] == pm[i]);
        assert(opg(ol2, j) == i);
    }
    if oobj_at(ol2, i, o) {
        let j = choose|j: int| #[trigger] ol2.contains_key(j) && opg(ol2, j) == i && ooff(ol2, j) == o;
        assert(ol1.contains_key(j));
    }
    if oinside(h, ol1, pm[i], o) {
        let j = choose|j: int| #[trigger] ol1.contains_key(j) && opg(ol1, j) == pm[i] && ooff(ol1, j) < o < ooff(ol1, j) + size(h, j);
        assert(ol2.contains_key(j));
        assert(pm[opg(ol2, j)] == pm[i]);
        assert(opg(ol2, j) == i);
    }
    if oinside(h, ol2, i, o) {
        let j = choose|j: int| #[trigger] ol2.contains_key(j) && opg(ol2, j) == i && ooff(ol2, j) < o < ooff(ol2, j) + size(h, j);
        assert(ol1.contains_key(j));
    }
    if 0 <= o < oend(oc2, i) {
        assert(op2[(i, o)] == op1[(pm[i], o)]);
    }
}

/// TILING SURVIVES A SELECTION OF THE PAGES: an injective selection that
/// keeps every located object (`selected`) of a tiled old space with its
/// objects in bounds and apart is tiled, in bounds and apart.
pub proof fn lemma_otiled_select(c: Ctx, oc1: OCtx, h: H, ol1: Map<int, (int, int)>, op1: Map<(int, int), PointsTo<usize>>,
                                 pm: Seq<int>, oc2: OCtx, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>)
    requires
        otiled(c, oc1, h, ol1, op1), obounds(oc1, h, ol1), oapart(h, ol1),
        pm_inj(oc1.no as int, pm), selected(oc1, ol1, op1, pm, oc2, ol2, op2),
    ensures otiled(c, oc2, h, ol2, op2), obounds(oc2, h, ol2), oapart(h, ol2),
{
    assert forall|i: int| 0 <= i < oc2.no && oend(oc2, i) > 0 implies #[trigger] ostart_ok(ol2, op2, i, 0) by {
        assert(ostart_ok(ol1, op1, pm[i], 0));
        lemma_select_at(oc1, h, ol1, op1, pm, oc2, ol2, op2, i, 0);
    }
    assert forall|j: int| #[trigger] ol2.contains_key(j) implies
        ooff(ol2, j) + size(h, j) == oend(oc2, opg(ol2, j)) || ostart_ok(ol2, op2, opg(ol2, j), ooff(ol2, j) + size(h, j)) by {
        assert(ol1.contains_key(j));
        let i = opg(ol2, j);
        let e = ooff(ol1, j) + size(h, j);
        if e != oend(oc2, i) {
            assert(ostart_ok(ol1, op1, pm[i], e));
            assert(e <= oend(oc1, pm[i]));
            lemma_select_at(oc1, h, ol1, op1, pm, oc2, ol2, op2, i, e);
        }
    }
    assert forall|i: int, o: int| 0 <= i < oc2.no && 0 <= o < oend(oc2, i) && #[trigger] ofiller(op2, i, o)
        && !oobj_at(ol2, i, o) && !oinside(h, ol2, i, o) implies o + 1 == oend(oc2, i) || ostart_ok(ol2, op2, i, o + 1) by {
        lemma_select_at(oc1, h, ol1, op1, pm, oc2, ol2, op2, i, o);
        assert(ofiller(op1, pm[i], o) && !oobj_at(ol1, pm[i], o) && !oinside(h, ol1, pm[i], o));
        if o + 1 != oend(oc2, i) {
            assert(ostart_ok(ol1, op1, pm[i], o + 1));
            lemma_select_at(oc1, h, ol1, op1, pm, oc2, ol2, op2, i, o + 1);
        }
    }
    assert forall|j: int| #[trigger] ol2.contains_key(j) implies 0 <= opg(ol2, j) < oc2.no && 0 <= ooff(ol2, j) && 1 <= size(h, j)
        && ooff(ol2, j) + size(h, j) <= oend(oc2, opg(ol2, j)) by {
        assert(ol1.contains_key(j));
    }
    assert forall|j1: int, j2: int| ol2.contains_key(j1) && ol2.contains_key(j2) && j1 != j2 implies #[trigger] odisjoint(h, ol2, j1, j2) by {
        assert(odisjoint(h, ol1, j1, j2));
        if opg(ol2, j1) == opg(ol2, j2) {
            assert(pm[opg(ol2, j1)] == pm[opg(ol2, j2)]);
        }
    }
}

// ---------------------------------------------------------------------------
// After a sweep.

/// The old space of the next minor collection after a sweep (`hf`, the heap
/// after the sweep's weak and finalizer passes; `mk`, its marks; `st`, its
/// state: the pages' words `st.tp`, their new tops `st.tus`): the selected
/// pages `pm` (`pm_ok`) with the new tops as used words, every marked object
/// on its unchanged page and offset (`hf.loc`), its size as in `hf`, the
/// pages' words after the sweep.
pub open spec fn sw_next_old(c: Ctx, hf: H, mk: Mk, st: St, pm: Seq<int>,
                             oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& pm_ok(c.nf as int, st.tus, pm)
    &&& oc2.no == pm.len()
    &&& forall|i: int| 0 <= i < pm.len() ==> #[trigger] oend(oc2, i) == st.tus[pm[i]]
    &&& forall|j: int| #[trigger] ol2.contains_key(j) <==> marked(mk, j) && from(hf, j)
    &&& forall|j: int| #[trigger] ol2.contains_key(j) ==> 0 <= opg(ol2, j) < pm.len() && pm[opg(ol2, j)] == fpg(hf, j)
            && ooff(ol2, j) == foff(hf, j) && size(h2, j) == size(hf, j)
    &&& forall|i: int, o: int| 0 <= i < pm.len() && 0 <= o < oend(oc2, i) ==> #[trigger] op2[(i, o)] == st.tp[(pm[i], o)]
}

/// Every old space `sw_next_old` describes is tiled, in bounds and apart.
pub open spec fn sw_next_tiled(c: Ctx, hf: H, mk: Mk, st: St) -> bool {
    forall|pm: Seq<int>, oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] sw_next_old(c, hf, mk, st, pm, oc2, h2, ol2, op2) ==>
        otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2)
}

/// The whole table as an old space (the identity selection's source).
pub open spec fn tab_oc(c: Ctx, oc2: OCtx, tus: Seq<int>) -> OCtx {
    OCtx { no: c.nf, ous: Ghost(Seq::new(c.nf as nat, |p: int| tus[p] as usize)), ..oc2 }
}

/// One described old space after a sweep.
proof fn lemma_sw_next_one(c: Ctx, hf: H, mk: Mk, st: St, pm: Seq<int>,
                           oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>)
    requires
        heap_ok(c, hf),
        forall|p: int| 0 <= p < c.nf ==> #[trigger] swept(c, hf, mk, st.tp, p, st.tus[p]),
        sw_next_old(c, hf, mk, st, pm, oc2, h2, ol2, op2),
    ensures otiled(c, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
{
    let oc1 = tab_oc(c, oc2, st.tus);
    let ol1 = Map::new(mk.pos.dom().filter(|j: int| from(hf, j)), |j: int| hf.loc[j]);
    // The new tops are words of a page (`swept`'s bound), so the table's
    // used words are the new tops.
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] oend(oc1, p) == st.tus[p] by {
        assert(swept(c, hf, mk, st.tp, p, st.tus[p]));
    }
    assert forall|j: int| #[trigger] ol1.contains_key(j) implies ol1[j] == hf.loc[j] && size(h2, j) == size(hf, j) by {
        assert(ol2.contains_key(j));
    }
    lemma_swept_otiled(c, hf, mk, st.tp, oc1, h2, ol1, st.tp);
    assert(pm_inj(oc1.no as int, pm));
    assert forall|j: int| #[trigger] ol2.contains_key(j) implies 0 <= opg(ol2, j) < pm.len() && pm[opg(ol2, j)] == opg(ol1, j)
        && ooff(ol2, j) == ooff(ol1, j) by {
    }
    assert forall|i: int| 0 <= i < pm.len() implies #[trigger] oend(oc2, i) == oend(oc1, pm[i]) by {
        assert(0 <= pm[i] < c.nf);
    }
    assert forall|i: int, o: int| 0 <= i < pm.len() && 0 <= o < oend(oc2, i) implies #[trigger] op2[(i, o)] == st.tp[(pm[i], o)] by {}
    assert(selected(oc1, ol1, st.tp, pm, oc2, ol2, op2));
    lemma_otiled_select(c, oc1, h2, ol1, st.tp, pm, oc2, ol2, op2);
}

/// THE OLD SPACE OF THE NEXT MINOR COLLECTION AFTER A SWEEP IS TILED: if
/// the sweeping collection returned (`sweepst::sw_done`), then for the heap
/// `hf` after its weak and finalizer passes every old space made of the
/// pages with a non-zero new top (and possibly others) with their new tops
/// as used words and the marked objects at their places (`sw_next_old`) is
/// tiled (`gscan::otiled`), its objects in bounds and apart: T1's E6 tiling
/// when the last collection that ran was a sweep.
pub proof fn theorem_sw_next_minor(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>,
                                   nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, mk: Mk, lw: int)
    requires sw_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw),
    ensures exists|hf: H| hf.loc == h.loc && hf.objs.len() == h.objs.len() && heap_ok(c, hf) && #[trigger] sw_next_tiled(c, hf, mk, st),
{
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && (forall|p: int| 0 <= p < c.nf ==> #[trigger] swept(c, hf, mk, st.tp, p, st.tus[p]))
        && lw == tlive(hf, mk, c.pw as int, c.nf as int);
    lemma_hide_weak_loc(c, h, hs, nodes, nodes2, hw, nodesw, ncb);
    assert forall|pm: Seq<int>, oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] sw_next_old(c, hf, mk, st, pm, oc2, h2, ol2, op2) implies
        otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2) by {
        lemma_sw_next_one(c, hf, mk, st, pm, oc2, h2, ol2, op2);
    }
    assert(sw_next_tiled(c, hf, mk, st));
}

/// `sw_next_tiled` for a given heap after the weak passes (for
/// `gnext::lemma_sw_after_linked`, which needs it for the same `hf` as the
/// collection's other facts): from that heap's sweep of every page.
pub proof fn lemma_sw_next_tiled_of(c: Ctx, hf: H, mk: Mk, st: St)
    requires
        heap_ok(c, hf),
        forall|p: int| 0 <= p < c.nf ==> #[trigger] swept(c, hf, mk, st.tp, p, st.tus[p]),
    ensures sw_next_tiled(c, hf, mk, st),
{
    assert forall|pm: Seq<int>, oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] sw_next_old(c, hf, mk, st, pm, oc2, h2, ol2, op2) implies
        otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2) by {
        lemma_sw_next_one(c, hf, mk, st, pm, oc2, h2, ol2, op2);
    }
}

/// Hiding and the weak pass keep every object's place and the object count.
proof fn lemma_hide_weak_loc(c: Ctx, h: H, hs: H, nodes: Seq<Node>, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, ncb: int)
    requires hide_ok(c, h, hs, nodes, nodes2, ncb), weak_ok(c, hs, hw, nodes2, nodesw, ncb),
    ensures hw.loc == h.loc, hw.objs.len() == h.objs.len(),
{
}

// ---------------------------------------------------------------------------
// After an evacuation.

/// The old space of the next minor collection after an evacuation: as
/// `sw_next_old`, every marked object at its place under the evacuation's
/// placement `pl` (an evacuated object on its target page; the others where
/// they were).
pub open spec fn ev_next_old(c: Ctx, hf: H, mk: Mk, st: St, pl: Map<int, (int, int)>, pm: Seq<int>,
                             oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& pm_ok(c.nf as int, st.tus, pm)
    &&& oc2.no == pm.len()
    &&& forall|i: int| 0 <= i < pm.len() ==> #[trigger] oend(oc2, i) == st.tus[pm[i]]
    &&& forall|j: int| #[trigger] ol2.contains_key(j) <==> marked(mk, j) && from(hf, j)
    &&& forall|j: int| #[trigger] ol2.contains_key(j) ==> 0 <= opg(ol2, j) < pm.len() && pm[opg(ol2, j)] == pl[j].0
            && ooff(ol2, j) == pl[j].1 && size(h2, j) == size(hf, j)
    &&& forall|i: int, o: int| 0 <= i < pm.len() && 0 <= o < oend(oc2, i) ==> #[trigger] op2[(i, o)] == st.tp[(pm[i], o)]
}

/// Every old space `ev_next_old` describes is tiled, in bounds and apart.
pub open spec fn ev_next_tiled(c: Ctx, hf: H, mk: Mk, st: St, pl: Map<int, (int, int)>) -> bool {
    forall|pm: Seq<int>, oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] ev_next_old(c, hf, mk, st, pl, pm, oc2, h2, ol2, op2) ==>
        otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2)
}

/// One described old space after an evacuation.
proof fn lemma_ev_next_one(c: Ctx, hf: H, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>, st: St, pm: Seq<int>,
                           oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>)
    requires
        ctx_ok(c), heap_ok(c, hf), mbk_ok(hf, mk), ev_pages(c, hf, mk, ev, tg, pl, st.tp, st.tus),
        ev_next_old(c, hf, mk, st, pl, pm, oc2, h2, ol2, op2),
    ensures otiled(c, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
{
    let oc1 = tab_oc(c, oc2, st.tus);
    let ol1 = Map::new(mk.pos.dom().filter(|j: int| from(hf, j)), |j: int| pl[j]);
    // Every new top is a word of its page: evacuated pages 0, targets and
    // swept pages below the last word.
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] oend(oc1, p) == st.tus[p] by {
        if ev.contains(p) {
        } else if tg.contains(p) {
        } else {
            assert(swept(c, hf, mk, st.tp, p, st.tus[p]));
        }
    }
    assert forall|j: int| #[trigger] ol1.contains_key(j) implies ol1[j] == pl[j] && size(h2, j) == size(hf, j) by {
        assert(ol2.contains_key(j));
    }
    lemma_ev_tiled(c, hf, mk, ev, tg, pl, st.tp, st.tus, oc1, h2, ol1, st.tp);
    assert(pm_inj(oc1.no as int, pm));
    assert forall|j: int| #[trigger] ol2.contains_key(j) implies 0 <= opg(ol2, j) < pm.len() && pm[opg(ol2, j)] == opg(ol1, j)
        && ooff(ol2, j) == ooff(ol1, j) by {
    }
    assert forall|i: int| 0 <= i < pm.len() implies #[trigger] oend(oc2, i) == oend(oc1, pm[i]) by {
        assert(0 <= pm[i] < c.nf);
    }
    assert(selected(oc1, ol1, st.tp, pm, oc2, ol2, op2));
    lemma_otiled_select(c, oc1, h2, ol1, st.tp, pm, oc2, ol2, op2);
}

/// THE OLD SPACE OF THE NEXT MINOR COLLECTION AFTER AN EVACUATION IS TILED:
/// if the evacuating collection returned (`evst::ev_done`), then for the
/// heap `hf` after its weak and finalizer passes every old space made of
/// the pages with a non-zero new top (evacuated pages have top 0) with
/// their new tops as used words and the marked objects at their places
/// under the placement `pl` (`ev_next_old`) is tiled, its objects in bounds
/// and apart: T1's E6 tiling when the last collection that ran was an
/// evacuation.
pub proof fn theorem_ev_next_minor(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>,
                                   nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, mk: Mk,
                                   ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>, lw: int)
    requires ctx_ok(c), ev_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw),
    ensures exists|hf: H| hf.loc == h.loc && hf.objs.len() == h.objs.len() && heap_ok(c, hf) && #[trigger] ev_next_tiled(c, hf, mk, st, pl),
{
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && ev_pages(c, hf, mk, ev, tg, pl, st.tp, st.tus)
        && mbk_ok(hf, mk)
        && lw == tlive(hf, mk, c.pw as int, c.nf as int);
    lemma_hide_weak_loc(c, h, hs, nodes, nodes2, hw, nodesw, ncb);
    assert forall|pm: Seq<int>, oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] ev_next_old(c, hf, mk, st, pl, pm, oc2, h2, ol2, op2) implies
        otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2) by {
        lemma_ev_next_one(c, hf, mk, ev, tg, pl, st, pm, oc2, h2, ol2, op2);
    }
    assert(ev_next_tiled(c, hf, mk, st, pl));
}

/// `ev_next_tiled` for a given heap after the weak passes (for
/// `gnext::lemma_ev_after_linked`): from that heap's evacuated, target and
/// swept pages.
pub proof fn lemma_ev_next_tiled_of(c: Ctx, hf: H, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>, st: St)
    requires ctx_ok(c), heap_ok(c, hf), mbk_ok(hf, mk), ev_pages(c, hf, mk, ev, tg, pl, st.tp, st.tus),
    ensures ev_next_tiled(c, hf, mk, st, pl),
{
    assert forall|pm: Seq<int>, oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] ev_next_old(c, hf, mk, st, pl, pm, oc2, h2, ol2, op2) implies
        otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2) by {
        lemma_ev_next_one(c, hf, mk, ev, tg, pl, st, pm, oc2, h2, ol2, op2);
    }
}

} // verus!
