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

//! The evacuating collection's copy pass (EVACUATE.md 8.2, stage E2).
//!
//! After the sweep (`evsweep::sweep_lv`: every page swept, its live words in
//! its first line word), `evacuate` takes the pages with live words (so a
//! non-zero top) in table order, chooses those of the lowest occupancy buckets within the
//! budget (`evsweep::ev_hist`, `evsweep::ev_thresh`), and copies each
//! chosen page's marked objects (start bits, `mark::next_marked`) word by
//! word to the bump pointer `(tp, tc)` over the target pages (the pages
//! with top 0), next fit per object; after each copy the object's first
//! word gets the copy's tagged address (its forwarding word). A target page
//! left gets its top in `tused`, the zero sentinel there and `TG_MARK` in
//! its first line word; an evacuated page top 0 and `EV_MARK`.
//!
//! No undo (design point 1): before page `p` with `lv` live words is
//! evacuated, `2 * lv / (cap + 1) + 2` target candidates must remain from
//! the current target page on (`cap = pw - 1`). Next fit per object needs
//! no more: with `a` target switches during the page and `w` words placed,
//! `(a - 1) * (cap + 1) + tc <= 2 * w` (`lemma_need`).
//!
//! The ghost state: the placement `pl` (the identity but for the copied
//! objects `ds`), the evacuated pages `ev`, the used target pages `tg`;
//! the copy invariant `cinv`. The result is `evshared::ev_copied`.
//!
//! The word count (stage E5), beside `cinv`: the sum of the tops plus the
//! current target's top is `esum`, the sweep's sum of the tops with each
//! evacuated page's live words instead of its top; so at the end the live
//! words are at most the sum of the new tops (`lemma_ev_count`). Every
//! evacuated page has live words, so no word moved means nothing changed.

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
use crate::tiling::*;
use crate::slide::*;
use crate::sweep::*;
use crate::swlive::*;
use crate::evplace::*;
use crate::evword::*;
use crate::evshared::*;
use crate::evsweep::*;

verus! {

// ---------------------------------------------------------------------------
// Small facts.

/// A page whose sweep top is 0 holds no marked object.
pub proof fn lemma_top0_mfree(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, p: int)
    requires heap_ok(c, h), swept(c, h, mk, fp, p, 0),
    ensures mfree(h, mk, p),
{
    assert forall|j: int| !#[trigger] pobj(h, mk, p, j) by {
        if pobj(h, mk, p, j) {
            lemma_from_obj(c, h, j);
        }
    }
}

/// A swept page stays swept when none of its words changes.
pub proof fn lemma_swept_frame0(c: Ctx, h: H, mk: Mk, fp1: Map<(int, int), PointsTo<usize>>, fp2: Map<(int, int), PointsTo<usize>>,
                                p: int, e: int)
    requires swept(c, h, mk, fp1, p, e), forall|q: int| 0 <= q ==> #[trigger] fp2[(p, q)] == fp1[(p, q)],
    ensures swept(c, h, mk, fp2, p, e),
{
    assert(fp2[(p, e)] == fp1[(p, e)]);
    assert forall|q: int| 0 <= q < e implies #[trigger] swq(h, mk, fp2, p, q) by {
        assert(swq(h, mk, fp1, p, q));
        assert(fp2[(p, q)] == fp1[(p, q)]);
    }
}

/// The live words of a page up to `n` are not negative.
pub proof fn lemma_lsum_nonneg(c: Ctx, h: H, mk: Mk, p: int, b: int, n: int)
    requires heap_ok(c, h),
    ensures lsum(h, mk, p, b, n) >= 0,
    decreases n,
{
    if n > 0 {
        lemma_lsum_nonneg(c, h, mk, p, b, n - 1);
        if mstart(h, mk, p, b + n - 1) {
            let j = oat(h, mk, p, b + n - 1);
            lemma_from_obj(c, h, j);
        }
    }
}

/// The live words of a page up to `a` are at most those up to `b >= a`.
pub proof fn lemma_lsum_mono(c: Ctx, h: H, mk: Mk, p: int, a: int, b: int)
    requires heap_ok(c, h), 0 <= a <= b,
    ensures lsum(h, mk, p, 0, a) <= lsum(h, mk, p, 0, b),
{
    lemma_lsum_split(h, mk, p, 0, a, b - a);
    lemma_lsum_nonneg(c, h, mk, p, a, b - a);
}

/// Pages without top 0 do not count as candidates.
pub proof fn lemma_cnt0_skip(t: Map<int, PointsTo<usize>>, a: int, b: int, n: int)
    requires a <= b <= n, forall|q: int| a <= q < b ==> #[trigger] t[q].value() != 0,
    ensures cnt0(t, a, n) == cnt0(t, b, n),
    decreases b - a,
{
    if a < b {
        lemma_cnt0_skip(t, a + 1, b, n);
    }
}

/// THE PRE-CHECK SUFFICES: at a target switch during a page (`a` switches
/// so far, `w` words placed, the object of `sz` words does not fit the `tc`
/// words of the current target), `a` is at most `2 * lv / (cap + 1)`.
pub proof fn lemma_need(a: int, tc: int, w: int, sz: int, cap: int, lv: int)
    requires
        a >= 0, w >= 0, sz >= 1, cap >= 1, tc >= 0,
        a >= 1 ==> (a - 1) * (cap + 1) + tc <= 2 * w,
        tc + sz >= cap + 1, w + sz <= lv,
    ensures
        a <= 2 * lv / (cap + 1),
        a * (cap + 1) + sz <= 2 * (w + sz),
{
    if a >= 1 {
        assert(a * (cap + 1) == (a - 1) * (cap + 1) + (cap + 1)) by (nonlinear_arith);
    }
    assert(a * (cap + 1) <= 2 * lv);
    assert(a <= 2 * lv / (cap + 1)) by (nonlinear_arith) requires a * (cap + 1) <= 2 * lv, cap + 1 > 0, a >= 0;
}

/// The counters' invariant after an object placed without a switch.
pub proof fn lemma_pair_put(a: int, tc: int, w: int, sz: int, cap: int)
    requires a >= 1 ==> (a - 1) * (cap + 1) + tc <= 2 * w, sz >= 0,
    ensures a >= 1 ==> (a - 1) * (cap + 1) + (tc + sz) <= 2 * (w + sz),
{
}

/// The counters' invariant: `a` target switches during the page, `w`
/// words placed, `tc` the current target's top.
#[verifier::opaque]
pub open spec fn pair_ok(a: int, tc: int, w: int, pw: int) -> bool {
    a >= 1 ==> (a - 1) * pw + tc <= 2 * w
}

/// The pre-check: `t` candidates suffice for `lv` live words.
#[verifier::opaque]
pub open spec fn need_ok(lv: int, pw: int, t: int) -> bool {
    2 * lv / pw + 2 <= t
}

/// The counters at the start of a page.
pub proof fn lemma_pair_start(tc: int, pw: int)
    ensures pair_ok(0, tc, 0, pw),
{
    reveal(pair_ok);
}

/// The counters after an object put without a switch.
pub proof fn lemma_pair_step(a: int, tc: int, w: int, sz: int, pw: int)
    requires pair_ok(a, tc, w, pw), sz >= 0,
    ensures pair_ok(a, tc + sz, w + sz, pw),
{
    reveal(pair_ok);
    lemma_pair_put(a, tc, w, sz, pw - 1);
}

/// The counters at a switch: a candidate is left after the current one,
/// and after the object put on the new target the invariant holds.
pub proof fn lemma_pair_switch(a: int, tc: int, w: int, sz: int, pw: int, lv: int, t: int)
    requires
        pair_ok(a, tc, w, pw), need_ok(lv, pw, t), a >= 0, w >= 0, sz >= 1, pw >= 2, tc >= 0,
        tc + sz >= pw, w + sz <= lv,
    ensures
        a + 2 <= t, pair_ok(a + 1, sz, w + sz, pw),
{
    reveal(pair_ok);
    reveal(need_ok);
    lemma_need(a, tc, w, sz, pw - 1, lv);
}

// ---------------------------------------------------------------------------
// Word moves.

/// Writes word `q` of page `pi`.
pub fn wr_pg(c: &Ctx, page: *mut usize, pi: usize, q: usize, v: usize, Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires ctx_ok(*c), fpages_ok(*c), fshape(*c, *old(fp)), pi < c.nf, page == fptr(*c, pi as int), q < c.pw,
    ensures
        fshape(*c, *final(fp)),
        final(fp)[(pi as int, q as int)].is_init(), final(fp)[(pi as int, q as int)].value() == v,
        forall|key: (int, int)| key != (pi as int, q as int) ==> #[trigger] final(fp)[key] == old(fp)[key],
{
    proof {
        lemma_fs_room(*c, pi as int);
        lemma_w();
        assert(wperm_ok(*fp, (pi as int, q as int), fptr(*c, pi as int), q as int));
        assert(q * W <= c.pw * W) by (nonlinear_arith) requires q <= c.pw, W > 0;
    }
    let ghost fp1 = *fp;
    wr(page, q, v, Ghost((pi as int, q as int)), Tracked(fp));
    proof {
        assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw implies #[trigger] wperm_ok(*fp, (i, k), fptr(*c, i), k) by {
            assert(wperm_ok(fp1, (i, k), fptr(*c, i), k));
        }
    }
}

/// Reads word `q` of page `pi`.
pub fn rd_pg(c: &Ctx, page: *mut usize, pi: usize, q: usize, Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>) -> (v: usize)
    requires ctx_ok(*c), fpages_ok(*c), fshape(*c, *fp), pi < c.nf, page == fptr(*c, pi as int), q < c.pw,
             fp[(pi as int, q as int)].is_init(),
    ensures v == fp[(pi as int, q as int)].value(),
{
    proof {
        lemma_fs_room(*c, pi as int);
        lemma_w();
        assert(wperm_ok(*fp, (pi as int, q as int), fptr(*c, pi as int), q as int));
        assert(q * W <= c.pw * W) by (nonlinear_arith) requires q <= c.pw, W > 0;
    }
    rd(page, q, Ghost((pi as int, q as int)), Tracked(fp))
}

