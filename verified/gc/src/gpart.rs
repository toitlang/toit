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

//! Split promotion (DENSE.md, stage D1): a minor collection that promotes
//! the first `m` of its `tn` kept pages and keeps the others YOUNG
//! (`0 <= m < tn`; the glue keeps the last one, the only one that is not
//! full). `m == tn` is the promotion of every kept page
//! (`gmut::theorem_minor_chain`), `m == 0` aging (`gmut::
//! theorem_minor_chain_aging`, with the card clause `split_cards_ok` instead
//! of "no card byte cleared"). Proof only; nothing here changes a
//! proved statement or a trusted text.
//!
//! The minor collection compacts its survivors into a prefix of the young
//! pages (`places`: next fit by lines, `slide`), so kept pages `0 .. tn-1`
//! are full up to the next-fit waste and only the last is partly filled.
//! Promoting all but the last fills the old space densely; the last stays
//! young until later survivors fill it.
//!
//! - `lemma_otiled_prefix`: the first pages of a tiled old space, with
//!   the objects located on them, are tiled.
//! - `split_old` / `lemma_split_old_one`: the old space of the next minor
//!   collection (the old pages after the write-back, then kept pages
//!   `0 .. m`) is tiled, bounded and apart.
//! - `split_after` / `lemma_split_after`: a heap after the collection's
//!   weak processing exists for which `gmut::minor_after` holds and every
//!   such old space is tiled.
//! - `split_heap`: the heap the mutator starts from: the survivors on
//!   pages `m ..` and the dead young objects young, everything else old.
//! - `promo_cards`: the glue's card clause for the promoted pages: every
//!   card byte of every promoted page set (the promoted survivors may
//!   refer to survivors kept young, and no card scan has seen them).
//! - `theorem_minor_chain_split`: the chain minor collection -> mutator ->
//!   next minor collection (E7, `minor_collect`'s `rs_ok`, E6's tiling),
//!   with the old pages' card bytes as `split_cards_ok` allows (keep the
//!   cards of pages with a gathered slot that now refers to the page kept
//!   young; the in-force aging clause `gage::age_cards_ok` and "none" are
//!   instances) and the promoted pages' cards set;
//!   `theorem_minor_chain_split_next` carries it into the next
//!   derivation's numbering (`gnext::theorem_next_derivation`).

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
use crate::gmut::*;
use crate::gnext::*;

verus! {

// ---------------------------------------------------------------------------
// 1. The first pages of a tiled old space.

/// RESTRICTION: the first `oc2.no` pages of a tiled, bounded, apart old
/// space, with the same used words, the objects located on them at the
/// same places and sizes, and the same words below the used words, are
/// tiled, bounded and apart.
pub proof fn lemma_otiled_prefix(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>,
                                 oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>)
    requires
        otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol),
        oc2.no <= oc.no,
        forall|p: int| 0 <= p < oc2.no ==> #[trigger] oend(oc2, p) == oend(oc, p),
        forall|j: int| #[trigger] ol2.contains_key(j) <==> ol.contains_key(j) && opg(ol, j) < oc2.no,
        forall|j: int| #[trigger] ol2.contains_key(j) ==> ol2[j] == ol[j] && size(h2, j) == size(h, j),
        forall|p: int, o: int| 0 <= p < oc2.no && 0 <= o < oend(oc2, p) ==> #[trigger] op2[(p, o)] == op[(p, o)],
    ensures otiled(c, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
{
    // On the first pages, object starts and insides agree.
    assert forall|p: int, o: int| 0 <= p < oc2.no implies (#[trigger] oobj_at(ol2, p, o) <==> oobj_at(ol, p, o)) by {
        if oobj_at(ol, p, o) {
            let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o;
            assert(ol2.contains_key(j));
        }
        if oobj_at(ol2, p, o) {
            let j = choose|j: int| #[trigger] ol2.contains_key(j) && opg(ol2, j) == p && ooff(ol2, j) == o;
            assert(ol.contains_key(j));
        }
    }
    assert forall|p: int, o: int| 0 <= p < oc2.no implies (#[trigger] oinside(h2, ol2, p, o) <==> oinside(h, ol, p, o)) by {
        if oinside(h, ol, p, o) {
            let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o < ooff(ol, j) + size(h, j);
            assert(ol2.contains_key(j));
        }
        if oinside(h2, ol2, p, o) {
            let j = choose|j: int| #[trigger] ol2.contains_key(j) && opg(ol2, j) == p && ooff(ol2, j) < o < ooff(ol2, j) + size(h2, j);
            assert(ol.contains_key(j));
        }
    }
    // A start below the used words of a first page carries over.
    assert forall|p: int, o: int| 0 <= p < oc2.no && 0 <= o < oend(oc2, p) && #[trigger] ostart_ok(ol, op, p, o)
        implies ostart_ok(ol2, op2, p, o) by {
        assert(oobj_at(ol2, p, o) <==> oobj_at(ol, p, o));
        assert(op2[(p, o)] == op[(p, o)]);
    }
    assert forall|p: int| 0 <= p < oc2.no && oend(oc2, p) > 0 implies #[trigger] ostart_ok(ol2, op2, p, 0) by {
        assert(ostart_ok(ol, op, p, 0));
    }
    assert forall|j: int| #[trigger] ol2.contains_key(j) implies
        ooff(ol2, j) + size(h2, j) == oend(oc2, opg(ol2, j)) || ostart_ok(ol2, op2, opg(ol2, j), ooff(ol2, j) + size(h2, j)) by {
        assert(ol.contains_key(j));
        let p = opg(ol, j);
        let e = ooff(ol, j) + size(h, j);
        if e != oend(oc, p) {
            assert(ostart_ok(ol, op, p, e));
            assert(0 <= e < oend(oc2, p));
        }
    }
    assert forall|p: int, o: int| 0 <= p < oc2.no && 0 <= o < oend(oc2, p) && #[trigger] ofiller(op2, p, o)
        && !oobj_at(ol2, p, o) && !oinside(h2, ol2, p, o) implies o + 1 == oend(oc2, p) || ostart_ok(ol2, op2, p, o + 1) by {
        assert(op2[(p, o)] == op[(p, o)]);
        assert(ofiller(op, p, o));
        assert(oobj_at(ol2, p, o) <==> oobj_at(ol, p, o));
        assert(oinside(h2, ol2, p, o) <==> oinside(h, ol, p, o));
        if o + 1 != oend(oc2, p) {
            assert(ostart_ok(ol, op, p, o + 1));
        }
    }
    assert forall|j1: int, j2: int| ol2.contains_key(j1) && ol2.contains_key(j2) && j1 != j2 implies #[trigger] odisjoint(h2, ol2, j1, j2) by {
        assert(odisjoint(h, ol, j1, j2));
    }
}

