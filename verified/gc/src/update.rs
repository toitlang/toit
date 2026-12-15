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

//! The update phase of the in-place collector: after placement
//! (`dest::placed`), every reference to a marked object, in a reference
//! slot of a marked object or in a root, gets the object's destination.
//! The objects do not move yet. The new address map (`naddr`) is the
//! destination for marked from-space objects and the old address for every
//! other object; afterwards every marked object's words are its abstract
//! words encoded under it (as the copying collector's copies are under
//! `addr2`), and every root is its value encoded under it.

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
use crate::mark::*;
use crate::dest::*;

verus! {

/// The new address map: destinations for the marked from-space objects.
pub open spec fn naddr(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>) -> Seq<usize> {
    Seq::new(h.addr.len() as nat, |j: int| if from(h, j) && marked(mk, j) { daddr(c, pl, j) as usize } else { h.addr[j] })
}

/// The map word `k` of object `j` is encoded under when the walk is at
/// `cur` and at slot `sk` of object `js`.
pub open spec fn umap(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, j: int, k: int, cur: (int, int), js: int, sk: int) -> Seq<usize> {
    if lt2(h.loc[j], cur) || (j == js && k < sk) { naddr(c, h, mk, pl) } else { h.addr }
}

/// The marked objects' words during the walk.
pub open spec fn uwords(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                        cur: (int, int), js: int, sk: int) -> bool {
    &&& fshape(c, fp)
    &&& forall|j: int, k: int| #[trigger] marked(mk, j) && 0 <= k < size(h, j) ==>
            (#[trigger] fp[fkey(h, j, k)]).is_init()
            && fp[fkey(h, j, k)].value() == wval(obj(h, j), umap(c, h, mk, pl, j, k, cur, js, sk), k)
}

/// After the update: every marked object's words under the new map.
pub open spec fn updated(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& fshape(c, fp)
    &&& forall|j: int, k: int| #[trigger] marked(mk, j) && 0 <= k < size(h, j) ==>
            (#[trigger] fp[fkey(h, j, k)]).is_init()
            && fp[fkey(h, j, k)].value() == wval(obj(h, j), naddr(c, h, mk, pl), k)
}

/// A raw word is the same under every map.
pub proof fn lemma_raw_any(o: AObj, a1: Seq<usize>, a2: Seq<usize>, k: int)
    requires o.words[k] is Raw,
    ensures wval(o, a1, k) == wval(o, a2, k),
{
}

/// A value that does not designate a marked from-space object is the same
/// under both maps.
pub proof fn lemma_same_val(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, v: AVal)
    requires heap_ok(c, h), slot_ok(c, h.objs.len() as int, v), v is Ref ==> !(from(h, v->Ref_0) && marked(mk, v->Ref_0)),
    ensures enc(naddr(c, h, mk, pl), v) == enc(h.addr, v),
{
}

/// The raw words of a marked object are intact during the walk.
pub proof fn lemma_uraw_at(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                           cur: (int, int), js: int, sk: int, j: int)
    requires heap_ok(c, h), uwords(c, h, mk, pl, fp, cur, js, sk), marked(mk, j), from(h, j),
    ensures raw_words_at(fp, fptr(c, fpg(h, j)), fpg(h, j), foff(h, j), obj(h, j)),
{
    lemma_from_obj(c, h, j);
    let o = obj(h, j);
    assert forall|k: int| 0 <= k < lay(o).size && #[trigger] o.words[k] is Raw implies
        wperm_ok(fp, (fpg(h, j), foff(h, j) + k), fptr(c, fpg(h, j)), foff(h, j) + k) && fp[(fpg(h, j), foff(h, j) + k)].is_init()
        && fp[(fpg(h, j), foff(h, j) + k)].value() == raw(o.words[k]) by {
        assert(fkey(h, j, k) == (fpg(h, j), foff(h, j) + k));
        assert(fp[fkey(h, j, k)].is_init());
    }
}

/// The new word of a slot holding `w` (the encoding of `v` under the old
/// map): the referent's destination if it is a marked from-space object,
/// else `w`.
#[cfg_attr(feature = "page-bounds", inline(always))]
pub fn new_word(c: &Ctx, m: &MCtx, l: &LCtx, lk: Lk, w: usize, Ghost(h): Ghost<H>, Ghost(v): Ghost<AVal>, Ghost(mk): Ghost<Mk>,
                Ghost(pl): Ghost<Map<int, (int, int)>>, Ghost(rv): Ghost<Seq<AVal>>,
                Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>) -> (r: (bool, usize))
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
        placed(*c, *m, *l, h, mk, *lw, pl, rv), *mb == mk.mb,
        w == enc(h.addr, v), slot_ok(*c, h.objs.len() as int, v),
        v is Ref && from(h, v->Ref_0) ==> marked(mk, v->Ref_0),
    ensures
        r.1 == enc(naddr(*c, h, mk, pl), v),
        !r.0 ==> r.1 == w,
{
    proof {
        if v is Ref && from(h, v->Ref_0) { lemma_from_addr(*c, h, v->Ref_0); }
    }
    if w % 2 == 1 {
        #[cfg(not(feature = "page-bounds"))]
        let pi = find_page(c, w, Tracked(&ro.ftp));
        #[cfg(feature = "page-bounds")]
        let pi = find_page_lk(c, lk, w, Tracked(&ro.ftp));
        if pi < c.nf {
            let ghost j = v->Ref_0;
            let s = ftab_at(c, pi, Tracked(&ro.ftp));
            proof {
                lemma_decode(*c, h, v, w, pi as int);
                lemma_w();
            }
            let off = (w - 1 - s) / W;
            let d = dest_of(c, m, l, pi, off, Ghost(h), Ghost(j), Ghost(mk), Ghost(pl), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lw));
            proof {
                assert(0 <= j < h.objs.len());
                assert(naddr(*c, h, mk, pl)[j] == daddr(*c, pl, j) as usize);
            }
            return (true, d);
        }
    }
    (false, w)
}

/// Updates the reference slots of marked object `j` (at word `off` of page
/// `pi`, which starts at `s`). Returns its size.
pub fn update_obj(c: &Ctx, m: &MCtx, l: &LCtx, lk: Lk, pi: usize, s: usize, off: usize, Ghost(h): Ghost<H>, Ghost(j): Ghost<int>,
                  Ghost(mk): Ghost<Mk>, Ghost(pl): Ghost<Map<int, (int, int)>>, Ghost(rv): Ghost<Seq<AVal>>,
                  Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                  Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>,
                  Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>) -> (sz: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
        placed(*c, *m, *l, h, mk, *lw, pl, rv), *mb == mk.mb,
        uwords(*c, h, mk, pl, *old(fp), h.loc[j], -1, 0),
        marked(mk, j), from(h, j), pi == fpg(h, j), off == foff(h, j), s == fs(*c, pi as int),
    ensures
        uwords(*c, h, mk, pl, *final(fp), (pi as int, off + size(h, j)), -1, 0),
        sz == size(h, j),
{
    let ghost o = obj(h, j);
    let ghost cur = h.loc[j];
    let ghost a2 = naddr(*c, h, mk, pl);
    proof {
        lemma_from_obj(*c, h, j);
        lemma_uraw_at(*c, h, mk, pl, *fp, cur, -1, 0, j);
        assert(fs(*c, pi as int) + pbytes(*c) < usize::MAX);
        // Moving the exception to `j`, at its first word.
        assert forall|j2: int, k: int| #[trigger] marked(mk, j2) && 0 <= k < size(h, j2) implies
            (#[trigger] fp[fkey(h, j2, k)]).is_init()
            && fp[fkey(h, j2, k)].value() == wval(obj(h, j2), umap(*c, h, mk, pl, j2, k, cur, j, 0), k) by {
            assert(umap(*c, h, mk, pl, j2, k, cur, j, 0) == umap(*c, h, mk, pl, j2, k, cur, -1, 0));
        }
    }
    let page = c.base.with_addr(s);
    proof { assert(page == fptr(*c, pi as int)); }
    let (sz, lo_s, hi_s) = obj_layout(c, page, off, Ghost(pi as int), Tracked(&*fp), Ghost(o), Ghost(c.pw as int), Tracked(&ro.ctp));
    // Words below the reference slots are raw.
    proof {
        assert forall|j2: int, k: int| #[trigger] marked(mk, j2) && 0 <= k < size(h, j2) implies
            (#[trigger] fp[fkey(h, j2, k)]).is_init()
            && fp[fkey(h, j2, k)].value() == wval(obj(h, j2), umap(*c, h, mk, pl, j2, k, cur, j, lo_s as int), k) by {
            if j2 == j && k < lo_s {
                assert(!(lay(o).lo <= k < lay(o).hi));
                assert(o.words[k] is Raw);
                lemma_raw_any(o, a2, h.addr, k);
            } else {
                assert(umap(*c, h, mk, pl, j2, k, cur, j, lo_s as int) == umap(*c, h, mk, pl, j2, k, cur, j, 0));
            }
        }
    }
    let mut si = lo_s;
    while si < hi_s
        invariant
            ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
            lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
            placed(*c, *m, *l, h, mk, *lw, pl, rv), *mb == mk.mb,
            uwords(*c, h, mk, pl, *fp, cur, j, si as int),
            marked(mk, j), from(h, j), pi == fpg(h, j), off == foff(h, j), cur == h.loc[j], page == fptr(*c, pi as int),
            o == obj(h, j), sz == lay(o).size, lo_s == lay(o).lo, hi_s == lay(o).hi, a2 == naddr(*c, h, mk, pl),
            lo_s <= si <= hi_s, hi_s <= sz, off + sz <= c.pw - 1,
        decreases hi_s - si,
    {
        proof {
            lemma_w();
            assert(fkey(h, j, si as int) == (pi as int, off + si));
            assert(wperm_ok(*fp, (pi as int, off + si), fptr(*c, pi as int), off + si));
            assert(fp[fkey(h, j, si as int)].is_init());
            assert((off + si) * W <= c.pw * W) by (nonlinear_arith) requires off + si <= c.pw, W > 0;
            assert(slots_ok(*c, h, j));
            assert(slot_ok(*c, h.objs.len() as int, o.words[si as int]));
            assert(umap(*c, h, mk, pl, j, si as int, cur, j, si as int) == h.addr);
            assert(mk.black.contains(j));
            assert(is_ref(o, si as int));
            if o.words[si as int] is Ref && from(h, o.words[si as int]->Ref_0) {
                assert(marked(mk, o.words[si as int]->Ref_0));
            }
        }
        let w = rd(page, off + si, Ghost((pi as int, off + si)), Tracked(&*fp));
        let (changed, nw) = new_word(c, m, l, lk, w, Ghost(h), Ghost(o.words[si as int]), Ghost(mk), Ghost(pl), Ghost(rv),
                                     Tracked(ro), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lw));
        let ghost fp0 = *fp;
        if changed {
            wr(page, off + si, nw, Ghost((pi as int, off + si)), Tracked(fp));
        }
        proof {
            let fp1 = *fp;
            assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw implies #[trigger] wperm_ok(fp1, (i, k), fptr(*c, i), k) by {
                assert(wperm_ok(fp0, (i, k), fptr(*c, i), k));
            }
            assert forall|j2: int, k: int| #[trigger] marked(mk, j2) && 0 <= k < size(h, j2) implies
                (#[trigger] fp1[fkey(h, j2, k)]).is_init()
                && fp1[fkey(h, j2, k)].value() == wval(obj(h, j2), umap(*c, h, mk, pl, j2, k, cur, j, si + 1), k) by {
                lemma_from_obj(*c, h, j2);
                if j2 == j && k == si {
                    if !changed { assert(fp1[fkey(h, j, k)] == fp0[fkey(h, j, k)]); }
                } else {
                    if j2 != j { lemma_extents_apart(*c, h, j2, j); }
                    assert(fkey(h, j2, k) != (pi as int, off + si));
                    assert(fp1[fkey(h, j2, k)] == fp0[fkey(h, j2, k)]);
                    assert(umap(*c, h, mk, pl, j2, k, cur, j, si + 1) == umap(*c, h, mk, pl, j2, k, cur, j, si as int));
                }
            }
        }
        si += 1;
    }
    proof {
        let ncur = (pi as int, off + sz);
        assert forall|j2: int, k: int| #[trigger] marked(mk, j2) && 0 <= k < size(h, j2) implies
            (#[trigger] fp[fkey(h, j2, k)]).is_init()
            && fp[fkey(h, j2, k)].value() == wval(obj(h, j2), umap(*c, h, mk, pl, j2, k, ncur, -1, 0), k) by {
            lemma_from_obj(*c, h, j2);
            if j2 == j {
                assert(lt2(h.loc[j], ncur));
                if k >= hi_s {
                    assert(o.words[k] is Raw);
                    lemma_raw_any(o, a2, h.addr, k);
                }
            } else {
                assert(fdisjoint(h, j2, j));
                assert(lt2(h.loc[j2], ncur) == lt2(h.loc[j2], cur));
            }
        }
    }
    sz
}

/// Updates the slots of every marked object, page by page.
pub fn update_heap(c: &Ctx, m: &MCtx, l: &LCtx, lk: Lk, Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>, Ghost(pl): Ghost<Map<int, (int, int)>>,
                   Ghost(rv): Ghost<Seq<AVal>>,
                   Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                   Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>,
                   Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
        placed(*c, *m, *l, h, mk, *lw, pl, rv), *mb == mk.mb,
        from_ok(*c, h, *old(fp)),
    ensures
        updated(*c, h, mk, pl, *final(fp)),
{
    proof {
        assert forall|j: int, k: int| #[trigger] marked(mk, j) && 0 <= k < size(h, j) implies
            (#[trigger] fp[fkey(h, j, k)]).is_init()
            && fp[fkey(h, j, k)].value() == wval(obj(h, j), umap(*c, h, mk, pl, j, k, (0int, 0int), -1, 0), k) by {
            assert(from(h, j));
            lemma_from_obj(*c, h, j);
            assert(!lt2(h.loc[j], (0int, 0int)));
        }
    }
    let mut pi: usize = 0;
    while pi < c.nf
        invariant
            ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
            lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
            placed(*c, *m, *l, h, mk, *lw, pl, rv), *mb == mk.mb,
            uwords(*c, h, mk, pl, *fp, (pi as int, 0int), -1, 0), pi <= c.nf,
        decreases c.nf - pi,
    {
        let s = ftab_at(c, pi, Tracked(&ro.ftp));
        let ms = mtab_at(c, m, pi, Tracked(mtp));
        let mut k: usize = 0;
        while k < c.pw
            invariant
                ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
                lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
                placed(*c, *m, *l, h, mk, *lw, pl, rv), *mb == mk.mb,
                uwords(*c, h, mk, pl, *fp, (pi as int, k as int), -1, 0), pi < c.nf, k <= c.pw,
                s == fs(*c, pi as int), ms == m.mss@[pi as int],
                // No marked object of this page straddles `k`.
                forall|j: int| #[trigger] marked(mk, j) && fpg(h, j) == pi ==> foff(h, j) >= k || foff(h, j) + size(h, j) <= k,
            decreases c.pw - k,
        {
            let k2 = next_marked(c, m, pi, ms, k, Tracked(mb));
            if k2 == c.pw {
                proof {
                    let cur2 = (pi as int, c.pw as int);
                    assert forall|j: int, kk: int| #[trigger] marked(mk, j) && 0 <= kk < size(h, j) implies
                        (#[trigger] fp[fkey(h, j, kk)]).is_init()
                        && fp[fkey(h, j, kk)].value() == wval(obj(h, j), umap(*c, h, mk, pl, j, kk, cur2, -1, 0), kk) by {
                        lemma_from_obj(*c, h, j);
                        if fpg(h, j) == pi as int && foff(h, j) >= k {
                            assert(mbit(mk.mb, fpg(h, j), foff(h, j) + 0));
                        }
                        assert(lt2(h.loc[j], cur2) == lt2(h.loc[j], (pi as int, k as int)));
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
                    if foff(h, j) < k2 {
                        if foff(h, j) >= k {
                            assert(mbit(mk.mb, fpg(h, j), foff(h, j) + 0));
                        }
                    }
                    assert(foff(h, j) == k2);
                    assert forall|j2: int, kk: int| #[trigger] marked(mk, j2) && 0 <= kk < size(h, j2) implies
                        (#[trigger] fp[fkey(h, j2, kk)]).is_init()
                        && fp[fkey(h, j2, kk)].value() == wval(obj(h, j2), umap(*c, h, mk, pl, j2, kk, h.loc[j], -1, 0), kk) by {
                        lemma_from_obj(*c, h, j2);
                        if fpg(h, j2) == pi as int && k <= foff(h, j2) < k2 {
                            assert(mbit(mk.mb, fpg(h, j2), foff(h, j2) + 0));
                        }
                        assert(lt2(h.loc[j2], h.loc[j]) == lt2(h.loc[j2], (pi as int, k as int)));
                    }
                }
                let sz = update_obj(c, m, l, lk, pi, s, k2, Ghost(h), Ghost(j), Ghost(mk), Ghost(pl), Ghost(rv),
                                    Tracked(ro), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lw), Tracked(fp));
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
            assert forall|j: int, kk: int| #[trigger] marked(mk, j) && 0 <= kk < size(h, j) implies
                (#[trigger] fp[fkey(h, j, kk)]).is_init()
                && fp[fkey(h, j, kk)].value() == wval(obj(h, j), umap(*c, h, mk, pl, j, kk, (pi + 1, 0int), -1, 0), kk) by {
                lemma_from_obj(*c, h, j);
                assert(lt2(h.loc[j], (pi + 1, 0int)) == lt2(h.loc[j], (pi as int, c.pw as int)));
            }
        }
        pi += 1;
    }
    proof {
        assert forall|j: int, kk: int| #[trigger] marked(mk, j) && 0 <= kk < size(h, j) implies
            (#[trigger] fp[fkey(h, j, kk)]).is_init()
            && fp[fkey(h, j, kk)].value() == wval(obj(h, j), naddr(*c, h, mk, pl), kk) by {
            lemma_from_obj(*c, h, j);
            assert(lt2(h.loc[j], (c.nf as int, 0int)));
        }
    }
}

/// The roots after the update: their values under the new map.
pub open spec fn roots_upd(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, rp: Map<int, PointsTo<usize>>, rptr: *mut usize,
                           rv: Seq<AVal>, ri: int) -> bool {
    &&& rptr@.addr + rv.len() * W <= usize::MAX
    &&& forall|i: int| 0 <= i < rv.len() ==> #[trigger] slot_ok(c, h.objs.len() as int, rv[i])
    &&& forall|i: int| 0 <= i < rv.len() ==> #[trigger] wperm_ok(rp, i, rptr, i) && rp[i].is_init()
            && rp[i].value() == enc(if i < ri { naddr(c, h, mk, pl) } else { h.addr }, rv[i])
}

/// Updates the root words `[0, rlen)` of `rptr` (`rv`: their values; every
/// from-space object they refer to is marked).
pub fn update_roots(c: &Ctx, m: &MCtx, l: &LCtx, lk: Lk, rptr: *mut usize, rlen: usize, Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
                    Ghost(pl): Ghost<Map<int, (int, int)>>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(rvm): Ghost<Seq<AVal>>,
                    Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
                    Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>,
                    Tracked(rp): Tracked<&mut Map<int, PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
        placed(*c, *m, *l, h, mk, *lw, pl, rvm), *mb == mk.mb,
        roots_in(*c, h, *old(rp), rptr, rv), rv.len() == rlen,
        forall|i: int| 0 <= i < rv.len() && #[trigger] rv[i] is Ref && from(h, rv[i]->Ref_0) ==> marked(mk, rv[i]->Ref_0),
    ensures
        roots_upd(*c, h, mk, pl, *final(rp), rptr, rv, rlen as int),
{
    let mut i: usize = 0;
    while i < rlen
        invariant
            ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
            lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
            placed(*c, *m, *l, h, mk, *lw, pl, rvm), *mb == mk.mb,
            roots_upd(*c, h, mk, pl, *rp, rptr, rv, i as int), rv.len() == rlen, i <= rlen,
            forall|i2: int| 0 <= i2 < rv.len() && #[trigger] rv[i2] is Ref && from(h, rv[i2]->Ref_0) ==> marked(mk, rv[i2]->Ref_0),
        decreases rlen - i,
    {
        proof {
            lemma_w();
            assert(wperm_ok(*rp, i as int, rptr, i as int));
            assert(i * W <= rlen * W) by (nonlinear_arith) requires i <= rlen, W >= 1;
            assert(slot_ok(*c, h.objs.len() as int, rv[i as int]));
        }
        let w = rd(rptr, i, Ghost(i as int), Tracked(&*rp));
        let (changed, nw) = new_word(c, m, l, lk, w, Ghost(h), Ghost(rv[i as int]), Ghost(mk), Ghost(pl), Ghost(rvm),
                                     Tracked(ro), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lw));
        let ghost rp0 = *rp;
        if changed {
            wr(rptr, i, nw, Ghost(i as int), Tracked(rp));
        }
        proof {
            assert forall|i2: int| 0 <= i2 < rv.len() implies #[trigger] wperm_ok(*rp, i2, rptr, i2) && rp[i2].is_init()
                && rp[i2].value() == enc(if i2 < i + 1 { naddr(*c, h, mk, pl) } else { h.addr }, rv[i2]) by {
                assert(wperm_ok(rp0, i2, rptr, i2));
                if i2 != i { assert(rp[i2] == rp0[i2]); }
            }
        }
        i += 1;
    }
}

} // verus!