/// Copies the words `a .. a + n` of page `si` to `b .. b + n` of page `di`.
pub fn copy_run(c: &Ctx, src: *mut usize, si: usize, a: usize, dst: *mut usize, di: usize, b: usize, n: usize,
                Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), fshape(*c, *old(fp)), si < c.nf, di < c.nf, si != di,
        src == fptr(*c, si as int), dst == fptr(*c, di as int), a + n <= c.pw, b + n <= c.pw,
        forall|q: int| a <= q < a + n ==> #[trigger] old(fp)[(si as int, q)].is_init(),
    ensures
        fshape(*c, *final(fp)),
        forall|q: int| b <= q < b + n ==> (#[trigger] final(fp)[(di as int, q)]).is_init()
            && final(fp)[(di as int, q)].value() == old(fp)[(si as int, q - b + a)].value(),
        forall|key: (int, int)| !(key.0 == di && b <= key.1 < b + n) ==> #[trigger] final(fp)[key] == old(fp)[key],
{
    let ghost fp0 = *fp;
    let mut i: usize = 0;
    while i < n
        invariant
            ctx_ok(*c), fpages_ok(*c), fshape(*c, *fp), si < c.nf, di < c.nf, si != di,
            src == fptr(*c, si as int), dst == fptr(*c, di as int), a + n <= c.pw, b + n <= c.pw, i <= n,
            forall|q: int| a <= q < a + n ==> #[trigger] fp0[(si as int, q)].is_init(),
            forall|q: int| b <= q < b + i ==> (#[trigger] fp[(di as int, q)]).is_init()
                && fp[(di as int, q)].value() == fp0[(si as int, q - b + a)].value(),
            forall|key: (int, int)| !(key.0 == di && b <= key.1 < b + i) ==> #[trigger] fp[key] == fp0[key],
        decreases n - i,
    {
        proof { assert(fp[(si as int, a + i)] == fp0[(si as int, a + i)]); }
        let v = rd_pg(c, src, si, a + i, Tracked(&*fp));
        let ghost fp1 = *fp;
        wr_pg(c, dst, di, b + i, v, Tracked(fp));
        proof {
            assert forall|q: int| b <= q < b + i + 1 implies (#[trigger] fp[(di as int, q)]).is_init()
                && fp[(di as int, q)].value() == fp0[(si as int, q - b + a)].value() by {
                if q < b + i { assert(fp[(di as int, q)] == fp1[(di as int, q)]); }
            }
            assert forall|key: (int, int)| !(key.0 == di && b <= key.1 < b + i + 1) implies #[trigger] fp[key] == fp0[key] by {
                assert(fp[key] == fp1[key]);
            }
        }
        i = i + 1;
    }
}

/// The first page from `q0` on with top 0 in `tused` and not evacuated
/// (`EV_MARK`), or `nf`.
pub fn next_cand(c: &Ctx, tused: *mut usize, l: &LCtx, q0: usize, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                 Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>, Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>) -> (q: usize)
    requires
        ctx_ok(*c), c.pw % 32 == 0, lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *lw), q0 <= c.nf,
        tperm(*c, tused, *tup),
    ensures
        q0 <= q <= c.nf,
        forall|p: int| q0 <= p < q ==> !(#[trigger] tup[p].value() == 0 && kword(*lw, p) != EV_MARK),
        q < c.nf ==> tup[q as int].value() == 0 && kword(*lw, q as int) != EV_MARK,
{
    let mut q = q0;
    while q < c.nf
        invariant
            ctx_ok(*c), c.pw % 32 == 0, lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *lw), q0 <= q <= c.nf,
            tperm(*c, tused, *tup),
            forall|p: int| q0 <= p < q ==> !(#[trigger] tup[p].value() == 0 && kword(*lw, p) != EV_MARK),
        decreases c.nf - q,
    {
        proof {
            lemma_w();
            assert(wperm_ok(*tup, q as int, tused, q as int));
            assert(q * W <= c.nf * W) by (nonlinear_arith) requires q <= c.nf, W > 0;
        }
        let t = rd(tused, q, Ghost(q as int), Tracked(tup));
        if t == 0 {
            let k = kw_rd(c, l, q, Tracked(ltp), Tracked(lw));
            if k != EV_MARK {
                return q;
            }
        }
        q = q + 1;
    }
    q
}

/// The next marked object of a page (as `sweep`'s private lemma): a set
/// bit at `k` is the start of a marked object of the page.
proof fn lemma_bit_at(c: Ctx, m: MCtx, h: H, mk: Mk, pi: int, k: int) -> (j: int)
    requires ctx_ok(c), heap_ok(c, h), bits_ok(c, m, h, mk), 0 <= pi < c.nf, 0 <= k < c.pw, mbit(mk.mb, pi, k),
    ensures pobj(h, mk, pi, j), foff(h, j) == k, 1 <= size(h, j), k + size(h, j) <= c.pw - 1,
{
    let j = choose|j: int| #[trigger] from(h, j) && h.loc[j] == (pi, k);
    assert(from(h, j) && h.loc[j] == (pi, k));
    assert(mbit(mk.mb, fpg(h, j), foff(h, j)));
    lemma_from_obj(c, h, j);
    j
}

// ---------------------------------------------------------------------------
// The copy state.

/// The ghost state of the copy: the evacuated pages done (`ev`: top 0,
/// `EV_MARK`), those and the page being evacuated (`evp`), the copied
/// objects (`ds`), the placement (`pl`), the target pages left (`tg`).
pub struct Cs {
    pub ev: Set<int>,
    pub evp: Set<int>,
    pub ds: ISet<int>,
    pub pl: Map<int, (int, int)>,
    pub tg: Set<int>,
}

/// What the sweep leaves: the words `fp0` (every page swept with its top
/// in `tup0`), each page's live words in its first line word (`lw0`).
pub open spec fn einit(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                       lw0: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& fshape(c, fp0)
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] swept(c, h, mk, fp0, p, tup0[p].value() as int)
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] kword(lw0, p) == lsum(h, mk, p, 0, c.pw as int)
            && lsum(h, mk, p, 0, c.pw as int) <= tup0[p].value()
}

/// The top of a target page: its bump pointer if current, else its top in
/// `tused`.
pub open spec fn ctop(tp: int, tc: int, tup: Map<int, PointsTo<usize>>, p: int) -> int {
    if p == tp { tc } else { tup[p].value() as int }
}

/// The placement during the copy: each copied object of a page in `evp`
/// on a target page left or on the current one below its top, disjointly,
/// the target pages dense; every other marked object in place.
pub open spec fn cpl(c: Ctx, h: H, mk: Mk, s: Cs, tp: int, tc: int, tup: Map<int, PointsTo<usize>>) -> bool {
    &&& forall|j: int| #[trigger] s.ds.contains(j) ==> marked(mk, j) && from(h, j) && s.evp.contains(fpg(h, j))
            && (s.tg.contains(dpg(s.pl, j)) || dpg(s.pl, j) == tp)
            && 0 <= doff(s.pl, j) && doff(s.pl, j) + size(h, j) <= ctop(tp, tc, tup, dpg(s.pl, j))
    &&& forall|j: int| #[trigger] marked(mk, j) && from(h, j) ==> s.pl.contains_key(j)
            && (!s.ds.contains(j) ==> s.pl[j] == h.loc[j])
    &&& forall|j1: int, j2: int| s.ds.contains(j1) && s.ds.contains(j2) && j1 != j2
            && #[trigger] dpg(s.pl, j1) == #[trigger] dpg(s.pl, j2) ==>
            doff(s.pl, j1) + size(h, j1) <= doff(s.pl, j2) || doff(s.pl, j2) + size(h, j2) <= doff(s.pl, j1)
    &&& forall|t: int| #[trigger] s.tg.contains(t) ==> tdense(c, h, s.ds, s.pl, t, tup[t].value() as int)
    &&& tdense(c, h, s.ds, s.pl, tp, tc)
}

/// The words during the copy: each copied object's old words at its
/// destination and its forwarding word in its first word; every other
/// marked object's old words in place.
pub open spec fn cwd(c: Ctx, h: H, mk: Mk, s: Cs, fp: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& forall|j: int, k: int| #[trigger] s.ds.contains(j) && 0 <= k < size(h, j) ==>
            (#[trigger] fp[dkey(s.pl, j, k)]).is_init() && fp[dkey(s.pl, j, k)].value() == wval(obj(h, j), h.addr, k)
    &&& forall|j: int| #[trigger] s.ds.contains(j) ==> fp[fkey(h, j, 0)].is_init() && fp[fkey(h, j, 0)].value() == daddr(c, s.pl, j)
    &&& forall|j: int, k: int| #[trigger] marked(mk, j) && from(h, j) && !s.ds.contains(j) && 0 <= k < size(h, j) ==>
            (#[trigger] fp[fkey(h, j, k)]).is_init() && fp[fkey(h, j, k)].value() == wval(obj(h, j), h.addr, k)
}

/// The frame: no word changed outside the evacuated pages, the target
/// pages left and the current target's used words.
pub open spec fn cfr(c: Ctx, s: Cs, tp: int, tc: int, fp0: Map<(int, int), PointsTo<usize>>, fp: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& fshape(c, fp)
    &&& forall|key: (int, int)| !s.evp.contains(key.0) && !s.tg.contains(key.0) && !(key.0 == tp && key.1 < tc) ==>
            #[trigger] fp[key] == fp0[key]
}

/// The tops and the first line words: evacuated pages (non-zero top after
/// the sweep) top 0 and `EV_MARK`; target pages left (top 0 after the
/// sweep, before the current one) their top, the sentinel there, `TG_MARK`;
/// every other page as the sweep left it; the current target has top 0
/// after the sweep.
pub open spec fn ctu(c: Ctx, tup0: Map<int, PointsTo<usize>>, lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                     fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                     l: LCtx, lw: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& tperm(c, tused, tup)
    &&& forall|p: int| #[trigger] s.evp.contains(p) ==> 0 <= p < c.nf && tup0[p].value() != 0
    &&& forall|p: int| #[trigger] s.ev.contains(p) ==> s.evp.contains(p) && tup[p].value() == 0
    &&& forall|p: int| #[trigger] s.tg.contains(p) ==> 0 <= p < tp && p < c.nf && tup0[p].value() == 0
            && 1 <= tup[p].value() <= c.pw - 1
            && fp[(p, tup[p].value() as int)].is_init() && fp[(p, tup[p].value() as int)].value() == 0
    &&& forall|p: int| 0 <= p < c.nf && !s.ev.contains(p) && !s.tg.contains(p) ==> #[trigger] tup[p].value() == tup0[p].value()
    &&& 0 <= tp <= c.nf && 0 <= tc <= c.pw - 1
    &&& tp < c.nf ==> tup0[tp].value() == 0
    &&& tp == c.nf ==> tc == 0
    &&& lshape(c, l, lw)
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] kword(lw, p)
            == (if s.ev.contains(p) { EV_MARK } else if s.tg.contains(p) { TG_MARK } else { kword(lw0, p) })
}

/// THE COPY INVARIANT.
#[verifier::opaque]
pub open spec fn cinv(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                      lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                      fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                      l: LCtx, lw: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& cpl(c, h, mk, s, tp, tc, tup)
    &&& cwd(c, h, mk, s, fp)
    &&& cfr(c, s, tp, tc, fp0, fp)
    &&& ctu(c, tup0, lw0, s, tp, tc, fp, tused, tup, l, lw)
}

// ---------------------------------------------------------------------------
// Density.

/// A target page stays dense when an object is put at its top.
pub proof fn lemma_tdense_push(c: Ctx, h: H, ds: ISet<int>, pl: Map<int, (int, int)>, p: int, e: int, j: int)
    requires tdense(c, h, ds, pl, p, e), !ds.contains(j), size(h, j) >= 1, e + size(h, j) <= c.pw - 1,
    ensures tdense(c, h, ds.insert(j), pl.insert(j, (p, e)), p, e + size(h, j)),
{
    let ds1 = ds.insert(j);
    let pl1 = pl.insert(j, (p, e));
    let e1 = e + size(h, j);
    assert(cop(ds1, pl1, p, j));
    assert forall|q: int| #[trigger] dstart(ds, pl, p, q) implies dstart(ds1, pl1, p, q) by {
        let x = choose|x: int| #[trigger] cop(ds, pl, p, x) && doff(pl, x) == q;
        assert(x != j);
        assert(cop(ds1, pl1, p, x));
    }
    if e == 0 {
        assert(doff(pl1, j) == 0);
    } else {
        assert(dstart(ds, pl, p, 0));
    }
    assert forall|x: int| #[trigger] cop(ds1, pl1, p, x) implies 0 <= doff(pl1, x) && doff(pl1, x) + size(h, x) <= e1
        && (doff(pl1, x) + size(h, x) == e1 || dstart(ds1, pl1, p, doff(pl1, x) + size(h, x))) by {
        if x != j {
            assert(cop(ds, pl, p, x));
            if doff(pl, x) + size(h, x) == e {
                assert(doff(pl1, j) == e);
            } else {
                assert(dstart(ds, pl, p, doff(pl, x) + size(h, x)));
            }
        }
    }
}

/// Another page's density does not see an object put on page `p`.
pub proof fn lemma_tdense_other(c: Ctx, h: H, ds: ISet<int>, pl: Map<int, (int, int)>, t: int, e: int, j: int, d: (int, int))
    requires tdense(c, h, ds, pl, t, e), !ds.contains(j), d.0 != t,
    ensures tdense(c, h, ds.insert(j), pl.insert(j, d), t, e),
{
    let ds1 = ds.insert(j);
    let pl1 = pl.insert(j, d);
    assert forall|x: int| #[trigger] cop(ds1, pl1, t, x) <==> cop(ds, pl, t, x) by {
        if x == j { assert(dpg(pl1, j) == d.0); }
    }
    assert forall|q: int| #[trigger] dstart(ds, pl, t, q) implies dstart(ds1, pl1, t, q) by {
        let x = choose|x: int| #[trigger] cop(ds, pl, t, x) && doff(pl, x) == q;
        assert(cop(ds1, pl1, t, x));
    }
    if e > 0 { assert(dstart(ds, pl, t, 0)); }
    assert forall|x: int| #[trigger] cop(ds1, pl1, t, x) implies 0 <= doff(pl1, x) && doff(pl1, x) + size(h, x) <= e
        && (doff(pl1, x) + size(h, x) == e || dstart(ds1, pl1, t, doff(pl1, x) + size(h, x))) by {
        assert(cop(ds, pl, t, x));
        if doff(pl, x) + size(h, x) != e { assert(dstart(ds, pl, t, doff(pl, x) + size(h, x))); }
    }
}

/// A page without copies is dense up to 0.
pub proof fn lemma_tdense_empty(c: Ctx, h: H, ds: ISet<int>, pl: Map<int, (int, int)>, t: int)
    requires forall|x: int| !#[trigger] cop(ds, pl, t, x), c.pw >= 1,
    ensures tdense(c, h, ds, pl, t, 0),
{
}

// ---------------------------------------------------------------------------
// One object copied.

/// The state after copying object `j` (`sz` words at `k` of page `pc`) to
/// `(tp, tc)`.
pub open spec fn cs_put(s: Cs, j: int, tp: int, tc: int) -> Cs {
    Cs { ev: s.ev, evp: s.evp, ds: s.ds.insert(j), pl: s.pl.insert(j, (tp, tc)), tg: s.tg }
}

