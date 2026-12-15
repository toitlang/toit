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

//! The evacuating collection, assembled (EVACUATE.md, stage E4): the
//! in-place trace, the sweep with the live words per page
//! (`evsweep::sweep_lv`), the copy pass (`evcopy::evacuate`, stage E2), the
//! update of the heap, the roots and the nodes (`evupdate.rs`, stage E3b)
//! and the seal (a zero word at word 0 of every page with top 0).
//!
//! - `ev_pages`: the pages afterwards. Evacuated pages have top 0; target
//!   pages hold no marked object of the old heap and are dense with copies
//!   up to their top (`evshared::tdense`), with the zero sentinel there;
//!   every other page is swept up to its top (`sweep::swept`).
//! - `ev_done`: THE STATEMENT. `sweepst::sw_done` with the evacuation's
//!   placement (`evplace::ev_ok`) for the identity and `ev_pages` for "every
//!   page swept". `lemma_ev_sw`: without an evacuated page it is `sw_done`.
//! - `lemma_ev_tiled`: the result is tiled up to the new tops for the next
//!   minor collection (`gscan::otiled`), as `sweep::lemma_swept_otiled` says
//!   of a sweep.
//! - `collect_ev`: the collection. With a budget of 0, when the sweep
//!   leaves no page with top 0 (no target), or when the copy pass moves no
//!   word, it is the sweep: no page is evacuated and the roots and nodes
//!   keep their words. The live words are at most the sum of the new tops
//!   (stage E5: `evcopy::esum`, the word count through the copy pass).
//!
//! `evbridge2::lemma_ev_spec` takes `ev_done` to the spec's `collection`.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::cheney::*;
use crate::copy::*;
use crate::collect::*;
use crate::statement::*;
use crate::fin::*;
use crate::weak::*;
use crate::mark::*;
use crate::dest::*;
use crate::update::*;
use crate::slide::*;
use crate::shrink::*;
use crate::places::*;
use crate::inplace::*;
use crate::itrace::*;
use crate::icollect::*;
use crate::sweep::*;
use crate::swlive::*;
use crate::sweepst::*;
use crate::tiling::*;
use crate::gscan::*;
use crate::evplace::*;
use crate::evword::*;
use crate::evshared::*;
use crate::evsweep::*;
use crate::evcopy::*;
use crate::evupdate::*;

verus! {

// ---------------------------------------------------------------------------
// The statement.

/// THE PAGES AFTER AN EVACUATION of the pages `ev` into the target pages
/// `tg` with the placement `pl`, for the words `tp` and the new tops `tus`:
/// every evacuated object's copy on a target page; evacuated pages top 0;
/// each target page outside `ev`, without a marked object of the old heap,
/// dense with copies up to its top (non-zero), the zero sentinel there;
/// every other page swept up to its top.
pub open spec fn ev_pages(c: Ctx, h: H, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>,
                          tp: Map<(int, int), PointsTo<usize>>, tus: Seq<int>) -> bool {
    &&& ev_ok(c, h, mk, ev, pl)
    &&& forall|j: int| #[trigger] marked(mk, j) && from(h, j) && ev.contains(fpg(h, j)) ==> tg.contains(dpg(pl, j))
    &&& forall|p: int| #[trigger] ev.contains(p) ==> 0 <= p < c.nf && tus[p] == 0
    &&& forall|p: int| #[trigger] tg.contains(p) ==> 0 <= p < c.nf && !ev.contains(p) && mfree(h, mk, p)
            && 1 <= tus[p] <= c.pw - 1 && tp[(p, tus[p])].is_init() && tp[(p, tus[p])].value() == 0
            && tdense(c, h, evobjs(h, mk, ev), pl, p, tus[p])
    &&& forall|p: int| 0 <= p < c.nf && !ev.contains(p) && !tg.contains(p) ==> #[trigger] swept(c, h, mk, tp, p, tus[p])
}

/// THE EVACUATING COLLECTION'S STATEMENT: `sweepst::sw_done` with the
/// evacuation placement `pl` of the pages `ev` into the pages `tg`
/// (`evplace::ev_ok`) instead of the identity, and the pages as
/// `ev_pages` says instead of every page swept. `lw` is the live words.
/// `mbk_ok(hf, mk)`: the marks are bookkept for the heap after the passes
/// (from the trace, `mark::mark_base`; `lemma_ev_tiled` needs it, for the
/// next minor collection: `gsweep::theorem_ev_next_minor`).
pub open spec fn ev_done(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                         ncb: int, nn: int, tused: *mut usize, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>,
                         lw: int) -> bool {
    exists|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && ev_pages(c, hf, mk, ev, tg, pl, st.tp, st.tus) && mbk_ok(hf, mk)
        && lw == tlive(hf, mk, c.pw as int, c.nf as int)
}

/// WITHOUT AN EVACUATED PAGE THE EVACUATING COLLECTION IS A SWEEP: no
/// target page is used, every page is swept.
pub proof fn lemma_ev_sw(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                         ncb: int, nn: int, tused: *mut usize, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>, lw: int)
    requires ev_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw), ev == Set::<int>::empty(),
    ensures sw_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw),
{
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && ev_pages(c, hf, mk, ev, tg, pl, st.tp, st.tus) && mbk_ok(hf, mk)
        && lw == tlive(hf, mk, c.pw as int, c.nf as int);
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] swept(c, hf, mk, st.tp, p, st.tus[p]) by {
        if tg.contains(p) {
            assert(dstart(evobjs(hf, mk, ev), pl, p, 0));
            let j = choose|j: int| #[trigger] cop(evobjs(hf, mk, ev), pl, p, j) && doff(pl, j) == 0;
            assert(evobjs(hf, mk, ev).contains(j));
            assert(ev.contains(fpg(hf, j)));
        }
    }
    assert(weak_ok(c, hs, hw, nodes2, nodesw, ncb) && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main));
}

// ---------------------------------------------------------------------------
// The tiling for the next collection.

