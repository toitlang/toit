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

//! The sweep of the non-compacting full collection (SWEEP.md). After the
//! in-place trace (`itrace::trace_ip`: the mark bits are exactly the start
//! words of the marked objects, `mark::bits_ok`), every page keeps its
//! marked objects where they are; every other word below the page's new
//! top (the end of its last marked object, 0 for a page without one)
//! becomes a one-word filler (`tail::filler_word`, the C++
//! `FreeListRegion::single_free_word_header()`), and the word at the new
//! top the zero sentinel. A page whose new top is 0 holds no object and
//! goes back to the caller.
//!
//! Proved here: the sweep of one page (`sweep_page`) and of every page
//! (`sweep_pages`), and that the swept pages are tiled by the marked
//! objects and one-word fillers up to their new tops, as the next minor
//! collection's card scan needs (`lemma_swept_otiled`, the counterpart of
//! `tiling::lemma_kept_otiled` for the compacting collection).

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::copy::*;
use crate::mark::*;
use crate::tail::*;
use crate::gscan::*;
use crate::tiling::*;
use crate::places::*;
use crate::swlive::*;

verus! {

/// Marked from-space object `j` lies on page `p`.
pub open spec fn pobj(h: H, mk: Mk, p: int, j: int) -> bool {
    marked(mk, j) && from(h, j) && fpg(h, j) == p
}

/// Word `q` of page `p` is a word of a marked from-space object.
pub open spec fn mcov(h: H, mk: Mk, p: int, q: int) -> bool {
    exists|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) <= q < foff(h, j) + size(h, j)
}

/// Below the new top a word is a marked object's or a one-word filler.
pub open spec fn swq(h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, p: int, q: int) -> bool {
    mcov(h, mk, p, q) || filler(fp, p, q)
}

/// The marked objects of page `p` have their words in `fp` (the part of
/// `model::from_ok` the sweep of page `p` needs).
pub open spec fn pwords(h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, p: int) -> bool {
    forall|j: int, k: int| #[trigger] pobj(h, mk, p, j) && 0 <= k < size(h, j) ==>
        (#[trigger] fp[fkey(h, j, k)]).is_init() && fp[fkey(h, j, k)].value() == wval(obj(h, j), h.addr, k)
}

/// Sweeping page `p` changed no word of another page and no word of a
/// marked object, and kept the permissions of every page word.
pub open spec fn pframe(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, fp: Map<(int, int), PointsTo<usize>>, p: int) -> bool {
    &&& fshape(c, fp)
    &&& forall|key: (int, int)| key.0 != p ==> #[trigger] fp[key] == fp0[key]
    &&& forall|q: int| #[trigger] mcov(h, mk, p, q) ==> fp[(p, q)] == fp0[(p, q)]
}

/// THE SWEPT PAGE: the new top `e` is below the sentinel word and holds
/// the zero sentinel, every marked object of the page ends at or below it,
/// and below it every word is a marked object's or a one-word filler.
pub open spec fn swept(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, p: int, e: int) -> bool {
    &&& 0 <= e <= c.pw - 1
    &&& fp[(p, e)].is_init() && fp[(p, e)].value() == 0
    &&& forall|j: int| #[trigger] pobj(h, mk, p, j) ==> foff(h, j) + size(h, j) <= e
    &&& forall|q: int| 0 <= q < e ==> #[trigger] swq(h, mk, fp, p, q)
}

/// Writes one-word fillers over the words `[a, b)` of page `pi`.
pub fn fill_run(c: &Ctx, page: *mut usize, pi: usize, a: usize, b: usize,
                Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), fshape(*c, *old(fp)), pi < c.nf, page == fptr(*c, pi as int), a <= b <= c.pw,
    ensures
        fshape(*c, *final(fp)),
        forall|key: (int, int)| !(key.0 == pi && a <= key.1 < b) ==> #[trigger] final(fp)[key] == old(fp)[key],
        forall|q: int| a <= q < b ==> #[trigger] filler(*final(fp), pi as int, q),
{
    proof { lemma_fs_room(*c, pi as int); lemma_w(); }
    let ghost fp0 = *fp;
    let mut q = a;
    while q < b
        invariant
            ctx_ok(*c), fpages_ok(*c), fshape(*c, *fp), pi < c.nf, page == fptr(*c, pi as int), a <= q <= b, b <= c.pw,
            fs(*c, pi as int) + pbytes(*c) < usize::MAX,
            forall|key: (int, int)| !(key.0 == pi && a <= key.1 < q) ==> #[trigger] fp[key] == fp0[key],
            forall|q2: int| a <= q2 < q ==> #[trigger] filler(*fp, pi as int, q2),
        decreases b - q,
    {
        proof {
            assert(wperm_ok(*fp, (pi as int, q as int), fptr(*c, pi as int), q as int));
            assert(q * W <= c.pw * W) by (nonlinear_arith) requires q <= c.pw, W > 0;
            assert(page@.addr == fs(*c, pi as int));
        }
        let ghost fp1 = *fp;
        let fw: usize = usize::MAX - 107;
        wr(page, q, fw, Ghost((pi as int, q as int)), Tracked(fp));
        proof {
            assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw implies #[trigger] wperm_ok(*fp, (i, k), fptr(*c, i), k) by {
                assert(wperm_ok(fp1, (i, k), fptr(*c, i), k));
            }
            assert forall|q2: int| a <= q2 < q + 1 implies #[trigger] filler(*fp, pi as int, q2) by {
                if q2 < q { assert(filler(fp1, pi as int, q2)); assert(fp[(pi as int, q2)] == fp1[(pi as int, q2)]); }
            }
        }
        q = q + 1;
    }
}