// ---------------------------------------------------------------------------
// 2. The next old space: the old pages, then kept pages 0 .. m.

/// Survivor `j` is on one of the first `m` kept pages (it is promoted).
pub open spec fn promoted(h: H, st: St, m: int, j: int) -> bool {
    0 <= j < h.objs.len() && copied(st, j) && cpg(st, j) < m
}

/// The old space `(oc2, h2, ol2, op2)` of the next minor collection after
/// a minor collection that promoted its kept pages `0 .. m` (`st`, the
/// heap `hf` after weak processing): the old pages first, as before (same
/// used words, objects, places and sizes, their words after the write-back
/// `op`), then kept pages `0 .. m` in table order (used words the tops,
/// the survivors on them at their places, each one's size its shrunk
/// image's, the kept pages' words). `m == tn`: `tiling::next_old`.
pub open spec fn split_old(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, hf: H, st: St, m: int,
                           op: Map<(int, int), PointsTo<usize>>,
                           oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& oc2.no == oc.no + m
    &&& forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc2, p) == oend(oc, p)
    &&& forall|p: int| 0 <= p < m ==> #[trigger] oend(oc2, oc.no + p) == st.tus[p]
    &&& forall|j: int| #[trigger] ol2.contains_key(j) <==> ol.contains_key(j) || promoted(h, st, m, j)
    &&& forall|j: int| #[trigger] ol.contains_key(j) ==> ol2[j] == ol[j] && size(h2, j) == size(h, j)
    &&& forall|j: int| #[trigger] promoted(h, st, m, j) ==> ol2[j] == (oc.no + cpg(st, j), coff(st, j))
            && size(h2, j) == lay(cimg(c, obj(hf, j))).size
    &&& forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) ==> #[trigger] op2[(p, o)] == op[(p, o)]
    &&& forall|p: int, o: int| 0 <= p < m && 0 <= o < st.tus[p] ==> #[trigger] op2[(oc.no + p, o)] == st.tp[(p, o)]
}

/// Every old space described by `split_old` is tiled, bounded and apart.
pub open spec fn split_old_all(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, hf: H, st: St, m: int,
                               op: Map<(int, int), PointsTo<usize>>) -> bool {
    forall|oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] split_old(c, oc, h, ol, hf, st, m, op, oc2, h2, ol2, op2) ==>
            otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2)
}

/// The heap whose objects are the survivors' shrunk images and every
/// other object as in `h` (its sizes are those of every kept page's
/// tiling).
pub open spec fn shrunk_heap(c: Ctx, h: H, hf: H, st: St) -> H {
    H { objs: after_objs(c, h, hf, st), ..h }
}

/// The survivors on kept pages `0 .. m`, at their places.
pub open spec fn promo_ol(hf: H, st: St, m: int) -> Map<int, (int, int)> {
    Map::new(st.pos.dom().filter(|j: int| 0 <= j < hf.objs.len() && cpg(st, j) < m), |j: int| (cpg(st, j), coff(st, j)))
}

