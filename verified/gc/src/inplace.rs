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

//! The in-place collector's result in the copying collector's terms: one
//! statement, two collectors. After mark, placement, update and slide,
//! the heap is described by an `St` (`ip_st`) whose copies are the marked
//! objects at their destinations, whose pages are the first `tn` heap pages
//! and whose new address map is `update::naddr`; for it `statement::
//! collected_objs` holds, the part of the copying collector's statement
//! that the bridge to the spec consumes (`bridge::lemma_bridge` and the
//! theorems built on it need nothing else). The pages part differs (no
//! to-space: the pages kept are a prefix of the heap's, `ip_pages`).

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::plk::*;
use crate::layout::*;
use crate::space::*;
use crate::cheney::*;
use crate::copy::*;
use crate::collect::*;
use crate::statement::*;
use crate::shrink::*;
use crate::mark::*;
use crate::dest::*;
use crate::update::*;
use crate::slide::*;

verus! {

/// The in-place result as the copying collector's state.
pub open spec fn ip_st(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                       rp: Map<int, PointsTo<usize>>, tup: Map<int, PointsTo<usize>>, tn: int) -> St {
    St {
        fp: fp,
        tp: fp,
        rp: rp,
        ttp: Map::empty(),
        tup: tup,
        order: mk.order,
        tloc: Seq::new(mk.order.len(), |k: int| pl[mk.order[k]]),
        pos: mk.pos,
        addr2: naddr(c, h, mk, pl),
        used: Set::empty(),
        words: 0,
        parent: mk.parent,
        tss: Seq::new(tn as nat, |p: int| c.fss@[p]),
        tus: Seq::new(tn as nat, |p: int| tup[p].value() as int),
    }
}

/// The pages after an in-place collection: the first `tn` heap pages, their
/// used words in `tused` (a zero sentinel word after them), the
/// permissions of every heap page word (the pages from `tn` on hold nothing
/// and go back to the caller).
pub open spec fn ip_pages(c: Ctx, h: H, st: St, tused: *mut usize, tn: int) -> bool {
    &&& 1 <= tn <= c.nf
    &&& st.tss.len() == tn && st.tus.len() == tn
    &&& tused@.addr + c.nf * W <= usize::MAX
    &&& forall|p: int| 0 <= p < tn ==> #[trigger] st.tss[p] == fs(c, p)
    &&& forall|p: int| 0 <= p < tn ==> #[trigger] wperm_ok(st.tup, p, tused, p) && st.tup[p].is_init()
            && st.tup[p].value() == st.tus[p] && 0 <= st.tus[p] <= c.pw - 1
    &&& fshape(c, st.tp)
    &&& forall|p: int| 0 <= p < tn ==> #[trigger] st.tp[(p, st.tus[p])].is_init() && st.tp[(p, st.tus[p])].value() == 0
}

/// THE IN-PLACE STATEMENT: the copying collector's `collected_objs` for the
/// in-place result, and its pages.
pub open spec fn ip_collected(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>, tused: *mut usize, tn: int) -> bool {
    &&& collected_objs(c, h, st, rptr, rv, rvp, tn)
    &&& ip_pages(c, h, st, tused, tn)
}

/// A destination address is tagged with a word-aligned base.
pub proof fn lemma_daddr4(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, j: int)
    requires ctx_ok(c), fpages_ok(c), heap_ok(c, h), place_ok(c, h, mk, pl), marked(mk, j), from(h, j),
    ensures daddr(c, pl, j) % 4 == 1, in_from(c, daddr(c, pl, j) as usize),
{
    lemma_daddr(c, h, mk, pl, j);
    lemma_w();
    let s = fs(c, dpg(pl, j));
    let o = doff(pl, j);
    let w = W as int;
    assert(s % w == 0 && s >= 0);
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(s, w);
    let q = s / w;
    assert((s + o * w + 1) % 4 == 1) by (nonlinear_arith)
        requires s == w * q, w == 4 || w == 8, o >= 0, q >= 0;
}

/// The marked objects' destination addresses are distinct, and distinct from
/// every address outside the heap.
pub proof fn lemma_naddr_distinct(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, j1: int, j2: int)
    requires
        ctx_ok(c), fpages_ok(c), heap_ok(c, h), mbk_ok(h, mk), place_ok(c, h, mk, pl),
        0 <= j1 < h.objs.len(), 0 <= j2 < h.objs.len(), j1 != j2,
        !from(h, j1) || marked(mk, j1), !from(h, j2) || marked(mk, j2),
    ensures naddr(c, h, mk, pl)[j1] != naddr(c, h, mk, pl)[j2],
{
    let a2 = naddr(c, h, mk, pl);
    if from(h, j1) && from(h, j2) {
        lemma_daddr4(c, h, mk, pl, j1);
        lemma_daddr4(c, h, mk, pl, j2);
        lemma_daddr(c, h, mk, pl, j1);
        lemma_daddr(c, h, mk, pl, j2);
        lemma_from_obj(c, h, j1);
        lemma_from_obj(c, h, j2);
        lemma_w();
        if dpg(pl, j1) == dpg(pl, j2) {
            assert(doff(pl, j1) != doff(pl, j2));
            let w = W as int;
            assert(doff(pl, j1) * w != doff(pl, j2) * w) by (nonlinear_arith)
                requires doff(pl, j1) != doff(pl, j2), w > 0;
        } else {
            if a2[j1] == a2[j2] {
                lemma_one_page(c, dpg(pl, j1), dpg(pl, j2), a2[j1]);
            }
        }
    } else if from(h, j1) {
        lemma_daddr4(c, h, mk, pl, j1);
        assert(!in_from(c, h.addr[j2]));
    } else if from(h, j2) {
        lemma_daddr4(c, h, mk, pl, j2);
        assert(!in_from(c, h.addr[j1]));
    }
}

/// The in-place result satisfies the copying collector's object statement.
/// In a Z3 instance of its own: its proof depends on the context otherwise.
#[verifier::spinoff_prover]
pub proof fn lemma_ip_objs(c: Ctx, m: MCtx, l: LCtx, h: H, mk: Mk, lw: Map<(int, int), PointsTo<usize>>, pl: Map<int, (int, int)>,
                           rv: Seq<AVal>, rvp: Seq<AVal>, fp: Map<(int, int), PointsTo<usize>>, rp: Map<int, PointsTo<usize>>,
                           rptr: *mut usize, tused: *mut usize, tup: Map<int, PointsTo<usize>>, tn: int)
    requires
        ctx_ok(c), fpages_ok(c), heap_ok(c, h),
        placed(c, m, l, h, mk, lw, pl, rvp),
        forall|j: int| #[trigger] from(h, j) && reachable(h, rv, j) ==> marked(mk, j),
        slid_pages(c, h, mk, pl, fp, tused, tup, tn),
        roots_upd(c, h, mk, pl, rp, rptr, rv, rv.len() as int),
        forall|i: int| 0 <= i < rv.len() && #[trigger] rv[i] is Ref && from(h, rv[i]->Ref_0) ==> marked(mk, rv[i]->Ref_0),
    ensures
        ip_collected(c, h, ip_st(c, h, mk, pl, fp, rp, tup, tn), rptr, rv, rvp, tused, tn),
{
    let st = ip_st(c, h, mk, pl, fp, rp, tup, tn);
    let n = h.objs.len() as int;
    let a2 = naddr(c, h, mk, pl);
    assert forall|j: int| #[trigger] copied(st, j) == marked(mk, j) by {}
    assert forall|j: int| #[trigger] marked(mk, j) implies cpg(st, j) == dpg(pl, j) && coff(st, j) == doff(pl, j) by {
        assert(0 <= mk.pos[j] < mk.order.len() && mk.order[mk.pos[j]] == j);
    }
    assert forall|v: AVal| #[trigger] val_live(h, st, v) == (match v { AVal::Ref(i) => 0 <= i < n && (!from(h, i) || marked(mk, i)), _ => true }) by {}
    // The objects.
    assert forall|j: int| 0 <= j < n implies (from(h, j) && reachable(h, rv, j) ==> #[trigger] copied(st, j))
        && (copied(st, j) ==> from(h, j) && reachable(h, rvp, j)) by {
        if copied(st, j) { assert(marked(mk, j)); assert(from(h, j)); lemma_mreach(c, h, mk, rvp, mk.pos[j]); }
    }
    assert forall|j: int| 0 <= j < n && live(h, st, j) implies #[trigger] st.addr2[j] % 4 == 1 by {
        if from(h, j) {
            lemma_daddr4(c, h, mk, pl, j);
            lemma_daddr(c, h, mk, pl, j);
            assert(a2[j] == daddr(c, pl, j) as usize);
        } else {
            assert(a2[j] == h.addr[j]);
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
            assert(slots_ok(c, h, j));
            assert(slot_ok(c, n, obj(h, j).words[k]));
        } else {
            assert(prog_ref_ok(h, obj(h, j).words[k]));
            assert(slots_ok(c, h, j));
            assert(slot_ok(c, n, obj(h, j).words[k]));
        }
    }
    // The copies.
    assert forall|j: int| 0 <= j < n && #[trigger] copied(st, j) implies
        0 <= cpg(st, j) < tn && 0 <= coff(st, j) && coff(st, j) + size(h, j) <= st.tus[cpg(st, j)]
        && st.addr2[j] == st.tss[cpg(st, j)] + coff(st, j) * W + 1 by {
        assert(marked(mk, j));
        assert(lt2(h.loc[j], (c.nf as int, 0int))) by { assert(from(h, j)); lemma_from_obj(c, h, j); }
        lemma_daddr(c, h, mk, pl, j);
    }
    assert forall|j1: int, j2: int| 0 <= j1 < n && 0 <= j2 < n && copied(st, j1) && copied(st, j2) && j1 != j2
        && #[trigger] cpg(st, j1) == #[trigger] cpg(st, j2) implies
        coff(st, j1) + size(h, j1) <= coff(st, j2) || coff(st, j2) + size(h, j2) <= coff(st, j1) by {
        assert(marked(mk, j1) && marked(mk, j2));
    }
    // The roots.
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
    // The words.
    assert forall|j: int, k: int| 0 <= j < n && copied(st, j) && 0 <= k < size(h, j) implies
        (#[trigger] st.tp[(cpg(st, j), coff(st, j) + k)]).is_init()
        && st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(cimg(c, obj(h, j)), st.addr2, k) by {
        assert(marked(mk, j));
        assert(dkey(pl, j, k) == (cpg(st, j), coff(st, j) + k));
    }
    // The pages.
    assert forall|p: int| 0 <= p < tn implies #[trigger] wperm_ok(st.tup, p, tused, p) && st.tup[p].is_init()
        && st.tup[p].value() == st.tus[p] && 0 <= st.tus[p] <= c.pw - 1 by {
        assert(wperm_ok(tup, p, tused, p));
    }
    assert forall|p: int| 0 <= p < tn implies #[trigger] st.tp[(p, st.tus[p])].is_init() && st.tp[(p, st.tus[p])].value() == 0 by {
        assert(st.tus[p] == tup[p].value() as int);
    }
}

