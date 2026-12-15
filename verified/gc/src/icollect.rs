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

//! The in-place collection with finalizer nodes and weak maps: the trace
//! (`itrace::trace_ip`), the placement, the update (heap, roots, node
//! slots), the slide. Its statement is the copying collector's
//! (`statement::collect`'s `Ok` case) with the in-place result as the
//! state (`inplace::ip_st`) and the in-place pages (`inplace::ip_pages`):
//! the same `hide_ok`, `weak_ok`, `collected_objs` and `fin_done`, which
//! `bridge::lemma_spec_collection_core_w` takes to the spec.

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
use crate::inplace::*;
use crate::itrace::*;

verus! {

/// An unmarked object's start word has no bit after placement.
pub proof fn lemma_unmarked_bit(c: Ctx, m: MCtx, h: H, mk: Mk, x: int)
    requires heap_ok(c, h), mbk_ok(h, mk), fbits_ok(c, m, h, mk), from(h, x), !marked(mk, x),
    ensures !mbit(mk.mb, fpg(h, x), foff(h, x)),
{
    lemma_from_obj(c, h, x);
    if mbit(mk.mb, fpg(h, x), foff(h, x)) {
        let j = choose|j: int| #[trigger] marked(mk, j) && fpg(h, j) == fpg(h, x) && foff(h, j) <= foff(h, x) < foff(h, j) + size(h, j);
        assert(from(h, j));
        assert(j != x);
        assert(fdisjoint(h, j, x));
    }
}

/// The new word of a node slot holding `w` (the encoding of `v` under the
/// old map): the destination of a marked from-space object, else `w`.
pub fn node_word(c: &Ctx, m: &MCtx, l: &LCtx, w: usize, Ghost(h): Ghost<H>, Ghost(v): Ghost<AVal>, Ghost(mk): Ghost<Mk>,
                 Ghost(pl): Ghost<Map<int, (int, int)>>, Ghost(rvp): Ghost<Seq<AVal>>,
                 Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                 Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>) -> (r: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
        placed(*c, *m, *l, h, mk, *lw, pl, rvp), *mb == mk.mb,
        w == enc(h.addr, v), slot_ok(*c, h.objs.len() as int, v),
    ensures
        r == (if v is Ref && from(h, v->Ref_0) && marked(mk, v->Ref_0) { enc(naddr(*c, h, mk, pl), v) } else { w }),
{
    let (isf, pi, s, off) = locate(c, w, Ghost(h), Ghost(v), Tracked(ro));
    if !isf {
        return w;
    }
    let ghost x = v->Ref_0;
    proof { lemma_from_obj(*c, h, x); }
    let b = mbit_at(c, m, pi, off, Tracked(mtp), Tracked(mb));
    proof {
        if !marked(mk, x) { lemma_unmarked_bit(*c, *m, h, mk, x); }
        else { assert(mbit(mk.mb, fpg(h, x), foff(h, x) + 0)); }
    }
    if !b {
        return w;
    }
    let d = dest_of(c, m, l, pi, off, Ghost(h), Ghost(x), Ghost(mk), Ghost(pl), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lw));
    proof {
        lemma_daddr(*c, h, mk, pl, x);
        assert(naddr(*c, h, mk, pl)[x] == daddr(*c, pl, x) as usize);
    }
    d
}

/// The fate in place gives the copying collector's fate for the in-place
/// state, once the key and lambda words have their new values.
pub proof fn lemma_fate_ip(c: Ctx, h0: H, h: H, mk: Mk, st: St, main: Set<int>, nd: Node, d: usize, kw: usize, lw: usize,
                           kw2: usize, lw2: usize, pl: Map<int, (int, int)>)
    requires
        ifate(c, h0, h, mk, main, nd, d, kw, lw), heap_ok(c, h),
        st.pos == mk.pos, st.addr2 == naddr(c, h, mk, pl),
        nd.kind <= KIND_VM, slot_ok(c, h.objs.len() as int, nd.key), slot_ok(c, h.objs.len() as int, nd.lam),
        kw2 == (if kval(c, nd, d) is Ref && from(h, kval(c, nd, d)->Ref_0) && marked(mk, kval(c, nd, d)->Ref_0)
            { enc(naddr(c, h, mk, pl), kval(c, nd, d)) } else { kw }),
        lw2 == (if nd.lam is Ref && from(h, nd.lam->Ref_0) && marked(mk, nd.lam->Ref_0) { enc(naddr(c, h, mk, pl), nd.lam) } else { lw }),
    ensures fate(c, h0, h, st, main, nd, d, kw2, lw2),
{
    let a2 = naddr(c, h, mk, pl);
    assert forall|v: AVal| #[trigger] val_live(h, st, v) == mlive(h, mk, v) by {
        if v is Ref { assert(copied(st, v->Ref_0) == marked(mk, v->Ref_0)); }
    }
    assert forall|v: AVal| #[trigger] key_dead(h, st, v) == mdead(h, mk, v) by {
        if v is Ref { assert(copied(st, v->Ref_0) == marked(mk, v->Ref_0)); }
    }
    // A surviving value's new word.
    if nd.key is Ref && !from(h, nd.key->Ref_0) { assert(a2[nd.key->Ref_0] == h.addr[nd.key->Ref_0]); }
    if nd.lam is Ref && !from(h, nd.lam->Ref_0) && 0 <= nd.lam->Ref_0 < h.objs.len() { assert(a2[nd.lam->Ref_0] == h.addr[nd.lam->Ref_0]); }
    assert(!from(h, c.nullid@));
    assert(0 <= c.nullid@ < h.objs.len());
}


