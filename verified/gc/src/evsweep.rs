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

//! The evacuating collection's sweep and selection (EVACUATE.md 8.2,
//! stage E2):
//!
//! - `sweep_lv`: the sweep of every page (`sweep::sweep_page`, as
//!   `sweep::sweep_pages` does), each page's live words stored in its first
//!   line word (`evshared::kword`; no new memory) for the selection.
//! - `ev_hist`: the occupancy histogram (64 buckets of `lv / (pw - 1)`,
//!   weighted by the live words) of the pages with a non-zero top, and the
//!   number of target candidates (top 0: `cnt0`).
//! - `ev_thresh`: the threshold bucket and the budget left in it.
//! The selection needs no proof beyond its bounds: `evcopy::evacuate`
//! checks what it relies on (`evshared::sel_ok`) page by page.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::copy::*;
use crate::mark::*;
use crate::dest::*;
use crate::places::*;
use crate::sweep::*;
use crate::swlive::*;
use crate::evshared::*;

verus! {

/// The page size admits line words: at least one per page.
pub proof fn lemma_mwords(c: Ctx)
    requires ctx_ok(c), c.pw % 32 == 0,
    ensures mwords(c) >= 1,
{
    assert(c.pw as int / 32 >= 1) by (nonlinear_arith) requires c.pw >= 2, c.pw % 32 == 0;
}

/// Reads the first line word of page `pi`.
pub fn kw_rd(c: &Ctx, l: &LCtx, pi: usize, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
             Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>) -> (v: usize)
    requires ctx_ok(*c), c.pw % 32 == 0, lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *lw), pi < c.nf,
    ensures v == kword(*lw, pi as int),
{
    let ls = ltab_at(c, l, pi, Tracked(ltp));
    let lp = l.lbase.with_addr(ls);
    proof {
        lemma_mwords(*c);
        assert(lp == lptr(*l, pi as int, 0));
        assert(lw.contains_key((pi as int, 0)));
    }
    *ptr_ref(lp, Tracked(lw.tracked_borrow((pi as int, 0))))
}

/// Writes the first line word of page `pi`.
pub fn kw_wr(c: &Ctx, l: &LCtx, pi: usize, v: usize, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
             Tracked(lw): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires ctx_ok(*c), c.pw % 32 == 0, lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *old(lw)), pi < c.nf,
    ensures
        lshape(*c, *l, *final(lw)), kword(*final(lw), pi as int) == v,
        forall|key: (int, int)| key != (pi as int, 0) ==> #[trigger] final(lw)[key] == old(lw)[key],
{
    let ls = ltab_at(c, l, pi, Tracked(ltp));
    let lp = l.lbase.with_addr(ls);
    proof {
        lemma_mwords(*c);
        assert(lp == lptr(*l, pi as int, 0));
        assert(lw.contains_key((pi as int, 0)));
    }
    let ghost lw0 = *lw;
    ptr_mut_write(lp, Tracked(lw.tracked_borrow_mut((pi as int, 0))), v);
    proof {
        assert forall|i: int, w: int| 0 <= i < c.nf && 0 <= w < mwords(*c) implies
            #[trigger] lw.contains_key((i, w)) && lw[(i, w)].ptr() == lptr(*l, i, w) && lw[(i, w)].is_init() by {
            assert(lw0.contains_key((i, w)));
        }
    }
}