/// The next marked object of a page: a set bit at `k` is the start of a
/// marked object of the page, which no other marked object overlaps.
proof fn lemma_bit_obj(c: Ctx, m: MCtx, h: H, mk: Mk, pi: int, k: int) -> (j: int)
    requires ctx_ok(c), heap_ok(c, h), bits_ok(c, m, h, mk), 0 <= pi < c.nf, 0 <= k < c.pw, mbit(mk.mb, pi, k),
    ensures pobj(h, mk, pi, j), foff(h, j) == k, 1 <= size(h, j), k + size(h, j) <= c.pw - 1,
{
    let j = choose|j: int| #[trigger] from(h, j) && h.loc[j] == (pi, k);
    assert(from(h, j) && h.loc[j] == (pi, k));
    assert(mbit(mk.mb, fpg(h, j), foff(h, j)));
    lemma_from_obj(c, h, j);
    j
}

/// THE SWEEP OF ONE PAGE: walks the page's mark bits; the words before
/// each marked object (after the previous one) become fillers; returns the
/// new top, after which it writes the zero sentinel, and the page's live
/// words (`places::lsum`: the sum of its marked objects' sizes; SWEEP.md
/// stage S1, `swlive`).
#[cfg_attr(feature = "mark-scan", allow(unreachable_code))]
pub fn sweep_page(c: &Ctx, m: &MCtx, pi: usize, Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
                  Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                  Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>,
                  Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>) -> (r: (usize, usize))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
        fshape(*c, *old(fp)), pwords(h, mk, *old(fp), pi as int), pi < c.nf,
    ensures
        pframe(*c, h, mk, *old(fp), *final(fp), pi as int),
        swept(*c, h, mk, *final(fp), pi as int, r.0 as int),
        r.1 <= r.0, r.1 == lsum(h, mk, pi as int, 0, c.pw as int),
{
    // With the crate feature `mark-scan` (hosts): the next marked object
    // from the bits alone (`swscan::sweep_page_d`, TIME.md).
    #[cfg(feature = "mark-scan")]
    {
        return crate::swscan::sweep_page_d(c, m, pi, Ghost(h), Ghost(mk), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(fp));
    }
    let ghost fp0 = *fp;
    let ghost p = pi as int;
    proof { lemma_fs_room(*c, p); lemma_w(); }
    let s = ftab_at(c, pi, Tracked(&ro.ftp));
    let ms = mtab_at(c, m, pi, Tracked(mtp));
    let page = c.base.with_addr(s);
    proof { assert(page == fptr(*c, p)); }
    let mut e: usize = 0;
    let mut lv: usize = 0;
    loop
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
            mctx_ok(*c, *m), bits_ok(*c, *m, h, mk), *mb == mk.mb, pi < c.nf, p == pi as int,
            s == fs(*c, p), ms == m.mss@[p], page == fptr(*c, p), fs(*c, p) + pbytes(*c) < usize::MAX,
            pwords(h, mk, fp0, p),
            e <= c.pw - 1,
            lv <= e, lv == lsum(h, mk, p, 0, e as int),
            pframe(*c, h, mk, fp0, *fp, p),
            forall|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) < e ==> foff(h, j) + size(h, j) <= e,
            forall|q: int| 0 <= q < e ==> #[trigger] swq(h, mk, *fp, p, q),
        ensures
            forall|q: int| e <= q < c.pw ==> !#[trigger] mbit(mk.mb, p, q),
        decreases c.pw - e,
    {
        let k = next_marked(c, m, pi, ms, e, Tracked(mb));
        if k >= c.pw {
            break;
        }
        let ghost j = lemma_bit_obj(*c, *m, h, mk, p, k as int);
        let ghost fp1 = *fp;
        // No marked object has a word in [e, k).
        proof {
            assert forall|q: int| e <= q < k implies !#[trigger] mcov(h, mk, p, q) by {
                if mcov(h, mk, p, q) {
                    let j2 = choose|j2: int| #[trigger] pobj(h, mk, p, j2) && foff(h, j2) <= q < foff(h, j2) + size(h, j2);
                    if foff(h, j2) >= e {
                        assert(mbit(mk.mb, fpg(h, j2), foff(h, j2)));
                    }
                }
            }
        }
        fill_run(c, page, pi, e, k, Tracked(fp));
        let ghost o = obj(h, j);
        proof {
            lemma_from_obj(*c, h, j);
            assert forall|key: (int, int)| key.0 != p implies #[trigger] fp[key] == fp0[key] by {
                assert(fp[key] == fp1[key]);
            }
            assert forall|q: int| #[trigger] mcov(h, mk, p, q) implies fp[(p, q)] == fp0[(p, q)] by {
                assert(!(e <= q < k));
                assert(fp[(p, q)] == fp1[(p, q)]);
            }
            // The raw words of `j` are where `obj_layout` reads them.
            assert forall|t: int| 0 <= t < lay(o).size && #[trigger] o.words[t] is Raw implies
                wperm_ok(*fp, (p, k + t), page, k + t) && fp[(p, k + t)].is_init()
                && fp[(p, k + t)].value() == raw(o.words[t]) by {
                assert(fkey(h, j, t) == (p, k + t));
                assert(fp0[fkey(h, j, t)].is_init() && fp0[fkey(h, j, t)].value() == wval(o, h.addr, t));
                assert(mcov(h, mk, p, k + t));
                assert(wperm_ok(*fp, (p, k + t), fptr(*c, p), k + t));
            }
            assert(page@.addr + c.pw * W <= usize::MAX) by (nonlinear_arith)
                requires page@.addr == fs(*c, p), fs(*c, p) + pbytes(*c) < usize::MAX, pbytes(*c) == c.pw * W;
        }
        let (sz, _lo, _hi) = obj_layout(c, page, k, Ghost(p), Tracked(&*fp), Ghost(o), Ghost(c.pw as int), Tracked(&ro.ctp));
        let ghost e0 = e as int;
        proof { lemma_lsum_step(*c, *m, h, mk, p, e0, k as int, j); }
        e = k + sz;
        lv = lv + sz;
        proof {
            assert(sz == size(h, j));
            assert forall|j2: int| #[trigger] pobj(h, mk, p, j2) && foff(h, j2) < e implies foff(h, j2) + size(h, j2) <= e by {
                if j2 != j && foff(h, j2) >= e0 {
                    assert(fdisjoint(h, j, j2));
                    if foff(h, j2) < k { assert(mbit(mk.mb, fpg(h, j2), foff(h, j2))); }
                }
            }
            assert forall|q: int| 0 <= q < e implies #[trigger] swq(h, mk, *fp, p, q) by {
                if q < e0 {
                    assert(swq(h, mk, fp1, p, q));
                    assert(fp[(p, q)] == fp1[(p, q)]);
                } else if q >= k {
                    assert(pobj(h, mk, p, j) && foff(h, j) <= q < foff(h, j) + size(h, j));
                }
            }
        }
    }
    // The new top: no marked object has a word there.
    proof {
        lemma_lsum_end(*c, *m, h, mk, p, e as int);
        assert forall|j: int| #[trigger] pobj(h, mk, p, j) implies foff(h, j) + size(h, j) <= e by {
            lemma_from_obj(*c, h, j);
            if foff(h, j) >= e { assert(mbit(mk.mb, fpg(h, j), foff(h, j))); }
        }
        assert(!mcov(h, mk, p, e as int));
        assert(wperm_ok(*fp, (p, e as int), fptr(*c, p), e as int));
        assert(e * W <= c.pw * W) by (nonlinear_arith) requires e <= c.pw, W > 0;
    }
    let ghost fp2 = *fp;
    wr(page, e, 0, Ghost((p, e as int)), Tracked(fp));
    proof {
        assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw implies #[trigger] wperm_ok(*fp, (i, k), fptr(*c, i), k) by {
            assert(wperm_ok(fp2, (i, k), fptr(*c, i), k));
        }
        assert forall|key: (int, int)| key.0 != p implies #[trigger] fp[key] == fp0[key] by {
            assert(fp[key] == fp2[key]);
        }
        assert forall|q: int| #[trigger] mcov(h, mk, p, q) implies fp[(p, q)] == fp0[(p, q)] by {
            assert(q != e);
            assert(fp[(p, q)] == fp2[(p, q)]);
        }
        assert forall|q: int| 0 <= q < e implies #[trigger] swq(h, mk, *fp, p, q) by {
            assert(swq(h, mk, fp2, p, q));
            assert(fp[(p, q)] == fp2[(p, q)]);
        }
    }
    (e, lv)
}