/// The words after the copy of `j` and its forwarding store.
pub open spec fn put_words(c: Ctx, fp: Map<(int, int), PointsTo<usize>>, fp2: Map<(int, int), PointsTo<usize>>,
                           pc: int, k: int, tp: int, tc: int, sz: int) -> bool {
    &&& fshape(c, fp2)
    &&& forall|q: int| tc <= q < tc + sz ==> (#[trigger] fp2[(tp, q)]).is_init() && fp2[(tp, q)].value() == fp[(pc, q - tc + k)].value()
    &&& fp2[(pc, k)].is_init() && fp2[(pc, k)].value() == fs(c, tp) + tc * W + 1
    &&& forall|key: (int, int)| !(key.0 == tp && tc <= key.1 < tc + sz) && key != (pc, k) ==> #[trigger] fp2[key] == fp[key]
}

/// The placement after an object put at the current target's top.
proof fn lemma_put_cpl(c: Ctx, h: H, mk: Mk, s: Cs, tp: int, tc: int, tup: Map<int, PointsTo<usize>>, j: int)
    requires
        heap_ok(c, h), cpl(c, h, mk, s, tp, tc, tup), marked(mk, j), from(h, j), s.evp.contains(fpg(h, j)),
        !s.ds.contains(j), size(h, j) >= 1, tc + size(h, j) <= c.pw - 1, !s.tg.contains(tp),
    ensures cpl(c, h, mk, cs_put(s, j, tp, tc), tp, tc + size(h, j), tup),
{
    let s1 = cs_put(s, j, tp, tc);
    let tc1 = tc + size(h, j);
    assert forall|x: int| #[trigger] s1.ds.contains(x) implies marked(mk, x) && from(h, x) && s1.evp.contains(fpg(h, x))
        && (s1.tg.contains(dpg(s1.pl, x)) || dpg(s1.pl, x) == tp)
        && 0 <= doff(s1.pl, x) && doff(s1.pl, x) + size(h, x) <= ctop(tp, tc1, tup, dpg(s1.pl, x)) by {
        if x != j { assert(s.ds.contains(x)); }
    }
    assert forall|x: int| #[trigger] marked(mk, x) && from(h, x) implies s1.pl.contains_key(x)
        && (!s1.ds.contains(x) ==> s1.pl[x] == h.loc[x]) by {}
    assert forall|j1: int, j2: int| s1.ds.contains(j1) && s1.ds.contains(j2) && j1 != j2
        && #[trigger] dpg(s1.pl, j1) == #[trigger] dpg(s1.pl, j2) implies
        doff(s1.pl, j1) + size(h, j1) <= doff(s1.pl, j2) || doff(s1.pl, j2) + size(h, j2) <= doff(s1.pl, j1) by {
        if j1 == j { assert(s.ds.contains(j2)); }
        else if j2 == j { assert(s.ds.contains(j1)); }
        else { assert(dpg(s.pl, j1) == dpg(s.pl, j2)); }
    }
    assert forall|t: int| #[trigger] s1.tg.contains(t) implies tdense(c, h, s1.ds, s1.pl, t, tup[t].value() as int) by {
        assert(tdense(c, h, s.ds, s.pl, t, tup[t].value() as int));
        lemma_tdense_other(c, h, s.ds, s.pl, t, tup[t].value() as int, j, (tp, tc));
    }
    lemma_tdense_push(c, h, s.ds, s.pl, tp, tc, j);
}

/// The words after an object put.
proof fn lemma_put_cwd(c: Ctx, h: H, mk: Mk, s: Cs, tp: int, tc: int, fp: Map<(int, int), PointsTo<usize>>,
                       fp2: Map<(int, int), PointsTo<usize>>, tup: Map<int, PointsTo<usize>>, pc: int, j: int)
    requires
        heap_ok(c, h), cpl(c, h, mk, s, tp, tc, tup), cwd(c, h, mk, s, fp),
        pobj(h, mk, pc, j), !s.ds.contains(j), s.evp.contains(pc), mfree(h, mk, tp),
        pc != tp, !s.tg.contains(pc), forall|x: int| #[trigger] s.evp.contains(x) ==> x != tp && !s.tg.contains(x),
        put_words(c, fp, fp2, pc, foff(h, j), tp, tc, size(h, j)),
    ensures cwd(c, h, mk, cs_put(s, j, tp, tc), fp2),
{
    let s1 = cs_put(s, j, tp, tc);
    let k = foff(h, j);
    let sz = size(h, j);
    lemma_from_obj(c, h, j);
    assert forall|x: int, t: int| #[trigger] s1.ds.contains(x) && 0 <= t < size(h, x) implies
        (#[trigger] fp2[dkey(s1.pl, x, t)]).is_init() && fp2[dkey(s1.pl, x, t)].value() == wval(obj(h, x), h.addr, t) by {
        if x == j {
            assert(dkey(s1.pl, j, t) == (tp, tc + t));
            assert(fkey(h, j, t) == (pc, (tc + t) - tc + k));
            assert(fp[fkey(h, j, t)].value() == wval(obj(h, j), h.addr, t));
        } else {
            assert(s.ds.contains(x));
            assert(dkey(s1.pl, x, t) == dkey(s.pl, x, t));
            assert(fp[dkey(s.pl, x, t)].is_init());
            assert(fp2[dkey(s.pl, x, t)] == fp[dkey(s.pl, x, t)]);
        }
    }
    assert forall|x: int| #[trigger] s1.ds.contains(x) implies fp2[fkey(h, x, 0)].is_init() && fp2[fkey(h, x, 0)].value() == daddr(c, s1.pl, x) by {
        if x == j {
            assert(fkey(h, j, 0) == (pc, k));
        } else {
            assert(s.ds.contains(x));
            assert(s.evp.contains(fpg(h, x)));
            if fpg(h, x) == pc && foff(h, x) == k { lemma_one_obj(c, h, x, j); }
            assert(fp2[fkey(h, x, 0)] == fp[fkey(h, x, 0)]);
        }
    }
    assert forall|x: int, t: int| #[trigger] marked(mk, x) && from(h, x) && !s1.ds.contains(x) && 0 <= t < size(h, x) implies
        (#[trigger] fp2[fkey(h, x, t)]).is_init() && fp2[fkey(h, x, t)].value() == wval(obj(h, x), h.addr, t) by {
        assert(x != j);
        if fpg(h, x) == tp { assert(pobj(h, mk, tp, x)); }
        if fkey(h, x, t) == (pc, k) { assert(fdisjoint(h, x, j)); }
        assert(fp2[fkey(h, x, t)] == fp[fkey(h, x, t)]);
    }
}

/// THE STEP OF ONE OBJECT: after copying object `j` of page `pc` to the
/// current target's top `(tp, tc)` and its forwarding store, the copy
/// invariant holds with `j` copied and the top `tc + sz`.
pub proof fn lemma_put(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                       lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                       fp: Map<(int, int), PointsTo<usize>>, fp2: Map<(int, int), PointsTo<usize>>, tused: *mut usize,
                       tup: Map<int, PointsTo<usize>>, l: LCtx, lw: Map<(int, int), PointsTo<usize>>, pc: int, j: int)
    requires
        ctx_ok(c), heap_ok(c, h), einit(c, h, mk, fp0, tup0, lw0),
        cinv(c, h, mk, fp0, tup0, lw0, s, tp, tc, fp, tused, tup, l, lw),
        pobj(h, mk, pc, j), !s.ds.contains(j), s.evp.contains(pc), 0 <= tp < c.nf, tc + size(h, j) <= c.pw - 1,
        put_words(c, fp, fp2, pc, foff(h, j), tp, tc, size(h, j)),
    ensures
        cinv(c, h, mk, fp0, tup0, lw0, cs_put(s, j, tp, tc), tp, tc + size(h, j), fp2, tused, tup, l, lw),
{
    reveal(cinv);
    let s1 = cs_put(s, j, tp, tc);
    let k = foff(h, j);
    let sz = size(h, j);
    lemma_from_obj(c, h, j);
    assert(tup0[tp].value() == 0);
    assert(swept(c, h, mk, fp0, tp, tup0[tp].value() as int));
    lemma_top0_mfree(c, h, mk, fp0, tp);
    assert forall|x: int| #[trigger] s.evp.contains(x) implies x != tp && !s.tg.contains(x) by {
        assert(tup0[x].value() != 0);
    }
    lemma_put_cpl(c, h, mk, s, tp, tc, tup, j);
    lemma_put_cwd(c, h, mk, s, tp, tc, fp, fp2, tup, pc, j);
    assert forall|key: (int, int)| !s1.evp.contains(key.0) && !s1.tg.contains(key.0) && !(key.0 == tp && key.1 < tc + sz) implies
        #[trigger] fp2[key] == fp0[key] by {
        assert(fp2[key] == fp[key]);
    }
    assert forall|t: int| #[trigger] s1.tg.contains(t) implies 0 <= t < tp && t < c.nf && tup0[t].value() == 0
        && 1 <= tup[t].value() <= c.pw - 1
        && fp2[(t, tup[t].value() as int)].is_init() && fp2[(t, tup[t].value() as int)].value() == 0 by {
        assert(fp2[(t, tup[t].value() as int)] == fp[(t, tup[t].value() as int)]);
    }
}

// ---------------------------------------------------------------------------
// A target page left.

/// The words, tops and line words after target page `tp` is left at `tc`:
/// its top in `tused`, the zero sentinel there, `TG_MARK`.
pub open spec fn close_words(c: Ctx, tp: int, tc: int, fp: Map<(int, int), PointsTo<usize>>, fp1: Map<(int, int), PointsTo<usize>>,
                             tused: *mut usize, tup: Map<int, PointsTo<usize>>, tup1: Map<int, PointsTo<usize>>,
                             l: LCtx, lw: Map<(int, int), PointsTo<usize>>, lw1: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& fshape(c, fp1) && fp1[(tp, tc)].is_init() && fp1[(tp, tc)].value() == 0
    &&& forall|key: (int, int)| key != (tp, tc) ==> #[trigger] fp1[key] == fp[key]
    &&& tperm(c, tused, tup1) && tup1[tp].value() == tc
    &&& forall|p: int| p != tp ==> #[trigger] tup1[p] == tup[p]
    &&& lshape(c, l, lw1) && kword(lw1, tp) == TG_MARK
    &&& forall|key: (int, int)| key != (tp, 0) ==> #[trigger] lw1[key] == lw[key]
}

/// The state after target page `tp` is left.
pub open spec fn cs_close(s: Cs, tp: int) -> Cs {
    Cs { ev: s.ev, evp: s.evp, ds: s.ds, pl: s.pl, tg: s.tg.insert(tp) }
}

/// Leaves the target page `tp` at `tc`: its top, its sentinel, `TG_MARK`.
pub fn close_target(c: &Ctx, tused: *mut usize, l: &LCtx, tp: usize, tpage: *mut usize, tc: usize,
                    Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(lw): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>, Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), c.pw % 32 == 0, lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *old(lw)),
        fshape(*c, *old(fp)), tp < c.nf, tpage == fptr(*c, tp as int), tc < c.pw, tperm(*c, tused, *old(tup)),
    ensures
        close_words(*c, tp as int, tc as int, *old(fp), *final(fp), tused, *old(tup), *final(tup), *l, *old(lw), *final(lw)),
{
    proof {
        lemma_w();
        assert(wperm_ok(*tup, tp as int, tused, tp as int));
        assert(tp * W <= c.nf * W) by (nonlinear_arith) requires tp <= c.nf, W > 0;
    }
    let ghost tup0 = *tup;
    wr(tused, tp, tc, Ghost(tp as int), Tracked(tup));
    proof {
        assert forall|p: int| #![trigger wperm_ok(*tup, p, tused, p)] #![trigger tup[p]]
            0 <= p < c.nf implies wperm_ok(*tup, p, tused, p) && tup[p].is_init() by {
            assert(wperm_ok(tup0, p, tused, p));
        }
    }
    kw_wr(c, l, tp, TG_MARK, Tracked(ltp), Tracked(lw));
    wr_pg(c, tpage, tp, tc, 0, Tracked(fp));
}