/// The phases after placement: the update of the heap and the roots, the
/// slide (stacks shrunk). Returns the number of pages in use; the in-place
/// statement holds.
pub fn finish(c: &Ctx, m: &MCtx, l: &LCtx, lk: Lk, rptr: *mut usize, rlen: usize, tused: *mut usize,
              Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>, Ghost(pl): Ghost<Map<int, (int, int)>>,
              Ghost(rv): Ghost<Seq<AVal>>, Ghost(rvp): Ghost<Seq<AVal>>,
              Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
              Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>,
              Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>, Tracked(rp): Tracked<&mut Map<int, PointsTo<usize>>>,
              Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>) -> (tn: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
        placed(*c, *m, *l, h, mk, *lw, pl, rvp), *mb == mk.mb, dense(*c, h, mk, pl),
        forall|j: int| #[trigger] from(h, j) && reachable(h, rv, j) ==> marked(mk, j),
        from_ok(*c, h, *old(fp)),
        roots_in(*c, h, *old(rp), rptr, rv), rv.len() == rlen,
        forall|i: int| 0 <= i < rv.len() && #[trigger] rv[i] is Ref && from(h, rv[i]->Ref_0) ==> marked(mk, rv[i]->Ref_0),
        c.nf >= 1, tused@.addr + c.nf * W <= usize::MAX,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*old(tup), p, tused, p),
    ensures
        ip_collected(*c, h, ip_st(*c, h, mk, pl, *final(fp), *final(rp), *final(tup), tn as int), rptr, rv, rvp, tused, tn as int),
        crate::tiling::kept_dense(h, ip_st(*c, h, mk, pl, *final(fp), *final(rp), *final(tup), tn as int), tn as int),
{
    #[cfg(not(feature = "fused-slide"))]
    update_heap(c, m, l, lk, Ghost(h), Ghost(mk), Ghost(pl), Ghost(rvp), Tracked(ro), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lw), Tracked(fp));
    update_roots(c, m, l, lk, rptr, rlen, Ghost(h), Ghost(mk), Ghost(pl), Ghost(rv), Ghost(rvp), Tracked(ro), Tracked(mtp), Tracked(ltp),
                 Tracked(mb), Tracked(lw), Tracked(rp));
    #[cfg(not(feature = "fused-slide"))]
    let tn = slide(c, m, l, tused, Ghost(h), Ghost(mk), Ghost(pl), Ghost(rvp), Tracked(ro), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lw),
                   Tracked(fp), Tracked(tup));
    // With the crate feature `fused-slide` (hosts): the heap's update done
    // by the slide (`fslide::fslide`, one walk), the same result.
    #[cfg(feature = "fused-slide")]
    let tn = crate::fslide::fslide(c, m, l, lk, tused, Ghost(h), Ghost(mk), Ghost(pl), Ghost(rvp), Tracked(ro), Tracked(mtp), Tracked(ltp),
                                   Tracked(mb), Tracked(lw), Tracked(fp), Tracked(tup));
    proof {
        lemma_ip_objs(*c, *m, *l, h, mk, *lw, pl, rv, rvp, *fp, *rp, rptr, tused, *tup, tn as int);
        crate::tiling::lemma_kept_dense(*c, h, mk, pl, *fp, *rp, tused, *tup, tn as int);
    }
    tn
}


