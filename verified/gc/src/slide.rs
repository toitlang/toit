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

//! The slide of the in-place collector: after the update (`update::
//! updated`), the marked objects move to their destinations, in page order,
//! word by word from the first. A destination is never later than its
//! object in page order and the destinations keep the objects' order
//! (`dest::place_ok`), so a move overwrites only words of objects already
//! moved away or of the object itself below the word being read (a
//! destination overlapping its own source lies below it). The used words
//! of each page in use go to the C++ table `tused` (the page's new top),
//! a zero sentinel word follows them; the pages from `tn` on hold nothing
//! and are given back by the caller.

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
use crate::shrink::*;

verus! {

/// Word `t` of marked object `j`'s destination.
pub open spec fn dkey(pl: Map<int, (int, int)>, j: int, t: int) -> (int, int) { (dpg(pl, j), doff(pl, j) + t) }

/// The image of marked object `j` at its destination once moved (`cur` past
/// it): its stack shrunk (`shrink::cimg`, the identity for other objects).
pub open spec fn mimg(c: Ctx, h: H, j: int, cur: (int, int)) -> AObj {
    if lt2(h.loc[j], cur) { cimg(c, obj(h, j)) } else { obj(h, j) }
}

/// The slide's state at `cur` (page order), within object `js` at word
/// `sk`: the objects before `cur` (and `js`'s first `sk` words) are at their
/// destinations, the others (and `js`'s other words) at their sources.
pub open spec fn swords(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                        cur: (int, int), js: int, sk: int) -> bool {
    let a2 = naddr(c, h, mk, pl);
    &&& fshape(c, fp)
    &&& forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) && (lt2(h.loc[j], cur) || (j == js && t < sk)) ==>
            (#[trigger] fp[dkey(pl, j, t)]).is_init() && fp[dkey(pl, j, t)].value() == wval(mimg(c, h, j, cur), a2, t)
    &&& forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) && !lt2(h.loc[j], cur) && !(j == js && t < sk) ==>
            (#[trigger] fp[fkey(h, j, t)]).is_init() && fp[fkey(h, j, t)].value() == wval(obj(h, j), a2, t)
}

/// After the slide: every marked object at its destination.
pub open spec fn slid(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& fshape(c, fp)
    &&& forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) ==>
            (#[trigger] fp[dkey(pl, j, t)]).is_init() && fp[dkey(pl, j, t)].value() == wval(cimg(c, obj(h, j)), naddr(c, h, mk, pl), t)
}

/// The new tops: `tused` holds, for each of the `tn` pages in use, a used
/// word count at or above every destination on it, below the sentinel;
/// each non-zero top is a destination's end (`tops_ends`).
pub open spec fn tops_ok(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                         tn: int, cur: (int, int)) -> bool {
    &&& tused@.addr + c.nf * W <= usize::MAX
    &&& 1 <= tn <= c.nf
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(tup, p, tused, p) && tup[p].is_init() && tup[p].value() <= c.pw - 1
    &&& forall|j: int| #[trigger] marked(mk, j) && lt2(h.loc[j], cur) ==>
            dpg(pl, j) < tn && doff(pl, j) + size(h, j) <= tup[dpg(pl, j)].value()
    &&& tops_ends(c, h, mk, pl, tup)
}

/// Each non-zero top is the end of a destination on its page (with
/// `tops_ok`: the top of a page is its last destination's end). Opaque:
/// only the tiling of the kept pages (`tiling.rs`) needs it.
#[verifier::opaque]
pub open spec fn tops_ends(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, tup: Map<int, PointsTo<usize>>) -> bool {
    forall|p: int| 0 <= p < c.nf && #[trigger] tup[p].value() != 0 ==>
        exists|j: int| #[trigger] marked(mk, j) && dpg(pl, j) == p && doff(pl, j) + size(h, j) == tup[p].value()
}

/// A destination's words lie below the destinations of the objects after
/// it, and below their sources on the same page.
pub proof fn lemma_before(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, j: int, j2: int)
    requires heap_ok(c, h), place_ok(c, h, mk, pl), marked(mk, j), marked(mk, j2), from(h, j), from(h, j2),
        lt2(h.loc[j], h.loc[j2]),
    ensures
        dpg(pl, j) < dpg(pl, j2) || (dpg(pl, j) == dpg(pl, j2) && doff(pl, j) + size(h, j) <= doff(pl, j2)),
        dpg(pl, j) < fpg(h, j2) || (dpg(pl, j) == fpg(h, j2) && doff(pl, j) + size(h, j) <= foff(h, j2)),
{
    assert(lt2(pl[j], pl[j2]));
    assert(le2(pl[j2], h.loc[j2]));
    lemma_from_obj(c, h, j);
    lemma_from_obj(c, h, j2);
    if dpg(pl, j) == dpg(pl, j2) {
        assert(j != j2);
    }
}

/// Moves marked object `j` (at word `off` of page `pi`, start `s`) to its
/// destination (page `dp` starting at `ds`, word `doff_`), and raises the
/// destination page's top.
pub fn slide_obj(c: &Ctx, pi: usize, s: usize, off: usize, dp: usize, ds: usize, dof: usize, tused: *mut usize,
                 Ghost(h): Ghost<H>, Ghost(j): Ghost<int>, Ghost(mk): Ghost<Mk>, Ghost(pl): Ghost<Map<int, (int, int)>>,
                 Ghost(tn): Ghost<int>,
                 Tracked(ro): Tracked<&Ro>, Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                 Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>) -> (sz: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
        mbk_ok(h, mk), place_ok(*c, h, mk, pl),
        swords(*c, h, mk, pl, *old(fp), h.loc[j], -1, 0),
        tops_ok(*c, h, mk, pl, tused, *old(tup), tn, h.loc[j]),
        marked(mk, j), from(h, j), pi == fpg(h, j), off == foff(h, j), s == fs(*c, pi as int),
        dp == dpg(pl, j), dof == doff(pl, j), ds == fs(*c, dp as int), dp < tn,
    ensures
        swords(*c, h, mk, pl, *final(fp), (pi as int, off + size(h, j)), -1, 0),
        tops_ok(*c, h, mk, pl, tused, *final(tup), tn, (pi as int, off + size(h, j))),
        sz == size(h, j),
{
    // As in `slide`: the page table's pairwise order is for the callees.
    hide(fpages_ok);
    let ghost o = obj(h, j);
    let ghost cur = h.loc[j];
    let ghost a2 = naddr(*c, h, mk, pl);
    proof {
        lemma_from_obj(*c, h, j);
        crate::tiling::lemma_fs_room(*c, pi as int);
        crate::tiling::lemma_fs_room(*c, dp as int);
        assert(fs(*c, pi as int) + pbytes(*c) < usize::MAX);
        assert(fs(*c, dp as int) + pbytes(*c) < usize::MAX);
        assert(le2(pl[j], h.loc[j]));
        // The raw words are where `obj_layout` reads them.
        assert forall|k: int| 0 <= k < lay(o).size && #[trigger] o.words[k] is Raw implies
            wperm_ok(*fp, (pi as int, off + k), fptr(*c, pi as int), off + k) && fp[(pi as int, off + k)].is_init()
            && fp[(pi as int, off + k)].value() == raw(o.words[k]) by {
            assert(fkey(h, j, k) == (pi as int, off + k));
            assert(fp[fkey(h, j, k)].is_init());
        }
    }
    let page = c.base.with_addr(s);
    let dpage = c.base.with_addr(ds);
    proof { assert(page == fptr(*c, pi as int)); assert(dpage == fptr(*c, dp as int)); }
    let (sz, _lo, _hi) = obj_layout(c, page, off, Ghost(pi as int), Tracked(&*fp), Ghost(o), Ghost(c.pw as int), Tracked(&ro.ctp));
    let mut t: usize = 0;
    while t < sz
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h),
            mbk_ok(h, mk), place_ok(*c, h, mk, pl),
            swords(*c, h, mk, pl, *fp, cur, j, t as int),
            marked(mk, j), from(h, j), pi == fpg(h, j), off == foff(h, j), cur == h.loc[j],
            dp == dpg(pl, j), dof == doff(pl, j), le2(pl[j], h.loc[j]),
            page == fptr(*c, pi as int), dpage == fptr(*c, dp as int), o == obj(h, j), sz == size(h, j),
            fs(*c, pi as int) + pbytes(*c) < usize::MAX, fs(*c, dp as int) + pbytes(*c) < usize::MAX,
            off + sz <= c.pw - 1, dof + sz <= c.pw - 1, t <= sz, a2 == naddr(*c, h, mk, pl),
        decreases sz - t,
    {
        proof {
            lemma_w();
            assert(fkey(h, j, t as int) == (pi as int, off + t));
            assert(fp[fkey(h, j, t as int)].is_init());
            assert(wperm_ok(*fp, (pi as int, off + t), fptr(*c, pi as int), off + t));
            assert(wperm_ok(*fp, (dp as int, dof + t), fptr(*c, dp as int), dof + t));
            assert((off + t) * W <= c.pw * W) by (nonlinear_arith) requires off + t <= c.pw, W > 0;
            assert((dof + t) * W <= c.pw * W) by (nonlinear_arith) requires dof + t <= c.pw, W > 0;
        }
        let v = rd(page, off + t, Ghost((pi as int, off + t)), Tracked(&*fp));
        let ghost fp0 = *fp;
        wr(dpage, dof + t, v, Ghost((dp as int, dof + t)), Tracked(fp));
        proof {
            let fp1 = *fp;
            let key = (dp as int, dof + t);
            assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw implies #[trigger] wperm_ok(fp1, (i, k), fptr(*c, i), k) by {
                assert(wperm_ok(fp0, (i, k), fptr(*c, i), k));
            }
            assert(fp1[key].value() == wval(o, a2, t as int));
            assert forall|j2: int, t2: int| #[trigger] marked(mk, j2) && 0 <= t2 < size(h, j2)
                && (lt2(h.loc[j2], cur) || (j2 == j && t2 < t + 1)) implies
                (#[trigger] fp1[dkey(pl, j2, t2)]).is_init() && fp1[dkey(pl, j2, t2)].value() == wval(mimg(*c, h, j2, cur), a2, t2) by {
                if !(j2 == j && t2 == t) {
                    assert(from(h, j2));
                    if j2 != j {
                        assert(lt2(h.loc[j2], h.loc[j]));
                        lemma_before(*c, h, mk, pl, j2, j);
                    }
                    assert(dkey(pl, j2, t2) != key);
                    assert(fp1[dkey(pl, j2, t2)] == fp0[dkey(pl, j2, t2)]);
                }
            }
            assert forall|j2: int, t2: int| #[trigger] marked(mk, j2) && 0 <= t2 < size(h, j2)
                && !lt2(h.loc[j2], cur) && !(j2 == j && t2 < t + 1) implies
                (#[trigger] fp1[fkey(h, j2, t2)]).is_init() && fp1[fkey(h, j2, t2)].value() == wval(obj(h, j2), a2, t2) by {
                assert(from(h, j2));
                lemma_from_obj(*c, h, j2);
                if j2 == j {
                    // Its own later words: the destination is not above the source.
                    assert(t2 > t);
                } else {
                    assert(lt2(h.loc[j], h.loc[j2]) || h.loc[j2] == h.loc[j]);
                    if h.loc[j2] == h.loc[j] { lemma_one_obj(*c, h, j2, j); }
                    lemma_before(*c, h, mk, pl, j, j2);
                }
                assert(fkey(h, j2, t2) != key);
                assert(fp1[fkey(h, j2, t2)] == fp0[fkey(h, j2, t2)]);
            }
        }
        t += 1;
    }
    // A stack is shrunk at its destination.
    let ghost fpc = *fp;
    proof {
        lemma_w();
        assert(fp[dkey(pl, j, 0)].is_init());
        assert(dkey(pl, j, 0) == (dp as int, dof as int));
        assert(wperm_ok(*fp, (dp as int, dof as int), fptr(*c, dp as int), dof as int));
        assert(dof * W <= c.pw * W) by (nonlinear_arith) requires dof <= c.pw, W > 0;
        assert(o.words[0] is Raw);
        assert(mimg(*c, h, j, cur) == o);
    }
    let hd = rd(dpage, dof, Ghost((dp as int, dof as int)), Tracked(&*fp));
    proof { assert(hd == hdr(o)); }
    if (hd >> 1) & 15 == STACK_TAG {
        proof {
            assert(cls_ok(*c, o));
            assert(o.sw == c.sw);
            assert forall|q: int| 0 <= q < sz implies #[trigger] wperm_ok(*fp, (dp as int, dof + q), dpage, dof + q)
                && fp[(dp as int, dof + q)].is_init() && fp[(dp as int, dof + q)].value() == wval(o, a2, q) by {
                assert(dkey(pl, j, q) == (dp as int, dof + q));
                assert(wperm_ok(*fp, (dp as int, dof + q), fptr(*c, dp as int), dof + q));
            }
            lemma_holds_intro(*fp, dp as int, dof as int, dpage, sz as int, |q: int| wval(o, a2, q));
        }
        shrink_one(c, dpage, dof, Ghost(dp as int), Ghost(o), Ghost(a2), Tracked(fp));
    } else {
        proof { assert(htag(hdr(o)) != STACK_TAG); assert(red(*c, o) == 0); assert(cimg(*c, o) == o); }
    }
    let ghost fps = *fp;
    proof {
        assert forall|q: int| 0 <= q < sz implies (#[trigger] fps[(dp as int, dof + q)]).is_init()
            && fps[(dp as int, dof + q)].value() == wval(cimg(*c, o), a2, q) by {
            if htag(hdr(o)) == STACK_TAG {
                lemma_holds_at(fps, dp as int, dof as int, dpage, sz as int, |q: int| wval(cimg(*c, o), a2, q), q);
            } else {
                assert(dkey(pl, j, q) == (dp as int, dof + q));
            }
        }
        assert forall|key: (int, int)| !(key.0 == dp as int && dof <= key.1 < dof + sz) implies #[trigger] fps[key] == fpc[key] by {}
        assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw implies #[trigger] wperm_ok(fps, (i, k), fptr(*c, i), k) by {
            assert(wperm_ok(fpc, (i, k), fptr(*c, i), k));
            if i == dp as int && dof <= k < dof + sz {
                if htag(hdr(o)) == STACK_TAG {
                    lemma_holds_at(fps, dp as int, dof as int, dpage, sz as int, |q: int| wval(cimg(*c, o), a2, q), k - dof);
                }
            }
        }
    }
    // The destination page's top.
    proof {
        lemma_w();
        assert(wperm_ok(*tup, dp as int, tused, dp as int));
        assert(dp * W <= c.nf * W) by (nonlinear_arith) requires dp <= c.nf, W > 0;
    }
    let ghost tup0 = *tup;
    wr(tused, dp, dof + sz, Ghost(dp as int), Tracked(tup));
    proof {
        let ncur = (pi as int, off + sz);
        let fp1 = *fp;
        assert forall|p: int| 0 <= p < c.nf implies #[trigger] wperm_ok(*tup, p, tused, p) && tup[p].is_init() && tup[p].value() <= c.pw - 1 by {
            assert(wperm_ok(tup0, p, tused, p));
        }
        crate::tiling::lemma_tops_ends_write(*c, h, mk, pl, tup0, *tup, j);
        assert forall|j2: int| #[trigger] marked(mk, j2) && lt2(h.loc[j2], ncur) implies
            dpg(pl, j2) < tn && doff(pl, j2) + size(h, j2) <= tup[dpg(pl, j2)].value() by {
            assert(from(h, j2));
            lemma_from_obj(*c, h, j2);
            if j2 != j {
                if !lt2(h.loc[j2], cur) {
                    assert(fdisjoint(h, j2, j));
                }
                assert(lt2(h.loc[j2], cur));
                lemma_before(*c, h, mk, pl, j2, j);
            }
        }
        assert forall|j2: int, t2: int| #[trigger] marked(mk, j2) && 0 <= t2 < size(h, j2) && lt2(h.loc[j2], ncur) implies
            (#[trigger] fp1[dkey(pl, j2, t2)]).is_init() && fp1[dkey(pl, j2, t2)].value() == wval(mimg(*c, h, j2, ncur), a2, t2) by {
            assert(from(h, j2));
            lemma_from_obj(*c, h, j2);
            if j2 == j {
                assert(dkey(pl, j, t2) == (dp as int, dof + t2));
            } else {
                if !lt2(h.loc[j2], cur) { assert(fdisjoint(h, j2, j)); }
                assert(lt2(h.loc[j2], cur));
                lemma_before(*c, h, mk, pl, j2, j);
                assert(fps[dkey(pl, j2, t2)] == fpc[dkey(pl, j2, t2)]);
                assert(fpc[dkey(pl, j2, t2)].value() == wval(mimg(*c, h, j2, cur), a2, t2));
            }
        }
        assert forall|j2: int, t2: int| #[trigger] marked(mk, j2) && 0 <= t2 < size(h, j2) && !lt2(h.loc[j2], ncur) implies
            (#[trigger] fp1[fkey(h, j2, t2)]).is_init() && fp1[fkey(h, j2, t2)].value() == wval(obj(h, j2), a2, t2) by {
            assert(from(h, j2));
            lemma_from_obj(*c, h, j2);
            assert(j2 != j);
            assert(!lt2(h.loc[j2], cur));
            assert(lt2(h.loc[j], h.loc[j2]) || h.loc[j2] == h.loc[j]);
            if h.loc[j2] == h.loc[j] { lemma_one_obj(*c, h, j2, j); }
            lemma_before(*c, h, mk, pl, j, j2);
            assert(fps[fkey(h, j2, t2)] == fpc[fkey(h, j2, t2)]);
        }
    }
    sz
}