/// THE STEP OF A TARGET SWITCH: after target page `tp` is left at
/// `tc >= 1`, the copy invariant holds with `tp` among the target pages
/// left and any later candidate `tp1` (or `nf`) current, its top 0.
pub proof fn lemma_close(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                         lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                         fp: Map<(int, int), PointsTo<usize>>, fp1: Map<(int, int), PointsTo<usize>>, tused: *mut usize,
                         tup: Map<int, PointsTo<usize>>, tup1: Map<int, PointsTo<usize>>,
                         l: LCtx, lw: Map<(int, int), PointsTo<usize>>, lw1: Map<(int, int), PointsTo<usize>>, tp1: int)
    requires
        ctx_ok(c), heap_ok(c, h), einit(c, h, mk, fp0, tup0, lw0),
        cinv(c, h, mk, fp0, tup0, lw0, s, tp, tc, fp, tused, tup, l, lw),
        0 <= tp < c.nf, tc >= 1,
        close_words(c, tp, tc, fp, fp1, tused, tup, tup1, l, lw, lw1),
        tp < tp1 <= c.nf, tp1 < c.nf ==> tup0[tp1].value() == 0,
    ensures
        cinv(c, h, mk, fp0, tup0, lw0, cs_close(s, tp), tp1, 0, fp1, tused, tup1, l, lw1),
{
    reveal(cinv);
    let s1 = cs_close(s, tp);
    assert(swept(c, h, mk, fp0, tp, tup0[tp].value() as int));
    lemma_top0_mfree(c, h, mk, fp0, tp);
    // cpl
    assert forall|x: int| #[trigger] s1.ds.contains(x) implies marked(mk, x) && from(h, x) && s1.evp.contains(fpg(h, x))
        && (s1.tg.contains(dpg(s1.pl, x)) || dpg(s1.pl, x) == tp1)
        && 0 <= doff(s1.pl, x) && doff(s1.pl, x) + size(h, x) <= ctop(tp1, 0, tup1, dpg(s1.pl, x)) by {
        assert(s.ds.contains(x));
        if dpg(s.pl, x) != tp { assert(s.tg.contains(dpg(s.pl, x))); }
    }
    assert forall|t: int| #[trigger] s1.tg.contains(t) implies tdense(c, h, s1.ds, s1.pl, t, tup1[t].value() as int) by {
        if t != tp { assert(s.tg.contains(t)); assert(tup1[t] == tup[t]); }
    }
    assert forall|x: int| !#[trigger] cop(s1.ds, s1.pl, tp1, x) by {
        if cop(s1.ds, s1.pl, tp1, x) {
            assert(s.ds.contains(x));
            if dpg(s.pl, x) != tp { assert(s.tg.contains(dpg(s.pl, x))); }
        }
    }
    lemma_tdense_empty(c, h, s1.ds, s1.pl, tp1);
    assert(cpl(c, h, mk, s1, tp1, 0, tup1));
    // cwd
    assert forall|x: int, t: int| #[trigger] s1.ds.contains(x) && 0 <= t < size(h, x) implies
        (#[trigger] fp1[dkey(s1.pl, x, t)]).is_init() && fp1[dkey(s1.pl, x, t)].value() == wval(obj(h, x), h.addr, t) by {
        assert(s.ds.contains(x));
        if dpg(s.pl, x) == tp { assert(doff(s.pl, x) + size(h, x) <= tc); }
        assert(fp1[dkey(s.pl, x, t)] == fp[dkey(s.pl, x, t)]);
    }
    assert forall|x: int| #[trigger] s1.ds.contains(x) implies fp1[fkey(h, x, 0)].is_init() && fp1[fkey(h, x, 0)].value() == daddr(c, s1.pl, x) by {
        assert(s.ds.contains(x));
        assert(s.evp.contains(fpg(h, x)));
        assert(tup0[fpg(h, x)].value() != 0);
        assert(fp1[fkey(h, x, 0)] == fp[fkey(h, x, 0)]);
    }
    assert forall|x: int, t: int| #[trigger] marked(mk, x) && from(h, x) && !s1.ds.contains(x) && 0 <= t < size(h, x) implies
        (#[trigger] fp1[fkey(h, x, t)]).is_init() && fp1[fkey(h, x, t)].value() == wval(obj(h, x), h.addr, t) by {
        if fpg(h, x) == tp { assert(pobj(h, mk, tp, x)); }
        assert(fp1[fkey(h, x, t)] == fp[fkey(h, x, t)]);
    }
    assert(cwd(c, h, mk, s1, fp1));
    // cfr
    assert forall|key: (int, int)| !s1.evp.contains(key.0) && !s1.tg.contains(key.0) && !(key.0 == tp1 && key.1 < 0) implies
        #[trigger] fp1[key] == fp0[key] by {
        assert(fp1[key] == fp[key]);
    }
    // ctu
    assert forall|p: int| #[trigger] s1.ev.contains(p) implies s1.evp.contains(p) && tup1[p].value() == 0 by {
        assert(tup0[p].value() != 0);
        assert(tup1[p] == tup[p]);
    }
    assert forall|t: int| #[trigger] s1.tg.contains(t) implies 0 <= t < tp1 && t < c.nf && tup0[t].value() == 0
        && 1 <= tup1[t].value() <= c.pw - 1
        && fp1[(t, tup1[t].value() as int)].is_init() && fp1[(t, tup1[t].value() as int)].value() == 0 by {
        if t != tp {
            assert(s.tg.contains(t));
            assert(tup1[t] == tup[t]);
            assert(fp1[(t, tup[t].value() as int)] == fp[(t, tup[t].value() as int)]);
        }
    }
    assert forall|p: int| 0 <= p < c.nf && !s1.ev.contains(p) && !s1.tg.contains(p) implies #[trigger] tup1[p].value() == tup0[p].value() by {
        assert(tup1[p] == tup[p]);
    }
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] kword(lw1, p)
        == (if s1.ev.contains(p) { EV_MARK } else if s1.tg.contains(p) { TG_MARK } else { kword(lw0, p) }) by {
        if p != tp {
            assert(lw1[(p, 0)] == lw[(p, 0)]);
            assert(kword(lw, p) == (if s.ev.contains(p) { EV_MARK } else if s.tg.contains(p) { TG_MARK } else { kword(lw0, p) }));
        } else {
            assert(!s.ev.contains(tp)) by { if s.ev.contains(tp) { assert(tup0[tp].value() != 0); } }
        }
    }
}

/// THE NEXT CANDIDATE: the first page after `tp` with top 0 and without
/// `EV_MARK` (after `tp` is left) is the first after `tp` with top 0 after
/// the sweep; the candidates from `tp` on are one more than from it on.
pub proof fn lemma_next(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                        lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                        fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize,
                        tup: Map<int, PointsTo<usize>>, tup1: Map<int, PointsTo<usize>>,
                        l: LCtx, lw: Map<(int, int), PointsTo<usize>>, lw1: Map<(int, int), PointsTo<usize>>, tp1: int)
    requires
        ctx_ok(c), heap_ok(c, h), einit(c, h, mk, fp0, tup0, lw0),
        cinv(c, h, mk, fp0, tup0, lw0, s, tp, tc, fp, tused, tup, l, lw),
        0 <= tp < c.nf,
        forall|p: int| p != tp ==> #[trigger] tup1[p] == tup[p],
        forall|key: (int, int)| key != (tp, 0) ==> #[trigger] lw1[key] == lw[key],
        tp + 1 <= tp1 <= c.nf,
        forall|p: int| tp + 1 <= p < tp1 ==> !(#[trigger] tup1[p].value() == 0 && kword(lw1, p) != EV_MARK),
        tp1 < c.nf ==> tup1[tp1].value() == 0 && kword(lw1, tp1) != EV_MARK,
    ensures
        tp1 < c.nf ==> tup0[tp1].value() == 0,
        cnt0(tup0, tp, c.nf as int) == 1 + cnt0(tup0, tp1, c.nf as int),
{
    reveal(cinv);
    // After `tp` a page is a candidate (top 0, no `EV_MARK`) iff its top was 0 after the sweep.
    assert forall|p: int| tp < p < c.nf implies (#[trigger] tup0[p].value() == 0 <==> (tup1[p].value() == 0 && kword(lw1, p) != EV_MARK)) by {
        assert(!s.tg.contains(p));
        assert(tup1[p] == tup[p]);
        assert(lw1[(p, 0)] == lw[(p, 0)]);
        assert(kword(lw, p) == (if s.ev.contains(p) { EV_MARK } else if s.tg.contains(p) { TG_MARK } else { kword(lw0, p) }));
        if s.ev.contains(p) {
            assert(tup0[p].value() != 0);
        } else {
            assert(kword(lw0, p) <= tup0[p].value());
            assert(swept(c, h, mk, fp0, p, tup0[p].value() as int));
        }
    }
    assert forall|p: int| tp + 1 <= p < tp1 implies #[trigger] tup0[p].value() != 0 by {
        assert(!(tup1[p].value() == 0 && kword(lw1, p) != EV_MARK));
    }
    lemma_cnt0_skip(tup0, tp + 1, tp1, c.nf as int);
    assert(tup0[tp].value() == 0);
}

// ---------------------------------------------------------------------------
// Pages, start and end.

/// The state before the copy: nothing copied, the identity placement.
pub open spec fn cs_init(h: H) -> Cs {
    Cs { ev: Set::empty(), evp: Set::empty(), ds: ISet::empty(), pl: h.loc, tg: Set::empty() }
}

/// The state while page `pc` is evacuated.
pub open spec fn cs_enter(s: Cs, pc: int) -> Cs {
    Cs { ev: s.ev, evp: s.evp.insert(pc), ds: s.ds, pl: s.pl, tg: s.tg }
}

/// The state after page `pc` is evacuated.
pub open spec fn cs_done(s: Cs, pc: int) -> Cs {
    Cs { ev: s.ev.insert(pc), evp: s.evp, ds: s.ds, pl: s.pl, tg: s.tg }
}

/// The copy invariant before the copy.
pub proof fn lemma_cinv_init(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                             lw0: Map<(int, int), PointsTo<usize>>, tused: *mut usize, l: LCtx, tp: int)
    requires
        ctx_ok(c), heap_ok(c, h), einit(c, h, mk, fp0, tup0, lw0), tperm(c, tused, tup0), lshape(c, l, lw0),
        forall|j: int, k: int| #[trigger] marked(mk, j) && from(h, j) && 0 <= k < size(h, j) ==>
            (#[trigger] fp0[fkey(h, j, k)]).is_init() && fp0[fkey(h, j, k)].value() == wval(obj(h, j), h.addr, k),
        0 <= tp <= c.nf, tp < c.nf ==> tup0[tp].value() == 0,
    ensures
        cinv(c, h, mk, fp0, tup0, lw0, cs_init(h), tp, 0, fp0, tused, tup0, l, lw0),
{
    reveal(cinv);
    let s = cs_init(h);
    lemma_tdense_empty(c, h, s.ds, s.pl, tp);
    assert(cpl(c, h, mk, s, tp, 0, tup0));
    assert(cwd(c, h, mk, s, fp0));
}

/// Page `pc` (non-zero top after the sweep) is being evacuated.
pub proof fn lemma_enter(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                         lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                         fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                         l: LCtx, lw: Map<(int, int), PointsTo<usize>>, pc: int)
    requires
        cinv(c, h, mk, fp0, tup0, lw0, s, tp, tc, fp, tused, tup, l, lw), 0 <= pc < c.nf, tup0[pc].value() != 0,
    ensures
        cinv(c, h, mk, fp0, tup0, lw0, cs_enter(s, pc), tp, tc, fp, tused, tup, l, lw),
{
    reveal(cinv);
    let s1 = cs_enter(s, pc);
    assert forall|x: int| #[trigger] s1.ds.contains(x) implies marked(mk, x) && from(h, x) && s1.evp.contains(fpg(h, x))
        && (s1.tg.contains(dpg(s1.pl, x)) || dpg(s1.pl, x) == tp)
        && 0 <= doff(s1.pl, x) && doff(s1.pl, x) + size(h, x) <= ctop(tp, tc, tup, dpg(s1.pl, x)) by {
        assert(s.ds.contains(x));
    }
    assert(cpl(c, h, mk, s1, tp, tc, tup));
    assert forall|key: (int, int)| !s1.evp.contains(key.0) && !s1.tg.contains(key.0) && !(key.0 == tp && key.1 < tc) implies
        #[trigger] fp[key] == fp0[key] by {}
    assert forall|p: int| #[trigger] s1.ev.contains(p) implies s1.evp.contains(p) && tup[p].value() == 0 by {
        assert(s.ev.contains(p));
    }
}

