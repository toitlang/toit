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

//! The evacuating collection's placement (EVACUATE.md, stage E1): the
//! statement of an evacuation, before any executable step exists.
//!
//! - `place_in`: what the in-place statement needs of a placement (each
//!   marked object inside one page below its sentinel, destinations on a page
//!   disjoint): the first and third conjuncts of `dest::place_ok`, without
//!   "never later" and "order preserving", which only the slide's in-place
//!   moves need.
//! - `ev_ok`: an evacuation placement. The pages in `ev` are evacuated:
//!   their marked objects go to pages outside `ev` that hold no marked object
//!   (free pages), disjointly; every other marked object stays where it is.
//!   The sweep's identity placement is the case `ev` empty
//!   (`lemma_ploc_ev`).
//! - `lemma_pl_objs`: THE IN-PLACE STATEMENT FOR ANY `place_in` PLACEMENT:
//!   `inplace::ip_collected` with every page kept (`tn = nf`) from the
//!   placement, the mark phase's facts, the words of every marked object at
//!   its destination under the new address map (`slide::slid`), the new
//!   tops (each destination below its page's top, a zero sentinel at each
//!   top) and the roots under the new map (`update::roots_upd`). This is
//!   `inplace::lemma_ip_objs` with `place_in` for `place_ok` and without the
//!   line words, which only the slide's `dest_of` reads.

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
use crate::mark::*;
use crate::dest::*;
use crate::update::*;
use crate::slide::*;
use crate::inplace::*;
use crate::sweep::*;
use crate::shrink::*;