/// A swept page stays swept when none of its words changes.
pub proof fn lemma_swept_frame(c: Ctx, h: H, mk: Mk, fp1: Map<(int, int), PointsTo<usize>>, fp2: Map<(int, int), PointsTo<usize>>,
                               p: int, e: int)
    requires swept(c, h, mk, fp1, p, e), forall|q: int| #[trigger] fp2[(p, q)] == fp1[(p, q)],
    ensures swept(c, h, mk, fp2, p, e),
{
    assert(fp2[(p, e)] == fp1[(p, e)]);
    assert forall|q: int| 0 <= q < e implies #[trigger] swq(h, mk, fp2, p, q) by {
        assert(swq(h, mk, fp1, p, q));
        assert(fp2[(p, q)] == fp1[(p, q)]);
    }
}

/// THE SWEPT HEAP: every page swept, with its new top in the `tused` table;
/// no word outside the pages and no word of a marked object changed.
pub open spec fn swept_all(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, fp: Map<(int, int), PointsTo<usize>>,
                           tused: *mut usize, tup: Map<int, PointsTo<usize>>) -> bool {
    &&& fshape(c, fp)
    &&& forall|key: (int, int)| !(0 <= key.0 < c.nf) ==> #[trigger] fp[key] == fp0[key]
    &&& forall|p: int, q: int| 0 <= p < c.nf && #[trigger] mcov(h, mk, p, q) ==> fp[(p, q)] == fp0[(p, q)]
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(tup, p, tused, p) && tup[p].is_init()
            && swept(c, h, mk, fp, p, tup[p].value() as int)
}