/// THE STEP OF A PAGE: after its objects are copied, page `pc` gets top 0
/// and `EV_MARK`.
pub proof fn lemma_done(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                        lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                        fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize,
                        tup: Map<int, PointsTo<usize>>, tup1: Map<int, PointsTo<usize>>,
                        l: LCtx, lw: Map<(int, int), PointsTo<usize>>, lw1: Map<(int, int), PointsTo<usize>>, pc: int)
    requires
        cinv(c, h, mk, fp0, tup0, lw0, s, tp, tc, fp, tused, tup, l, lw), s.evp.contains(pc),
        tperm(c, tused, tup1), tup1[pc].value() == 0, forall|p: int| p != pc ==> #[trigger] tup1[p] == tup[p],
        lshape(c, l, lw1), kword(lw1, pc) == EV_MARK, forall|key: (int, int)| key != (pc, 0) ==> #[trigger] lw1[key] == lw[key],
    ensures
        cinv(c, h, mk, fp0, tup0, lw0, cs_done(s, pc), tp, tc, fp, tused, tup1, l, lw1),
{
    reveal(cinv);
    let s1 = cs_done(s, pc);
    assert(tup0[pc].value() != 0);
    assert(!s.tg.contains(pc));
    assert(pc != tp);
    assert forall|x: int| #[trigger] s1.ds.contains(x) implies marked(mk, x) && from(h, x) && s1.evp.contains(fpg(h, x))
        && (s1.tg.contains(dpg(s1.pl, x)) || dpg(s1.pl, x) == tp)
        && 0 <= doff(s1.pl, x) && doff(s1.pl, x) + size(h, x) <= ctop(tp, tc, tup1, dpg(s1.pl, x)) by {
        assert(s.ds.contains(x));
        if dpg(s.pl, x) != tp { assert(s.tg.contains(dpg(s.pl, x))); assert(tup1[dpg(s.pl, x)] == tup[dpg(s.pl, x)]); }
    }
    assert forall|t: int| #[trigger] s1.tg.contains(t) implies tdense(c, h, s1.ds, s1.pl, t, tup1[t].value() as int) by {
        assert(tup1[t] == tup[t]);
    }
    assert(cpl(c, h, mk, s1, tp, tc, tup1));
    assert forall|p: int| #[trigger] s1.ev.contains(p) implies s1.evp.contains(p) && tup1[p].value() == 0 by {
        if p != pc { assert(tup1[p] == tup[p]); }
    }
    assert forall|t: int| #[trigger] s1.tg.contains(t) implies 0 <= t < tp && t < c.nf && tup0[t].value() == 0
        && 1 <= tup1[t].value() <= c.pw - 1
        && fp[(t, tup1[t].value() as int)].is_init() && fp[(t, tup1[t].value() as int)].value() == 0 by {
        assert(tup1[t] == tup[t]);
    }
    assert forall|p: int| 0 <= p < c.nf && !s1.ev.contains(p) && !s1.tg.contains(p) implies #[trigger] tup1[p].value() == tup0[p].value() by {
        assert(tup1[p] == tup[p]);
    }
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] kword(lw1, p)
        == (if s1.ev.contains(p) { EV_MARK } else if s1.tg.contains(p) { TG_MARK } else { kword(lw0, p) }) by {
        if p != pc {
            assert(lw1[(p, 0)] == lw[(p, 0)]);
            assert(kword(lw, p) == (if s.ev.contains(p) { EV_MARK } else if s.tg.contains(p) { TG_MARK } else { kword(lw0, p) }));
        }
    }
}

/// THE COPY'S RESULT: with no copy on the current target (`tc` 0) and
/// every marked object of an evacuated page copied, `evshared::ev_copied`
/// and the selection's `sel_ok`.
pub proof fn lemma_final(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                         lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int,
                         fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                         l: LCtx, lw: Map<(int, int), PointsTo<usize>>)
    requires
        ctx_ok(c), fpages_ok(c), heap_ok(c, h), mbk_ok(h, mk), einit(c, h, mk, fp0, tup0, lw0),
        cinv(c, h, mk, fp0, tup0, lw0, s, tp, 0, fp, tused, tup, l, lw), s.evp == s.ev,
        forall|x: int| #[trigger] s.ds.contains(x) <==> marked(mk, x) && from(h, x) && s.ev.contains(fpg(h, x)),
    ensures
        ev_copied(c, h, mk, s.ev, s.pl, s.tg, fp, tused, tup, l, lw),
        sel_ok(c, tup0, s.ev, s.tg),
{
    reveal(cinv);
    let ev = s.ev;
    let pl = s.pl;
    let tg = s.tg;
    assert(s.ds =~= evobjs(h, mk, ev));
    assert forall|t: int| #[trigger] tg.contains(t) implies mfree(h, mk, t) by {
        assert(swept(c, h, mk, fp0, t, tup0[t].value() as int));
        lemma_top0_mfree(c, h, mk, fp0, t);
    }
    // ev_ok
    assert forall|j: int| #[trigger] marked(mk, j) implies pl.contains_key(j)
        && 0 <= dpg(pl, j) < c.nf && 0 <= doff(pl, j) && doff(pl, j) + size(h, j) <= c.pw - 1 by {
        assert(from(h, mk.order[mk.pos[j]]));
        lemma_from_obj(c, h, j);
        if s.ds.contains(j) {
            if dpg(pl, j) == tp { assert(false); }
            assert(tg.contains(dpg(pl, j)));
        }
    }
    assert forall|j: int| #[trigger] marked(mk, j) && ev.contains(fpg(h, j)) implies
        !ev.contains(dpg(pl, j)) && mfree(h, mk, dpg(pl, j)) by {
        assert(from(h, mk.order[mk.pos[j]]));
        assert(s.ds.contains(j));
        lemma_from_obj(c, h, j);
        if dpg(pl, j) == tp { assert(false); }
        assert(tg.contains(dpg(pl, j)));
        if ev.contains(dpg(pl, j)) { assert(tup0[dpg(pl, j)].value() != 0); }
    }
    assert forall|j: int| #[trigger] marked(mk, j) && !ev.contains(fpg(h, j)) implies pl[j] == h.loc[j] by {
        assert(from(h, mk.order[mk.pos[j]]));
    }
    assert forall|j1: int, j2: int| marked(mk, j1) && marked(mk, j2) && j1 != j2 && ev.contains(fpg(h, j1)) && ev.contains(fpg(h, j2))
        && #[trigger] dpg(pl, j1) == #[trigger] dpg(pl, j2) implies
        doff(pl, j1) + size(h, j1) <= doff(pl, j2) || doff(pl, j2) + size(h, j2) <= doff(pl, j1) by {
        assert(from(h, mk.order[mk.pos[j1]]) && from(h, mk.order[mk.pos[j2]]));
        assert(s.ds.contains(j1) && s.ds.contains(j2));
    }
    assert(ev_ok(c, h, mk, ev, pl));
    // fwd_ok
    assert forall|j: int| #[trigger] marked(mk, j) && from(h, j) && !ev.contains(fpg(h, j)) implies tup[fpg(h, j)].value() != 0 by {
        lemma_from_obj(c, h, j);
        let p = fpg(h, j);
        assert(pobj(h, mk, p, j));
        if tg.contains(p) { assert(mfree(h, mk, p)); }
        assert(swept(c, h, mk, fp0, p, tup0[p].value() as int));
    }
    assert forall|j: int| #[trigger] marked(mk, j) && from(h, j) && ev.contains(fpg(h, j)) implies
        fp[fkey(h, j, 0)].is_init() && fp[fkey(h, j, 0)].value() == daddr(c, pl, j) by {
        assert(s.ds.contains(j));
    }
    assert(fwd_ok(c, h, mk, ev, pl, fp, tused, tup));
    // The words.
    assert forall|j: int, k: int| #[trigger] marked(mk, j) && from(h, j) && ev.contains(fpg(h, j)) && 0 <= k < size(h, j) implies
        (#[trigger] fp[dkey(pl, j, k)]).is_init() && fp[dkey(pl, j, k)].value() == wval(obj(h, j), h.addr, k) by {
        assert(s.ds.contains(j));
    }
    assert forall|j: int| #[trigger] marked(mk, j) && from(h, j) && ev.contains(fpg(h, j)) implies tg.contains(dpg(pl, j)) by {
        assert(s.ds.contains(j));
        lemma_from_obj(c, h, j);
        if dpg(pl, j) == tp { assert(false); }
    }
    // The pages.
    assert forall|p: int| #[trigger] tg.contains(p) implies 0 <= p < c.nf && !ev.contains(p) && mfree(h, mk, p)
        && 1 <= tup[p].value() <= c.pw - 1
        && fp[(p, tup[p].value() as int)].is_init() && fp[(p, tup[p].value() as int)].value() == 0
        && tdense(c, h, evobjs(h, mk, ev), pl, p, tup[p].value() as int) by {
        if ev.contains(p) { assert(tup0[p].value() != 0); }
    }
    assert forall|p: int| 0 <= p < c.nf && !ev.contains(p) && !tg.contains(p) implies #[trigger] swept(c, h, mk, fp, p, tup[p].value() as int) by {
        assert(swept(c, h, mk, fp0, p, tup0[p].value() as int));
        assert forall|q: int| 0 <= q implies #[trigger] fp[(p, q)] == fp0[(p, q)] by {
            let key = (p, q);
            assert(!s.evp.contains(key.0) && !s.tg.contains(key.0) && !(key.0 == tp && key.1 < 0));
        }
        lemma_swept_frame0(c, h, mk, fp0, fp, p, tup0[p].value() as int);
    }
    assert forall|p: int| 0 <= p < c.nf implies (#[trigger] kword(lw, p) == TG_MARK <==> tg.contains(p)) by {
        if !ev.contains(p) && !tg.contains(p) {
            assert(kword(lw0, p) <= tup0[p].value());
            assert(swept(c, h, mk, fp0, p, tup0[p].value() as int));
        }
    }
}

// ---------------------------------------------------------------------------
// The word count (stage E5): the live words at most the sum of the new tops.

/// The tops after the sweep (`tup0`) of the pages `0 .. n`, with the live
/// words instead for the evacuated pages `ev`. During the copy it is the
/// sum of the tops plus the current target's top (`stops + tc`): an
/// evacuated page's live words went to the targets.
pub open spec fn esum(h: H, mk: Mk, pw: int, tup0: Map<int, PointsTo<usize>>, ev: Set<int>, n: int) -> int
    decreases n,
{
    if n <= 0 {
        0
    } else {
        esum(h, mk, pw, tup0, ev, n - 1)
            + (if ev.contains(n - 1) { lsum(h, mk, n - 1, 0, pw) } else { tup0[n - 1].value() as int })
    }
}

/// Without an evacuated page it is the sum of the tops.
pub proof fn lemma_esum_empty(h: H, mk: Mk, pw: int, tup0: Map<int, PointsTo<usize>>, n: int)
    ensures esum(h, mk, pw, tup0, Set::<int>::empty(), n) == stops(tup0, n),
    decreases n,
{
    if n > 0 {
        lemma_esum_empty(h, mk, pw, tup0, n - 1);
    }
}

/// One more evacuated page: its top replaced by its live words.
pub proof fn lemma_esum_ins(h: H, mk: Mk, pw: int, tup0: Map<int, PointsTo<usize>>, ev: Set<int>, p: int, n: int)
    requires 0 <= p < n, !ev.contains(p),
    ensures esum(h, mk, pw, tup0, ev.insert(p), n) == esum(h, mk, pw, tup0, ev, n) + lsum(h, mk, p, 0, pw) - tup0[p].value() as int,
    decreases n,
{
    if n - 1 > p {
        lemma_esum_ins(h, mk, pw, tup0, ev, p, n - 1);
        assert(ev.insert(p).contains(n - 1) == ev.contains(n - 1));
    } else {
        lemma_esum_same(h, mk, pw, tup0, ev, ev.insert(p), p);
    }
}

/// Two sets that agree below `n` give the same sum.
pub proof fn lemma_esum_same(h: H, mk: Mk, pw: int, tup0: Map<int, PointsTo<usize>>, ev1: Set<int>, ev2: Set<int>, n: int)
    requires forall|q: int| 0 <= q < n ==> (#[trigger] ev1.contains(q) <==> ev2.contains(q)),
    ensures esum(h, mk, pw, tup0, ev1, n) == esum(h, mk, pw, tup0, ev2, n),
    decreases n,
{
    if n > 0 {
        lemma_esum_same(h, mk, pw, tup0, ev1, ev2, n - 1);
        assert(ev1.contains(n - 1) <==> ev2.contains(n - 1));
    }
}

/// The live words are at most the sum when each page's are at most its top.
pub proof fn lemma_esum_ge(h: H, mk: Mk, pw: int, tup0: Map<int, PointsTo<usize>>, ev: Set<int>, n: int)
    requires forall|p: int| 0 <= p < n ==> lsum(h, mk, p, 0, pw) <= #[trigger] tup0[p].value(),
    ensures tlive(h, mk, pw, n) <= esum(h, mk, pw, tup0, ev, n),
    decreases n,
{
    if n > 0 {
        lemma_esum_ge(h, mk, pw, tup0, ev, n - 1);
        assert(lsum(h, mk, n - 1, 0, pw) <= tup0[n - 1].value());
    }
}

/// One top changed.
pub proof fn lemma_stops_set(t1: Map<int, PointsTo<usize>>, t2: Map<int, PointsTo<usize>>, p: int, n: int)
    requires 0 <= p < n, forall|q: int| q != p ==> #[trigger] t2[q] == t1[q],
    ensures stops(t2, n) == stops(t1, n) + t2[p].value() as int - t1[p].value() as int,
    decreases n,
{
    if n - 1 > p {
        lemma_stops_set(t1, t2, p, n - 1);
        assert(t2[n - 1] == t1[n - 1]);
    } else {
        lemma_stops_frame(t1, t2, p);
    }
}

/// The sum of the tops of `n` pages, each at most `b`, is at most `n * b`.
pub proof fn lemma_stops_le(t: Map<int, PointsTo<usize>>, n: int, b: int)
    requires n >= 0, forall|p: int| 0 <= p < n ==> #[trigger] t[p].value() <= b,
    ensures stops(t, n) <= n * b,
    decreases n,
{
    if n > 0 {
        lemma_stops_le(t, n - 1, b);
        assert(t[n - 1].value() <= b);
        assert(n * b == (n - 1) * b + b) by (nonlinear_arith);
    } else {
        assert(n * b == 0) by (nonlinear_arith) requires n == 0;
    }
}

/// What the count reads of the copy invariant: the current target has top
/// 0 in `tused`; a page being evacuated still has its top of the sweep.
pub proof fn lemma_cnt_facts(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                             lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                             fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                             l: LCtx, lw: Map<(int, int), PointsTo<usize>>)
    requires cinv(c, h, mk, fp0, tup0, lw0, s, tp, tc, fp, tused, tup, l, lw),
    ensures
        tp < c.nf ==> tup[tp].value() == 0,
        forall|p: int| #[trigger] s.evp.contains(p) && !s.ev.contains(p) ==> tup[p].value() == tup0[p].value(),
{
    reveal(cinv);
    if tp < c.nf {
        if s.ev.contains(tp) {
            assert(s.evp.contains(tp));
        }
        assert(!s.tg.contains(tp));
    }
    assert forall|p: int| #[trigger] s.evp.contains(p) && !s.ev.contains(p) implies tup[p].value() == tup0[p].value() by {
        assert(tup0[p].value() != 0);
        assert(!s.tg.contains(p));
    }
}