/// ONE DESCRIBED OLD SPACE IS TILED, BOUNDED AND APART (for `m == tn` this
/// is `gmut`'s `lemma_next_old_all_one`): the kept pages are tiled
/// (`tiling::lemma_kept_otiled`), so their first `m` are
/// (`lemma_otiled_prefix`), and appended to the old pages after the
/// write-back they are (`tiling::lemma_otiled_append`).
pub proof fn lemma_split_old_one(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, hf: H, st: St, rptr: *mut usize, rv: Seq<AVal>,
                                 rvp: Seq<AVal>, tused: *mut usize, tn: int, op: Map<(int, int), PointsTo<usize>>, m: int,
                                 oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol),
        heap_ok(c, hf), ip_collected(c, hf, st, rptr, rv, rvp, tused, tn), kept_dense(hf, st, tn), hf.loc == h.loc,
        hf.objs.len() == h.objs.len(),
        0 <= m <= tn,
        split_old(c, oc, h, ol, hf, st, m, op, oc2, h2, ol2, op2),
    ensures otiled(c, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
{
    let n = h.objs.len() as int;
    // Every kept page, tiled.
    let ock = kept_oc(oc, st, tn);
    let olk = kept_ol(hf, st);
    let hk = shrunk_heap(c, h, hf, st);
    assert(1 <= tn <= c.nf);
    assert forall|p: int| 0 <= p < tn implies #[trigger] oend(ock, p) == st.tus[p] by {
        assert(wperm_ok(st.tup, p, tused, p));
        assert(0 <= st.tus[p] <= c.pw - 1);
    }
    assert forall|j: int| #[trigger] olk.contains_key(j) <==> 0 <= j < hf.objs.len() && copied(st, j) by {}
    assert forall|j: int| #[trigger] olk.contains_key(j) implies olk[j] == (cpg(st, j), coff(st, j))
        && size(hk, j) == lay(cimg(c, obj(hf, j))).size by {
        assert(0 <= j < n && copied(st, j));
        assert(obj(hk, j) == cimg(c, obj(hf, j)));
    }
    lemma_kept_otiled(c, hf, st, rptr, rv, rvp, tn, ock, hk, olk, st.tp);
    // Its first m pages.
    let ocm = kept_oc(oc, st, m);
    let olm = promo_ol(hf, st, m);
    assert forall|p: int| 0 <= p < m implies #[trigger] oend(ocm, p) == oend(ock, p) by {
        assert(wperm_ok(st.tup, p, tused, p));
        assert(0 <= st.tus[p] <= c.pw - 1);
    }
    assert forall|j: int| #[trigger] olm.contains_key(j) <==> olk.contains_key(j) && opg(olk, j) < ocm.no by {}
    assert forall|j: int| #[trigger] olm.contains_key(j) implies olm[j] == olk[j] && size(h2, j) == size(hk, j) by {
        assert(promoted(h, st, m, j));
        assert(obj(hk, j) == cimg(c, obj(hf, j)));
    }
    lemma_otiled_prefix(c, ock, hk, olk, st.tp, ocm, h2, olm, st.tp);
    // The old part (bounds from old_ok).
    // Old objects are not survivors (survivors are young).
    assert forall|j: int| #[trigger] ol.contains_key(j) implies !olm.contains_key(j) by {
        assert(old_obj(h, j));
        if olm.contains_key(j) {
            assert(copied(st, j) && 0 <= j < hf.objs.len());
            assert(from(hf, j));
        }
    }
    assert forall|j: int| #[trigger] olm.contains_key(j) <==> promoted(h, st, m, j) by {}
    assert forall|j: int| #[trigger] ol2.contains_key(j) <==> ol.contains_key(j) || olm.contains_key(j) by {}
    assert forall|j: int| #[trigger] olm.contains_key(j) implies ol2[j] == (oc.no + olm[j].0, olm[j].1) && size(h2, j) == size(h2, j) by {
        assert(promoted(h, st, m, j));
    }
    assert forall|p: int| 0 <= p < ocm.no implies #[trigger] oend(oc2, oc.no + p) == oend(ocm, p) by {
        assert(wperm_ok(st.tup, p, tused, p));
        assert(0 <= st.tus[p] <= c.pw - 1);
    }
    assert forall|p: int, o: int| 0 <= p < ocm.no && 0 <= o < oend(ocm, p) implies #[trigger] op2[(oc.no + p, o)] == st.tp[(p, o)] by {
        assert(wperm_ok(st.tup, p, tused, p));
        assert(0 <= st.tus[p] <= c.pw - 1);
    }
    lemma_otiled_append(c, oc, h, ol, op, ocm, h2, olm, st.tp, oc2, h2, ol2, op2);
    // Apart: within a part, each part's; across, different pages.
    assert forall|j1: int, j2: int| ol2.contains_key(j1) && ol2.contains_key(j2) && j1 != j2 implies #[trigger] odisjoint(h2, ol2, j1, j2) by {
        if ol.contains_key(j1) && ol.contains_key(j2) {
            assert(odisjoint(h, ol, j1, j2));
        } else if olm.contains_key(j1) && olm.contains_key(j2) {
            assert(odisjoint(h2, olm, j1, j2));
        } else if ol.contains_key(j1) {
            assert(opg(ol, j1) < oc.no);
        } else {
            assert(opg(ol, j2) < oc.no);
        }
    }
}

/// What a minor collection leaves for a split promotion of `m` kept
/// pages: `gmut::minor_after` and every next old space tiled.
pub open spec fn split_after(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St, tn: int,
                             op: Map<(int, int), PointsTo<usize>>, hf: H, m: int) -> bool {
    &&& minor_after(c, oc, h, ol, st, tn, op, hf)
    &&& split_old_all(c, oc, h, ol, hf, st, m, op)
}

/// THE HEAP AFTER A SPLIT PROMOTION EXISTS: from the collection's result,
/// some heap after weak processing `hf` has `split_after` (the heap of
/// `gmut::lemma_minor_after`, for which the next old spaces of every split
/// are tiled too).
pub proof fn lemma_split_after(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                               rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                               nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                               op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>, m: int)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
        0 <= m <= tn,
    ensures exists|hf: H| #[trigger] split_after(c, oc, h, ol, st, tn, op, hf, m),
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
    // The old part after the write-back.
    lemma_old_tiled_scatter(c, oc, h, ol, rem, g, gk, op0, op);
    // Every kept page promoted: gmut's next old spaces.
    assert forall|oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] next_old(c, oc, h, ol, hf, st, tn, op, oc2, h2, ol2, op2) implies
            otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2) by {
        assert forall|j: int| #[trigger] promoted(h, st, tn, j) <==> 0 <= j < hf.objs.len() && copied(st, j) by {}
        assert(split_old(c, oc, h, ol, hf, st, tn, op, oc2, h2, ol2, op2));
        lemma_split_old_one(c, oc, h, ol, hf, st, rptr, rv2, rvp, tused, tn, op, tn, oc2, h2, ol2, op2);
    }
    assert(minor_after(c, oc, h, ol, st, tn, op, hf));
    // The first m promoted.
    assert forall|oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] split_old(c, oc, h, ol, hf, st, m, op, oc2, h2, ol2, op2) implies
            otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2) by {
        lemma_split_old_one(c, oc, h, ol, hf, st, rptr, rv2, rvp, tused, tn, op, m, oc2, h2, ol2, op2);
    }
    assert(split_after(c, oc, h, ol, st, tn, op, hf, m));
}