/// A dense page is covered: every word below its top lies in a copy.
pub proof fn lemma_tdense_cover(c: Ctx, h: H, ds: ISet<int>, pl: Map<int, (int, int)>, p: int, e: int, o: int)
    requires
        tdense(c, h, ds, pl, p, e), 0 <= o < e,
        forall|j: int| #[trigger] cop(ds, pl, p, j) ==> size(h, j) >= 1,
    ensures exists|j: int| #[trigger] cop(ds, pl, p, j) && doff(pl, j) <= o < doff(pl, j) + size(h, j),
    decreases o,
{
    if o == 0 {
        assert(dstart(ds, pl, p, 0));
        let j = choose|j: int| #[trigger] cop(ds, pl, p, j) && doff(pl, j) == 0;
        assert(size(h, j) >= 1);
    } else {
        lemma_tdense_cover(c, h, ds, pl, p, e, o - 1);
        let j = choose|j: int| #[trigger] cop(ds, pl, p, j) && doff(pl, j) <= o - 1 < doff(pl, j) + size(h, j);
        if o >= doff(pl, j) + size(h, j) {
            assert(dstart(ds, pl, p, o));
            let j2 = choose|j2: int| #[trigger] cop(ds, pl, p, j2) && doff(pl, j2) == o;
            assert(size(h, j2) >= 1);
        }
    }
}

/// Where a marked object's copy lies: a kept object at its place on a page
/// outside `ev` and `tg`; an evacuated one on a target page.
pub proof fn lemma_ev_where(c: Ctx, h: H, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>,
                            tp: Map<(int, int), PointsTo<usize>>, tus: Seq<int>, j: int)
    requires heap_ok(c, h), mbk_ok(h, mk), ev_pages(c, h, mk, ev, tg, pl, tp, tus), marked(mk, j),
    ensures
        from(h, j), 1 <= size(h, j),
        !ev.contains(fpg(h, j)) ==> pl[j] == h.loc[j] && !tg.contains(fpg(h, j)) && pobj(h, mk, fpg(h, j), j)
            && 0 <= fpg(h, j) < c.nf && 0 <= foff(h, j) && swept(c, h, mk, tp, fpg(h, j), tus[fpg(h, j)])
            && foff(h, j) + size(h, j) <= tus[fpg(h, j)],
        ev.contains(fpg(h, j)) ==> tg.contains(dpg(pl, j)) && cop(evobjs(h, mk, ev), pl, dpg(pl, j), j)
            && 0 <= dpg(pl, j) < c.nf && 0 <= doff(pl, j) && doff(pl, j) + size(h, j) <= tus[dpg(pl, j)],
{
    assert(from(h, mk.order[mk.pos[j]]));
    lemma_from_obj(c, h, j);
    let p = fpg(h, j);
    if !ev.contains(p) {
        assert(pobj(h, mk, p, j));
        if tg.contains(p) { assert(mfree(h, mk, p)); }
        assert(swept(c, h, mk, tp, p, tus[p]));
    } else {
        assert(evobjs(h, mk, ev).contains(j));
        assert(cop(evobjs(h, mk, ev), pl, dpg(pl, j), j));
    }
}

/// The marked objects at their new places with sizes of `h2` are apart and
/// inside their pages below the new tops (`oend`).
pub proof fn lemma_ev_obounds(c: Ctx, h: H, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>,
                              tp: Map<(int, int), PointsTo<usize>>, tus: Seq<int>, oc: OCtx, h2: H, ol: Map<int, (int, int)>)
    requires
        ctx_ok(c), heap_ok(c, h), mbk_ok(h, mk), ev_pages(c, h, mk, ev, tg, pl, tp, tus), oc.no == c.nf,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] oend(oc, p) == tus[p],
        forall|j: int| #[trigger] ol.contains_key(j) <==> marked(mk, j) && from(h, j),
        forall|j: int| #[trigger] ol.contains_key(j) ==> ol[j] == pl[j] && size(h2, j) == size(h, j),
    ensures obounds(oc, h2, ol), oapart(h2, ol),
{
    assert forall|j: int| #[trigger] ol.contains_key(j) implies 0 <= opg(ol, j) < oc.no && 0 <= ooff(ol, j) && 1 <= size(h2, j)
        && ooff(ol, j) + size(h2, j) <= oend(oc, opg(ol, j)) by {
        lemma_ev_where(c, h, mk, ev, tg, pl, tp, tus, j);
    }
    lemma_ev_in(c, h, mk, ev, pl);
    assert forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 implies #[trigger] odisjoint(h2, ol, j1, j2) by {
        if dpg(pl, j1) == dpg(pl, j2) {
            assert(marked(mk, j1) && marked(mk, j2));
        }
    }
}