/// A page with live words in its first line word, not evacuated, has a
/// non-zero top: it is a kept page of the sweep.
pub proof fn lemma_sel_lv(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                          lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                          fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                          l: LCtx, lw: Map<(int, int), PointsTo<usize>>, p: int)
    requires
        cinv(c, h, mk, fp0, tup0, lw0, s, tp, tc, fp, tused, tup, l, lw), ctx_ok(c), einit(c, h, mk, fp0, tup0, lw0),
        0 <= p < c.nf, !s.ev.contains(p), 0 < kword(lw, p) <= c.pw - 1,
    ensures tup[p].value() != 0,
{
    reveal(cinv);
    assert(!s.tg.contains(p));
    assert(kword(lw, p) == kword(lw0, p));
    assert(kword(lw0, p) <= tup0[p].value());
}

/// THE COUNT'S RESULT: with the sum of the tops the sweep's sum with the
/// evacuated pages' live words, the live words are at most the sum of the
/// tops, and that is at most `nf * (pw - 1)`.
pub proof fn lemma_ev_count(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, tg: Set<int>,
                            fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                            l: LCtx, lw: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>)
    requires
        ctx_ok(c), ev_copied(c, h, mk, ev, pl, tg, fp, tused, tup, l, lw),
        stops(tup, c.nf as int) == esum(h, mk, c.pw as int, tup0, ev, c.nf as int),
        forall|p: int| 0 <= p < c.nf ==> lsum(h, mk, p, 0, c.pw as int) <= #[trigger] tup0[p].value(),
    ensures
        tlive(h, mk, c.pw as int, c.nf as int) <= stops(tup, c.nf as int),
        stops(tup, c.nf as int) <= c.nf * (c.pw - 1),
{
    lemma_esum_ge(h, mk, c.pw as int, tup0, ev, c.nf as int);
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] tup[p].value() <= c.pw - 1 by {
        if ev.contains(p) {
            assert(fwd_ok(c, h, mk, ev, pl, fp, tused, tup));
        } else if !tg.contains(p) {
            assert(swept(c, h, mk, fp, p, tup[p].value() as int));
        }
    }
    lemma_stops_le(tup, c.nf as int, c.pw - 1);
}

// ---------------------------------------------------------------------------
// The walk of one page.

/// What the walk reads of the copy invariant.
pub proof fn lemma_cinv_facts(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                              lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                              fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                              l: LCtx, lw: Map<(int, int), PointsTo<usize>>)
    requires cinv(c, h, mk, fp0, tup0, lw0, s, tp, tc, fp, tused, tup, l, lw),
    ensures
        fshape(c, fp), tperm(c, tused, tup), lshape(c, l, lw), 0 <= tc <= c.pw - 1, 0 <= tp <= c.nf,
        tp < c.nf ==> tup0[tp].value() == 0, tp == c.nf ==> tc == 0,
        forall|p: int| #[trigger] s.evp.contains(p) ==> 0 <= p < c.nf && tup0[p].value() != 0,
{
    reveal(cinv);
}

/// The words of an uncopied marked object, in place.
pub proof fn lemma_src(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                       lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                       fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                       l: LCtx, lw: Map<(int, int), PointsTo<usize>>, pc: int, j: int)
    requires
        ctx_ok(c), fpages_ok(c), heap_ok(c, h), cinv(c, h, mk, fp0, tup0, lw0, s, tp, tc, fp, tused, tup, l, lw),
        pobj(h, mk, pc, j), !s.ds.contains(j),
    ensures
        forall|q: int| foff(h, j) <= q < foff(h, j) + size(h, j) ==> (#[trigger] fp[(pc, q)]).is_init()
            && fp[(pc, q)].value() == wval(obj(h, j), h.addr, q - foff(h, j)),
        raw_words_at(fp, fptr(c, pc), pc, foff(h, j), obj(h, j)),
        fptr(c, pc)@.addr + c.pw * W <= usize::MAX,
{
    reveal(cinv);
    lemma_from_obj(c, h, j);
    let k = foff(h, j);
    let o = obj(h, j);
    assert forall|q: int| k <= q < k + size(h, j) implies (#[trigger] fp[(pc, q)]).is_init()
        && fp[(pc, q)].value() == wval(o, h.addr, q - k) by {
        assert(fkey(h, j, q - k) == (pc, q));
    }
    assert forall|t: int| 0 <= t < lay(o).size && #[trigger] o.words[t] is Raw implies
        wperm_ok(fp, (pc, k + t), fptr(c, pc), k + t) && fp[(pc, k + t)].is_init()
        && fp[(pc, k + t)].value() == raw(o.words[t]) by {
        assert(fp[(pc, k + t)].value() == wval(o, h.addr, (k + t) - k));
        assert(wperm_ok(fp, (pc, k + t), fptr(c, pc), k + t));
    }
    lemma_fs_room(c, pc);
    lemma_w();
    assert(fptr(c, pc)@.addr + c.pw * W <= usize::MAX) by (nonlinear_arith)
        requires fptr(c, pc)@.addr == fs(c, pc), fs(c, pc) + pbytes(c) < usize::MAX, pbytes(c) == c.pw * W;
}

/// The forwarding word of a copy at `(tp, tc)` fits a word.
pub proof fn lemma_fwd_addr(c: Ctx, tp: int, tc: int)
    requires fpages_ok(c), 0 <= tp < c.nf, 0 <= tc < c.pw,
    ensures fs(c, tp) + tc * W + 1 < usize::MAX,
{
    lemma_fs_room(c, tp);
    lemma_w();
    assert(tc * W < c.pw * W) by (nonlinear_arith) requires tc < c.pw, W > 0;
}

/// The copied objects after object `j` at `k` of the page `pc` walked up
/// to `e`: those of the evacuated pages and of `pc` up to `k + size`.
pub proof fn lemma_ds_step(c: Ctx, m: MCtx, h: H, mk: Mk, ev: Set<int>, ds: ISet<int>, pc: int, e: int, k: int, j: int)
    requires
        heap_ok(c, h), bits_ok(c, m, h, mk), 0 <= pc < c.nf, e <= k, pobj(h, mk, pc, j), foff(h, j) == k,
        forall|q: int| e <= q < k ==> !#[trigger] mbit(mk.mb, pc, q),
        forall|x: int| #[trigger] ds.contains(x) <==> marked(mk, x) && from(h, x) && (ev.contains(fpg(h, x)) || (fpg(h, x) == pc && foff(h, x) < e)),
    ensures
        forall|x: int| #[trigger] ds.insert(j).contains(x) <==> marked(mk, x) && from(h, x)
            && (ev.contains(fpg(h, x)) || (fpg(h, x) == pc && foff(h, x) < k + size(h, j))),
{
    lemma_from_obj(c, h, j);
    assert forall|x: int| #[trigger] ds.insert(j).contains(x) <==> marked(mk, x) && from(h, x)
        && (ev.contains(fpg(h, x)) || (fpg(h, x) == pc && foff(h, x) < k + size(h, j))) by {
        if x != j {
            assert(ds.insert(j).contains(x) == ds.contains(x));
            if ds.contains(x) {
                assert(marked(mk, x) && from(h, x) && (ev.contains(fpg(h, x)) || (fpg(h, x) == pc && foff(h, x) < e)));
            }
            if marked(mk, x) && from(h, x) && (ev.contains(fpg(h, x)) || (fpg(h, x) == pc && foff(h, x) < e))  {
                assert(ds.contains(x));
            }
            if marked(mk, x) && from(h, x) && !ev.contains(fpg(h, x)) && fpg(h, x) == pc && e <= foff(h, x) < k + size(h, j) {
                if foff(h, x) < k {
                    assert(mbit(mk.mb, fpg(h, x), foff(h, x)));
                } else if foff(h, x) == k {
                    assert(h.loc[x] == h.loc[j]);
                    lemma_one_obj(c, h, x, j);
                } else {
                    lemma_from_obj(c, h, x);
                    assert(fdisjoint(h, x, j));
                }
            }
        }
    }
}

/// At the end of the walk of page `pc` every marked object of it is copied.
pub proof fn lemma_ds_end(c: Ctx, m: MCtx, h: H, mk: Mk, ev: Set<int>, ds: ISet<int>, pc: int, e: int)
    requires
        heap_ok(c, h), bits_ok(c, m, h, mk), 0 <= pc < c.nf, 0 <= e,
        forall|q: int| e <= q < c.pw ==> !#[trigger] mbit(mk.mb, pc, q),
        forall|x: int| #[trigger] ds.contains(x) <==> marked(mk, x) && from(h, x) && (ev.contains(fpg(h, x)) || (fpg(h, x) == pc && foff(h, x) < e)),
    ensures
        forall|x: int| #[trigger] ds.contains(x) <==> marked(mk, x) && from(h, x) && ev.insert(pc).contains(fpg(h, x)),
{
    assert forall|x: int| #[trigger] ds.contains(x) <==> marked(mk, x) && from(h, x) && ev.insert(pc).contains(fpg(h, x)) by {
        if marked(mk, x) && from(h, x) && fpg(h, x) == pc && foff(h, x) >= e {
            lemma_from_obj(c, h, x);
            assert(mbit(mk.mb, fpg(h, x), foff(h, x)));
        }
    }
}

/// THE TARGET SWITCH: leaves target page `tp` at `tc` and moves to the
/// next candidate, which exists (at least two candidates from `tp` on).
pub fn switch_target(c: &Ctx, tused: *mut usize, l: &LCtx, tp: usize, ts: usize, tc: usize, tleft: usize,
                     Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>, Ghost(fp0): Ghost<Map<(int, int), PointsTo<usize>>>,
                     Ghost(tup0): Ghost<Map<int, PointsTo<usize>>>, Ghost(lw0): Ghost<Map<(int, int), PointsTo<usize>>>,
                     Ghost(s): Ghost<Cs>, Tracked(ro): Tracked<&Ro>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                     Tracked(lw): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                     Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                     Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>) -> (r: (usize, usize))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), c.pw % 32 == 0, lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
        einit(*c, h, mk, fp0, tup0, lw0),
        cinv(*c, h, mk, fp0, tup0, lw0, s, tp as int, tc as int, *old(fp), tused, *old(tup), *l, *old(lw)),
        tp < c.nf, ts == fs(*c, tp as int), 1 <= tc, tleft == cnt0(tup0, tp as int, c.nf as int), tleft >= 2,
    ensures
        cinv(*c, h, mk, fp0, tup0, lw0, cs_close(s, tp as int), r.0 as int, 0, *final(fp), tused, *final(tup), *l, *final(lw)),
        r.0 < c.nf, r.1 == fs(*c, r.0 as int), tleft - 1 == cnt0(tup0, r.0 as int, c.nf as int),
        stops(*final(tup), c.nf as int) == stops(*old(tup), c.nf as int) + tc,
{
    proof {
        lemma_cinv_facts(*c, h, mk, fp0, tup0, lw0, s, tp as int, tc as int, *fp, tused, *tup, *l, *lw);
        lemma_cnt_facts(*c, h, mk, fp0, tup0, lw0, s, tp as int, tc as int, *fp, tused, *tup, *l, *lw);
    }
    let tpage = c.base.with_addr(ts);
    proof { assert(tpage == fptr(*c, tp as int)); }
    let ghost fpa = *fp;
    let ghost tupa = *tup;
    let ghost lwa = *lw;
    close_target(c, tused, l, tp, tpage, tc, Tracked(ltp), Tracked(lw), Tracked(fp), Tracked(tup));
    let tp1 = next_cand(c, tused, l, tp + 1, Tracked(ltp), Tracked(&*lw), Tracked(&*tup));
    proof {
        lemma_next(*c, h, mk, fp0, tup0, lw0, s, tp as int, tc as int, fpa, tused, tupa, *tup, *l, lwa, *lw, tp1 as int);
        if tp1 == c.nf { assert(cnt0(tup0, c.nf as int, c.nf as int) == 0); }
        lemma_close(*c, h, mk, fp0, tup0, lw0, s, tp as int, tc as int, fpa, *fp, tused, tupa, *tup, *l, lwa, *lw, tp1 as int);
        lemma_stops_set(tupa, *tup, tp as int, c.nf as int);
    }
    let ts1 = ftab_at(c, tp1, Tracked(&ro.ftp));
    (tp1, ts1)
}

