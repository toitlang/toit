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

//! The statement of the non-compacting full collection (SWEEP.md section
//! 3): the in-place trace followed by the sweep (`sweep::sweep_pages`)
//! instead of placement, update and slide. Every marked object stays at
//! its address: the placement is the identity (`ploc`), the new address
//! map is the old one, and the result is the in-place collector's state
//! (`inplace::ip_st`) for that placement with every page kept. So the
//! sweeping collection satisfies the in-place statement's parts
//! `ip_collected` (with `tn = nf`) and `fin_done` unchanged, which are the
//! hypotheses `bridge::lemma_spec_collection_core_ip_w` takes to the
//! spec's `collection`: no new bridge. Of `icollect::ip_done` only the
//! density of the kept pages (`tiling::kept_dense`) does not hold; its use,
//! the tiling of the kept pages, is `sweep::lemma_swept_otiled` instead.
//! No stack shrinks in a sweep (`Ctx::smin` is `usize::MAX`).
//!
//! The free-list sweep (`freelist::collect_sw_fl`, the one the VM calls) has
//! the same statement with every page region-swept instead (`sw_fl_done`:
//! `freelist::rswept`, the recorded free runs `freelist::runs_swept`); the
//! statement reads only the part both sweeps share (`sweep::swept_top`,
//! `sweep::tops_all`), so `lemma_sweep_objs` serves both, and
//! `swbridge::lemma_sw_spec` takes either statement to the spec's
//! `collection`. `lemma_sw_fl_old` gives a following minor collection the
//! old pages `rtiled` and the runs free (`freelist::runs_free`).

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
use crate::shrink::*;
use crate::inplace::*;
use crate::itrace::*;
use crate::icollect::*;
use crate::sweep::*;
use crate::swlive::*;
use crate::freelist::*;
use crate::gscan::*;

verus! {

/// The identity placement: every marked from-space object where it is
/// (the placement is read at marked objects only).
pub open spec fn ploc(h: H, mk: Mk) -> Map<int, (int, int)> {
    h.loc
}

/// The state after a sweep: the in-place state for the identity placement,
/// every page kept.
pub open spec fn sw_st(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, rp: Map<int, PointsTo<usize>>,
                       tup: Map<int, PointsTo<usize>>) -> St {
    ip_st(c, h, mk, ploc(h, mk), fp, rp, tup, c.nf as int)
}

/// The identity placement is a placement, and its new address map is the
/// old one.
pub proof fn lemma_ploc(c: Ctx, h: H, mk: Mk)
    requires ctx_ok(c), fpages_ok(c), heap_ok(c, h), mbk_ok(h, mk),
    ensures place_ok(c, h, mk, ploc(h, mk)), naddr(c, h, mk, ploc(h, mk)) == h.addr,
{
    let pl = ploc(h, mk);
    assert forall|j: int| #[trigger] marked(mk, j) implies pl.contains_key(j)
        && 0 <= dpg(pl, j) < c.nf && 0 <= doff(pl, j) && doff(pl, j) + size(h, j) <= c.pw - 1 by {
        assert(from(h, mk.order[mk.pos[j]]));
        lemma_from_obj(c, h, j);
    }
    assert forall|j1: int, j2: int| marked(mk, j1) && marked(mk, j2) && j1 != j2 && #[trigger] dpg(pl, j1) == #[trigger] dpg(pl, j2) implies
        doff(pl, j1) + size(h, j1) <= doff(pl, j2) || doff(pl, j2) + size(h, j2) <= doff(pl, j1) by {
        assert(from(h, mk.order[mk.pos[j1]]) && from(h, mk.order[mk.pos[j2]]));
        assert(fdisjoint(h, j1, j2));
    }
    assert forall|j1: int, j2: int| marked(mk, j1) && marked(mk, j2) && #[trigger] lt2(h.loc[j1], h.loc[j2]) implies #[trigger] lt2(pl[j1], pl[j2]) by {
        assert(from(h, mk.order[mk.pos[j1]]) && from(h, mk.order[mk.pos[j2]]));
    }
    assert(place_ok(c, h, mk, pl));
    let a2 = naddr(c, h, mk, pl);
    assert forall|j: int| 0 <= j < h.addr.len() implies #[trigger] a2[j] == h.addr[j] by {
        if from(h, j) && marked(mk, j) {
            lemma_from_obj(c, h, j);
            assert(daddr(c, pl, j) == h.addr[j]);
        }
    }
    assert(a2 =~= h.addr);
}