/// THE SWEEP WITH THE LIVE WORDS PER PAGE: `sweep::sweep_pages`, and each
/// page's live words (at most its new top) in its first line word.
pub fn sweep_lv(c: &Ctx, m: &MCtx, tused: *mut usize, l: &LCtx, Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
                Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>,
                Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                Tracked(lwp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>) -> (lw: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *old(lwp)),
        from_ok(*c, h, *old(fp)),
        tused@.addr + c.nf * W <= usize::MAX,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*old(tup), p, tused, p),
    ensures
        swept_all(*c, h, mk, *old(fp), *final(fp), tused, *final(tup)),
        lw == tlive(h, mk, c.pw as int, c.nf as int), lw <= stops(*final(tup), c.nf as int),
        stops(*final(tup), c.nf as int) <= c.nf * (c.pw - 1),
        lshape(*c, *l, *final(lwp)),
        forall|p: int| 0 <= p < c.nf ==> #[trigger] kword(*final(lwp), p) == lsum(h, mk, p, 0, c.pw as int)
            && lsum(h, mk, p, 0, c.pw as int) <= final(tup)[p].value(),
{
    let ghost fp0 = *fp;
    let mut i: usize = 0;
    let mut lw: usize = 0;
    while i < c.nf
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
            lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *lwp),
            from_ok(*c, h, fp0), i <= c.nf,
            tused@.addr + c.nf * W <= usize::MAX,
            lw == tlive(h, mk, c.pw as int, i as int), lw <= stops(*tup, i as int),
            stops(*tup, i as int) <= i * (c.pw - 1),
            fshape(*c, *fp),
            forall|key: (int, int)| !(0 <= key.0 < i) ==> #[trigger] fp[key] == fp0[key],
            forall|p: int, q: int| 0 <= p < c.nf && #[trigger] mcov(h, mk, p, q) ==> fp[(p, q)] == fp0[(p, q)],
            forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*tup, p, tused, p),
            forall|p: int| 0 <= p < i ==> #[trigger] tup[p].is_init() && swept(*c, h, mk, *fp, p, tup[p].value() as int),
            forall|p: int| 0 <= p < i ==> #[trigger] kword(*lwp, p) == lsum(h, mk, p, 0, c.pw as int)
                && lsum(h, mk, p, 0, c.pw as int) <= tup[p].value(),
        decreases c.nf - i,
    {
        let ghost p = i as int;
        proof {
            assert forall|j: int, k: int| #[trigger] pobj(h, mk, p, j) && 0 <= k < size(h, j) implies
                (#[trigger] fp[fkey(h, j, k)]).is_init() && fp[fkey(h, j, k)].value() == wval(obj(h, j), h.addr, k) by {
                assert(fp0[fkey(h, j, k)].is_init());
                assert(fp[fkey(h, j, k)] == fp0[fkey(h, j, k)]);
            }
        }
        let ghost fp1 = *fp;
        let (e, lv) = sweep_page(c, m, i, Ghost(h), Ghost(mk), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(fp));
        proof {
            lemma_w();
            assert(wperm_ok(*tup, p, tused, p));
            assert(i * W <= c.nf * W) by (nonlinear_arith) requires i <= c.nf, W > 0;
            lemma_pages_words(*c, p);
            assert((p + 1) * (c.pw - 1) == p * (c.pw - 1) + (c.pw - 1)) by (nonlinear_arith);
            assert((p + 1) * (c.pw - 1) <= (p + 1) * (c.pw as int)) by (nonlinear_arith) requires p >= 0;
        }
        let ghost tup1 = *tup;
        let ghost lwp1 = *lwp;
        let ghost lw0 = lw as int;
        lw = lw + lv;
        wr(tused, i, e, Ghost(p), Tracked(tup));
        kw_wr(c, l, i, lv, Tracked(ltp), Tracked(lwp));
        proof {
            lemma_stops_frame(tup1, *tup, p);
            assert(stops(*tup, p + 1) == stops(*tup, p) + tup[p].value() as int);
            assert(tlive(h, mk, c.pw as int, p + 1) == tlive(h, mk, c.pw as int, p) + lsum(h, mk, p, 0, c.pw as int));
            assert((p + 1) * (c.pw - 1) == p * (c.pw - 1) + (c.pw - 1)) by (nonlinear_arith);
            assert forall|key: (int, int)| !(0 <= key.0 < i + 1) implies #[trigger] fp[key] == fp0[key] by {
                assert(fp[key] == fp1[key]);
            }
            assert forall|p2: int, q: int| 0 <= p2 < c.nf && #[trigger] mcov(h, mk, p2, q) implies fp[(p2, q)] == fp0[(p2, q)] by {
                if p2 == p { assert(fp[(p2, q)] == fp1[(p2, q)]); } else { assert(fp[(p2, q)] == fp1[(p2, q)]); }
            }
            assert forall|p2: int| 0 <= p2 < c.nf implies #[trigger] wperm_ok(*tup, p2, tused, p2) by {
                assert(wperm_ok(tup1, p2, tused, p2));
            }
            assert forall|p2: int| 0 <= p2 < i + 1 implies #[trigger] tup[p2].is_init() && swept(*c, h, mk, *fp, p2, tup[p2].value() as int) by {
                if p2 < p {
                    assert(tup[p2] == tup1[p2]);
                    assert(swept(*c, h, mk, fp1, p2, tup1[p2].value() as int));
                    assert forall|q: int| #[trigger] fp[(p2, q)] == fp1[(p2, q)] by {}
                    lemma_swept_frame(*c, h, mk, fp1, *fp, p2, tup1[p2].value() as int);
                }
            }
            assert forall|p2: int| 0 <= p2 < i + 1 implies #[trigger] kword(*lwp, p2) == lsum(h, mk, p2, 0, c.pw as int)
                && lsum(h, mk, p2, 0, c.pw as int) <= tup[p2].value() by {
                if p2 < p {
                    assert(lwp[(p2, 0)] == lwp1[(p2, 0)]);
                    assert(tup[p2] == tup1[p2]);
                    assert(kword(lwp1, p2) == lsum(h, mk, p2, 0, c.pw as int));
                    assert(lsum(h, mk, p2, 0, c.pw as int) <= tup1[p2].value());
                } else {
                    assert(kword(*lwp, p2) == lv);
                    assert(tup[p2].value() == e);
                }
            }
        }
        i = i + 1;
    }
    lw
}