// ---------------------------------------------------------------------------
// 3. The heap after the collection, the glue's cards, the chain.

/// The heap after a minor collection that promoted its kept pages
/// `0 .. m`: the survivors as copied (shrunk), every other object as in
/// `h`, the collection's address map; young: the survivors on the pages
/// kept young and the dead young objects (unreferenced), at their places.
/// `m == 0`: `gmut::aged_heap`.
pub open spec fn split_heap(c: Ctx, h: H, hf: H, st: St, m: int) -> H {
    H {
        objs: after_objs(c, h, hf, st),
        addr: st.addr2,
        loc: Map::new(h.loc.dom().filter(|j: int| !(copied(st, j) && cpg(st, j) < m)),
                      |j: int| if copied(st, j) { (cpg(st, j), coff(st, j)) } else { h.loc[j] }),
    }
}

/// THE GLUE'S CARD CLAUSE FOR THE PROMOTED PAGES: every card byte that
/// covers a word of a promoted page (old page `oc.no + p`, `p < m`, in the
/// next old space) is not zero.
pub open spec fn promo_cards(c: Ctx, oc: OCtx, m: int, cp: Map<(int, int), PointsTo<u8>>) -> bool {
    forall|p: int, o: int| 0 <= p < m && 0 <= o < c.pw ==> #[trigger] cp[(oc.no + p, o / (CARD_WORDS as int))].value() != 0u8
}

/// `w` is a tagged word of one of the kept pages `m .. tn` (the pages kept
/// young) below its new top: the glue's test with the split rule (one
/// page, one range).
pub open spec fn young_word(c: Ctx, st: St, m: int, tn: int, w: int) -> bool {
    w % 4 == 1 && exists|p: int| m <= p < tn && #[trigger] kept_on(c, st, p, w)
}

/// THE GLUE'S CARD CLAUSE FOR THE OLD PAGES WITH THE SPLIT RULE:
/// `gage::age_cards_ok` with the pages kept young in place of all kept
/// pages: for every gathered entry `q` whose slot, after the write-back
/// (`op`), holds a word of a page kept young below its new top
/// (`young_word`), no card byte of that slot's old page that was not zero
/// when the card scan read the cards (`cp0`) is zero afterwards (`cp1`).
/// Every other card byte of an old page may be cleared (a slot that refers
/// to a promoted survivor needs no mark: the survivor is old now).
pub open spec fn split_cards_ok(c: Ctx, st: St, m: int, tn: int, ol: Map<int, (int, int)>, gk: Seq<(int, int)>,
                                op: Map<(int, int), PointsTo<usize>>, cp0: Map<(int, int), PointsTo<u8>>,
                                cp1: Map<(int, int), PointsTo<u8>>) -> bool {
    forall|q: int, b: int| #![trigger cp1[(gslot(ol, gk, q).0, b)]]
        0 <= q < gk.len() && 0 <= b < c.pw as int / (CARD_WORDS as int)
        && young_word(c, st, m, tn, op[gslot(ol, gk, q)].value() as int)
        && cp0[(gslot(ol, gk, q).0, b)].value() != 0u8
        ==> cp1[(gslot(ol, gk, q).0, b)].value() != 0u8
}

/// The in-force aging clause (all kept pages) is an instance.
pub proof fn lemma_age_split_cards(c: Ctx, st: St, m: int, tn: int, ol: Map<int, (int, int)>, gk: Seq<(int, int)>,
                                   op: Map<(int, int), PointsTo<usize>>, cp0: Map<(int, int), PointsTo<u8>>,
                                   cp1: Map<(int, int), PointsTo<u8>>)
    requires 0 <= m, age_cards_ok(c, st, tn, ol, gk, op, cp0, cp1),
    ensures split_cards_ok(c, st, m, tn, ol, gk, op, cp0, cp1),
{
    assert forall|q: int, b: int| 0 <= q < gk.len() && 0 <= b < c.pw as int / (CARD_WORDS as int)
        && young_word(c, st, m, tn, op[gslot(ol, gk, q)].value() as int)
        && cp0[(gslot(ol, gk, q).0, b)].value() != 0u8
        implies #[trigger] cp1[(gslot(ol, gk, q).0, b)].value() != 0u8 by {
        let w = op[gslot(ol, gk, q)].value() as int;
        let p = choose|p: int| m <= p < tn && #[trigger] kept_on(c, st, p, w);
        assert(kept_on(c, st, p, w));
        assert(kept_word(c, st, tn, w));
    }
}

/// Word `i` of the slot buffer is one the glue's keep test reads
/// (`rust_gen_split_keep`): below `room`, and no word up to it is 0.
pub open spec fn keep_entry(sp: Map<int, PointsTo<usize>>, room: int, i: int) -> bool {
    0 <= i < room && forall|i2: int| 0 <= i2 <= i ==> #[trigger] sp[i2].value() != 0usize
}

/// THE GLUE'S KEEP TEST WITH THE SPLIT RULE, PAGE-WIDE (`rust_gen_split_keep`,
/// then the clearing of the old pages' card bytes): a card byte of old page
/// `p` that was not zero when the card scan read the cards (`cp0`) is not
/// zero afterwards (`cp1`) if a word of the slot buffer the test reads
/// (`keep_entry`) is the address of a word of `p` that holds, after the
/// write-back (`op`), a word of a page kept young below its new top
/// (`young_word`).
pub open spec fn keep_cards_ok(c: Ctx, oc: OCtx, st: St, m: int, tn: int, sp: Map<int, PointsTo<usize>>, room: int,
                               op: Map<(int, int), PointsTo<usize>>, cp0: Map<(int, int), PointsTo<u8>>,
                               cp1: Map<(int, int), PointsTo<u8>>) -> bool {
    forall|i: int, p: int, o: int, b: int| #![trigger keep_entry(sp, room, i), op[(p, o)], cp1[(p, b)]]
        keep_entry(sp, room, i) && 0 <= p < oc.no && 0 <= o < c.pw && 0 <= b < c.pw as int / (CARD_WORDS as int)
        && sp[i].value() == oaddr(oc, p, o) && young_word(c, st, m, tn, op[(p, o)].value() as int)
        && cp0[(p, b)].value() != 0u8
        ==> cp1[(p, b)].value() != 0u8
}