verus! {

/// What the in-place statement needs of a placement: inside one of the
/// heap's pages below the sentinel word, disjoint on each page.
pub open spec fn place_in(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>) -> bool {
    &&& forall|j: int| #[trigger] marked(mk, j) ==> pl.contains_key(j)
            && 0 <= dpg(pl, j) < c.nf && 0 <= doff(pl, j) && doff(pl, j) + size(h, j) <= c.pw - 1
    &&& forall|j1: int, j2: int| marked(mk, j1) && marked(mk, j2) && j1 != j2 && #[trigger] dpg(pl, j1) == #[trigger] dpg(pl, j2) ==>
            doff(pl, j1) + size(h, j1) <= doff(pl, j2) || doff(pl, j2) + size(h, j2) <= doff(pl, j1)
}

/// A sliding placement is one.
pub proof fn lemma_place_in(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>)
    requires place_ok(c, h, mk, pl),
    ensures place_in(c, h, mk, pl),
{
}

/// Page `p` holds no marked object.
pub open spec fn mfree(h: H, mk: Mk, p: int) -> bool {
    forall|j: int| !#[trigger] pobj(h, mk, p, j)
}

/// AN EVACUATION PLACEMENT: the marked objects of the pages in `ev` go to
/// free pages outside `ev`, below their sentinels, disjointly; every other
/// marked object keeps its place.
pub open spec fn ev_ok(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>) -> bool {
    &&& forall|j: int| #[trigger] marked(mk, j) ==> pl.contains_key(j)
            && 0 <= dpg(pl, j) < c.nf && 0 <= doff(pl, j) && doff(pl, j) + size(h, j) <= c.pw - 1
    // Kept: at its own place.
    &&& forall|j: int| #[trigger] marked(mk, j) && !ev.contains(fpg(h, j)) ==> pl[j] == h.loc[j]
    // Evacuated: to a free page outside `ev`.
    &&& forall|j: int| #[trigger] marked(mk, j) && ev.contains(fpg(h, j)) ==>
            !ev.contains(dpg(pl, j)) && mfree(h, mk, dpg(pl, j))
    // Evacuated objects' destinations are disjoint.
    &&& forall|j1: int, j2: int| marked(mk, j1) && marked(mk, j2) && j1 != j2 && ev.contains(fpg(h, j1)) && ev.contains(fpg(h, j2))
            && #[trigger] dpg(pl, j1) == #[trigger] dpg(pl, j2) ==>
            doff(pl, j1) + size(h, j1) <= doff(pl, j2) || doff(pl, j2) + size(h, j2) <= doff(pl, j1)
}

/// An evacuation placement is one the in-place statement takes.
pub proof fn lemma_ev_in(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>)
    requires ctx_ok(c), heap_ok(c, h), mbk_ok(h, mk), ev_ok(c, h, mk, ev, pl),
    ensures place_in(c, h, mk, pl),
{
    assert forall|j1: int, j2: int| marked(mk, j1) && marked(mk, j2) && j1 != j2 && #[trigger] dpg(pl, j1) == #[trigger] dpg(pl, j2) implies
        doff(pl, j1) + size(h, j1) <= doff(pl, j2) || doff(pl, j2) + size(h, j2) <= doff(pl, j1) by {
        assert(from(h, mk.order[mk.pos[j1]]) && from(h, mk.order[mk.pos[j2]]));
        let e1 = ev.contains(fpg(h, j1));
        let e2 = ev.contains(fpg(h, j2));
        if !e1 && !e2 {
            assert(fdisjoint(h, j1, j2));
        } else if e1 && !e2 {
            assert(pobj(h, mk, dpg(pl, j1), j2));
        } else if !e1 && e2 {
            assert(pobj(h, mk, dpg(pl, j2), j1));
        }
    }
}

/// The sweep's identity placement is the evacuation of no page.
pub proof fn lemma_ploc_ev(c: Ctx, h: H, mk: Mk)
    requires ctx_ok(c), fpages_ok(c), heap_ok(c, h), mbk_ok(h, mk),
    ensures ev_ok(c, h, mk, Set::empty(), crate::sweepst::ploc(h, mk)),
{
    crate::sweepst::lemma_ploc(c, h, mk);
}

/// A destination address is tagged and inside its page.
pub proof fn lemma_daddr_in(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, j: int)
    requires ctx_ok(c), fpages_ok(c), heap_ok(c, h), place_in(c, h, mk, pl), marked(mk, j), from(h, j),
    ensures
        daddr(c, pl, j) % 2 == 1,
        in_fpage(c, dpg(pl, j), daddr(c, pl, j) as usize),
        daddr(c, pl, j) < usize::MAX,
{
    lemma_w();
    lemma_from_obj(c, h, j);
    let p = dpg(pl, j);
    assert(doff(pl, j) * W + 1 < pbytes(c)) by (nonlinear_arith)
        requires doff(pl, j) + 2 <= c.pw, W >= 2;
    assert(fs(c, p) % (W as int) == 0);
    assert(fs(c, p) >= 0);
    assert(fs(c, p) + pbytes(c) < usize::MAX);
    lemma_tag_odd(fs(c, p), doff(pl, j));
}

/// A destination address is tagged with a word-aligned base.
pub proof fn lemma_daddr4_in(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, j: int)
    requires ctx_ok(c), fpages_ok(c), heap_ok(c, h), place_in(c, h, mk, pl), marked(mk, j), from(h, j),
    ensures daddr(c, pl, j) % 4 == 1, in_from(c, daddr(c, pl, j) as usize),
{
    lemma_daddr_in(c, h, mk, pl, j);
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
pub proof fn lemma_naddr_distinct_in(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, j1: int, j2: int)
    requires
        ctx_ok(c), fpages_ok(c), heap_ok(c, h), mbk_ok(h, mk), place_in(c, h, mk, pl),
        0 <= j1 < h.objs.len(), 0 <= j2 < h.objs.len(), j1 != j2,
        !from(h, j1) || marked(mk, j1), !from(h, j2) || marked(mk, j2),
    ensures naddr(c, h, mk, pl)[j1] != naddr(c, h, mk, pl)[j2],
{
    let a2 = naddr(c, h, mk, pl);
    if from(h, j1) && from(h, j2) {
        lemma_daddr4_in(c, h, mk, pl, j1);
        lemma_daddr4_in(c, h, mk, pl, j2);
        lemma_daddr_in(c, h, mk, pl, j1);
        lemma_daddr_in(c, h, mk, pl, j2);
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
        lemma_daddr4_in(c, h, mk, pl, j1);
        assert(!in_from(c, h.addr[j2]));
    } else if from(h, j2) {
        lemma_daddr4_in(c, h, mk, pl, j2);
        assert(!in_from(c, h.addr[j1]));
    }
}

/// The pages after a collection that keeps every page: each page's new top
/// in `tused` (below its sentinel word, a zero there), each destination
/// below its page's top.
pub open spec fn pl_tops(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                         tused: *mut usize, tup: Map<int, PointsTo<usize>>) -> bool {
    &&& c.nf >= 1
    &&& tused@.addr + c.nf * W <= usize::MAX
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(tup, p, tused, p) && tup[p].is_init() && tup[p].value() <= c.pw - 1
    &&& forall|j: int| #[trigger] marked(mk, j) ==> doff(pl, j) + size(h, j) <= tup[dpg(pl, j)].value()
    &&& forall|p: int| 0 <= p < c.nf ==> (#[trigger] fp[(p, tup[p].value() as int)]).is_init() && fp[(p, tup[p].value() as int)].value() == 0
}

/// THE IN-PLACE STATEMENT FOR ANY PLACEMENT `place_in` TAKES, every page
/// kept: from the mark phase's facts, the placement, the words at the
/// destinations under the new map, the tops and the roots.
#[verifier::spinoff_prover]
pub proof fn lemma_pl_objs(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, rv: Seq<AVal>, rvp: Seq<AVal>,
                           fp: Map<(int, int), PointsTo<usize>>, rp: Map<int, PointsTo<usize>>, rptr: *mut usize,
                           tused: *mut usize, tup: Map<int, PointsTo<usize>>)
    requires
        ctx_ok(c), fpages_ok(c), heap_ok(c, h),
        mbk_ok(h, mk), mpar_ok(h, mk, rvp), black_ok(h, mk),
        forall|j: int| #[trigger] marked(mk, j) ==> mk.black.contains(j),
        place_in(c, h, mk, pl),
        forall|j: int| #[trigger] from(h, j) && reachable(h, rv, j) ==> marked(mk, j),
        slid(c, h, mk, pl, fp),
        pl_tops(c, h, mk, pl, fp, tused, tup),
        roots_upd(c, h, mk, pl, rp, rptr, rv, rv.len() as int),
        forall|i: int| 0 <= i < rv.len() && #[trigger] rv[i] is Ref && from(h, rv[i]->Ref_0) ==> marked(mk, rv[i]->Ref_0),
    ensures
        ip_collected(c, h, ip_st(c, h, mk, pl, fp, rp, tup, c.nf as int), rptr, rv, rvp, tused, c.nf as int),
{
    let tn = c.nf as int;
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
            lemma_daddr4_in(c, h, mk, pl, j);
            lemma_daddr_in(c, h, mk, pl, j);
            assert(a2[j] == daddr(c, pl, j) as usize);
        } else {
            assert(a2[j] == h.addr[j]);
        }
    }
    assert forall|j1: int, j2: int| 0 <= j1 < n && 0 <= j2 < n && live(h, st, j1) && live(h, st, j2) && j1 != j2
        implies #[trigger] st.addr2[j1] != #[trigger] st.addr2[j2] by {
        lemma_naddr_distinct_in(c, h, mk, pl, j1, j2);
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
        assert(from(h, j));
        lemma_daddr_in(c, h, mk, pl, j);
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

} // verus!