/// THE EVACUATED HEAP IS TILED: the marked objects at their new places
/// (`ol`, with the sizes of `h2`) and one-word fillers tile each page up to
/// its new top (`oend`): kept pages as the sweep left them, target pages
/// with dense copies, evacuated pages empty; as the next minor collection's
/// card scan needs (`gscan::otiled`; `sweep::lemma_swept_otiled` for a
/// sweep).
pub proof fn lemma_ev_tiled(c: Ctx, h: H, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>,
                            tp: Map<(int, int), PointsTo<usize>>, tus: Seq<int>,
                            oc: OCtx, h2: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>)
    requires
        ctx_ok(c), heap_ok(c, h), mbk_ok(h, mk), ev_pages(c, h, mk, ev, tg, pl, tp, tus), oc.no == c.nf,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] oend(oc, p) == tus[p],
        forall|j: int| #[trigger] ol.contains_key(j) <==> marked(mk, j) && from(h, j),
        forall|j: int| #[trigger] ol.contains_key(j) ==> ol[j] == pl[j] && size(h2, j) == size(h, j),
        forall|p: int, o: int| 0 <= p < c.nf && 0 <= o < oend(oc, p) ==> #[trigger] op[(p, o)] == tp[(p, o)],
    ensures otiled(c, oc, h2, ol, op), obounds(oc, h2, ol), oapart(h2, ol),
{
    lemma_ev_obounds(c, h, mk, ev, tg, pl, tp, tus, oc, h2, ol);
    let ds = evobjs(h, mk, ev);
    assert forall|j: int| #[trigger] cop(ds, pl, dpg(pl, j), j) implies ol.contains_key(j) && size(h, j) >= 1 by {
        lemma_from_obj(c, h, j);
    }
    // A non-empty page starts with an object or a filler.
    assert forall|p: int| 0 <= p < oc.no && oend(oc, p) > 0 implies #[trigger] ostart_ok(ol, op, p, 0) by {
        if ev.contains(p) {
        } else if tg.contains(p) {
            assert(dstart(ds, pl, p, 0));
            let j = choose|j: int| #[trigger] cop(ds, pl, p, j) && doff(pl, j) == 0;
            assert(cop(ds, pl, dpg(pl, j), j));
            assert(oobj_at(ol, p, 0));
        } else {
            assert(swept(c, h, mk, tp, p, tus[p]));
            assert(swq(h, mk, tp, p, 0));
            if mcov(h, mk, p, 0) {
                let j = choose|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) <= 0 < foff(h, j) + size(h, j);
                lemma_from_obj(c, h, j);
                assert(ol.contains_key(j));
                assert(pl[j] == h.loc[j]);
                assert(oobj_at(ol, p, 0));
            } else {
                assert(op[(p, 0)] == tp[(p, 0)]);
            }
        }
    }
    // After each object: the new top, an object or a filler.
    assert forall|j: int| #[trigger] ol.contains_key(j) implies
        ooff(ol, j) + size(h2, j) == oend(oc, opg(ol, j)) || ostart_ok(ol, op, opg(ol, j), ooff(ol, j) + size(h2, j)) by {
        lemma_ev_where(c, h, mk, ev, tg, pl, tp, tus, j);
        if ev.contains(fpg(h, j)) {
            let p = dpg(pl, j);
            let o = doff(pl, j) + size(h, j);
            assert(tdense(c, h, ds, pl, p, tus[p]));
            if o != tus[p] {
                assert(dstart(ds, pl, p, o));
                let j2 = choose|j2: int| #[trigger] cop(ds, pl, p, j2) && doff(pl, j2) == o;
                assert(cop(ds, pl, dpg(pl, j2), j2));
                assert(oobj_at(ol, p, o));
            }
        } else {
            let p = fpg(h, j);
            let o = foff(h, j) + size(h, j);
            if o < tus[p] {
                assert(swq(h, mk, tp, p, o));
                if mcov(h, mk, p, o) {
                    let j2 = choose|j2: int| #[trigger] pobj(h, mk, p, j2) && foff(h, j2) <= o < foff(h, j2) + size(h, j2);
                    assert(j2 != j);
                    assert(fdisjoint(h, j, j2));
                    assert(ol.contains_key(j2));
                    lemma_ev_where(c, h, mk, ev, tg, pl, tp, tus, j2);
                    assert(oobj_at(ol, p, o));
                } else {
                    assert(op[(p, o)] == tp[(p, o)]);
                }
            }
        }
    }
    // After each filler outside the objects: the new top, an object or a filler.
    assert forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && #[trigger] ofiller(op, p, o)
        && !oobj_at(ol, p, o) && !oinside(h2, ol, p, o) implies o + 1 == oend(oc, p) || ostart_ok(ol, op, p, o + 1) by {
        if ev.contains(p) {
        } else if tg.contains(p) {
            lemma_tdense_cover(c, h, ds, pl, p, tus[p], o);
            let j = choose|j: int| #[trigger] cop(ds, pl, p, j) && doff(pl, j) <= o < doff(pl, j) + size(h, j);
            assert(cop(ds, pl, dpg(pl, j), j));
            if doff(pl, j) == o { assert(oobj_at(ol, p, o)); } else { assert(oinside(h2, ol, p, o)); }
        } else {
            assert(swept(c, h, mk, tp, p, tus[p]));
            if o + 1 < tus[p] {
                assert(swq(h, mk, tp, p, o + 1));
                if mcov(h, mk, p, o + 1) {
                    let j2 = choose|j2: int| #[trigger] pobj(h, mk, p, j2) && foff(h, j2) <= o + 1 < foff(h, j2) + size(h, j2);
                    lemma_from_obj(c, h, j2);
                    assert(ol.contains_key(j2));
                    assert(pl[j2] == h.loc[j2]);
                    if foff(h, j2) == o { assert(oobj_at(ol, p, o)); }
                    if foff(h, j2) < o { assert(oinside(h2, ol, p, o)); }
                    assert(oobj_at(ol, p, o + 1));
                } else {
                    assert(op[(p, o + 1)] == tp[(p, o + 1)]);
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// The seal and the target check.

/// The pages `[0, n)` with top 0 have a zero at word 0; nothing else changed.
pub open spec fn sealed(c: Ctx, tup: Map<int, PointsTo<usize>>, n: int, fp0: Map<(int, int), PointsTo<usize>>,
                        fp: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& fshape(c, fp)
    &&& forall|p: int| 0 <= p < n && tup[p].value() == 0 ==> (#[trigger] fp[(p, 0)]).is_init() && fp[(p, 0)].value() == 0
    &&& forall|key: (int, int)| !(0 <= key.0 < n && key.1 == 0 && tup[key.0].value() == 0) ==> #[trigger] fp[key] == fp0[key]
}

/// THE SEAL: a zero word at word 0 of every page with top 0 (an evacuated
/// page's sentinel; on any other page with top 0 the sweep already left
/// it). After the update of the nodes: the forwarding words are no longer
/// read.
pub fn ev_seal(c: &Ctx, tused: *mut usize, Tracked(ro): Tracked<&Ro>, Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>,
               Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), fshape(*c, *old(fp)), tperm(*c, tused, *tup),
    ensures sealed(*c, *tup, c.nf as int, *old(fp), *final(fp)),
{
    let ghost fp0 = *fp;
    let mut p: usize = 0;
    while p < c.nf
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), tperm(*c, tused, *tup), p <= c.nf,
            sealed(*c, *tup, p as int, fp0, *fp),
        decreases c.nf - p,
    {
        proof {
            lemma_w();
            assert(wperm_ok(*tup, p as int, tused, p as int));
            assert(p * W <= c.nf * W) by (nonlinear_arith) requires p <= c.nf, W > 0;
        }
        let t = rd(tused, p, Ghost(p as int), Tracked(tup));
        let ghost fpa = *fp;
        if t == 0 {
            proof { lemma_fs_room(*c, p as int); }
            let s = ftab_at(c, p, Tracked(&ro.ftp));
            let page = c.base.with_addr(s);
            proof { assert(page == fptr(*c, p as int)); }
            wr_pg(c, page, p, 0, 0, Tracked(fp));
        }
        proof {
            assert forall|key: (int, int)| !(0 <= key.0 < p + 1 && key.1 == 0 && tup[key.0].value() == 0) implies
                #[trigger] fp[key] == fp0[key] by {
                assert(fp[key] == fpa[key]);
            }
            assert forall|q: int| 0 <= q < p + 1 && tup[q].value() == 0 implies
                (#[trigger] fp[(q, 0)]).is_init() && fp[(q, 0)].value() == 0 by {
                if q < p { assert(fp[(q, 0)] == fpa[(q, 0)]); }
            }
        }
        p = p + 1;
    }
}

/// Some page has top 0 (a target candidate for `evcopy::evacuate`).
pub fn has_cand(c: &Ctx, tused: *mut usize, Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>) -> (r: bool)
    requires ctx_ok(*c), tperm(*c, tused, *tup),
    ensures !r ==> forall|p: int| 0 <= p < c.nf ==> #[trigger] tup[p].value() != 0,
{
    let mut p: usize = 0;
    while p < c.nf
        invariant ctx_ok(*c), tperm(*c, tused, *tup), p <= c.nf, forall|q: int| 0 <= q < p ==> #[trigger] tup[q].value() != 0,
        decreases c.nf - p,
    {
        proof {
            lemma_w();
            assert(wperm_ok(*tup, p as int, tused, p as int));
            assert(p * W <= c.nf * W) by (nonlinear_arith) requires p <= c.nf, W > 0;
        }
        let t = rd(tused, p, Ghost(p as int), Tracked(tup));
        if t == 0 {
            return true;
        }
        p = p + 1;
    }
    false
}

// ---------------------------------------------------------------------------
// The assembly.

/// The sweep's result is the copy pass's precondition.
pub proof fn lemma_ev_pre(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, fp: Map<(int, int), PointsTo<usize>>,
                          tused: *mut usize, tup: Map<int, PointsTo<usize>>, l: LCtx, lw: Map<(int, int), PointsTo<usize>>)
    requires
        heap_ok(c, h), from_ok(c, h, fp0), swept_all(c, h, mk, fp0, fp, tused, tup), tused@.addr + c.nf * W <= usize::MAX,
        lshape(c, l, lw),
        forall|p: int| 0 <= p < c.nf ==> #[trigger] kword(lw, p) == lsum(h, mk, p, 0, c.pw as int)
            && lsum(h, mk, p, 0, c.pw as int) <= tup[p].value(),
    ensures ev_pre(c, h, mk, fp, tused, tup, l, lw),
{
    assert forall|j: int, k: int| #[trigger] marked(mk, j) && from(h, j) && 0 <= k < size(h, j) implies
        (#[trigger] fp[fkey(h, j, k)]).is_init() && fp[fkey(h, j, k)].value() == wval(obj(h, j), h.addr, k) by {
        lemma_from_obj(c, h, j);
        let p = fpg(h, j);
        assert(pobj(h, mk, p, j));
        assert(mcov(h, mk, p, foff(h, j) + k));
        assert(fp[(p, foff(h, j) + k)] == fp0[(p, foff(h, j) + k)]);
    }
    assert forall|p: int| 0 <= p < c.nf implies wperm_ok(tup, p, tused, p) && #[trigger] tup[p].is_init() by {
        assert(wperm_ok(tup, p, tused, p));
    }
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] swept(c, h, mk, fp, p, tup[p].value() as int) by {
        assert(wperm_ok(tup, p, tused, p));
    }
    assert(fshape(c, fp));
    assert(tperm(c, tused, tup));
    assert(lshape(c, l, lw));
    assert(forall|j: int, k: int| #[trigger] marked(mk, j) && from(h, j) && 0 <= k < size(h, j) ==>
            (#[trigger] fp[fkey(h, j, k)]).is_init() && fp[fkey(h, j, k)].value() == wval(obj(h, j), h.addr, k));
    assert(forall|p: int| 0 <= p < c.nf ==> #[trigger] kword(lw, p) == lsum(h, mk, p, 0, c.pw as int)
            && lsum(h, mk, p, 0, c.pw as int) <= tup[p].value());
}

/// The seal keeps a page swept at its top.
pub proof fn lemma_seal_swept(c: Ctx, h: H, mk: Mk, tup: Map<int, PointsTo<usize>>, fp0: Map<(int, int), PointsTo<usize>>,
                              fp: Map<(int, int), PointsTo<usize>>, p: int)
    requires sealed(c, tup, c.nf as int, fp0, fp), 0 <= p < c.nf, swept(c, h, mk, fp0, p, tup[p].value() as int),
    ensures swept(c, h, mk, fp, p, tup[p].value() as int),
{
    let e = tup[p].value() as int;
    if e != 0 {
        assert(fp[(p, e)] == fp0[(p, e)]);
        assert forall|q: int| 0 <= q < e implies #[trigger] swq(h, mk, fp, p, q) by {
            assert(swq(h, mk, fp0, p, q));
            assert(fp[(p, q)] == fp0[(p, q)]);
        }
    }
}

/// The pages after the copy, the update and the seal: the words at the
/// destinations, the tops (`evplace::pl_tops`) and `ev_pages`.
pub proof fn lemma_ev_after(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, tg: Set<int>,
                            fp1: Map<(int, int), PointsTo<usize>>, fp2: Map<(int, int), PointsTo<usize>>,
                            fp3: Map<(int, int), PointsTo<usize>>, rp: Map<int, PointsTo<usize>>,
                            tused: *mut usize, tup: Map<int, PointsTo<usize>>, l: LCtx, lw: Map<(int, int), PointsTo<usize>>)
    requires
        ctx_ok(c), heap_ok(c, h), mbk_ok(h, mk), c.nf >= 1,
        ev_copied(c, h, mk, ev, pl, tg, fp1, tused, tup, l, lw),
        slid(c, h, mk, pl, fp2), uframe(c, h, mk, pl, fp1, fp2),
        sealed(c, tup, c.nf as int, fp2, fp3),
    ensures
        slid(c, h, mk, pl, fp3), pl_tops(c, h, mk, pl, fp3, tused, tup),
        ev_pages(c, h, mk, ev, tg, pl, fp3, ip_st(c, h, mk, pl, fp3, rp, tup, c.nf as int).tus),
{
    let tus = ip_st(c, h, mk, pl, fp3, rp, tup, c.nf as int).tus;
    assert(fwd_ok(c, h, mk, ev, pl, fp1, tused, tup));
    assert forall|p: int| #![trigger wperm_ok(tup, p, tused, p)] #![trigger tup[p]] 0 <= p < c.nf implies wperm_ok(tup, p, tused, p) && tup[p].is_init() by {
        assert(wperm_ok(tup, p, tused, p));
    }
    // The pages.
    assert forall|p: int| #[trigger] tg.contains(p) implies 0 <= p < c.nf && !ev.contains(p) && mfree(h, mk, p)
        && 1 <= tus[p] <= c.pw - 1 && fp3[(p, tus[p])].is_init() && fp3[(p, tus[p])].value() == 0
        && tdense(c, h, evobjs(h, mk, ev), pl, p, tus[p]) by {
        let e = tup[p].value() as int;
        lemma_uframe_top(c, h, mk, ev, pl, fp1, fp2, p, e, e);
        assert(fp3[(p, e)] == fp2[(p, e)]);
    }
    assert forall|p: int| 0 <= p < c.nf && !ev.contains(p) && !tg.contains(p) implies #[trigger] swept(c, h, mk, fp3, p, tus[p]) by {
        lemma_uframe_swept(c, h, mk, ev, tg, pl, fp1, fp2, p, tup[p].value() as int);
        lemma_seal_swept(c, h, mk, tup, fp2, fp3, p);
    }
    assert(ev_pages(c, h, mk, ev, tg, pl, fp3, tus));
    // Each destination below its page's top, so not a sealed word.
    assert forall|j: int| #[trigger] marked(mk, j) implies doff(pl, j) + size(h, j) <= tup[dpg(pl, j)].value() && 1 <= size(h, j) by {
        lemma_ev_where(c, h, mk, ev, tg, pl, fp3, tus, j);
    }
    assert forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) implies
        (#[trigger] fp3[dkey(pl, j, t)]).is_init() && fp3[dkey(pl, j, t)].value() == wval(cimg(c, obj(h, j)), naddr(c, h, mk, pl), t) by {
        assert(fp3[dkey(pl, j, t)] == fp2[dkey(pl, j, t)]);
    }
    assert(slid(c, h, mk, pl, fp3));
    // The tops and their sentinels.
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] wperm_ok(tup, p, tused, p) && tup[p].is_init() && tup[p].value() <= c.pw - 1 by {
        assert(wperm_ok(tup, p, tused, p) && tup[p].is_init());
        if !ev.contains(p) && !tg.contains(p) { assert(swept(c, h, mk, fp3, p, tus[p])); }
    }
    assert forall|p: int| 0 <= p < c.nf implies (#[trigger] fp3[(p, tup[p].value() as int)]).is_init()
        && fp3[(p, tup[p].value() as int)].value() == 0 by {
        if ev.contains(p) {
        } else if tg.contains(p) {
        } else {
            assert(swept(c, h, mk, fp3, p, tus[p]));
        }
    }
}