/// The part of a swept page that the collection's statement reads
/// (`sweepst::lemma_sweep_objs`): the new top `e` is below the sentinel
/// word and holds the zero sentinel, and every marked object of the page
/// ends at or below it. What lies below the top besides the marked objects
/// (one-word fillers for `swept`, also `FreeListRegion`s for
/// `freelist::rswept`) is not read there.
pub open spec fn swept_top(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, p: int, e: int) -> bool {
    &&& 0 <= e <= c.pw - 1
    &&& fp[(p, e)].is_init() && fp[(p, e)].value() == 0
    &&& forall|j: int| #[trigger] pobj(h, mk, p, j) ==> foff(h, j) + size(h, j) <= e
}

/// Every page has its new top in the `tused` table (`swept_top`), and no
/// word of a marked object changed: what `swept_all` (and
/// `freelist::rswept_all`) give the collection's statement.
pub open spec fn tops_all(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, fp: Map<(int, int), PointsTo<usize>>,
                          tused: *mut usize, tup: Map<int, PointsTo<usize>>) -> bool {
    &&& fshape(c, fp)
    &&& forall|p: int, q: int| 0 <= p < c.nf && #[trigger] mcov(h, mk, p, q) ==> fp[(p, q)] == fp0[(p, q)]
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(tup, p, tused, p) && tup[p].is_init()
            && swept_top(c, h, mk, fp, p, tup[p].value() as int)
}