/// THE KEEP TEST OVER THE SLOT BUFFER GIVES THE SPLIT CARD CLAUSE. After a
/// minor collection the slot buffer is as `gmin::minor_collect` leaves it
/// on `MINOR_DONE` (`gscan::sbuf_post`, for its entries `gk`); the glue
/// zeroed its `room` words before the call (`sp0`). Then the words the
/// keep test reads are exactly the first `gk.len()` (the gathered slots'
/// addresses), and the page-wide keep test (`keep_cards_ok`) implies the
/// card clause `split_cards_ok` that `theorem_minor_chain_split` takes.
pub proof fn lemma_split_keep_cards(c: Ctx, oc: OCtx, st: St, m: int, tn: int, ol: Map<int, (int, int)>, gk: Seq<(int, int)>,
                                    sp0: Map<int, PointsTo<usize>>, sp: Map<int, PointsTo<usize>>, sptr: *mut usize, room: int,
                                    op: Map<(int, int), PointsTo<usize>>, cp0: Map<(int, int), PointsTo<u8>>,
                                    cp1: Map<(int, int), PointsTo<u8>>)
    requires
        sbuf_post(c, oc, ol, gk, sp0, sp, sptr, room),
        forall|i: int| 0 <= i < room ==> #[trigger] sp0[i].is_init() && sp0[i].value() == 0usize,
        keep_cards_ok(c, oc, st, m, tn, sp, room, op, cp0, cp1),
    ensures
        forall|i: int| 0 <= i < room ==> (#[trigger] keep_entry(sp, room, i) <==> i < gk.len()),
        split_cards_ok(c, st, m, tn, ol, gk, op, cp0, cp1),
{
    let n = gk.len() as int;
    assert forall|i: int| 0 <= i < room implies (#[trigger] keep_entry(sp, room, i) <==> i < n) by {
        if i >= n {
            assert(sp[n] == sp0[n]);
            assert(sp[n].value() == 0usize);
        } else {
            assert forall|i2: int| 0 <= i2 <= i implies #[trigger] sp[i2].value() != 0usize by {}
        }
    }
    assert forall|q: int, b: int| 0 <= q < gk.len() && 0 <= b < c.pw as int / (CARD_WORDS as int)
        && young_word(c, st, m, tn, op[gslot(ol, gk, q)].value() as int)
        && cp0[(gslot(ol, gk, q).0, b)].value() != 0u8
        implies #[trigger] cp1[(gslot(ol, gk, q).0, b)].value() != 0u8 by {
        let (p, o) = gslot(ol, gk, q);
        assert(wperm_ok(sp, q, sptr, q));
        assert(keep_entry(sp, room, q));
        assert(op[(p, o)] == op[gslot(ol, gk, q)]);
    }
}

/// The old space after a split promotion as the glue hands it over (T2's
/// relinking): `oc2` the old pages, then kept pages `0 .. m` with their new
/// tops as used words; `ol2` the old objects at their places, then the
/// promoted survivors at their copies' places; the old pages' words `om`
/// those after the write-back, the promoted pages' those the collection
/// left. `m == tn`: `gmut::relinked`.
pub open spec fn split_relinked(oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St, m: int, op: Map<(int, int), PointsTo<usize>>,
                                oc2: OCtx, ol2: Map<int, (int, int)>, om: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& oc2.no == oc.no + m
    &&& forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc2, p) == oend(oc, p)
    &&& forall|p: int| 0 <= p < m ==> #[trigger] oend(oc2, oc.no + p) == st.tus[p]
    &&& forall|j: int| #[trigger] ol2.contains_key(j) <==> ol.contains_key(j) || promoted(h, st, m, j)
    &&& forall|j: int| #[trigger] ol.contains_key(j) ==> ol2[j] == ol[j]
    &&& forall|j: int| #[trigger] promoted(h, st, m, j) ==> ol2[j] == (oc.no + cpg(st, j), coff(st, j))
    &&& forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) ==> #[trigger] om[(p, o)] == op[(p, o)]
    &&& forall|p: int, o: int| 0 <= p < m && 0 <= o < st.tus[p] ==> #[trigger] om[(oc.no + p, o)] == st.tp[(p, o)]
}

/// "No card byte cleared" (the in-force aging glue) is an instance of the
/// card clause `gage::age_cards_ok`.
pub proof fn lemma_kept_age_cards(c: Ctx, st: St, tn: int, ol: Map<int, (int, int)>, gk: Seq<(int, int)>,
                                  op: Map<(int, int), PointsTo<usize>>, cp0: Map<(int, int), PointsTo<u8>>,
                                  cp1: Map<(int, int), PointsTo<u8>>)
    requires marks_kept(cp0, cp1),
    ensures age_cards_ok(c, st, tn, ol, gk, op, cp0, cp1),
{
}