/// THE COPY OF ONE PAGE: walks the start bits of page `pi`; each marked
/// object goes to the current target's top, or to the next candidate's
/// word 0 if it does not fit (next fit); after its copy its first word gets
/// the copy's address. Requires the pre-check (`need_ok`): no undo.
pub fn copy_page(c: &Ctx, m: &MCtx, l: &LCtx, tused: *mut usize, pi: usize, lv: usize,
                 tp0: usize, ts0: usize, tc0: usize, tleft0: usize,
                 Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>, Ghost(fp0): Ghost<Map<(int, int), PointsTo<usize>>>,
                 Ghost(tup0): Ghost<Map<int, PointsTo<usize>>>, Ghost(lw0): Ghost<Map<(int, int), PointsTo<usize>>>,
                 Ghost(s0): Ghost<Cs>, Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                 Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                 Tracked(lw): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                 Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                 Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>) -> (r: (usize, usize, usize, usize, Ghost<Cs>))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), einit(*c, h, mk, fp0, tup0, lw0),
        cinv(*c, h, mk, fp0, tup0, lw0, s0, tp0 as int, tc0 as int, *old(fp), tused, *old(tup), *l, *old(lw)),
        s0.evp == s0.ev.insert(pi as int), !s0.ev.contains(pi as int),
        forall|x: int| #[trigger] s0.ds.contains(x) <==> marked(mk, x) && from(h, x) && s0.ev.contains(fpg(h, x)),
        pi < c.nf, lv == lsum(h, mk, pi as int, 0, c.pw as int),
        tp0 < c.nf, ts0 == fs(*c, tp0 as int), tleft0 == cnt0(tup0, tp0 as int, c.nf as int), need_ok(lv as int, c.pw as int, tleft0 as int),
        stops(*old(tup), c.nf as int) + tc0 == esum(h, mk, c.pw as int, tup0, s0.ev, c.nf as int),
    ensures
        cinv(*c, h, mk, fp0, tup0, lw0, r.4@, r.0 as int, r.2 as int, *final(fp), tused, *final(tup), *l, *final(lw)),
        r.4@.ev == s0.ev, r.4@.evp == s0.evp,
        forall|x: int| #[trigger] r.4@.ds.contains(x) <==> marked(mk, x) && from(h, x) && s0.evp.contains(fpg(h, x)),
        r.0 < c.nf, r.1 == fs(*c, r.0 as int), r.3 == cnt0(tup0, r.0 as int, c.nf as int),
        stops(*final(tup), c.nf as int) + r.2 == esum(h, mk, c.pw as int, tup0, s0.ev, c.nf as int) + lv,
{
    let ghost p = pi as int;
    proof { lemma_fs_room(*c, p); lemma_w(); }
    let ps = ftab_at(c, pi, Tracked(&ro.ftp));
    let ms = mtab_at(c, m, pi, Tracked(mtp));
    let page = c.base.with_addr(ps);
    proof { assert(page == fptr(*c, p)); lemma_pair_start(tc0 as int, c.pw as int); }
    let mut e: usize = 0;
    let mut tp = tp0;
    let mut ts = ts0;
    let mut tc = tc0;
    let mut tleft = tleft0;
    let ghost mut w: int = 0;
    let ghost mut a: int = 0;
    let ghost mut cs = s0;
    loop
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
            lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), einit(*c, h, mk, fp0, tup0, lw0),
            pi < c.nf, p == pi as int, ps == fs(*c, p), ms == m.mss@[p], page == fptr(*c, p),
            s0.evp == s0.ev.insert(p), !s0.ev.contains(p), lv == lsum(h, mk, p, 0, c.pw as int),
            need_ok(lv as int, c.pw as int, tleft0 as int),
            cinv(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, *fp, tused, *tup, *l, *lw),
            cs.ev == s0.ev, cs.evp == s0.evp,
            forall|x: int| #[trigger] cs.ds.contains(x) <==> marked(mk, x) && from(h, x)
                && (s0.ev.contains(fpg(h, x)) || (fpg(h, x) == p && foff(h, x) < e)),
            e <= c.pw - 1, w == lsum(h, mk, p, 0, e as int),
            tp < c.nf, ts == fs(*c, tp as int), tleft == cnt0(tup0, tp as int, c.nf as int),
            a >= 0, tleft + a == tleft0, pair_ok(a, tc as int, w, c.pw as int),
            stops(*tup, c.nf as int) + tc == esum(h, mk, c.pw as int, tup0, s0.ev, c.nf as int) + w,
        ensures
            forall|q: int| e <= q < c.pw ==> !#[trigger] mbit(mk.mb, p, q),
        decreases c.pw - e,
    {
        let k = next_marked(c, m, pi, ms, e, Tracked(mb));
        if k >= c.pw {
            break;
        }
        let ghost j = lemma_bit_at(*c, *m, h, mk, p, k as int);
        proof {
            assert(!cs.ds.contains(j));
            lemma_src(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, *fp, tused, *tup, *l, *lw, p, j);
            lemma_lsum_nonneg(*c, h, mk, p, 0, e as int);
        }
        let (sz, _lo, _hi) = obj_layout(c, page, k, Ghost(p), Tracked(&*fp), Ghost(obj(h, j)), Ghost(c.pw as int), Tracked(&ro.ctp));
        proof {
            lemma_lsum_step(*c, *m, h, mk, p, e as int, k as int, j);
            lemma_lsum_mono(*c, h, mk, p, k + sz, c.pw as int);
            lemma_cinv_facts(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, *fp, tused, *tup, *l, *lw);
        }
        let ghost sw = c.pw - 1 - tc < sz;
        if c.pw - 1 - tc < sz {
            proof { lemma_pair_switch(a, tc as int, w, sz as int, c.pw as int, lv as int, tleft0 as int); }
            let (tp1, ts1) = switch_target(c, tused, l, tp, ts, tc, tleft, Ghost(h), Ghost(mk), Ghost(fp0), Ghost(tup0), Ghost(lw0),
                                           Ghost(cs), Tracked(ro), Tracked(ltp), Tracked(lw), Tracked(fp), Tracked(tup));
            proof {
                cs = cs_close(cs, tp as int);
                a = a + 1;
            }
            tp = tp1;
            ts = ts1;
            tc = 0;
            tleft = tleft - 1;
        } else {
            proof { lemma_pair_step(a, tc as int, w, sz as int, c.pw as int); }
        }
        let tpage = c.base.with_addr(ts);
        proof {
            assert(tpage == fptr(*c, tp as int));
            lemma_cinv_facts(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, *fp, tused, *tup, *l, *lw);
            assert(cs.evp.contains(p));
            lemma_fwd_addr(*c, tp as int, tc as int);
            lemma_src(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, *fp, tused, *tup, *l, *lw, p, j);
        }
        let ghost fpb = *fp;
        copy_run(c, page, pi, k, tpage, tp, tc, sz, Tracked(fp));
        let ghost fp1 = *fp;
        let d = ts + tc * W + 1;
        wr_pg(c, page, pi, k, d, Tracked(fp));
        proof {
            assert forall|q: int| tc <= q < tc + sz implies (#[trigger] fp[(tp as int, q)]).is_init()
                && fp[(tp as int, q)].value() == fpb[(p, q - tc + k)].value() by {
                assert(fp[(tp as int, q)] == fp1[(tp as int, q)]);
            }
            assert forall|key: (int, int)| !(key.0 == tp && tc <= key.1 < tc + sz) && key != (p, k as int) implies
                #[trigger] fp[key] == fpb[key] by {
                assert(fp[key] == fp1[key]);
            }
            assert(put_words(*c, fpb, *fp, p, k as int, tp as int, tc as int, sz as int));
            lemma_put(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, fpb, *fp, tused, *tup, *l, *lw, p, j);
            lemma_ds_step(*c, *m, h, mk, s0.ev, cs.ds, p, e as int, k as int, j);
            cs = cs_put(cs, j, tp as int, tc as int);
            w = w + sz;
        }
        e = k + sz;
        tc = tc + sz;
    }
    proof {
        lemma_ds_end(*c, *m, h, mk, s0.ev, cs.ds, p, e as int);
        lemma_lsum_end(*c, *m, h, mk, p, e as int);
    }
    (tp, ts, tc, tleft, Ghost(cs))
}

// ---------------------------------------------------------------------------
// The page loop and the copy pass.

/// A page the walk takes (non-zero top, first line word at most `pw - 1`,
/// not yet evacuated) is a kept page of the sweep: its first line word its
/// live words.
pub proof fn lemma_sel(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                       lw0: Map<(int, int), PointsTo<usize>>, s: Cs, tp: int, tc: int,
                       fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                       l: LCtx, lw: Map<(int, int), PointsTo<usize>>, p: int)
    requires
        cinv(c, h, mk, fp0, tup0, lw0, s, tp, tc, fp, tused, tup, l, lw), ctx_ok(c),
        0 <= p < c.nf, !s.ev.contains(p), tup[p].value() != 0, kword(lw, p) <= c.pw - 1,
    ensures
        !s.tg.contains(p), p != tp, tup0[p].value() != 0, kword(lw, p) == kword(lw0, p),
{
    reveal(cinv);
}

/// The pages before `tp`, no candidates after the sweep, do not count.
pub proof fn lemma_first_cand(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, tup0: Map<int, PointsTo<usize>>,
                              lw0: Map<(int, int), PointsTo<usize>>, tp: int)
    requires
        ctx_ok(c), einit(c, h, mk, fp0, tup0, lw0), 0 <= tp <= c.nf,
        forall|p: int| 0 <= p < tp ==> !(#[trigger] tup0[p].value() == 0 && kword(lw0, p) != EV_MARK),
    ensures
        cnt0(tup0, 0, c.nf as int) == cnt0(tup0, tp, c.nf as int),
{
    assert forall|p: int| 0 <= p < tp implies #[trigger] tup0[p].value() != 0 by {
        assert(swept(c, h, mk, fp0, p, tup0[p].value() as int));
        assert(kword(lw0, p) <= tup0[p].value());
        assert(!(tup0[p].value() == 0 && kword(lw0, p) != EV_MARK));
    }
    lemma_cnt0_skip(tup0, 0, tp, c.nf as int);
}

/// Writes entry `p` of `tused`.
pub fn tset(c: &Ctx, tused: *mut usize, p: usize, v: usize, Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>)
    requires ctx_ok(*c), tperm(*c, tused, *old(tup)), p < c.nf,
    ensures
        tperm(*c, tused, *final(tup)), final(tup)[p as int].value() == v,
        forall|q: int| q != p ==> #[trigger] final(tup)[q] == old(tup)[q],
{
    proof {
        lemma_w();
        assert(wperm_ok(*tup, p as int, tused, p as int));
        assert(p * W <= c.nf * W) by (nonlinear_arith) requires p <= c.nf, W > 0;
    }
    let ghost tup0 = *tup;
    wr(tused, p, v, Ghost(p as int), Tracked(tup));
    proof {
        assert forall|q: int| #![trigger wperm_ok(*tup, q, tused, q)] #![trigger tup[q]]
            0 <= q < c.nf implies wperm_ok(*tup, q, tused, q) && tup[q].is_init() by {
            assert(wperm_ok(tup0, q, tused, q));
        }
    }
}