/// The key and lambda words of every node get their new values; then every
/// node has the copying collector's fate for the in-place state `st`.
pub fn update_nodes(c: &Ctx, m: &MCtx, l: &LCtx, nptr: *mut usize, nn: usize,
                    Ghost(h0): Ghost<H>, Ghost(h): Ghost<H>, Ghost(nodes): Ghost<Seq<Node>>, Ghost(mk): Ghost<Mk>, Ghost(main): Ghost<Set<int>>,
                    Ghost(pl): Ghost<Map<int, (int, int)>>, Ghost(rvp): Ghost<Seq<AVal>>, Ghost(st): Ghost<St>,
                    Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                    Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>,
                    Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
        placed(*c, *m, *l, h, mk, *lw, pl, rvp), *mb == mk.mb,
        st.pos == mk.pos, st.addr2 == naddr(*c, h, mk, pl),
        nodes.len() == nn, nodes_mem(*old(np), nptr, nn as int),
        forall|q: int| 0 <= q < nn ==> (#[trigger] nodes[q]).kind <= KIND_VM && slot_ok(*c, h.objs.len() as int, nodes[q].key)
            && slot_ok(*c, h.objs.len() as int, nodes[q].lam),
        forall|q: int| 0 <= q < nn ==> #[trigger] inode_out(*c, h0, h, mk, main, *old(np), nodes[q], q),
    ensures
        nodes_mem(*final(np), nptr, nn as int),
        forall|q: int| 0 <= q < nn ==> #[trigger] node_out(*c, h0, h, st, main, *final(np), nodes[q], q),
{
    let ghost np0 = *np;
    let mut q: usize = 0;
    while q < nn
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
            lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
            placed(*c, *m, *l, h, mk, *lw, pl, rvp), *mb == mk.mb,
            st.pos == mk.pos, st.addr2 == naddr(*c, h, mk, pl),
            nodes.len() == nn, nodes_mem(*np, nptr, nn as int), q <= nn,
            forall|q2: int| 0 <= q2 < nn ==> (#[trigger] nodes[q2]).kind <= KIND_VM && slot_ok(*c, h.objs.len() as int, nodes[q2].key)
                && slot_ok(*c, h.objs.len() as int, nodes[q2].lam),
            forall|q2: int| 0 <= q2 < nn ==> #[trigger] inode_out(*c, h0, h, mk, main, np0, nodes[q2], q2),
            forall|q2: int| q <= q2 < nn ==> #[trigger] np[6 * q2] == np0[6 * q2] && np[6 * q2 + 1] == np0[6 * q2 + 1]
                && np[6 * q2 + 2] == np0[6 * q2 + 2] && np[6 * q2 + 3] == np0[6 * q2 + 3],
            forall|q2: int| 0 <= q2 < q ==> #[trigger] node_out(*c, h0, h, st, main, *np, nodes[q2], q2),
        decreases nn - q,
    {
        let ghost nd = nodes[q as int];
        let ghost qq = q as int;
        proof {
            assert(inode_out(*c, h0, h, mk, main, np0, nd, qq));
            assert(np[6 * qq] == np0[6 * qq] && np[6 * qq + 1] == np0[6 * qq + 1] && np[6 * qq + 2] == np0[6 * qq + 2] && np[6 * qq + 3] == np0[6 * qq + 3]);
            assert(0 <= c.nullid@ < h.objs.len());
        }
        let d = nword(nptr, 6 * q + 3, Ghost(nn as int), Tracked(&*np));
        let kw = nword(nptr, 6 * q + 1, Ghost(nn as int), Tracked(&*np));
        let lw_ = nword(nptr, 6 * q + 2, Ghost(nn as int), Tracked(&*np));
        let ghost kv = kval(*c, nd, d);
        proof { assert(slot_ok(*c, h.objs.len() as int, kv)); }
        let kw2 = node_word(c, m, l, kw, Ghost(h), Ghost(kv), Ghost(mk), Ghost(pl), Ghost(rvp), Tracked(ro), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lw));
        let lw2 = node_word(c, m, l, lw_, Ghost(h), Ghost(nd.lam), Ghost(mk), Ghost(pl), Ghost(rvp), Tracked(ro), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lw));
        let ghost np1 = *np;
        set_nword(nptr, 6 * q + 1, kw2, Ghost(nn as int), Tracked(np));
        set_nword(nptr, 6 * q + 2, lw2, Ghost(nn as int), Tracked(np));
        proof {
            lemma_fate_ip(*c, h0, h, mk, st, main, nd, d, kw, lw_, kw2, lw2, pl);
            assert(node_out(*c, h0, h, st, main, *np, nd, qq));
            assert forall|q2: int| 0 <= q2 < q + 1 implies #[trigger] node_out(*c, h0, h, st, main, *np, nodes[q2], q2) by {
                if q2 < q {
                    assert(node_out(*c, h0, h, st, main, np1, nodes[q2], q2));
                    assert(np[6 * q2] == np1[6 * q2] && np[6 * q2 + 1] == np1[6 * q2 + 1]);
                    assert(np[6 * q2 + 2] == np1[6 * q2 + 2] && np[6 * q2 + 3] == np1[6 * q2 + 3]);
                }
            }
            assert forall|q2: int| q + 1 <= q2 < nn implies #[trigger] np[6 * q2] == np0[6 * q2] && np[6 * q2 + 1] == np0[6 * q2 + 1]
                && np[6 * q2 + 2] == np0[6 * q2 + 2] && np[6 * q2 + 3] == np0[6 * q2 + 3] by {
                assert(np[6 * q2] == np1[6 * q2]);
                assert(np[6 * q2 + 1] == np1[6 * q2 + 1]);
                assert(np[6 * q2 + 2] == np1[6 * q2 + 2]);
                assert(np[6 * q2 + 3] == np1[6 * q2 + 3]);
            }
        }
        q += 1;
    }
}