/// The start heap: its objects, its young set, its old words.
proof fn lemma_split_start(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St, tn: int,
                           op: Map<(int, int), PointsTo<usize>>, hf: H, m: int, h0: H)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), old_words_ok(oc, h, ol, op, st.addr2),
        minor_after(c, oc, h, ol, st, tn, op, hf),
        h0 == split_heap(c, h, hf, st, m),
    ensures
        h0.objs.len() == h.objs.len(), h0.addr == st.addr2,
        forall|j: int| 0 <= j < h.objs.len() && !copied(st, j) ==> #[trigger] obj(h0, j) == obj(h, j),
        forall|j: int| 0 <= j < h.objs.len() && #[trigger] copied(st, j) ==> obj(h0, j) == cimg(c, obj(hf, j)) && from(h, j),
        forall|j: int| #[trigger] from(h0, j) <==> from(h, j) && !promoted(h, st, m, j),
        forall|j: int| #[trigger] ol.contains_key(j) ==> old_obj(h, j) && !copied(st, j),
        old_words_ok(oc, h0, ol, op, h0.addr),
        forall|j: int| #[trigger] old_obj(h0, j) ==> refs_below(obj(h0, j), h0.objs.len() as int),
{
    let n = h.objs.len() as int;
    assert forall|j: int| #[trigger] from(h0, j) <==> from(h, j) && !promoted(h, st, m, j) by {
        if from(h, j) {
            assert(0 <= j < n);
        }
    }
    assert forall|j: int| #[trigger] ol.contains_key(j) implies old_obj(h, j) && !copied(st, j) by {
        assert(old_obj(h, j));
        if copied(st, j) {
            assert(from(h, j));
        }
    }
    assert forall|j: int, k: int| ol.contains_key(j) && 0 <= k < size(h0, j) implies
        (#[trigger] op[(opg(ol, j), ooff(ol, j) + k)]).is_init() && op[(opg(ol, j), ooff(ol, j) + k)].value() == wval(obj(h0, j), h0.addr, k) by {
        assert(old_obj(h, j) && !copied(st, j));
        assert(obj(h0, j) == obj(h, j));
    }
    assert forall|j: int| #[trigger] old_obj(h0, j) implies refs_below(obj(h0, j), h0.objs.len() as int) by {
        if copied(st, j) {
            assert(refs_below(cimg(c, obj(hf, j)), n));
        } else {
            assert(slots_ok(c, h, j));
            assert forall|k: int| is_ref(obj(h0, j), k) implies (#[trigger] obj(h0, j).words[k] matches AVal::Ref(i) ==> 0 <= i < n) by {
                assert(slot_ok(c, n, obj(h, j).words[k]));
            }
        }
    }
}