/// THE PAGE LOOP: in table order, every page with live words (`lv` in its
/// first line word, not 0: so its top is not 0) whose occupancy bucket
/// (`lv * 64 / (pw - 1)`) is below `bstar`, or equal while `rest` lasts, is
/// evacuated, while targets remain and the pre-check holds. Returns the
/// target and its top, and the words moved (the sweep's sum of the tops
/// with the evacuated pages' live words instead of their tops is the sum of
/// the tops plus the target's; nothing changed if no word moved).
pub fn ev_pages(c: &Ctx, m: &MCtx, l: &LCtx, tused: *mut usize, bstar: usize, rest0: usize,
                tp0: usize, ts0: usize, tleft0: usize,
                Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>, Ghost(fp0): Ghost<Map<(int, int), PointsTo<usize>>>,
                Ghost(tup0): Ghost<Map<int, PointsTo<usize>>>, Ghost(lw0): Ghost<Map<(int, int), PointsTo<usize>>>,
                Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                Tracked(lw): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>) -> (r: (usize, usize, usize, Ghost<Cs>))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
        c.nf >= 1,
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), einit(*c, h, mk, fp0, tup0, lw0),
        cinv(*c, h, mk, fp0, tup0, lw0, cs_init(h), tp0 as int, 0, *old(fp), tused, *old(tup), *l, *old(lw)),
        tleft0 == cnt0(tup0, tp0 as int, c.nf as int), tp0 < c.nf ==> ts0 == fs(*c, tp0 as int),
        stops(*old(tup), c.nf as int) == esum(h, mk, c.pw as int, tup0, Set::<int>::empty(), c.nf as int),
    ensures
        cinv(*c, h, mk, fp0, tup0, lw0, r.3@, r.0 as int, r.1 as int, *final(fp), tused, *final(tup), *l, *final(lw)),
        r.3@.evp == r.3@.ev,
        forall|x: int| #[trigger] r.3@.ds.contains(x) <==> marked(mk, x) && from(h, x) && r.3@.ev.contains(fpg(h, x)),
        stops(*final(tup), c.nf as int) + r.1 == esum(h, mk, c.pw as int, tup0, r.3@.ev, c.nf as int),
        r.2 == 0 ==> r.3@ == cs_init(h) && r.1 == 0
            && *final(fp) == *old(fp) && *final(tup) == *old(tup) && *final(lw) == *old(lw),
{
    let cap = c.pw - 1;
    let mut p: usize = 0;
    let mut tp = tp0;
    let mut ts = ts0;
    let mut tc: usize = 0;
    let mut tleft = tleft0;
    let mut rest = rest0;
    let mut wm: usize = 0;
    let ghost mut cs = cs_init(h);
    let ghost fpi = *fp;
    let ghost tupi = *tup;
    let ghost lwi = *lw;
    proof { lemma_pages_words(*c, c.nf - 1); }
    while p < c.nf && tp < c.nf
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
            lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), einit(*c, h, mk, fp0, tup0, lw0),
            cap == c.pw - 1, c.nf * c.pw < usize::MAX, p <= c.nf, wm <= p * cap,
            cinv(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, *fp, tused, *tup, *l, *lw),
            cs.evp == cs.ev,
            forall|x: int| #[trigger] cs.ds.contains(x) <==> marked(mk, x) && from(h, x) && cs.ev.contains(fpg(h, x)),
            forall|q: int| #[trigger] cs.ev.contains(q) ==> q < p,
            tleft == cnt0(tup0, tp as int, c.nf as int), tp < c.nf ==> ts == fs(*c, tp as int),
            stops(*tup, c.nf as int) + tc == esum(h, mk, c.pw as int, tup0, cs.ev, c.nf as int),
            wm == 0 ==> cs == cs_init(h) && tc == 0 && *fp == fpi && *tup == tupi && *lw == lwi,
        decreases c.nf - p,
    {
        proof {
            lemma_cinv_facts(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, *fp, tused, *tup, *l, *lw);
            lemma_w();
            assert((p + 1) * cap <= c.nf * c.pw) by (nonlinear_arith) requires p + 1 <= c.nf, cap < c.pw;
            assert((p + 1) * cap == p * cap + cap) by (nonlinear_arith);
            assert(p * cap <= (p + 1) * cap) by (nonlinear_arith);
        }
        let lv = kw_rd(c, l, p, Tracked(ltp), Tracked(&*lw));
        let mut take = false;
        // `cap != 0 && c.pw != 0` always holds (proved); the tests let the
        // compiler drop the division checks (no panic path: check.sh nopanic).
        // `lv != 0`: a page with live words, so its top is not 0
        // (`lemma_sel_lv`), and every evacuated page moves a word.
        if lv != 0 && lv <= cap && cap != 0 && c.pw != 0 {
            proof {
                assert(lv * 64 <= cap * 64) by (nonlinear_arith) requires lv <= cap;
            }
            let bk = lv * 64 / cap;
            take = !(bk > bstar || (bk == bstar && lv > rest));
            if take {
                if 2 * lv / c.pw + 2 > tleft {
                    break;
                }
                if bk == bstar {
                    rest = rest - lv;
                }
            }
        }
        if take {
            proof {
                assert(!cs.ev.contains(p as int));
                lemma_sel_lv(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, *fp, tused, *tup, *l, *lw, p as int);
                lemma_sel(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, *fp, tused, *tup, *l, *lw, p as int);
                reveal(need_ok);
                lemma_enter(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, *fp, tused, *tup, *l, *lw, p as int);
            }
            let (tp1, ts1, tc1, tleft1, Ghost(cs1)) = copy_page(c, m, l, tused, p, lv, tp, ts, tc, tleft,
                Ghost(h), Ghost(mk), Ghost(fp0), Ghost(tup0), Ghost(lw0), Ghost(cs_enter(cs, p as int)),
                Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(ltp), Tracked(lw), Tracked(fp), Tracked(tup));
            proof {
                lemma_cinv_facts(*c, h, mk, fp0, tup0, lw0, cs1, tp1 as int, tc1 as int, *fp, tused, *tup, *l, *lw);
                lemma_cnt_facts(*c, h, mk, fp0, tup0, lw0, cs1, tp1 as int, tc1 as int, *fp, tused, *tup, *l, *lw);
                assert(cs1.evp.contains(p as int) && !cs1.ev.contains(p as int));
            }
            let ghost lwa = *lw;
            let ghost tupa = *tup;
            kw_wr(c, l, p, EV_MARK, Tracked(ltp), Tracked(lw));
            tset(c, tused, p, 0, Tracked(tup));
            proof {
                lemma_done(*c, h, mk, fp0, tup0, lw0, cs1, tp1 as int, tc1 as int, *fp, tused, tupa, *tup, *l, lwa, *lw, p as int);
                lemma_stops_set(tupa, *tup, p as int, c.nf as int);
                lemma_esum_ins(h, mk, c.pw as int, tup0, cs.ev, p as int, c.nf as int);
                assert(cs_done(cs1, p as int).ev == cs.ev.insert(p as int));
                cs = cs_done(cs1, p as int);
            }
            tp = tp1;
            ts = ts1;
            tc = tc1;
            tleft = tleft1;
            wm = wm + lv;
        }
        p = p + 1;
    }
    (tp, tc, wm, Ghost(cs))
}

/// What the evacuation takes: the swept heap (every page swept, its top in
/// `tused`), the marked objects' old words in place, each page's live words
/// in its first line word (`evsweep::sweep_lv`).
pub open spec fn ev_pre(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize,
                        tup: Map<int, PointsTo<usize>>, l: LCtx, lw: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& fshape(c, fp)
    &&& forall|j: int, k: int| #[trigger] marked(mk, j) && from(h, j) && 0 <= k < size(h, j) ==>
            (#[trigger] fp[fkey(h, j, k)]).is_init() && fp[fkey(h, j, k)].value() == wval(obj(h, j), h.addr, k)
    &&& tperm(c, tused, tup)
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] swept(c, h, mk, fp, p, tup[p].value() as int)
    &&& lshape(c, l, lw)
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] kword(lw, p) == lsum(h, mk, p, 0, c.pw as int)
            && lsum(h, mk, p, 0, c.pw as int) <= tup[p].value()
}

/// THE COPY PASS (stage E2): chooses the pages to evacuate (the lowest
/// occupancy buckets within `budget` words, the targets' room and
/// `maxocc` %) and copies their marked objects to the target pages, each
/// evacuated object's first word its forwarding word. Returns the words
/// moved, the evacuated pages, the placement and the target pages; ensures
/// `evshared::ev_copied` (the update pass's precondition) and `sel_ok`, the
/// live words at most the sum of the new tops (`swlive`, as the sweep), and
/// that nothing changed if no word moved (no page evacuated, no target).
pub fn evacuate(c: &Ctx, m: &MCtx, l: &LCtx, tused: *mut usize, budget: usize, maxocc: usize,
                Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
                Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                Tracked(lw): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>)
                -> (r: (usize, Ghost<Set<int>>, Ghost<Map<int, (int, int)>>, Ghost<Set<int>>))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb, mbk_ok(h, mk),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), c.nf >= 1,
        ev_pre(*c, h, mk, *old(fp), tused, *old(tup), *l, *old(lw)),
    ensures
        ev_copied(*c, h, mk, r.1@, r.2@, r.3@, *final(fp), tused, *final(tup), *l, *final(lw)),
        sel_ok(*c, *old(tup), r.1@, r.3@),
        tlive(h, mk, c.pw as int, c.nf as int) <= stops(*final(tup), c.nf as int),
        stops(*final(tup), c.nf as int) <= c.nf * (c.pw - 1),
        r.0 == 0 ==> r.1@ == Set::<int>::empty() && r.3@ == Set::<int>::empty()
            && *final(fp) == *old(fp) && *final(tup) == *old(tup) && *final(lw) == *old(lw),
{
    let ghost fp0 = *fp;
    let ghost tup0 = *tup;
    let ghost lw0 = *lw;
    proof {
        assert forall|p: int| 0 <= p < c.nf implies #[trigger] kword(lw0, p) <= c.pw - 1 by {
            assert(swept(*c, h, mk, fp0, p, tup0[p].value() as int));
        }
        assert forall|p: int| 0 <= p < c.nf implies lsum(h, mk, p, 0, c.pw as int) <= #[trigger] tup0[p].value() by {
            assert(kword(lw0, p) == lsum(h, mk, p, 0, c.pw as int));
        }
        lemma_esum_empty(h, mk, c.pw as int, tup0, c.nf as int);
    }
    if budget == 0 || c.nf < 2 {
        proof {
            lemma_cinv_init(*c, h, mk, fp0, tup0, lw0, tused, *l, c.nf as int);
            lemma_final(*c, h, mk, fp0, tup0, lw0, cs_init(h), c.nf as int, fp0, tused, tup0, *l, lw0);
            lemma_ev_count(*c, h, mk, Set::<int>::empty(), h.loc, Set::<int>::empty(), fp0, tused, tup0, *l, lw0, tup0);
        }
        return (0, Ghost(Set::empty()), Ghost(h.loc), Ghost(Set::empty()));
    }
    let (hist, nt) = ev_hist(c, tused, l, Tracked(ltp), Tracked(&*lw), Tracked(&*tup));
    let (bstar, rest) = ev_thresh(c, &hist, nt, budget, maxocc);
    let tp = next_cand(c, tused, l, 0, Tracked(ltp), Tracked(&*lw), Tracked(&*tup));
    let ts = if tp < c.nf { ftab_at(c, tp, Tracked(&ro.ftp)) } else { 0 };
    proof {
        lemma_first_cand(*c, h, mk, fp0, tup0, lw0, tp as int);
        if tp < c.nf { assert(kword(lw0, tp as int) <= c.pw - 1); }
        lemma_cinv_init(*c, h, mk, fp0, tup0, lw0, tused, *l, tp as int);
    }
    let (tp, tc, wm, Ghost(cs)) = ev_pages(c, m, l, tused, bstar, rest, tp, ts, nt, Ghost(h), Ghost(mk), Ghost(fp0), Ghost(tup0), Ghost(lw0),
                                           Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(ltp), Tracked(lw), Tracked(fp), Tracked(tup));
    let ghost mut csf = cs;
    if tc > 0 {
        proof { lemma_cinv_facts(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, *fp, tused, *tup, *l, *lw); }
        let tpage = c.base.with_addr(ftab_at(c, tp, Tracked(&ro.ftp)));
        proof { assert(tpage == fptr(*c, tp as int)); }
        let ghost fpa = *fp;
        let ghost tupa = *tup;
        let ghost lwa = *lw;
        close_target(c, tused, l, tp, tpage, tc, Tracked(ltp), Tracked(lw), Tracked(fp), Tracked(tup));
        proof {
            lemma_cnt_facts(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, fpa, tused, tupa, *l, lwa);
            lemma_close(*c, h, mk, fp0, tup0, lw0, cs, tp as int, tc as int, fpa, *fp, tused, tupa, *tup, *l, lwa, *lw, c.nf as int);
            csf = cs_close(cs, tp as int);
            lemma_final(*c, h, mk, fp0, tup0, lw0, csf, c.nf as int, *fp, tused, *tup, *l, *lw);
            lemma_stops_set(tupa, *tup, tp as int, c.nf as int);
            lemma_ev_count(*c, h, mk, csf.ev, csf.pl, csf.tg, *fp, tused, *tup, *l, *lw, tup0);
        }
    } else {
        proof {
            lemma_final(*c, h, mk, fp0, tup0, lw0, cs, tp as int, *fp, tused, *tup, *l, *lw);
            lemma_ev_count(*c, h, mk, cs.ev, cs.pl, cs.tg, *fp, tused, *tup, *l, *lw, tup0);
        }
    }
    (wm, Ghost(csf.ev), Ghost(csf.pl), Ghost(csf.tg))
}

} // verus!