/// THE IN-PLACE STATEMENT WITH FINALIZERS AND WEAK MAPS: the copying
/// collector's (`statement::collect`'s `Ok` case) for the in-place state,
/// with the in-place pages, which are dense (`tiling::kept_dense`: with
/// `tiling::lemma_kept_otiled` they are tiled as the next minor
/// collection's card scan needs).
pub open spec fn ip_done(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                         ncb: int, nn: int, tused: *mut usize, tn: int) -> bool {
    exists|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf) && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, tn)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && crate::tiling::kept_dense(hf, st, tn)
}

/// THE IN-PLACE COLLECTION: checks the page tables, traces (weak maps,
/// finalizers), places, updates the heap, the roots and the node slots,
/// slides. Either it returns the number of pages in use and the in-place
/// statement holds, or it changed nothing.
pub fn collect_ip(c: &Ctx, m: &MCtx, l: &LCtx, rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize,
                  Ghost(h): Ghost<H>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(nodes): Ghost<Seq<Node>>,
                  Tracked(st): Tracked<&mut St>, Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                  Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(mb): Tracked<Map<(int, int), PointsTo<u32>>>,
                  Tracked(lw): Tracked<&mut Map<(int, int), PointsTo<usize>>>, Tracked(nm): Tracked<&mut Map<int, PointsTo<usize>>>,
                  Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>) -> (r: Option<(usize, Tracked<Mk>, Ghost<Map<int, (int, int)>>)>)
    requires
        ctx_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), others_ok(h, ro.others),
        from_ok(*c, h, old(st).fp), roots_in(*c, h, old(st).rp, rptr, rv), rv.len() == rlen,
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), mperm(*c, *m, mb),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *old(lw)),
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
            Some((tn, mk, pl)) => ip_done(*c, h, ip_st(*c, h, mk@, pl@, final(st).fp, final(st).rp, *final(tup), tn as int),
                                          rptr, rv, nodes, *final(nm), ncb as int, nn as int, tused, tn as int),
            None => *final(st) == *old(st) && *final(nm) == *old(nm),
        },
{
    if !check_ftab(c, Tracked(&ro.ftp)) {
        return None;
    }
    if !crate::places::check_pages_high(c, Tracked(&ro.ftp)) {
        return None;
    }
    let lk = crate::plk::make_lk(c, Tracked(&ro.ftp));
    let (hsr, n2r, hwr, nwr, hfr, mainr, Tracked(mut mk)) = trace_ip(c, m, lk, rptr, rlen, nptr, ncb, nn, Ghost(h), Ghost(rv), Ghost(nodes),
                                                                     Tracked(st), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(nm));
    let ghost (hs, nodes2, hw, nodesw, hf, main) = (hsr@, n2r@, hwr@, nwr@, hfr@, mainr@);
    let ghost rvf = fin_roots(rv, nodesw);
    let ghost mkt = mk;
    let pl = crate::places::places(c, m, l, Ghost(hf), Ghost(rvf), Tracked(ro), Tracked(mtp), Tracked(ltp), Tracked(&st.fp),
                                   Tracked(&mut mk), Tracked(lw));
    let tn = finish(c, m, l, lk, rptr, rlen, tused, Ghost(hf), Ghost(mk), Ghost(pl@), Ghost(rv), Ghost(rvf), Tracked(ro), Tracked(mtp), Tracked(ltp),
                    Tracked(&mk.mb), Tracked(&*lw), Tracked(&mut st.fp), Tracked(&mut st.rp), Tracked(tup));
    let ghost sti = ip_st(*c, hf, mk, pl@, st.fp, st.rp, *tup, tn as int);
    proof {
        assert forall|q: int| 0 <= q < nn implies #[trigger] inode_out(*c, hw, hf, mk, main, *nm, nodesw[q], q) by {
            assert(inode_out(*c, hw, hf, mkt, main, *nm, nodesw[q], q));
            assert forall|v: AVal| #[trigger] mlive(hf, mk, v) == mlive(hf, mkt, v) by {}
            assert forall|v: AVal| #[trigger] mdead(hf, mk, v) == mdead(hf, mkt, v) by {}
        }
        assert forall|q: int| 0 <= q < nn implies (#[trigger] nodesw[q]).kind <= KIND_VM && slot_ok(*c, hf.objs.len() as int, nodesw[q].key)
            && slot_ok(*c, hf.objs.len() as int, nodesw[q].lam) by {}
    }
    update_nodes(c, m, l, nptr, nn, Ghost(hw), Ghost(hf), Ghost(nodesw), Ghost(mk), Ghost(main), Ghost(pl@), Ghost(rvf), Ghost(sti),
                 Tracked(ro), Tracked(mtp), Tracked(ltp), Tracked(&mk.mb), Tracked(&*lw), Tracked(nm));
    proof {
        assert(naddr(*c, h, mk, pl@) =~= naddr(*c, hf, mk, pl@));
        assert(ip_st(*c, h, mk, pl@, st.fp, st.rp, *tup, tn as int) == sti);
        assert(fin_done(*c, hw, hf, sti, rv, nodesw, *nm, ncb as int, nn as int, main));
        assert(ip_collected(*c, hf, sti, rptr, rv, rvf, tused, tn as int));
    }
    Some((tn, Tracked(mk), pl))
}

} // verus!
