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

//! The interface between the in-place collector's placement phase
//! (`places.rs`, on its own branch) and the phases after it (update,
//! slide, the statement): what holds once every marked object has its
//! destination.
//!
//! - The placement `pl`: a ghost map from each marked object to its
//!   destination (page index, word offset) in the heap's own pages, with
//!   four properties (`place_ok`): inside one page below its sentinel;
//!   destinations of distinct objects do not overlap; never later than the
//!   object itself in page order (page index, then offset); order
//!   preserving (an object before another in page order has its
//!   destination before the other's).
//! - The bitmap after placement (`fbits_ok`): every word of every marked
//!   object has its bit, no other word has one.
//! - The line words (`lines_ok`): one word per 32-word line of each page
//!   (the VM's "cumulative mark bits"), such that a marked object's
//!   destination address is its line's word plus `W` times the set bits of
//!   its line below it (`pop::pop_below`).
//!
//! - The density (`dense`, opaque): each destination is a page start or
//!   the end of another destination on its page.
//!
//! `dest_of` computes a destination from the tables; everything after the
//! placement uses only these predicates. The placement phase is to prove
//! them (`placed`), replacing the hypotheses.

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
use crate::pop::*;

verus! {

// ---------------------------------------------------------------------------
// The line words.

/// The line words' description: a table of `nf` words, the address of each
/// from-space page's line words (`pw / 32` words), and a pointer with their
/// provenance.
pub struct LCtx {
    pub ltab: *mut usize,
    pub lbase: *mut usize,
    pub lss: Ghost<Seq<usize>>,
}

pub open spec fn lctx_ok(c: Ctx, l: LCtx) -> bool {
    &&& l.lss@.len() == c.nf
    &&& l.ltab@.addr + c.nf * W <= usize::MAX
    &&& forall|i: int| 0 <= i < c.nf ==> #[trigger] l.lss@[i] + W * mwords(c) <= usize::MAX
}

pub open spec fn ltab_ok(c: Ctx, l: LCtx, ltp: Map<int, PointsTo<usize>>) -> bool {
    forall|i: int| 0 <= i < c.nf ==> #[trigger] wperm_ok(ltp, i, l.ltab, i) && ltp[i].is_init() && ltp[i].value() == l.lss@[i]
}

/// The pointer to line word `w` of page `i`.
pub open spec fn lptr(l: LCtx, i: int, w: int) -> *mut usize {
    ptr_mut_from_data::<usize>(PtrData::<usize> { addr: (l.lss@[i] + W * w) as usize, provenance: l.lbase@.provenance, metadata: () })
}

pub open spec fn lshape(c: Ctx, l: LCtx, lw: Map<(int, int), PointsTo<usize>>) -> bool {
    forall|i: int, w: int| 0 <= i < c.nf && 0 <= w < mwords(c) ==>
        #[trigger] lw.contains_key((i, w)) && lw[(i, w)].ptr() == lptr(l, i, w) && lw[(i, w)].is_init()
}

/// Reads entry `i` of the line table.
#[inline(always)]
pub fn ltab_at(c: &Ctx, l: &LCtx, i: usize, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>) -> (s: usize)
    requires ctx_ok(*c), lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), i < c.nf,
    ensures s == l.lss@[i as int],
{
    proof {
        lemma_w();
        assert(wperm_ok(*ltp, i as int, l.ltab, i as int));
        assert(i * W <= c.nf * W) by (nonlinear_arith) requires i <= c.nf, W > 0;
    }
    rd(l.ltab, i, Ghost(i as int), Tracked(ltp))
}

// ---------------------------------------------------------------------------
// The placement.

/// Page order: (page index, offset), lexicographic.
pub open spec fn lt2(a: (int, int), b: (int, int)) -> bool { a.0 < b.0 || (a.0 == b.0 && a.1 < b.1) }

pub open spec fn le2(a: (int, int), b: (int, int)) -> bool { a.0 < b.0 || (a.0 == b.0 && a.1 <= b.1) }

pub open spec fn dpg(pl: Map<int, (int, int)>, j: int) -> int { pl[j].0 }

pub open spec fn doff(pl: Map<int, (int, int)>, j: int) -> int { pl[j].1 }

/// The destination address (tagged) of a placed object.
pub open spec fn daddr(c: Ctx, pl: Map<int, (int, int)>, j: int) -> int { fs(c, dpg(pl, j)) + doff(pl, j) * W + 1 }

/// The four properties of a placement.
pub open spec fn place_ok(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>) -> bool {
    // Inside one of the heap's pages, below the sentinel word.
    &&& forall|j: int| #[trigger] marked(mk, j) ==> pl.contains_key(j)
            && 0 <= dpg(pl, j) < c.nf && 0 <= doff(pl, j) && doff(pl, j) + size(h, j) <= c.pw - 1
    // Never later than the object.
    &&& forall|j: int| #[trigger] marked(mk, j) ==> le2(pl[j], h.loc[j])
    // Disjoint.
    &&& forall|j1: int, j2: int| marked(mk, j1) && marked(mk, j2) && j1 != j2 && #[trigger] dpg(pl, j1) == #[trigger] dpg(pl, j2) ==>
            doff(pl, j1) + size(h, j1) <= doff(pl, j2) || doff(pl, j2) + size(h, j2) <= doff(pl, j1)
    // Order preserving.
    &&& forall|j1: int, j2: int| marked(mk, j1) && marked(mk, j2) && #[trigger] lt2(h.loc[j1], h.loc[j2]) ==> #[trigger] lt2(pl[j1], pl[j2])
}