/// The two results are `ev_done`.
pub proof fn lemma_ev_intro(c: Ctx, m: MCtx, h: H, hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>,
                            mk: Mk, rv: Seq<AVal>, nodes: Seq<Node>, nm0: Map<int, PointsTo<usize>>, nm: Map<int, PointsTo<usize>>,
                            ncb: int, nn: int, st0: St, rptr: *mut usize, tused: *mut usize, st: St,
                            ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>, lw: int)
    requires
        traced(c, m, h, hs, hw, hf, mk, main, rv, nodes, nodes2, nodesw, nm0, ncb, nn, st0, rptr),
        ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int),
        forall|q: int| 0 <= q < nn ==> #[trigger] node_out(c, hw, hf, st, main, nm, nodesw[q], q),
        ev_pages(c, hf, mk, ev, tg, pl, st.tp, st.tus),
        lw == tlive(hf, mk, c.pw as int, c.nf as int),
    ensures ev_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw),
{
    assert(fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main));
    assert(mark_base(c, m, hf, mk, fin_roots(rv, nodesw)));
    assert(weak_ok(c, hs, hw, nodes2, nodesw, ncb));
}

/// The sweep path (a budget of 0 or no target): the sweep's statement for
/// the identity placement, no page evacuated.
pub proof fn lemma_sw_path(c: Ctx, m: MCtx, h: H, hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>,
                           mk: Mk, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>, ncb: int, nn: int,
                           st0: St, rptr: *mut usize, fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize,
                           tup: Map<int, PointsTo<usize>>, lw: int)
    requires
        ctx_ok(c), fpages_ok(c), heap_ok(c, h), c.smin == usize::MAX, c.nf >= 1,
        traced(c, m, h, hs, hw, hf, mk, main, rv, nodes, nodes2, nodesw, nm, ncb, nn, st0, rptr),
        swept_all(c, hf, mk, st0.fp, fp, tused, tup), tused@.addr + c.nf * W <= usize::MAX,
        forall|q: int| 0 <= q < nn ==> (#[trigger] nodes[q]).kind <= KIND_VM && slot_ok(c, h.objs.len() as int, nodes[q].key)
            && slot_ok(c, h.objs.len() as int, nodes[q].lam),
        lw == tlive(hf, mk, c.pw as int, c.nf as int),
    ensures
        ev_done(c, h, ip_st(c, h, mk, ploc(hf, mk), fp, st0.rp, tup, c.nf as int), rptr, rv, nodes, nm, ncb, nn, tused, mk,
                Set::<int>::empty(), Set::<int>::empty(), ploc(hf, mk), lw),
{
    let rvf = fin_roots(rv, nodesw);
    let pl = ploc(hf, mk);
    lemma_sweep_objs(c, m, hf, mk, rv, rvf, st0.fp, fp, st0.rp, rptr, tused, tup);
    let st = ip_st(c, h, mk, pl, fp, st0.rp, tup, c.nf as int);
    assert(naddr(c, h, mk, pl) =~= naddr(c, hf, mk, pl));
    assert(st == sw_st(c, hf, mk, fp, st0.rp, tup));
    lemma_ploc(c, hf, mk);
    assert(st.addr2 == hf.addr);
    assert forall|q: int| 0 <= q < nn implies #[trigger] node_out(c, hw, hf, st, main, nm, nodesw[q], q) by {
        let nd = nodesw[q];
        assert(inode_out(c, hw, hf, mk, main, nm, nd, q));
        let d = nm[6 * q + 3].value();
        assert(nodesw[q].key == nodes[q].key && nodesw[q].lam == nodes[q].lam && nodesw[q].kind == nodes[q].kind);
        assert(nd.kind <= KIND_VM && slot_ok(c, hf.objs.len() as int, nd.key) && slot_ok(c, hf.objs.len() as int, nd.lam));
        assert(slot_ok(c, hf.objs.len() as int, kval(c, nd, d))) by {
            assert(0 <= c.nullid@ < hf.objs.len());
        }
        lemma_fate_ip(c, hw, hf, mk, st, main, nd, d, nm[6 * q + 1].value(), nm[6 * q + 2].value(),
                      nm[6 * q + 1].value(), nm[6 * q + 2].value(), pl);
    }
    lemma_ploc_ev(c, hf, mk);
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] swept(c, hf, mk, st.tp, p, st.tus[p]) by {
        assert(wperm_ok(tup, p, tused, p) && swept(c, hf, mk, fp, p, tup[p].value() as int));
    }
    assert(ev_pages(c, hf, mk, Set::<int>::empty(), Set::<int>::empty(), pl, st.tp, st.tus));
    lemma_ev_intro(c, m, h, hs, nodes2, hw, nodesw, hf, main, mk, rv, nodes, nm, nm, ncb, nn, st0, rptr, tused, st,
                   Set::<int>::empty(), Set::<int>::empty(), pl, lw);
}