/// The roots' from-space referents are reachable, hence marked.
pub proof fn lemma_roots_marked(c: Ctx, h: H, mk: Mk, rv: Seq<AVal>)
    requires heap_ok(c, h), forall|j: int| #[trigger] from(h, j) ==> (marked(mk, j) <==> reachable(h, rv, j)),
    ensures forall|i: int| 0 <= i < rv.len() && #[trigger] rv[i] is Ref && from(h, rv[i]->Ref_0) ==> marked(mk, rv[i]->Ref_0),
{
    assert forall|i: int| 0 <= i < rv.len() && #[trigger] rv[i] is Ref && from(h, rv[i]->Ref_0) implies marked(mk, rv[i]->Ref_0) by {
        let x = rv[i]->Ref_0;
        let p = seq![x];
        assert(rv[i] == AVal::Ref(p[0]));
        assert(path(h, rv, p, x));
    }
}

/// THE IN-PLACE COLLECTION (without finalizer nodes): checks the page
/// tables, marks, places, updates and slides. Either it returns the number
/// of pages in use and the in-place statement holds, or it changed nothing.
pub fn collect_inplace(c: &Ctx, m: &MCtx, l: &LCtx, rptr: *mut usize, rlen: usize, tused: *mut usize,
                       Ghost(h): Ghost<H>, Ghost(rv): Ghost<Seq<AVal>>,
                       Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                       Tracked(mb): Tracked<Map<(int, int), PointsTo<u32>>>, Tracked(lw): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                       Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>, Tracked(rp): Tracked<&mut Map<int, PointsTo<usize>>>,
                       Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>) -> (r: Option<(usize, Tracked<Mk>, Ghost<Map<int, (int, int)>>)>)
    requires
        ctx_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), from_ok(*c, h, *old(fp)),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), mperm(*c, *m, mb),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *old(lw)),
        roots_in(*c, h, *old(rp), rptr, rv), rv.len() == rlen,
        c.nf >= 1, tused@.addr + c.nf * W <= usize::MAX,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*old(tup), p, tused, p),
    ensures
        match r {
            Some((tn, mk, pl)) => ip_collected(*c, h, ip_st(*c, h, mk@, pl@, *final(fp), *final(rp), *final(tup), tn as int), rptr, rv, rv, tused, tn as int)
                && crate::tiling::kept_dense(h, ip_st(*c, h, mk@, pl@, *final(fp), *final(rp), *final(tup), tn as int), tn as int),
            None => *final(fp) == *old(fp) && *final(rp) == *old(rp),
        },
{
    if !check_ftab(c, Tracked(&ro.ftp)) {
        return None;
    }
    if !crate::places::check_pages_high(c, Tracked(&ro.ftp)) {
        return None;
    }
    let lk = make_lk(c, Tracked(&ro.ftp));
    let Tracked(mut mk) = mark(c, m, lk, rptr, rlen, Ghost(h), Ghost(rv), Tracked(ro), Tracked(mtp), Tracked(&*fp), Tracked(&*rp), Tracked(mb));
    let pl = crate::places::places(c, m, l, Ghost(h), Ghost(rv), Tracked(ro), Tracked(mtp), Tracked(ltp), Tracked(&*fp),
                                   Tracked(&mut mk), Tracked(lw));
    proof {
        lemma_roots_marked(*c, h, mk, rv);
    }
    let tn = finish(c, m, l, lk, rptr, rlen, tused, Ghost(h), Ghost(mk), Ghost(pl@), Ghost(rv), Ghost(rv), Tracked(ro), Tracked(mtp), Tracked(ltp),
                    Tracked(&mk.mb), Tracked(&*lw), Tracked(fp), Tracked(rp), Tracked(tup));
    Some((tn, Tracked(mk), pl))
}
} // verus!