/// THE DENSITY OF A PLACEMENT: each destination is the start of its page
/// or the end of another destination on its page (the placement leaves no
/// gap: `tiling::lemma_pmap_dense`, ensured by `places::places`). Opaque:
/// only the tiling of the kept pages (`tiling.rs`) needs it.
#[verifier::opaque]
pub open spec fn dense(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>) -> bool {
    forall|j: int| #[trigger] marked(mk, j) ==> doff(pl, j) == 0
        || exists|j2: int| #[trigger] marked(mk, j2) && dpg(pl, j2) == dpg(pl, j) && doff(pl, j2) + size(h, j2) == doff(pl, j)
}

/// The bitmap after placement: the words of the marked objects.
pub open spec fn fbits_ok(c: Ctx, m: MCtx, h: H, mk: Mk) -> bool {
    &&& mshape(c, m, mk.mb)
    &&& forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) ==> #[trigger] mbit(mk.mb, fpg(h, j), foff(h, j) + t)
    &&& forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw && #[trigger] mbit(mk.mb, i, k) ==>
            exists|j: int| #[trigger] marked(mk, j) && fpg(h, j) == i && foff(h, j) <= k < foff(h, j) + size(h, j)
}

/// The line words give the destinations.
pub open spec fn lines_ok(c: Ctx, l: LCtx, h: H, mk: Mk, lw: Map<(int, int), PointsTo<usize>>, pl: Map<int, (int, int)>) -> bool {
    &&& lshape(c, l, lw)
    &&& forall|j: int| #[trigger] marked(mk, j) ==>
            lw[(fpg(h, j), foff(h, j) / 32)].value() + W * pop_below(mk.mb[(fpg(h, j), foff(h, j) / 32)].value(), foff(h, j) % 32)
            == fs(c, dpg(pl, j)) + doff(pl, j) * W
}

/// What the placement phase establishes (with the mark phase's results).
pub open spec fn placed(c: Ctx, m: MCtx, l: LCtx, h: H, mk: Mk, lw: Map<(int, int), PointsTo<usize>>, pl: Map<int, (int, int)>,
                        rv: Seq<AVal>) -> bool {
    &&& mbk_ok(h, mk)
    &&& mpar_ok(h, mk, rv)
    &&& black_ok(h, mk)
    &&& forall|j: int| #[trigger] marked(mk, j) ==> mk.black.contains(j)
    &&& fbits_ok(c, m, h, mk)
    &&& place_ok(c, h, mk, pl)
    &&& lines_ok(c, l, h, mk, lw, pl)
}

/// A destination address is tagged and inside its page.
pub proof fn lemma_daddr(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, j: int)
    requires ctx_ok(c), fpages_ok(c), heap_ok(c, h), place_ok(c, h, mk, pl), marked(mk, j), from(h, j),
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

/// The destination of marked object `j` (at word `off` of page `pi`), as a
/// tagged address.
pub fn dest_of(c: &Ctx, m: &MCtx, l: &LCtx, pi: usize, off: usize, Ghost(h): Ghost<H>, Ghost(j): Ghost<int>,
               Ghost(mk): Ghost<Mk>, Ghost(pl): Ghost<Map<int, (int, int)>>,
               Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
               Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>) -> (r: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
        fbits_ok(*c, *m, h, mk), *mb == mk.mb, place_ok(*c, h, mk, pl), lines_ok(*c, *l, h, mk, *lw, pl),
        marked(mk, j), from(h, j), pi == fpg(h, j), off == foff(h, j),
    ensures r == daddr(*c, pl, j),
{
    proof {
        lemma_from_obj(*c, h, j);
        lemma_daddr(*c, h, mk, pl, j);
        vstd::arithmetic::div_mod::lemma_div_is_ordered(off as int, c.pw as int - 1, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int - 1, 32);
        lemma_w();
    }
    let wi = off / 32;
    let b = (off % 32) as u32;
    let ms = mtab_at(c, m, pi, Tracked(mtp));
    let ls = ltab_at(c, l, pi, Tracked(ltp));
    proof {
        assert(wi < mwords(*c));
        assert(mb.contains_key((pi as int, wi as int)));
        assert(lw.contains_key((pi as int, wi as int)));
        assert(l.lss@[pi as int] + W * mwords(*c) <= usize::MAX);
    }
    let mp = mword_ptr(c, m, ms, wi, Ghost(pi as int));
    let x: u32 = *ptr_ref(mp, Tracked(mb.tracked_borrow((pi as int, wi as int))));
    let lp = l.lbase.with_addr(ls + W * wi);
    proof { assert(lp == lptr(*l, pi as int, wi as int)); }
    let base: usize = *ptr_ref(lp, Tracked(lw.tracked_borrow((pi as int, wi as int))));
    let n = popcount_below(x, b);
    proof {
        lemma_pop_bounds(x, b as int);
        assert(base + W * pop_below(x, b as int) == fs(*c, dpg(pl, j)) + doff(pl, j) * W);
        assert(n * W == W * pop_below(x, b as int)) by (nonlinear_arith) requires n == pop_below(x, b as int);
    }
    base + (n as usize) * W + 1
}

} // verus!