/// Without shrinking (`smin` the largest word) an object's copy is itself.
pub proof fn lemma_no_shrink(c: Ctx, o: AObj)
    requires c.smin == usize::MAX,
    ensures cimg(c, o) == o,
{
    if htag(hdr(o)) == STACK_TAG && o.words.len() > STACK_RECORD_TOP_WORD {
        assert(rtop(o) >= 0);
        assert(stop(o) <= usize::MAX);
    }
}

/// THE SWEPT HEAP SATISFIES THE IN-PLACE STATEMENT'S OBJECT AND PAGE PARTS
/// (`ip_collected`) for the identity placement with every page kept.
#[verifier::spinoff_prover]
pub proof fn lemma_sweep_objs(c: Ctx, m: MCtx, h: H, mk: Mk, rv: Seq<AVal>, rvp: Seq<AVal>,
                              fp0: Map<(int, int), PointsTo<usize>>, fp: Map<(int, int), PointsTo<usize>>,
                              rp: Map<int, PointsTo<usize>>, rptr: *mut usize, tused: *mut usize, tup: Map<int, PointsTo<usize>>)
    requires
        ctx_ok(c), fpages_ok(c), heap_ok(c, h), c.smin == usize::MAX, c.nf >= 1,
        mark_base(c, m, h, mk, rvp),
        forall|j: int| #[trigger] from(h, j) && reachable(h, rv, j) ==> marked(mk, j),
        forall|i: int| 0 <= i < rv.len() && #[trigger] rv[i] is Ref && from(h, rv[i]->Ref_0) ==> marked(mk, rv[i]->Ref_0),
        from_ok(c, h, fp0), roots_in(c, h, rp, rptr, rv),
        tops_all(c, h, mk, fp0, fp, tused, tup), tused@.addr + c.nf * W <= usize::MAX,
    ensures
        ip_collected(c, h, sw_st(c, h, mk, fp, rp, tup), rptr, rv, rvp, tused, c.nf as int),
{
    let pl = ploc(h, mk);
    let tn = c.nf as int;
    let st = sw_st(c, h, mk, fp, rp, tup);
    let n = h.objs.len() as int;
    lemma_ploc(c, h, mk);
    let a2 = naddr(c, h, mk, pl);
    assert(st.addr2 == h.addr);
    assert forall|j: int| #[trigger] copied(st, j) == marked(mk, j) by {}
    assert forall|j: int| #[trigger] marked(mk, j) implies from(h, j) && cpg(st, j) == fpg(h, j) && coff(st, j) == foff(h, j) by {
        assert(0 <= mk.pos[j] < mk.order.len() && mk.order[mk.pos[j]] == j);
        assert(from(h, mk.order[mk.pos[j]]));
    }
    assert forall|v: AVal| #[trigger] val_live(h, st, v) == (match v { AVal::Ref(i) => 0 <= i < n && (!from(h, i) || marked(mk, i)), _ => true }) by {}
    // The objects.
    assert forall|j: int| 0 <= j < n implies (from(h, j) && reachable(h, rv, j) ==> #[trigger] copied(st, j))
        && (copied(st, j) ==> from(h, j) && reachable(h, rvp, j)) by {
        if copied(st, j) { assert(marked(mk, j)); lemma_mreach(c, h, mk, rvp, mk.pos[j]); }
    }
    assert forall|j: int| 0 <= j < n && live(h, st, j) implies #[trigger] st.addr2[j] % 4 == 1 by {
        if from(h, j) {
            lemma_daddr4(c, h, mk, pl, j);
            assert(a2[j] == daddr(c, pl, j) as usize);
        }
    }
    assert forall|j1: int, j2: int| 0 <= j1 < n && 0 <= j2 < n && live(h, st, j1) && live(h, st, j2) && j1 != j2
        implies #[trigger] st.addr2[j1] != #[trigger] st.addr2[j2] by {
        lemma_naddr_distinct(c, h, mk, pl, j1, j2);
    }
    assert forall|j: int, k: int| 0 <= j < n && live(h, st, j) && is_ref(obj(h, j), k)
        implies val_live(h, st, #[trigger] obj(h, j).words[k]) by {
        if from(h, j) {
            assert(mk.black.contains(j));
            lemma_from_obj(c, h, j);
            assert(slot_ok(c, n, obj(h, j).words[k]));
        } else {
            assert(prog_ref_ok(h, obj(h, j).words[k]));
            assert(slots_ok(c, h, j));
            assert(slot_ok(c, n, obj(h, j).words[k]));
        }
    }
    // The copies: the marked objects where they were.
    assert forall|j: int| 0 <= j < n && #[trigger] copied(st, j) implies
        0 <= cpg(st, j) < tn && 0 <= coff(st, j) && coff(st, j) + size(h, j) <= st.tus[cpg(st, j)]
        && st.addr2[j] == st.tss[cpg(st, j)] + coff(st, j) * W + 1 by {
        assert(marked(mk, j));
        lemma_from_obj(c, h, j);
        let p = fpg(h, j);
        assert(0 <= p < c.nf);
        assert(pobj(h, mk, p, j));
        assert(wperm_ok(tup, p, tused, p));
        assert(swept_top(c, h, mk, fp, p, tup[p].value() as int));
        assert(foff(h, j) + size(h, j) <= tup[p].value() as int);
        assert(st.tus[p] == tup[p].value() as int);
        assert(st.tss[p] == fs(c, p));
    }
    assert forall|j1: int, j2: int| 0 <= j1 < n && 0 <= j2 < n && copied(st, j1) && copied(st, j2) && j1 != j2
        && #[trigger] cpg(st, j1) == #[trigger] cpg(st, j2) implies
        coff(st, j1) + size(h, j1) <= coff(st, j2) || coff(st, j2) + size(h, j2) <= coff(st, j1) by {
        assert(marked(mk, j1) && marked(mk, j2));
        assert(fdisjoint(h, j1, j2));
    }
    // The roots: unchanged, and the address map is unchanged.
    assert forall|i: int| 0 <= i < rv.len() implies #[trigger] wperm_ok(st.rp, i, rptr, i) && st.rp[i].is_init()
        && st.rp[i].value() == enc(st.addr2, rv[i]) && val_live(h, st, rv[i]) by {
        assert(slot_ok(c, n, rv[i]));
        assert(wperm_ok(rp, i, rptr, i));
        if rv[i] is Ref {
            let x = rv[i]->Ref_0;
            if from(h, x) { assert(marked(mk, x)); assert(copied(st, x)); }
        }
    }
    assert(objs_core(c, h, st, rptr, rv, rvp, tn));
    // The words: the marked objects' words did not change.
    assert forall|j: int, k: int| 0 <= j < n && copied(st, j) && 0 <= k < size(h, j) implies
        (#[trigger] st.tp[(cpg(st, j), coff(st, j) + k)]).is_init()
        && st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(cimg(c, obj(h, j)), st.addr2, k) by {
        assert(marked(mk, j));
        lemma_no_shrink(c, obj(h, j));
        let p = fpg(h, j);
        assert(pobj(h, mk, p, j));
        assert(mcov(h, mk, p, foff(h, j) + k));
        assert(fkey(h, j, k) == (p, foff(h, j) + k));
        assert(fp0[fkey(h, j, k)].is_init());
        assert(fp[(p, foff(h, j) + k)] == fp0[(p, foff(h, j) + k)]);
    }
    // The pages: every page kept, its new top in `tused`, the zero sentinel there.
    assert forall|p: int| 0 <= p < tn implies #[trigger] st.tss[p] == fs(c, p) by {}
    assert forall|p: int| 0 <= p < tn implies #[trigger] wperm_ok(st.tup, p, tused, p) && st.tup[p].is_init()
        && st.tup[p].value() == st.tus[p] && 0 <= st.tus[p] <= c.pw - 1 by {
        assert(wperm_ok(tup, p, tused, p) && swept_top(c, h, mk, fp, p, tup[p].value() as int));
    }
    assert forall|p: int| 0 <= p < tn implies #[trigger] st.tp[(p, st.tus[p])].is_init() && st.tp[(p, st.tus[p])].value() == 0 by {
        assert(wperm_ok(tup, p, tused, p) && swept_top(c, h, mk, fp, p, tup[p].value() as int));
        assert(st.tus[p] == tup[p].value() as int);
    }
}