/// The swept heap has its tops in place.
pub proof fn lemma_swept_all_tops(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, fp: Map<(int, int), PointsTo<usize>>,
                                  tused: *mut usize, tup: Map<int, PointsTo<usize>>)
    requires swept_all(c, h, mk, fp0, fp, tused, tup),
    ensures tops_all(c, h, mk, fp0, fp, tused, tup),
{
    assert forall|p: int| 0 <= p < c.nf implies #[trigger] wperm_ok(tup, p, tused, p) && tup[p].is_init()
        && swept_top(c, h, mk, fp, p, tup[p].value() as int) by {
        assert(wperm_ok(tup, p, tused, p));
        assert(swept(c, h, mk, fp, p, tup[p].value() as int));
    }
}

/// THE SWEEP: every page in table order (`sweep_page`), its new top into
/// `tused`. The heap is the one the trace left (`itrace::traced`: its
/// words in place, the bits its marked objects' starts). Returns the live
/// words of all pages (`swlive::tlive`), at most the sum of the new tops.
pub fn sweep_pages(c: &Ctx, m: &MCtx, tused: *mut usize, Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
                   Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                   Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>,
                   Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                   Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>) -> (lw: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
        from_ok(*c, h, *old(fp)),
        tused@.addr + c.nf * W <= usize::MAX,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*old(tup), p, tused, p),
    ensures
        swept_all(*c, h, mk, *old(fp), *final(fp), tused, *final(tup)),
        lw == tlive(h, mk, c.pw as int, c.nf as int), lw <= stops(*final(tup), c.nf as int),
        stops(*final(tup), c.nf as int) <= c.nf * (c.pw - 1),
{
    let ghost fp0 = *fp;
    let mut i: usize = 0;
    let mut lw: usize = 0;
    while i < c.nf
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
            from_ok(*c, h, fp0), i <= c.nf,
            tused@.addr + c.nf * W <= usize::MAX,
            lw == tlive(h, mk, c.pw as int, i as int), lw <= stops(*tup, i as int),
            stops(*tup, i as int) <= i * (c.pw - 1),
            fshape(*c, *fp),
            forall|key: (int, int)| !(0 <= key.0 < i) ==> #[trigger] fp[key] == fp0[key],
            forall|p: int, q: int| 0 <= p < c.nf && #[trigger] mcov(h, mk, p, q) ==> fp[(p, q)] == fp0[(p, q)],
            forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*tup, p, tused, p),
            forall|p: int| 0 <= p < i ==> #[trigger] tup[p].is_init() && swept(*c, h, mk, *fp, p, tup[p].value() as int),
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
        let ghost lw0 = lw as int;
        lw = lw + lv;
        wr(tused, i, e, Ghost(p), Tracked(tup));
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
        }
        i = i + 1;
    }
    lw
}