/// THE CHAIN WITH A SPLIT PROMOTION: minor collection (kept pages `0 .. m`
/// promoted, `m .. tn` kept young, `m < tn`) -> the VM's mutator -> the
/// next minor collection. From `minor_collect`'s precondition (the old
/// space; the remembered-set invariant for the card bytes `cp0` the card
/// scan read, after `grun::mark_running`) and its result on `MINOR_DONE`,
/// with `hf` a heap after its weak processing (`lemma_split_after`: one
/// exists): the run starts from `split_heap` (the survivors kept young
/// young, the promoted ones old; the memory after the collection holds it:
/// the ensures' first part) with card bytes in which the glue cleared only
/// what `split_cards_ok` allows (the in-force aging clause and "none", the
/// in-force aging glue, are instances: `lemma_age_split_cards`,
/// `lemma_kept_age_cards`) and set
/// every card byte of the promoted pages (`promo_cards`), on the next old
/// space (`oc2`, `ol2`, `oms[0]`: the old pages, then kept pages `0 .. m`
/// with their new tops), and ends in the next minor collection's E7,
/// `minor_collect`'s `rs_ok` after `grun::mark_running` (`cp3`), and E6's
/// tiling.
pub proof fn theorem_minor_chain_split(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St,
                                       rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                       nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                       op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>,
                                       cp0: Map<(int, int), PointsTo<u8>>, hf: H, m: int, oc2: OCtx, ol2: Map<int, (int, int)>,
                                       hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                       oms: Seq<Map<(int, int), PointsTo<usize>>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        // The minor collection: minor_collect's precondition (old space,
        // invariant) and its result on MINOR_DONE.
        mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        rs_ok(h, rem_bytes(ol, cp0)),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
        split_after(c, oc, h, ol, st, tn, op, hf, m),
        0 <= m < tn,
        // The glue's card bytes: the old pages' as the split clause allows
        // (the aging clause is an instance: `lemma_age_split_cards`), every
        // card byte of the promoted pages set.
        split_cards_ok(c, st, m, tn, ol, gk, op, cp0, cps[0]),
        promo_cards(c, oc, m, cps[0]),
        // The relinked old space: the old pages, then kept pages 0 .. m.
        split_relinked(oc, h, ol, st, m, op, oc2, ol2, oms[0]),
        // The mutator: a run from the heap after the collection.
        vrun(ol2, hs, cps, xs), vframe(oc2, ol2, hs, oms),
        hs[0] == split_heap(c, h, hf, st, m),
        old_obj(hs[0], xs[0]) ==> ol2.contains_key(xs[0]),
        // The next minor collection: mark_running's ensures for cp3.
        marks_kept(cps.last(), cp3), ol2.contains_key(xs.last()) ==> rem_bytes(ol2, cp3)(xs.last()),
    ensures
        // The start: the young objects are h's but the promoted survivors;
        // the old pages after the write-back and the kept pages hold its
        // objects under its address map.
        forall|j: int| #[trigger] from(hs[0], j) <==> from(h, j) && !promoted(h, st, m, j),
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
    assert(minor_after(c, oc, h, ol, st, tn, op, hf));
    assert(old_words_ok(oc, h, ol, op, st.addr2));
    lemma_split_start(c, oc, h, ol, st, tn, op, hf, m, h0);
    // The next old space at the start is tiled (split_old for h0).
    assert forall|j: int| #[trigger] ol.contains_key(j) implies ol2[j] == ol[j] && size(h0, j) == size(h, j) by {
        assert(!copied(st, j) && 0 <= j < n);
    }
    assert forall|j: int| #[trigger] promoted(h, st, m, j) implies ol2[j] == (oc.no + cpg(st, j), coff(st, j))
        && size(h0, j) == lay(cimg(c, obj(hf, j))).size by {
        assert(obj(h0, j) == cimg(c, obj(hf, j)));
    }
    assert(split_old(c, oc, h, ol, hf, st, m, op, oc2, h0, ol2, oms[0]));
    assert(otiled(c, oc2, h0, ol2, oms[0]) && obounds(oc2, h0, ol2) && oapart(h0, ol2));
    // The gathered slots after the write-back hold survivors' new
    // addresses, on the kept pages below their tops.
    theorem_aging_remembered(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op);
    lemma_split_tops(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op);
    assert(gathered(h, rem_bytes(ol, cp0), g, gk));
    // The start invariant.
    assert forall|j: int, k: int| old_obj(h0, j) && j != xs[0] && is_ref(obj(h0, j), k) && #[trigger] yref(h0, obj(h0, j).words[k])
        implies rem_bytes(ol2, cps[0])(j) by {
        if promoted(h, st, m, j) {
            // A promoted survivor: every card of its page is set.
            assert(ol2.contains_key(j));
            assert(opg(ol2, j) == oc.no + cpg(st, j) && ooff(ol2, j) == coff(st, j));
            assert(0 <= cpg(st, j) < m);
            assert(oend(oc2, oc.no + cpg(st, j)) == st.tus[cpg(st, j)]);
            assert(ooff(ol2, j) + size(h0, j) <= oend(oc2, opg(ol2, j)));
            assert(0 <= coff(st, j) < c.pw);
            assert(cps[0][(oc.no + cpg(st, j), coff(st, j) / (CARD_WORDS as int))].value() != 0u8);
        } else {
            // An object old before the collection: its words are h's; it
            // was remembered, the slot gathered, and after the write-back
            // the slot holds the new address of a survivor kept young.
            assert(!from(h, j));
            assert(!copied(st, j));
            assert(obj(h0, j) == obj(h, j));
            let v = obj(h, j).words[k];
            let i = v->Ref_0;
            assert(from(h0, i));
            assert(from(h, i) && !promoted(h, st, m, i));
            assert(yref(h, v));
            assert(old_obj(h, j));
            assert(rem_bytes(ol, cp0)(j));
            assert(ol.contains_key(j));
            let q = choose|q: int| 0 <= q < gk.len() && #[trigger] gk[q] == (j, k);
            assert(gslot(ol, gk, q) == (opg(ol, j), ooff(ol, j) + k));
            let w = op[gslot(ol, gk, q)].value();
            assert(survivor_word(h, st, w as int));
            let i2 = choose|i2: int| 0 <= i2 < h.objs.len() && #[trigger] copied(st, i2) && w as int == st.addr2[i2] as int;
            assert(op[(opg(ol, j), ooff(ol, j) + k)].value() == st.addr2[i2]);
            assert(obj(h, j).words[k] == AVal::Ref(i2));
            assert(i2 == i);
            assert(0 <= cpg(st, i) < tn && 0 <= coff(st, i) < st.tus[cpg(st, i)]);
            assert(cpg(st, i) >= m);
            assert(st.addr2[i] == fs(c, cpg(st, i)) + coff(st, i) * W + 1);
            assert(kept_word(c, st, tn, st.addr2[i] as int));
            assert((W as int) > 0);
            assert(coff(st, i) * (W as int) < st.tus[cpg(st, i)] * (W as int)) by (nonlinear_arith)
                requires 0 <= coff(st, i) < st.tus[cpg(st, i)], (W as int) > 0;
            assert(kept_on(c, st, cpg(st, i), w as int));
            assert(young_word(c, st, m, tn, w as int));
            // The card of j's header was not zero at the scan, so it is not now.
            assert(oobj_ok(c, oc, h, ol, j));
            assert(obj_ok(obj(h, j)));
            let o = ooff(ol, j);
            assert(oend(oc, opg(ol, j)) <= c.pw - 1);
            assert(0 <= o < c.pw);
            assert(c.pw % CARD_WORDS == 0);
            assert(0 <= o / 32 < c.pw as int / 32) by (nonlinear_arith)
                requires 0 <= o < c.pw, c.pw % 32 == 0;
            let b = o / (CARD_WORDS as int);
            assert(cp0[(opg(ol, j), b)].value() != 0u8);
            assert(cps[0][(gslot(ol, gk, q).0, b)].value() != 0u8);
            assert(ol2.contains_key(j) && ol2[j] == ol[j]);
        }
    }
    assert(vinv(ol2, h0, cps[0], xs[0]));
    assert forall|j: int| #[trigger] ol2.contains_key(j) implies 0 <= j < h0.objs.len() by {
        if ol.contains_key(j) {
            assert(old_obj(h, j));
        }
    }
    lemma_vrun_chain(c, oc2, ol2, hs, cps, xs, oms, cp3);
}