/// The permissions of the `tused` table, its words initialized.
pub open spec fn tperm(c: Ctx, tused: *mut usize, tup: Map<int, PointsTo<usize>>) -> bool {
    &&& tused@.addr + c.nf * W <= usize::MAX
    &&& forall|p: int| #![trigger wperm_ok(tup, p, tused, p)] #![trigger tup[p]]
            0 <= p < c.nf ==> wperm_ok(tup, p, tused, p) && tup[p].is_init()
}

/// The pages `a .. n` with top 0 in `tup` (the target candidates).
pub open spec fn cnt0(tup: Map<int, PointsTo<usize>>, a: int, n: int) -> int
    decreases n - a,
{
    if a >= n { 0 } else { (if tup[a].value() == 0 { 1int } else { 0int }) + cnt0(tup, a + 1, n) }
}

/// The count reads only the pages `a .. n`, and is at most their number.
pub proof fn lemma_cnt0_frame(t1: Map<int, PointsTo<usize>>, t2: Map<int, PointsTo<usize>>, a: int, n: int)
    requires forall|p: int| a <= p < n ==> #[trigger] t1[p].value() == t2[p].value(),
    ensures cnt0(t1, a, n) == cnt0(t2, a, n), 0 <= cnt0(t1, a, n), a <= n ==> cnt0(t1, a, n) <= n - a,
    decreases n - a,
{
    if a < n {
        lemma_cnt0_frame(t1, t2, a + 1, n);
    }
}