/// THE SWEPT PAGES ARE TILED: the marked objects at their places (`ol`,
/// with the sizes of `h2`, as `tiling::lemma_kept_otiled` takes them) and
/// one-word fillers tile each page up to its new top (`oend`), as the next
/// minor collection's card scan needs (`gscan::otiled`).
pub proof fn lemma_swept_otiled(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>,
                                oc: OCtx, h2: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>)
    requires
        heap_ok(c, h), oc.no == c.nf,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] swept(c, h, mk, fp, p, oend(oc, p)),
        forall|j: int| #[trigger] ol.contains_key(j) <==> marked(mk, j) && from(h, j),
        forall|j: int| #[trigger] ol.contains_key(j) ==> ol[j] == h.loc[j] && size(h2, j) == size(h, j),
        forall|p: int, o: int| 0 <= p < c.nf && 0 <= o < oend(oc, p) ==> #[trigger] op[(p, o)] == fp[(p, o)],
    ensures otiled(c, oc, h2, ol, op), obounds(oc, h2, ol), oapart(h2, ol),
{
    // A marked object that covers word `q` of page `p` is an old object.
    assert forall|j: int| #[trigger] ol.contains_key(j) implies 0 <= opg(ol, j) < oc.no && 0 <= ooff(ol, j) && 1 <= size(h2, j)
        && ooff(ol, j) + size(h2, j) <= oend(oc, opg(ol, j)) by {
        lemma_from_obj(c, h, j);
        assert(pobj(h, mk, fpg(h, j), j));
        assert(swept(c, h, mk, fp, fpg(h, j), oend(oc, fpg(h, j))));
    }
    assert forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 implies #[trigger] odisjoint(h2, ol, j1, j2) by {
        assert(fdisjoint(h, j1, j2));
    }
    // A non-empty page starts with an object or a filler.
    assert forall|p: int| 0 <= p < oc.no && oend(oc, p) > 0 implies #[trigger] ostart_ok(ol, op, p, 0) by {
        assert(swept(c, h, mk, fp, p, oend(oc, p)));
        assert(swq(h, mk, fp, p, 0));
        if mcov(h, mk, p, 0) {
            let j = choose|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) <= 0 < foff(h, j) + size(h, j);
            assert(ol.contains_key(j));
            assert(oobj_at(ol, p, 0));
        } else {
            assert(op[(p, 0)] == fp[(p, 0)]);
        }
    }
    // After each object: the new top, an object or a filler.
    assert forall|j: int| #[trigger] ol.contains_key(j) implies
        ooff(ol, j) + size(h2, j) == oend(oc, opg(ol, j)) || ostart_ok(ol, op, opg(ol, j), ooff(ol, j) + size(h2, j)) by {
        let p = fpg(h, j);
        let o = foff(h, j) + size(h, j);
        assert(pobj(h, mk, p, j));
        assert(swept(c, h, mk, fp, p, oend(oc, p)));
        if o < oend(oc, p) {
            assert(swq(h, mk, fp, p, o));
            if mcov(h, mk, p, o) {
                let j2 = choose|j2: int| #[trigger] pobj(h, mk, p, j2) && foff(h, j2) <= o < foff(h, j2) + size(h, j2);
                assert(j2 != j);
                assert(fdisjoint(h, j, j2));
                assert(ol.contains_key(j2));
                assert(oobj_at(ol, p, o));
            } else {
                assert(op[(p, o)] == fp[(p, o)]);
            }
        }
    }
    // After each filler outside the objects: the new top, an object or a filler.
    assert forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && #[trigger] ofiller(op, p, o)
        && !oobj_at(ol, p, o) && !oinside(h2, ol, p, o) implies o + 1 == oend(oc, p) || ostart_ok(ol, op, p, o + 1) by {
        assert(swept(c, h, mk, fp, p, oend(oc, p)));
        if o + 1 < oend(oc, p) {
            assert(swq(h, mk, fp, p, o + 1));
            if mcov(h, mk, p, o + 1) {
                let j2 = choose|j2: int| #[trigger] pobj(h, mk, p, j2) && foff(h, j2) <= o + 1 < foff(h, j2) + size(h, j2);
                assert(ol.contains_key(j2));
                if foff(h, j2) == o { assert(oobj_at(ol, p, o)); }
                if foff(h, j2) < o { assert(oinside(h2, ol, p, o)); }
                assert(oobj_at(ol, p, o + 1));
            } else {
                assert(op[(p, o + 1)] == fp[(p, o + 1)]);
            }
        }
    }
}

} // verus!