/// THE SWEEPING COLLECTION'S STATEMENT: `icollect::ip_done` with every page
/// kept (`tn = nf`) and, instead of the kept pages' density, every page
/// swept (`sweep::swept`: tiled up to its new top by `lemma_swept_otiled`),
/// and `lw` the live words: the sum of the swept heap's marked objects'
/// sizes (`swlive::tlive`; SWEEP.md stage S1).
pub open spec fn sw_done(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                         ncb: int, nn: int, tused: *mut usize, mk: Mk, lw: int) -> bool {
    exists|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && (forall|p: int| 0 <= p < c.nf ==> #[trigger] swept(c, hf, mk, st.tp, p, st.tus[p]))
        && lw == tlive(hf, mk, c.pw as int, c.nf as int)
}

/// `sw_done` with the sweep's marks bookkept for the heap after its weak and
/// finalizer passes (`mbk_ok(hf, mk)`, from the trace, as `evst::ev_done`
/// states it), for the same witnesses. `collect_sw` ensures it beside
/// `sw_done`; `gnext::lemma_sw_after_placed` takes from it the copies'
/// coordinates (`cpg == fpg`, `coff == foff`) that `gsweep::sw_next_old`
/// names.
pub open spec fn sw_done_mbk(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                             ncb: int, nn: int, tused: *mut usize, mk: Mk, lw: int) -> bool {
    exists|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && (forall|p: int| 0 <= p < c.nf ==> #[trigger] swept(c, hf, mk, st.tp, p, st.tus[p]))
        && lw == tlive(hf, mk, c.pw as int, c.nf as int)
        && mbk_ok(hf, mk)
}

/// THE FREE-LIST SWEEPING COLLECTION'S STATEMENT (`freelist::collect_sw_fl`):
/// `sw_done_mbk` with every page region-swept (`freelist::rswept`: tiled up
/// to its new top by the marked objects, one-word fillers and
/// `FreeListRegion`s, instead of one-word fillers only), and the recorded
/// free runs `runs` dead gaps of the swept heap below the new tops, in
/// (page, offset) order (`freelist::runs_swept`).
pub open spec fn sw_fl_done(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                            ncb: int, nn: int, tused: *mut usize, mk: Mk, lw: int, runs: Seq<FreeRun>) -> bool {
    exists|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && (forall|p: int| 0 <= p < c.nf ==> #[trigger] rswept(c, hf, mk, st.tp, p, st.tus[p]))
        && lw == tlive(hf, mk, c.pw as int, c.nf as int)
        && mbk_ok(hf, mk)
        && runs_swept(c, hf, mk, st.tp, st.tus, runs)
        && hf.loc == h.loc && hf.addr == h.addr
}

/// The free-list sweep's region-swept pages have their tops in place.
pub proof fn lemma_rswept_all_tops(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, fp: Map<(int, int), PointsTo<usize>>,
                                   tused: *mut usize, tup: Map<int, PointsTo<usize>>)
    requires rswept_all(c, h, mk, fp0, fp, tused, tup),
    ensures tops_all(c, h, mk, fp0, fp, tused, tup),
{
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] wperm_ok(tup, p, tused, p) && tup[p].is_init()
        && swept_top(c, h, mk, fp, p, tup[p].value() as int) by {
        assert(wperm_ok(tup, p, tused, p));
        assert(rswept(c, h, mk, fp, p, tup[p].value() as int));
    }
}

/// THE FREE-LIST SWEEP IS A SWEEPING COLLECTION: from the trace's result
/// (`itrace::traced`) and the free-list sweep's (`freelist::sweep_pages_fl`:
/// every page region-swept, the live words, the recorded runs), the
/// statement `sw_fl_done` holds for the in-place state of the identity
/// placement (`sw_st`), as `collect_sw` proves `sw_done` from the trace and
/// `sweep::sweep_pages`.
pub proof fn lemma_sw_fl_done(c: Ctx, m: MCtx, h: H, hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>,
                              mk: Mk, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>, ncb: int, nn: int,
                              st0: St, fp: Map<(int, int), PointsTo<usize>>, tup: Map<int, PointsTo<usize>>,
                              rptr: *mut usize, tused: *mut usize, lw: int, runs: Seq<FreeRun>)
    requires
        ctx_ok(c), fpages_ok(c), heap_ok(c, h), c.smin == usize::MAX, c.nf >= 1, tused@.addr + c.nf * W <= usize::MAX,
        traced(c, m, h, hs, hw, hf, mk, main, rv, nodes, nodes2, nodesw, nm, ncb, nn, st0, rptr),
        0 <= ncb <= nn, nodes.len() == nn,
        forall|q: int| 0 <= q < ncb ==> (#[trigger] nodes[q]).kind <= KIND_WEAK_QUEUED,
        forall|q: int| ncb <= q < nn ==> (#[trigger] nodes[q]).kind == KIND_VM,
        forall|q: int| 0 <= q < nn ==> slot_ok(c, h.objs.len() as int, (#[trigger] nodes[q]).key)
            && slot_ok(c, h.objs.len() as int, nodes[q].lam),
        rswept_all(c, hf, mk, st0.fp, fp, tused, tup),
        lw == tlive(hf, mk, c.pw as int, c.nf as int),
        forall|i: int| 0 <= i < runs.len() ==> (#[trigger] runs[i]).page < c.nf
            && free_run_valid(hf, mk, fp, runs[i], runs[i].page as int, tup[runs[i].page as int].value() as int),
        forall|i: int, k: int| 0 <= i < k < runs.len() ==> run_before(#[trigger] runs[i], #[trigger] runs[k]),
    ensures
        sw_fl_done(c, h, sw_st(c, h, mk, fp, st0.rp, tup), rptr, rv, nodes, nm, ncb, nn, tused, mk, lw, runs),
{
    let rvf = fin_roots(rv, nodesw);
    let sts = sw_st(c, hf, mk, fp, st0.rp, tup);
    lemma_rswept_all_tops(c, hf, mk, st0.fp, fp, tused, tup);
    lemma_sweep_objs(c, m, hf, mk, rv, rvf, st0.fp, fp, st0.rp, rptr, tused, tup);
    lemma_ploc(c, hf, mk);
    assert(ploc(h, mk) =~= ploc(hf, mk));
    assert(naddr(c, h, mk, ploc(h, mk)) =~= naddr(c, hf, mk, ploc(hf, mk)));
    assert(sw_st(c, h, mk, fp, st0.rp, tup) == sts);
    assert(sts.addr2 == hf.addr);
    // The node slots keep their words: each node's fate for the swept state.
    assert forall|q: int| 0 <= q < nn implies #[trigger] node_out(c, hw, hf, sts, main, nm, nodesw[q], q) by {
        let nd = nodesw[q];
        assert(inode_out(c, hw, hf, mk, main, nm, nd, q));
        let d = nm[6 * q + 3].value();
        assert(nd.kind <= KIND_VM && slot_ok(c, hf.objs.len() as int, nd.key) && slot_ok(c, hf.objs.len() as int, nd.lam));
        assert(slot_ok(c, hf.objs.len() as int, kval(c, nd, d))) by {
            assert(0 <= c.nullid@ < hf.objs.len());
        }
        lemma_fate_ip(c, hw, hf, mk, sts, main, nd, d, nm[6 * q + 1].value(), nm[6 * q + 2].value(),
                      nm[6 * q + 1].value(), nm[6 * q + 2].value(), ploc(hf, mk));
    }
    assert(fin_done(c, hw, hf, sts, rv, nodesw, nm, ncb, nn, main));
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] rswept(c, hf, mk, sts.tp, p, sts.tus[p]) by {
        assert(wperm_ok(tup, p, tused, p));
        assert(rswept(c, hf, mk, fp, p, tup[p].value() as int));
    }
    assert(runs_swept(c, hf, mk, sts.tp, sts.tus, runs)) by {
        assert forall|i: int| 0 <= i < runs.len() implies (#[trigger] runs[i]).page < c.nf
            && free_run_valid(hf, mk, sts.tp, runs[i], runs[i].page as int, sts.tus[runs[i].page as int]) by {
            assert(free_run_valid(hf, mk, fp, runs[i], runs[i].page as int, tup[runs[i].page as int].value() as int));
        }
    }
    assert(mbk_ok(hf, mk));
}

/// THE SWEEPING COLLECTION: checks the page table, traces (weak maps,
/// finalizers: `itrace::trace_ip`), sweeps every page. The node slots and
/// the roots keep their words (every survivor keeps its address). Either
/// the statement holds, or nothing changed. Beside the statement,
/// `sw_done_mbk`: the same with the marks bookkept for the heap after the
/// passes.
pub fn collect_sw(c: &Ctx, m: &MCtx, rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize,
                  Ghost(h): Ghost<H>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(nodes): Ghost<Seq<Node>>,
                  Tracked(st): Tracked<&mut St>, Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                  Tracked(mb): Tracked<Map<(int, int), PointsTo<u32>>>, Tracked(nm): Tracked<&mut Map<int, PointsTo<usize>>>,
                  Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>) -> (r: Option<(usize, Tracked<Mk>)>)
    requires
        ctx_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), others_ok(h, ro.others), c.smin == usize::MAX,
        from_ok(*c, h, old(st).fp), roots_in(*c, h, old(st).rp, rptr, rv), rv.len() == rlen,
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), mperm(*c, *m, mb),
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
            Some((lw, mk)) => sw_done(*c, h, sw_st(*c, h, mk@, final(st).fp, final(st).rp, *final(tup)), rptr, rv, nodes, *final(nm),
                                      ncb as int, nn as int, tused, mk@, lw as int)
                && lw <= stops(*final(tup), c.nf as int) && stops(*final(tup), c.nf as int) <= c.nf * (c.pw - 1)
                && lw < c.nf * c.pw && c.nf * c.pw < usize::MAX
                && sw_done_mbk(*c, h, sw_st(*c, h, mk@, final(st).fp, final(st).rp, *final(tup)), rptr, rv, nodes, *final(nm),
                               ncb as int, nn as int, tused, mk@, lw as int),
            None => *final(st) == *old(st) && *final(nm) == *old(nm),
        },
{
    if !check_ftab(c, Tracked(&ro.ftp)) {
        return None;
    }
    let lk = crate::plk::make_lk(c, Tracked(&ro.ftp));
    let (hsr, n2r, hwr, nwr, hfr, mainr, Tracked(mk)) = trace_ip(c, m, lk, rptr, rlen, nptr, ncb, nn, Ghost(h), Ghost(rv), Ghost(nodes),
                                                                 Tracked(st), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(nm));
    let ghost (hs, nodes2, hw, nodesw, hf, main) = (hsr@, n2r@, hwr@, nwr@, hfr@, mainr@);
    let ghost rvf = fin_roots(rv, nodesw);
    let ghost fp0 = st.fp;
    let lw = sweep_pages(c, m, tused, Ghost(hf), Ghost(mk), Tracked(ro), Tracked(mtp), Tracked(&mk.mb), Tracked(&mut st.fp), Tracked(tup));
    let ghost sts = sw_st(*c, hf, mk, st.fp, st.rp, *tup);
    proof {
        // The live words and one more fit in a word.
        lemma_pages_words(*c, c.nf - 1);
        assert(c.nf * (c.pw - 1) < c.nf * c.pw) by (nonlinear_arith) requires c.nf >= 1;
        lemma_swept_all_tops(*c, hf, mk, fp0, st.fp, tused, *tup);
        lemma_sweep_objs(*c, *m, hf, mk, rv, rvf, fp0, st.fp, st.rp, rptr, tused, *tup);
        lemma_ploc(*c, hf, mk);
        assert(ploc(h, mk) =~= ploc(hf, mk));
        assert(naddr(*c, h, mk, ploc(h, mk)) =~= naddr(*c, hf, mk, ploc(hf, mk)));
        assert(sw_st(*c, h, mk, st.fp, st.rp, *tup) == sts);
        assert(sts.addr2 == hf.addr);
        // The node slots keep their words: each node's fate for the swept state.
        assert forall|q: int| 0 <= q < nn implies #[trigger] node_out(*c, hw, hf, sts, main, *nm, nodesw[q], q) by {
            let nd = nodesw[q];
            assert(inode_out(*c, hw, hf, mk, main, *nm, nd, q));
            let d = nm[6 * q + 3].value();
            assert(nd.kind <= KIND_VM && slot_ok(*c, hf.objs.len() as int, nd.key) && slot_ok(*c, hf.objs.len() as int, nd.lam));
            assert(slot_ok(*c, hf.objs.len() as int, kval(*c, nd, d))) by {
                assert(0 <= c.nullid@ < hf.objs.len());
            }
            lemma_fate_ip(*c, hw, hf, mk, sts, main, nd, d, nm[6 * q + 1].value(), nm[6 * q + 2].value(),
                          nm[6 * q + 1].value(), nm[6 * q + 2].value(), ploc(hf, mk));
        }
        assert(fin_done(*c, hw, hf, sts, rv, nodesw, *nm, ncb as int, nn as int, main));
        assert forall|p: int| 0 <= p < c.nf implies #[trigger] swept(*c, hf, mk, sts.tp, p, sts.tus[p]) by {
            assert(wperm_ok(*tup, p, tused, p) && swept(*c, hf, mk, st.fp, p, tup[p].value() as int));
        }
    }
    Some((lw, Tracked(mk)))
}

/// THE OLD PAGES AFTER A FREE-LIST SWEEP, for a minor collection that
/// promotes into them: with the swept pages as the old pages (`oc.no ==
/// nf`, `oend(oc, p)` the new tops), the survivors at their places as the
/// old objects (`ol`) and `op` the swept words below the tops, the old pages
/// are region-tiled (`freelist::rtiled`), and the runs the sweep recorded
/// are free runs of them (`freelist::runs_free`: in one page, below its
/// top, no old object in them, disjoint), each one `FreeListRegion`
/// (`freelist::runs_regions`).
pub proof fn lemma_sw_fl_old(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                             ncb: int, nn: int, tused: *mut usize, mk: Mk, lw: int, runs: Seq<FreeRun>,
                             oc: OCtx, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>)
    requires
        ctx_ok(c),
        sw_fl_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw, runs),
        oc.no == c.nf,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] oend(oc, p) == st.tus[p],
        forall|j: int| #[trigger] ol.contains_key(j) <==> marked(mk, j) && from(h, j),
        forall|j: int| #[trigger] ol.contains_key(j) ==> ol[j] == h.loc[j],
        forall|p: int, q: int| 0 <= p < c.nf && 0 <= q < oend(oc, p) ==>
            op.contains_key((p, q)) == #[trigger] st.tp.contains_key((p, q)) && (st.tp.contains_key((p, q)) ==> op[(p, q)] == st.tp[(p, q)]),
    ensures
        exists|hf: H| #![trigger rtiled(c, oc, hf, ol, op)] heap_ok(c, hf) && hf.loc == h.loc && hf.addr == h.addr
            && rtiled(c, oc, hf, ol, op) && runs_free(oc, hf, ol, runs) && runs_regions(op, runs),
{
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && (forall|p: int| 0 <= p < c.nf ==> #[trigger] rswept(c, hf, mk, st.tp, p, st.tus[p]))
        && lw == tlive(hf, mk, c.pw as int, c.nf as int)
        && mbk_ok(hf, mk)
        && runs_swept(c, hf, mk, st.tp, st.tus, runs)
        && hf.loc == h.loc && hf.addr == h.addr;
    assert(ip_pages(c, hf, st, tused, c.nf as int));
    // The swept words below the tops are there, and every page is region-swept up to its top.
    assert forall|p: int, q: int| 0 <= p < c.nf && 0 <= q < oend(oc, p) implies #[trigger] st.tp.contains_key((p, q)) by {
        assert(wperm_ok(st.tup, p, tused, p));
        assert(0 <= st.tus[p] <= c.pw - 1);
        assert(wperm_ok(st.tp, (p, q), fptr(c, p), q));
    }
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] rswept(c, hf, mk, st.tp, p, oend(oc, p)) by {
        assert(rswept(c, hf, mk, st.tp, p, st.tus[p]));
    }
    lemma_rswept_rtiled(c, hf, mk, st.tp, oc, hf, ol, op);
    // Each run: below its page's top, and no old object has a word in it.
    assert forall|i: int| 0 <= i < runs.len() implies #[trigger] run_free(oc, hf, ol, runs[i])
        && free_region(op, runs[i].page as int, runs[i].off as int, runs[i].len as int) by {
        let r = runs[i];
        let p = r.page as int;
        let a = r.off as int;
        let b = a + r.len as int;
        assert(r.page < c.nf && free_run_valid(hf, mk, st.tp, r, p, st.tus[p]));
        assert forall|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p implies
            ooff(ol, j) + size(hf, j) <= a || b <= ooff(ol, j) by {
            if !(ooff(ol, j) + size(hf, j) <= a || b <= ooff(ol, j)) {
                let q = if ooff(ol, j) >= a { ooff(ol, j) } else { a };
                assert(pobj(hf, mk, p, j));
                lemma_from_obj(c, hf, j);
                assert(foff(hf, j) <= q < foff(hf, j) + size(hf, j));
                assert(mcov(hf, mk, p, q));
                assert(a <= q < b);
            }
        }
        assert(st.tp.contains_key((p, a)) && st.tp.contains_key((p, a + 1)) && st.tp.contains_key((p, a + 2)));
        assert(op[(p, a)] == st.tp[(p, a)] && op[(p, a + 1)] == st.tp[(p, a + 1)] && op[(p, a + 2)] == st.tp[(p, a + 2)]);
    }
    // The sweep's (page, offset) order makes the runs pairwise disjoint.
    assert forall|i: int, k: int| 0 <= i < runs.len() && 0 <= k < runs.len() && i != k implies
        runs_disjoint(#[trigger] runs[i], #[trigger] runs[k]) by {
        if i < k { assert(run_before(runs[i], runs[k])); } else { assert(run_before(runs[k], runs[i])); }
    }
    assert(runs_free(oc, hf, ol, runs));
    assert(runs_regions(op, runs));
}

} // verus!