/// The sweep path's result with the line words of the sweep: no first line
/// word is `TG_MARK` (no target page).
pub proof fn lemma_sw_ret(c: Ctx, m: MCtx, h: H, hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>,
                          mk: Mk, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>, ncb: int, nn: int,
                          st0: St, rptr: *mut usize, fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize,
                          tup: Map<int, PointsTo<usize>>, lw: int, lwm: Map<(int, int), PointsTo<usize>>)
    requires
        ctx_ok(c), fpages_ok(c), heap_ok(c, h), c.smin == usize::MAX, c.nf >= 1,
        traced(c, m, h, hs, hw, hf, mk, main, rv, nodes, nodes2, nodesw, nm, ncb, nn, st0, rptr),
        swept_all(c, hf, mk, st0.fp, fp, tused, tup), tused@.addr + c.nf * W <= usize::MAX,
        forall|q: int| 0 <= q < nn ==> (#[trigger] nodes[q]).kind <= KIND_VM && slot_ok(c, h.objs.len() as int, nodes[q].key)
            && slot_ok(c, h.objs.len() as int, nodes[q].lam),
        lw == tlive(hf, mk, c.pw as int, c.nf as int),
        forall|p: int| 0 <= p < c.nf ==> #[trigger] kword(lwm, p) <= tup[p].value(),
        forall|p: int| 0 <= p < c.nf ==> #[trigger] swept(c, hf, mk, fp, p, tup[p].value() as int),
    ensures
        ev_done(c, h, ip_st(c, h, mk, ploc(hf, mk), fp, st0.rp, tup, c.nf as int), rptr, rv, nodes, nm, ncb, nn, tused, mk,
                Set::<int>::empty(), Set::<int>::empty(), ploc(hf, mk), lw),
        forall|p: int| 0 <= p < c.nf ==> !(#[trigger] kword(lwm, p) == TG_MARK),
{
    lemma_sw_path(c, m, h, hs, nodes2, hw, nodesw, hf, main, mk, rv, nodes, nm, ncb, nn, st0, rptr, fp, tused, tup, lw);
    assert forall|p: int| 0 <= p < c.nf implies !(#[trigger] kword(lwm, p) == TG_MARK) by {
        assert(kword(lwm, p) <= tup[p].value());
        assert(swept(c, hf, mk, fp, p, tup[p].value() as int));
    }
}

/// The evacuation path: copy, update, seal give `ev_done`.
pub proof fn lemma_ev_path(c: Ctx, m: MCtx, h: H, hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>,
                           mk: Mk, rv: Seq<AVal>, nodes: Seq<Node>, nm0: Map<int, PointsTo<usize>>, nm: Map<int, PointsTo<usize>>,
                           ncb: int, nn: int, st0: St, rptr: *mut usize, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>,
                           fp1: Map<(int, int), PointsTo<usize>>, fp2: Map<(int, int), PointsTo<usize>>,
                           fp3: Map<(int, int), PointsTo<usize>>, rp: Map<int, PointsTo<usize>>,
                           tused: *mut usize, tup: Map<int, PointsTo<usize>>, l: LCtx, lwm: Map<(int, int), PointsTo<usize>>,
                           stg: St, lw: int)
    requires
        ctx_ok(c), fpages_ok(c), heap_ok(c, h), c.smin == usize::MAX, c.nf >= 1,
        traced(c, m, h, hs, hw, hf, mk, main, rv, nodes, nodes2, nodesw, nm0, ncb, nn, st0, rptr),
        ev_copied(c, hf, mk, ev, pl, tg, fp1, tused, tup, l, lwm),
        slid(c, hf, mk, pl, fp2), uframe(c, hf, mk, pl, fp1, fp2), sealed(c, tup, c.nf as int, fp2, fp3),
        roots_upd(c, hf, mk, pl, rp, rptr, rv, rv.len() as int),
        stg.pos == mk.pos, stg.addr2 == naddr(c, hf, mk, pl),
        forall|q: int| 0 <= q < nn ==> #[trigger] node_out(c, hw, hf, stg, main, nm, nodesw[q], q),
        lw == tlive(hf, mk, c.pw as int, c.nf as int),
    ensures
        ev_done(c, h, ip_st(c, h, mk, pl, fp3, rp, tup, c.nf as int), rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw),
{
    let rvf = fin_roots(rv, nodesw);
    let st = ip_st(c, h, mk, pl, fp3, rp, tup, c.nf as int);
    assert(naddr(c, h, mk, pl) =~= naddr(c, hf, mk, pl));
    assert(st == ip_st(c, hf, mk, pl, fp3, rp, tup, c.nf as int));
    lemma_ev_after(c, hf, mk, ev, pl, tg, fp1, fp2, fp3, rp, tused, tup, l, lwm);
    lemma_ev_in(c, hf, mk, ev, pl);
    lemma_pl_objs(c, hf, mk, pl, rv, rvf, fp3, rp, rptr, tused, tup);
    assert forall|q: int| 0 <= q < nn implies #[trigger] node_out(c, hw, hf, st, main, nm, nodesw[q], q) by {
        let nd = nodesw[q];
        assert(node_out(c, hw, hf, stg, main, nm, nd, q));
        lemma_fate_same(c, hw, hf, stg, st, main, nd, nm[6 * q + 3].value(), nm[6 * q + 1].value(), nm[6 * q + 2].value());
    }
    lemma_ev_intro(c, m, h, hs, nodes2, hw, nodesw, hf, main, mk, rv, nodes, nm0, nm, ncb, nn, st0, rptr, tused, st, ev, tg, pl, lw);
}

/// THE EVACUATING COLLECTION: checks the page table, traces
/// (`itrace::trace_ip`), sweeps every page with its live words
/// (`evsweep::sweep_lv`); with `budget` 0 or no page of top 0 that is all
/// (a sweep: no page evacuated, the roots and nodes keep their words);
/// else evacuates the sparsest pages within `budget` words and `maxocc` %
/// occupancy into the pages of top 0 (`evcopy::evacuate`); if that moved no
/// word it is the sweep as well (nothing changed: no update pass, no seal);
/// else updates the heap, the roots and the node slots (`evupdate.rs`) and
/// seals the pages of top 0. Returns the live words (at most the sum of the
/// new tops, as the sweep's), the words moved (0 exactly when no page was
/// evacuated), the marking, the evacuated pages, the target pages (exactly
/// those whose first line word is `TG_MARK`) and the placement. Either the
/// statement holds, or nothing changed.
/// `#[inline]`: compiled only where used (`entry::collect_evacuate`), so the
/// device library, which does not use it, is unchanged (EVACUATE.md 8.7).
#[inline]
pub fn collect_ev(c: &Ctx, m: &MCtx, l: &LCtx, rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize,
                  tused: *mut usize, budget: usize, maxocc: usize,
                  Ghost(h): Ghost<H>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(nodes): Ghost<Seq<Node>>,
                  Tracked(st): Tracked<&mut St>, Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                  Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(mb): Tracked<Map<(int, int), PointsTo<u32>>>,
                  Tracked(lwm): Tracked<&mut Map<(int, int), PointsTo<usize>>>, Tracked(nm): Tracked<&mut Map<int, PointsTo<usize>>>,
                  Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>)
                  -> (r: Option<(usize, usize, Tracked<Mk>, Ghost<Set<int>>, Ghost<Set<int>>, Ghost<Map<int, (int, int)>>)>)
    requires
        ctx_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), others_ok(h, ro.others), c.smin == usize::MAX,
        from_ok(*c, h, old(st).fp), roots_in(*c, h, old(st).rp, rptr, rv), rv.len() == rlen,
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), mperm(*c, *m, mb),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *old(lwm)),
        c.map_cid != c.list_cid, keys_ok(h, nodes, ncb as int),
        ncb <= nn, nodes.len() == nn,
        forall|q: int| 0 <= q < ncb ==> (#[trigger] nodes[q]).kind <= KIND_WEAK_QUEUED,
        forall|q: int| ncb <= q < nn ==> (#[trigger] nodes[q]).kind == KIND_VM,
        forall|q: int| 0 <= q < nn ==> slot_ok(*c, h.objs.len() as int, (#[trigger] nodes[q]).key)
            && slot_ok(*c, h.objs.len() as int, nodes[q].lam) && !nodes[q].hid && !nodes[q].zap,
        nodes_mem(*old(nm), nptr, nn as int),
        forall|q: int| 0 <= q < nn ==> #[trigger] node_in(*old(nm), h, nodes[q], q),
        c.nf >= 1, tused@.addr + c.nf * W <= usize::MAX,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*old(tup), p, tused, p),
    ensures
        match r {
            Some((lw, moved, mk, ev, tg, pl)) =>
                ev_done(*c, h, ip_st(*c, h, mk@, pl@, final(st).fp, final(st).rp, *final(tup), c.nf as int), rptr, rv, nodes,
                        *final(nm), ncb as int, nn as int, tused, mk@, ev@, tg@, pl@, lw as int)
                && lw <= c.nf * (c.pw - 1) && lw < c.nf * c.pw && c.nf * c.pw < usize::MAX
                && lw <= stops(*final(tup), c.nf as int) && stops(*final(tup), c.nf as int) <= c.nf * (c.pw - 1)
                && (budget == 0 ==> ev@ == Set::<int>::empty() && tg@ == Set::<int>::empty())
                && (moved == 0 ==> ev@ == Set::<int>::empty() && tg@ == Set::<int>::empty())
                && (forall|p: int| 0 <= p < c.nf ==> (#[trigger] kword(*final(lwm), p) == TG_MARK <==> tg@.contains(p))),
            None => *final(st) == *old(st) && *final(nm) == *old(nm) && *final(lwm) == *old(lwm) && *final(tup) == *old(tup),
        },
{
    if !check_ftab(c, Tracked(&ro.ftp)) {
        return None;
    }
    let lk = crate::plk::make_lk(c, Tracked(&ro.ftp));
    let (hsr, n2r, hwr, nwr, hfr, mainr, Tracked(mk)) = trace_ip(c, m, lk, rptr, rlen, nptr, ncb, nn, Ghost(h), Ghost(rv), Ghost(nodes),
                                                                 Tracked(st), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(nm));
    let ghost (hs, nodes2, hw, nodesw, hf, main) = (hsr@, n2r@, hwr@, nwr@, hfr@, mainr@);
    let ghost st0 = *st;
    let ghost nm0 = *nm;
    let lw = sweep_lv(c, m, tused, l, Ghost(hf), Ghost(mk), Tracked(ro), Tracked(mtp), Tracked(&mk.mb), Tracked(ltp), Tracked(lwm),
                      Tracked(&mut st.fp), Tracked(tup));
    proof {
        lemma_pages_words(*c, c.nf - 1);
        assert(forall|p: int| 0 <= p < c.nf ==> #[trigger] kword(*lwm, p) == lsum(hf, mk, p, 0, c.pw as int));
        assert(forall|p: int| 0 <= p < c.nf ==> #[trigger] kword(*lwm, p) <= tup[p].value());
        assert(c.nf * (c.pw - 1) < c.nf * c.pw) by (nonlinear_arith) requires c.nf >= 1;
        assert forall|p: int| 0 <= p < c.nf implies wperm_ok(*tup, p, tused, p) && #[trigger] tup[p].is_init() by {
            assert(wperm_ok(*tup, p, tused, p));
        }
        assert(tperm(*c, tused, *tup));
        lemma_ev_pre(*c, hf, mk, st0.fp, st.fp, tused, *tup, *l, *lwm);
        assert forall|q: int| 0 <= q < nn implies (#[trigger] nodes[q]).kind <= KIND_VM && slot_ok(*c, h.objs.len() as int, nodes[q].key)
            && slot_ok(*c, h.objs.len() as int, nodes[q].lam) by {
            if q < ncb { assert(nodes[q].kind <= KIND_WEAK_QUEUED); } else { assert(nodes[q].kind == KIND_VM); }
        }
    }
    if budget == 0 || !has_cand(c, tused, Tracked(&*tup)) {
        proof {
            lemma_sw_ret(*c, *m, h, hs, nodes2, hw, nodesw, hf, main, mk, rv, nodes, *nm, ncb as int, nn as int, st0, rptr,
                         st.fp, tused, *tup, lw as int, *lwm);
        }
        return Some((lw, 0, Tracked(mk), Ghost(Set::<int>::empty()), Ghost(Set::<int>::empty()), Ghost(ploc(hf, mk))));
    }
    let (moved, Ghost(ev), Ghost(pl), Ghost(tg)) = evacuate(c, m, l, tused, budget, maxocc, Ghost(hf), Ghost(mk), Tracked(ro), Tracked(mtp),
                                                           Tracked(&mk.mb), Tracked(ltp), Tracked(lwm), Tracked(&mut st.fp), Tracked(tup));
    if moved == 0 {
        // Nothing evacuated (the pre-check or the selection took no page):
        // nothing changed since the sweep, so no update pass and no seal.
        proof {
            lemma_sw_ret(*c, *m, h, hs, nodes2, hw, nodesw, hf, main, mk, rv, nodes, *nm, ncb as int, nn as int, st0, rptr,
                         st.fp, tused, *tup, lw as int, *lwm);
        }
        return Some((lw, 0, Tracked(mk), Ghost(Set::<int>::empty()), Ghost(Set::<int>::empty()), Ghost(ploc(hf, mk))));
    }
    let ghost fp1 = st.fp;
    ev_update_heap(c, lk, m, l, tused, Ghost(hf), Ghost(mk), Ghost(ev), Ghost(pl), Ghost(tg), Tracked(ro), Tracked(mtp), Tracked(ltp),
                   Tracked(&mk.mb), Tracked(&*lwm), Tracked(&*tup), Tracked(&mut st.fp));
    let ghost fp2 = st.fp;
    proof {
        lemma_fwd_frame(*c, hf, mk, ev, pl, fp1, fp2, tused, *tup);
    }
    ev_update_roots(c, lk, tused, rptr, rlen, Ghost(hf), Ghost(mk), Ghost(ev), Ghost(pl), Ghost(rv), Tracked(ro), Tracked(&st.fp),
                    Tracked(&*tup), Tracked(&mut st.rp));
    let ghost stg = ip_st(*c, hf, mk, pl, st.fp, st.rp, *tup, c.nf as int);
    proof {
        assert forall|q: int| 0 <= q < nn implies (#[trigger] nodesw[q]).kind <= KIND_VM
            && slot_ok(*c, hf.objs.len() as int, nodesw[q].key) && slot_ok(*c, hf.objs.len() as int, nodesw[q].lam) by {
            assert(nodesw[q].key == nodes[q].key && nodesw[q].lam == nodes[q].lam && nodesw[q].kind == nodes[q].kind);
        }
    }
    ev_update_nodes(c, m, tused, nptr, nn, Ghost(hw), Ghost(hf), Ghost(nodesw), Ghost(mk), Ghost(main), Ghost(ev), Ghost(pl), Ghost(stg),
                    Tracked(ro), Tracked(mtp), Tracked(&mk.mb), Tracked(&st.fp), Tracked(&*tup), Tracked(nm));
    proof {
        assert forall|p: int| 0 <= p < c.nf implies wperm_ok(*tup, p, tused, p) && #[trigger] tup[p].is_init() by {
            assert(wperm_ok(*tup, p, tused, p));
        }
    }
    ev_seal(c, tused, Tracked(ro), Tracked(&*tup), Tracked(&mut st.fp));
    proof {
        lemma_ev_path(*c, *m, h, hs, nodes2, hw, nodesw, hf, main, mk, rv, nodes, nm0, *nm, ncb as int, nn as int, st0, rptr,
                      ev, tg, pl, fp1, fp2, st.fp, st.rp, tused, *tup, *l, *lwm, stg, lw as int);
    }
    Some((lw, moved, Tracked(mk), Ghost(ev), Ghost(tg), Ghost(pl)))
}

} // verus!