/// The occupancy histogram and the target candidates: for every page with
/// a non-zero top, its live words `lv` (its first line word) added to
/// bucket `lv * 64 / (pw - 1)`; the number of pages with top 0.
pub fn ev_hist(c: &Ctx, tused: *mut usize, l: &LCtx, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
               Tracked(lwp): Tracked<&Map<(int, int), PointsTo<usize>>>,
               Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>) -> (r: ([usize; 65], usize))
    requires
        ctx_ok(*c), fpages_ok(*c), c.pw % 32 == 0, c.nf >= 1, lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *lwp),
        tperm(*c, tused, *tup),
        forall|p: int| 0 <= p < c.nf ==> #[trigger] kword(*lwp, p) <= c.pw - 1,
    ensures
        r.1 == cnt0(*tup, 0, c.nf as int), r.1 <= c.nf,
{
    let cap = c.pw - 1;
    let mut hist = [0usize; 65];
    let mut nt: usize = 0;
    let mut p: usize = 0;
    proof { lemma_pages_words(*c, c.nf - 1); lemma_cnt0_frame(*tup, *tup, 0, c.nf as int); }
    while p < c.nf
        invariant
            ctx_ok(*c), fpages_ok(*c), c.pw % 32 == 0, c.nf >= 1, lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *lwp),
            tperm(*c, tused, *tup),
            forall|q: int| 0 <= q < c.nf ==> #[trigger] kword(*lwp, q) <= c.pw - 1,
            cap == c.pw - 1, p <= c.nf, c.nf * c.pw < usize::MAX,
            nt <= p, nt + cnt0(*tup, p as int, c.nf as int) == cnt0(*tup, 0, c.nf as int),
            forall|b: int| 0 <= b < 65 ==> #[trigger] hist@[b] <= p * cap,
        decreases c.nf - p,
    {
        proof {
            lemma_w();
            assert(wperm_ok(*tup, p as int, tused, p as int));
            assert(p * W <= c.nf * W) by (nonlinear_arith) requires p <= c.nf, W > 0;
            assert((p + 1) * cap <= c.nf * c.pw) by (nonlinear_arith) requires p + 1 <= c.nf, cap < c.pw;
            assert((p + 1) * cap == p * cap + cap) by (nonlinear_arith);
            assert(p * cap <= (p + 1) * cap) by (nonlinear_arith);
        }
        let t = rd(tused, p, Ghost(p as int), Tracked(tup));
        if t == 0 {
            nt = nt + 1;
        } else {
            let lv = kw_rd(c, l, p, Tracked(ltp), Tracked(lwp));
            proof {
                assert(lv * 64 <= cap * 64) by (nonlinear_arith) requires lv <= cap;
                assert(lv * 64 / (cap as int) <= 64) by (nonlinear_arith) requires lv * 64 <= cap * 64, cap > 0;
            }
            // Both tests always hold (proved); they let the compiler drop the
            // division and bounds checks (no panic path: check.sh nopanic).
            if cap != 0 {
                let b = lv * 64 / cap;
                if b < 65 {
                    hist[b] = hist[b] + lv;
                }
            }
        }
        p = p + 1;
    }
    (hist, nt)
}

/// The threshold bucket `bstar` and the words `rest` the budget leaves for
/// the pages of that bucket: the buckets below `bstar` fit the budget and
/// the targets' room (`nt` candidates of `pw - 1` words), up to the
/// maximum occupancy (`maxocc` %).
pub fn ev_thresh(c: &Ctx, hist: &[usize; 65], nt: usize, budget: usize, maxocc: usize) -> (r: (usize, usize))
    requires ctx_ok(*c), fpages_ok(*c), c.nf >= 1, nt <= c.nf,
{
    let cap = c.pw - 1;
    proof {
        lemma_pages_words(*c, c.nf - 1);
        assert(nt * cap <= c.nf * c.pw) by (nonlinear_arith) requires nt <= c.nf, cap < c.pw;
    }
    let room = nt * cap;
    let lim = if budget < room { budget } else { room };
    let maxb = if maxocc >= 100 { 64 } else { maxocc * 64 / 100 };
    let mut acc: usize = 0;
    let mut b: usize = 0;
    loop
        invariant acc <= lim, b <= 65,
        decreases 65 - b,
    {
        if b > maxb || b > 64 {
            return (b, 0);
        }
        if hist[b] > lim - acc {
            return (b, lim - acc);
        }
        acc = acc + hist[b];
        b = b + 1;
    }
}

} // verus!