/// The heap after the slide: the marked objects at their destinations in
/// the first `tn` pages, each page's used words in `tused` (at or above its
/// destinations), a zero sentinel word after them.
pub open spec fn slid_pages(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                            tused: *mut usize, tup: Map<int, PointsTo<usize>>, tn: int) -> bool {
    &&& slid(c, h, mk, pl, fp)
    &&& tops_ok(c, h, mk, pl, tused, tup, tn, (c.nf as int, 0int))
    &&& forall|p: int| 0 <= p < tn ==> (#[trigger] fp[(p, tup[p].value() as int)]).is_init() && fp[(p, tup[p].value() as int)].value() == 0
}

/// Slides every marked object, page by page; returns the number of pages
/// in use.
pub fn slide(c: &Ctx, m: &MCtx, l: &LCtx, tused: *mut usize, Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
             Ghost(pl): Ghost<Map<int, (int, int)>>, Ghost(rv): Ghost<Seq<AVal>>,
             Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
             Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>,
             Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>, Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>) -> (tn: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
        placed(*c, *m, *l, h, mk, *lw, pl, rv), *mb == mk.mb,
        updated(*c, h, mk, pl, *old(fp)),
        c.nf >= 1, tused@.addr + c.nf * W <= usize::MAX,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*old(tup), p, tused, p),
    ensures
        slid_pages(*c, h, mk, pl, *final(fp), tused, *final(tup), tn as int),
{
    // The page table's pairwise order is for the callees: hidden here, it
    // does not multiply this proof's instantiations.
    hide(fpages_ok);
    // The tops start at zero.
    let mut p: usize = 0;
    while p < c.nf
        invariant
            ctx_ok(*c), tused@.addr + c.nf * W <= usize::MAX, p <= c.nf,
            forall|q: int| 0 <= q < c.nf ==> #[trigger] wperm_ok(*tup, q, tused, q),
            forall|q: int| 0 <= q < p ==> (#[trigger] tup[q]).is_init() && tup[q].value() == 0,
        decreases c.nf - p,
    {
        proof {
            lemma_w();
            assert(p * W <= c.nf * W) by (nonlinear_arith) requires p <= c.nf, W > 0;
        }
        let ghost tup0 = *tup;
        wr(tused, p, 0, Ghost(p as int), Tracked(tup));
        proof {
            assert forall|q: int| 0 <= q < c.nf implies #[trigger] wperm_ok(*tup, q, tused, q) by { assert(wperm_ok(tup0, q, tused, q)); }
            assert forall|q: int| 0 <= q < p + 1 implies (#[trigger] tup[q]).is_init() && tup[q].value() == 0 by {
                if q < p { assert(tup0[q].is_init()); }
            }
        }
        p += 1;
    }
    proof {
        assert forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) && !lt2(h.loc[j], (0int, 0int)) && !(j == -1 && t < 0) implies
            (#[trigger] fp[fkey(h, j, t)]).is_init() && fp[fkey(h, j, t)].value() == wval(obj(h, j), naddr(*c, h, mk, pl), t) by {}
        assert forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) && (lt2(h.loc[j], (0int, 0int)) || (j == -1 && t < 0)) implies
            (#[trigger] fp[dkey(pl, j, t)]).is_init() && fp[dkey(pl, j, t)].value() == wval(mimg(*c, h, j, (0int, 0int)), naddr(*c, h, mk, pl), t) by {
            assert(from(h, j));
            lemma_from_obj(*c, h, j);
        }
        assert forall|j: int| #[trigger] marked(mk, j) && lt2(h.loc[j], (0int, 0int)) implies
            dpg(pl, j) < 1 && doff(pl, j) + size(h, j) <= tup[dpg(pl, j)].value() by {
            assert(from(h, j));
            lemma_from_obj(*c, h, j);
        }
        assert forall|q: int| 0 <= q < c.nf implies #[trigger] wperm_ok(*tup, q, tused, q) && tup[q].is_init() && tup[q].value() <= c.pw - 1 by {}
        crate::tiling::lemma_tops_ends_zero(*c, h, mk, pl, *tup);
    }
    let mut tn: usize = 1;
    let mut pi: usize = 0;
    while pi < c.nf
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
            lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
            placed(*c, *m, *l, h, mk, *lw, pl, rv), *mb == mk.mb,
            swords(*c, h, mk, pl, *fp, (pi as int, 0int), -1, 0),
            tops_ok(*c, h, mk, pl, tused, *tup, tn as int, (pi as int, 0int)), pi <= c.nf,
        decreases c.nf - pi,
    {
        let s = ftab_at(c, pi, Tracked(&ro.ftp));
        let ms = mtab_at(c, m, pi, Tracked(mtp));
        let mut k: usize = 0;
        while k < c.pw
            invariant
                ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
                lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
                placed(*c, *m, *l, h, mk, *lw, pl, rv), *mb == mk.mb,
                swords(*c, h, mk, pl, *fp, (pi as int, k as int), -1, 0),
                tops_ok(*c, h, mk, pl, tused, *tup, tn as int, (pi as int, k as int)), pi < c.nf, k <= c.pw,
                s == fs(*c, pi as int), ms == m.mss@[pi as int],
                forall|j: int| #[trigger] marked(mk, j) && fpg(h, j) == pi ==> foff(h, j) >= k || foff(h, j) + size(h, j) <= k,
            decreases c.pw - k,
        {
            let k2 = next_marked(c, m, pi, ms, k, Tracked(mb));
            if k2 == c.pw {
                proof {
                    let cur2 = (pi as int, c.pw as int);
                    assert forall|j: int| #[trigger] marked(mk, j) && fpg(h, j) == pi && foff(h, j) >= k implies false by {
                        lemma_from_obj(*c, h, j);
                        assert(mbit(mk.mb, fpg(h, j), foff(h, j) + 0));
                    }
                    assert forall|j: int| marked(mk, j) implies #[trigger] lt2(h.loc[j], cur2) == lt2(h.loc[j], (pi as int, k as int)) by {
                        assert(from(h, j));
                        lemma_from_obj(*c, h, j);
                    }
                }
                k = c.pw;
            } else {
                let ghost j = choose|j: int| #[trigger] marked(mk, j) && fpg(h, j) == pi && foff(h, j) <= k2 < foff(h, j) + size(h, j);
                proof {
                    assert(mbit(mk.mb, pi as int, k2 as int));
                    assert(exists|j2: int| #[trigger] marked(mk, j2) && fpg(h, j2) == pi && foff(h, j2) <= k2 < foff(h, j2) + size(h, j2));
                    assert(from(h, j));
                    lemma_from_obj(*c, h, j);
                    if foff(h, j) < k2 && foff(h, j) >= k {
                        assert(mbit(mk.mb, fpg(h, j), foff(h, j) + 0));
                    }
                    assert(foff(h, j) == k2);
                    assert forall|j2: int| marked(mk, j2) implies #[trigger] lt2(h.loc[j2], h.loc[j]) == lt2(h.loc[j2], (pi as int, k as int)) by {
                        assert(from(h, j2));
                        lemma_from_obj(*c, h, j2);
                        if fpg(h, j2) == pi as int && k <= foff(h, j2) < k2 {
                            assert(mbit(mk.mb, fpg(h, j2), foff(h, j2) + 0));
                        }
                    }
                }
                let d = dest_of(c, m, l, pi, k2, Ghost(h), Ghost(j), Ghost(mk), Ghost(pl), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lw));
                proof { lemma_daddr(*c, h, mk, pl, j); }
                let dp = find_page(c, d, Tracked(&ro.ftp));
                proof {
                    if dp == c.nf { assert(!in_fpage(*c, dpg(pl, j), d)); }
                    lemma_one_page(*c, dp as int, dpg(pl, j), d);
                }
                let ds = ftab_at(c, dp, Tracked(&ro.ftp));
                proof { lemma_offset(ds as int, doff(pl, j)); lemma_w(); }
                let dof = (d - 1 - ds) / W;
                if dp + 1 > tn {
                    tn = dp + 1;
                }
                let sz = slide_obj(c, pi, s, k2, dp, ds, dof, tused, Ghost(h), Ghost(j), Ghost(mk), Ghost(pl), Ghost(tn as int),
                                   Tracked(ro), Tracked(fp), Tracked(tup));
                proof {
                    assert forall|j2: int| #[trigger] marked(mk, j2) && fpg(h, j2) == pi implies
                        foff(h, j2) >= k2 + sz || foff(h, j2) + size(h, j2) <= k2 + sz by {
                        assert(from(h, j2));
                        if j2 != j { assert(fdisjoint(h, j2, j)); }
                    }
                }
                k = k2 + sz;
            }
        }
        proof {
            assert forall|j: int| marked(mk, j) implies #[trigger] lt2(h.loc[j], (pi + 1, 0int)) == lt2(h.loc[j], (pi as int, c.pw as int)) by {
                assert(from(h, j));
                lemma_from_obj(*c, h, j);
            }
            assert forall|j: int| #[trigger] marked(mk, j) && lt2(h.loc[j], (pi + 1, 0int)) implies
                dpg(pl, j) < tn && doff(pl, j) + size(h, j) <= tup[dpg(pl, j)].value() by {
                assert(lt2(h.loc[j], (pi as int, c.pw as int)));
            }
            crate::tiling::lemma_tops_next(*c, h, mk, pl, tused, *tup, tn as int, pi as int);
        }
        pi += 1;
    }
    // The sentinels.
    let mut q: usize = 0;
    while q < tn
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mbk_ok(h, mk), place_ok(*c, h, mk, pl),
            swords(*c, h, mk, pl, *fp, (c.nf as int, 0int), -1, 0),
            tops_ok(*c, h, mk, pl, tused, *tup, tn as int, (c.nf as int, 0int)), q <= tn,
            forall|p2: int| 0 <= p2 < q ==> (#[trigger] fp[(p2, tup[p2].value() as int)]).is_init() && fp[(p2, tup[p2].value() as int)].value() == 0,
        decreases tn - q,
    {
        proof { assert(wperm_ok(*tup, q as int, tused, q as int)); }
        let top = tab_at(tused, q, Ghost(c.nf as int), Tracked(&*tup));
        let qs = ftab_at(c, q, Tracked(&ro.ftp));
        let page = c.base.with_addr(qs);
        proof {
            crate::tiling::lemma_fs_room(*c, q as int);
            lemma_w();
            assert(fs(*c, q as int) + pbytes(*c) < usize::MAX);
            assert(page == fptr(*c, q as int));
            assert(wperm_ok(*fp, (q as int, top as int), fptr(*c, q as int), top as int));
            assert(top * W <= c.pw * W) by (nonlinear_arith) requires top <= c.pw, W > 0;
        }
        let ghost fp0 = *fp;
        wr(page, top, 0, Ghost((q as int, top as int)), Tracked(fp));
        proof {
            let fp1 = *fp;
            assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw implies #[trigger] wperm_ok(fp1, (i, k), fptr(*c, i), k) by {
                assert(wperm_ok(fp0, (i, k), fptr(*c, i), k));
            }
            assert forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) && (lt2(h.loc[j], (c.nf as int, 0int)) || (j == -1 && t < 0)) implies
                (#[trigger] fp1[dkey(pl, j, t)]).is_init() && fp1[dkey(pl, j, t)].value() == wval(mimg(*c, h, j, (c.nf as int, 0int)), naddr(*c, h, mk, pl), t) by {
                assert(from(h, j));
                lemma_from_obj(*c, h, j);
                assert(lt2(h.loc[j], (c.nf as int, 0int)));
                assert(dkey(pl, j, t) != (q as int, top as int));
            }
            assert forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) && !lt2(h.loc[j], (c.nf as int, 0int)) && !(j == -1 && t < 0) implies
                (#[trigger] fp1[fkey(h, j, t)]).is_init() && fp1[fkey(h, j, t)].value() == wval(obj(h, j), naddr(*c, h, mk, pl), t) by {
                assert(from(h, j));
                lemma_from_obj(*c, h, j);
            }
            assert forall|p2: int| 0 <= p2 < q + 1 implies (#[trigger] fp1[(p2, tup[p2].value() as int)]).is_init() && fp1[(p2, tup[p2].value() as int)].value() == 0 by {
                if p2 < q {
                    assert(wperm_ok(*tup, p2, tused, p2));
                    assert(tup[p2].value() <= c.pw - 1);
                    assert((p2, tup[p2].value() as int) != (q as int, top as int));
                }
            }
        }
        q += 1;
    }
    proof {
        assert forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) implies
            (#[trigger] fp[dkey(pl, j, t)]).is_init() && fp[dkey(pl, j, t)].value() == wval(cimg(*c, obj(h, j)), naddr(*c, h, mk, pl), t) by {
            assert(from(h, j));
            lemma_from_obj(*c, h, j);
            assert(lt2(h.loc[j], (c.nf as int, 0int)));
        }
    }
    tn
}
} // verus!