/// The kept pages' new tops are below the sentinel word (from
/// `minor_done`: `inplace::ip_pages`).
pub proof fn lemma_split_tops(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                              rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                              nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                              op: Map<(int, int), PointsTo<usize>>)
    requires 0 <= ncb <= nn, nodes.len() == nn, minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
    ensures
        1 <= tn <= c.nf, st.tus.len() == tn, forall|p: int| 0 <= p < tn ==> 0 <= #[trigger] st.tus[p] <= c.pw - 1,
        forall|i: int| 0 <= i < h.objs.len() && #[trigger] copied(st, i) ==>
            0 <= cpg(st, i) < tn && 0 <= coff(st, i) < st.tus[cpg(st, i)],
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
    assert(h1.objs.len() == h.objs.len());
    assert(ip_pages(c, hf, st, tused, tn));
    assert(collected_objs(c, hf, st, rptr, rv2, fin_roots(rv2, nodesw), tn));
    assert forall|i: int| 0 <= i < h.objs.len() && #[trigger] copied(st, i) implies
        0 <= cpg(st, i) < tn && 0 <= coff(st, i) < st.tus[cpg(st, i)] by {
        assert(obj_ok(obj(hf, i)));
    }
    assert forall|p: int| 0 <= p < tn implies 0 <= #[trigger] st.tus[p] <= c.pw - 1 by {
        assert(wperm_ok(st.tup, p, tused, p));
    }
}

/// THE CHAIN WITH A SPLIT PROMOTION, TO THE NEXT DERIVATION:
/// `theorem_minor_chain_split`'s conclusions, carried by an embedding into
/// the next derivation's index space (`gnext::theorem_next_derivation`).
pub proof fn theorem_minor_chain_split_next(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St,
                                            rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                            nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                            op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>,
                                            cp0: Map<(int, int), PointsTo<u8>>, hf: H, m: int, oc1: OCtx, ol1: Map<int, (int, int)>,
                                            hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                            oms: Seq<Map<(int, int), PointsTo<usize>>>, cp3c: Map<(int, int), PointsTo<u8>>,
                                            r: spec_fn(int) -> int,
                                            c2: Ctx, oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, cp2: Map<(int, int), PointsTo<u8>>,
                                            x2: int, op2: Map<(int, int), PointsTo<usize>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        // theorem_minor_chain_split's requires (`oc1`, `ol1` the relinked
        // old space; `cp3c` its `cp3`).
        mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        rs_ok(h, rem_bytes(ol, cp0)),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
        split_after(c, oc, h, ol, st, tn, op, hf, m),
        0 <= m < tn,
        split_cards_ok(c, st, m, tn, ol, gk, op, cp0, cps[0]),
        promo_cards(c, oc, m, cps[0]),
        split_relinked(oc, h, ol, st, m, op, oc1, ol1, oms[0]),
        vrun(ol1, hs, cps, xs), vframe(oc1, ol1, hs, oms),
        hs[0] == split_heap(c, h, hf, st, m),
        old_obj(hs[0], xs[0]) ==> ol1.contains_key(xs[0]),
        marks_kept(cps.last(), cp3c), ol1.contains_key(xs.last()) ==> rem_bytes(ol1, cp3c)(xs.last()),
        // The next derivation and the embedding.
        mheap_ok(c2, h2), old_ok(c2, oc2, h2, ol2),
        old_obj(h2, x2) ==> ol2.contains_key(x2),
        embeds(r, h2, ol2, cp2, x2, oc2, op2, hs.last(), ol1, cps.last(), xs.last(), oc1, oms.last()),
        marks_kept(cp2, cp3), ol2.contains_key(x2) ==> rem_bytes(ol2, cp3)(x2),
    ensures
        rs_ok_but(h2, rem_bytes(ol2, cp2), x2),
        otiled(c2, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
        rs_ok(h2, rem_bytes(ol2, cp3)),
{
    let cpl = cps.last();
    theorem_minor_chain_split(c, oc, h, ol, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op0, op, cp0, hf, m,
        oc1, ol1, hs, cps, xs, oms, cp3c);
    theorem_next_derivation(c, oc1, hs.last(), ol1, cpl, xs.last(), oms.last(), r, c2, oc2, h2, ol2, cp2, x2, op2, cp3);
}

// ---------------------------------------------------------------------------
// 4. The two ends: aging and full promotion as splits.

/// AGING IS THE SPLIT OF NO PAGE: `split_heap` with `m == 0` is
/// `gmut::aged_heap`, `split_old` describes the old pages alone, and
/// `split_relinked` hands over the old space unchanged.
pub proof fn lemma_split_zero(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St, tn: int,
                              op: Map<(int, int), PointsTo<usize>>, hf: H)
    requires mheap_ok(c, h), minor_after(c, oc, h, ol, st, tn, op, hf),
    ensures
        split_heap(c, h, hf, st, 0) == aged_heap(c, h, hf, st),
        forall|j: int| !(#[trigger] promoted(h, st, 0, j)),
{
    let n = h.objs.len() as int;
    assert forall|j: int| copied(st, j) && 0 <= j < n implies cpg(st, j) >= 0 by {}
    assert forall|j: int| h.loc.dom().contains(j) implies !(copied(st, j) && cpg(st, j) < 0) by {
        if copied(st, j) {
            assert(from(h, j));
        }
    }
    assert(split_heap(c, h, hf, st, 0).loc =~= aged_heap(c, h, hf, st).loc);
}

/// FULL PROMOTION IS THE SPLIT OF EVERY KEPT PAGE: with `m == tn` the
/// promoted survivors are all survivors (`split_old`, `split_relinked` are
/// then `tiling::next_old`, `gmut::relinked`).
pub proof fn lemma_split_all(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St, tn: int,
                             op: Map<(int, int), PointsTo<usize>>, hf: H)
    requires minor_after(c, oc, h, ol, st, tn, op, hf),
    ensures forall|j: int| #[trigger] promoted(h, st, tn, j) <==> 0 <= j < h.objs.len() && copied(st, j),
{
    assert forall|j: int| #[trigger] promoted(h, st, tn, j) <==> 0 <= j < h.objs.len() && copied(st, j) by {}
}

} // verus!
