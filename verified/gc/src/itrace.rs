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

//! The in-place collector's trace with finalizer nodes: the weak maps'
//! fields hidden (`weak::hide_maps`, shared with the copying collector),
//! marking, the weak pass and the finalizer pass with "alive = marked".
//!
//! The heap is modified during the trace (weak maps restored or reset,
//! dead values of backing arrays nulled, dead keys killed) through the
//! copying collector's machinery on a state with no copies (`St` with an
//! empty copy order: `kill_key`, `lemma_modify` keep its invariant, which
//! then says exactly that the from-space words hold the current heap). The
//! marking's invariant moves to the modified heap: an object that is not
//! marked may change at will (`lemma_mk_change`); a marked weak map whose
//! hidden fields come back is grey again until they are marked
//! (`lemma_mk_restore`).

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

verus! {

// ---------------------------------------------------------------------------
// The state with no copies.

/// The copying collector's invariant for a state without copies: the
/// from-space words hold the heap.
pub open spec fn nocopy(c: Ctx, h: H, st: St, t: Tos, rvp: Seq<AVal>) -> bool {
    &&& inv(c, h, st, t, 0, 0, rvp)
    &&& st.order.len() == 0
    &&& t.tn == 0
}

/// Without copies the invariant gives the from-space words.
pub proof fn lemma_nocopy_from(c: Ctx, h: H, st: St, t: Tos, rvp: Seq<AVal>)
    requires nocopy(c, h, st, t, rvp),
    ensures from_ok(c, h, st.fp), forall|j: int| !#[trigger] copied(st, j),
{
    assert forall|j: int| !#[trigger] copied(st, j) by {
        if copied(st, j) { assert(0 <= st.pos[j] < st.order.len()); }
    }
}

// ---------------------------------------------------------------------------
// The marking on a modified heap.

/// Changing an object that is not marked keeps the marking's invariant.
pub proof fn lemma_mk_change(c: Ctx, m: MCtx, h: H, h2: H, mk: Mk, rvp: Seq<AVal>, stk: Seq<usize>, sp: int, x: int)
    requires
        heap_ok(c, h), heap_ok(c, h2), mk_inv(c, m, h, mk, rvp, stk, sp),
        h2.loc == h.loc, h2.addr == h.addr, h2.objs.len() == h.objs.len(),
        forall|y: int| #![trigger obj(h2, y)] 0 <= y < h.objs.len() && y != x ==> obj(h2, y) == obj(h, y),
        !marked(mk, x),
    ensures mk_inv(c, m, h2, mk, rvp, stk, sp),
{
    assert forall|k: int| 0 <= k < mk.order.len() implies from(h2, #[trigger] mk.order[k]) && mk.pos.contains_key(mk.order[k])
        && mk.pos[mk.order[k]] == k by {}
    assert forall|k: int| 0 <= k < mk.order.len() implies #[trigger] mparent_ok(h2, mk, rvp, k) by {
        assert(mparent_ok(h, mk, rvp, k));
        let p = mk.parent[k].0;
        if p >= 0 {
            assert(marked(mk, mk.order[p]));
            assert(from(h, mk.order[p]));
            assert(obj(h2, mk.order[p]) == obj(h, mk.order[p]));
        }
    }
    assert forall|j: int, s: int| mk.black.contains(j) && is_ref(obj(h2, j), s) && #[trigger] obj(h2, j).words[s] is Ref
        && from(h2, obj(h2, j).words[s]->Ref_0) implies marked(mk, obj(h2, j).words[s]->Ref_0) by {
        assert(marked(mk, j));
        assert(from(h, j));
        assert(obj(h2, j) == obj(h, j));
    }
    assert forall|j: int| #[trigger] from(h2, j) implies (mbit(mk.mb, fpg(h2, j), foff(h2, j)) <==> marked(mk, j)) by {
        assert(from(h, j));
    }
    assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw && #[trigger] mbit(mk.mb, i, k) implies
        exists|j: int| #[trigger] from(h2, j) && h2.loc[j] == (i, k) by {
        let j = choose|j: int| #[trigger] from(h, j) && h.loc[j] == (i, k);
        assert(from(h2, j));
    }
}

/// A marked map whose hidden fields (words 3 and 4, raw while hidden) come
/// back is not black any more; everything else of the marking holds.
pub proof fn lemma_mk_restore(c: Ctx, m: MCtx, h: H, h2: H, mk: Mk, rvp: Seq<AVal>, stk: Seq<usize>, sp: int, x: int)
    requires
        heap_ok(c, h), heap_ok(c, h2), mk_inv(c, m, h, mk, rvp, stk, sp),
        h2.loc == h.loc, h2.addr == h.addr, h2.objs.len() == h.objs.len(),
        forall|y: int| #![trigger obj(h2, y)] 0 <= y < h.objs.len() && y != x ==> obj(h2, y) == obj(h, y),
        marked(mk, x), !mk.sid.contains(x),
        obj(h, x).words[3] is Raw, obj(h, x).words[4] is Raw,
        lay(obj(h2, x)) == lay(obj(h, x)),
        forall|s: int| 0 <= s < obj(h, x).words.len() && s != 3 && s != 4 ==> #[trigger] obj(h2, x).words[s] == obj(h, x).words[s],
    ensures mk_inv(c, m, h2, Mk { black: mk.black.remove(x), ..mk }, rvp, stk, sp),
{
    let mk2 = Mk { black: mk.black.remove(x), ..mk };
    assert forall|k: int| 0 <= k < mk2.order.len() implies from(h2, #[trigger] mk2.order[k]) && mk2.pos.contains_key(mk2.order[k])
        && mk2.pos[mk2.order[k]] == k by {}
    assert forall|j: int| #[trigger] marked(mk2, j) implies 0 <= mk2.pos[j] < mk2.order.len() && mk2.order[mk2.pos[j]] == j by {
        assert(marked(mk, j));
    }
    assert forall|k: int| 0 <= k < mk2.order.len() implies #[trigger] mparent_ok(h2, mk2, rvp, k) by {
        assert(mparent_ok(h, mk, rvp, k));
        let p = mk.parent[k].0;
        let s = mk.parent[k].1;
        if p >= 0 {
            let y = mk.order[p];
            assert(from(h, y));
            if y == x {
                lemma_from_obj(c, h, x);
                assert(obj(h, x).words.len() == lay(obj(h, x)).size);
                assert(is_ref(obj(h, x), s));
                assert(0 <= s < obj(h, x).words.len());
                assert(obj(h, x).words[s] is Ref);
                assert(s != 3 && s != 4);
                assert(obj(h2, x).words[s] == obj(h, x).words[s]);
                assert(mk2.order[p] == x);
            } else {
                assert(obj(h2, y) == obj(h, y));
            }
        }
    }
    assert forall|j: int| #[trigger] mk2.black.contains(j) implies marked(mk2, j) by {
        assert(mk.black.contains(j));
    }
    assert forall|j: int, s: int| mk2.black.contains(j) && is_ref(obj(h2, j), s) && #[trigger] obj(h2, j).words[s] is Ref
        && from(h2, obj(h2, j).words[s]->Ref_0) implies marked(mk2, obj(h2, j).words[s]->Ref_0) by {
        assert(j != x && mk.black.contains(j));
        assert(from(h, j));
        assert(obj(h2, j) == obj(h, j));
    }
    assert forall|j: int| #[trigger] from(h2, j) implies (mbit(mk2.mb, fpg(h2, j), foff(h2, j)) <==> marked(mk2, j)) by {
        assert(from(h, j));
    }
    assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw && #[trigger] mbit(mk2.mb, i, k) implies
        exists|j: int| #[trigger] from(h2, j) && h2.loc[j] == (i, k) by {
        let j = choose|j: int| #[trigger] from(h, j) && h.loc[j] == (i, k);
        assert(from(h2, j));
    }
    assert forall|q: int| 0 <= q < sp implies marked(mk2, #[trigger] mk2.sid[q]) && !mk2.black.contains(mk2.sid[q])
        && stk[q] == h2.addr[mk2.sid[q]] by {
        assert(marked(mk, mk.sid[q]));
    }
}

// ---------------------------------------------------------------------------
// Reading the heap.

/// The from-space object a word designates (its page, page start, offset),
/// if any.
pub fn locate(c: &Ctx, w: usize, Ghost(h): Ghost<H>, Ghost(v): Ghost<AVal>, Tracked(ro): Tracked<&Ro>) -> (r: (bool, usize, usize, usize))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h),
        w == enc(h.addr, v), slot_ok(*c, h.objs.len() as int, v),
    ensures
        r.0 == (v is Ref && from(h, v->Ref_0)),
        r.0 ==> r.1 == fpg(h, v->Ref_0) && r.2 == fs(*c, r.1 as int) && r.3 == foff(h, v->Ref_0) && r.1 < c.nf,
{
    proof {
        if v is Ref && from(h, v->Ref_0) { lemma_from_addr(*c, h, v->Ref_0); }
    }
    if w % 2 == 1 {
        let pi = find_page(c, w, Tracked(&ro.ftp));
        if pi < c.nf {
            let s = ftab_at(c, pi, Tracked(&ro.ftp));
            proof {
                lemma_decode(*c, h, v, w, pi as int);
                lemma_w();
            }
            let off = (w - 1 - s) / W;
            return (true, pi, s, off);
        }
    }
    (false, 0, 0, 0)
}

/// The mark bit of word `off` of page `pi`.
pub fn mbit_at(c: &Ctx, m: &MCtx, pi: usize, off: usize, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
               Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>) -> (b: bool)
    requires ctx_ok(*c), mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), mshape(*c, *m, *mb), pi < c.nf, off < c.pw,
    ensures b == mbit(*mb, pi as int, off as int),
{
    let ms = mtab_at(c, m, pi, Tracked(mtp));
    let wi = off / 32;
    let b = (off % 32) as u32;
    proof {
        vstd::arithmetic::div_mod::lemma_div_is_ordered(off as int, c.pw as int - 1, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int - 1, 32);
        assert(wi < mwords(*c));
        assert(mb.contains_key((pi as int, wi as int)));
    }
    let p = mword_ptr(c, m, ms, wi, Ghost(pi as int));
    let x: u32 = *ptr_ref(p, Tracked(mb.tracked_borrow((pi as int, wi as int))));
    proof { lemma_bit_read(x, b); }
    (x >> b) & 1u32 == 1u32
}

/// Word `k` of from-space object `j` (at `off` of the page starting at `s`).
pub fn oword(c: &Ctx, s: usize, off: usize, k: usize, Ghost(h): Ghost<H>, Ghost(j): Ghost<int>,
             Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>) -> (v: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), heap_ok(*c, h), from_ok(*c, h, *fp),
        from(h, j), s == fs(*c, fpg(h, j)), off == foff(h, j), k < size(h, j),
    ensures v == wval(obj(h, j), h.addr, k as int),
{
    proof {
        lemma_from_obj(*c, h, j);
        lemma_w();
        assert(fkey(h, j, k as int) == (fpg(h, j), off + k));
        assert(fp[fkey(h, j, k as int)].is_init());
        assert(wperm_ok(*fp, (fpg(h, j), off + k), fptr(*c, fpg(h, j)), off + k));
        assert(fs(*c, fpg(h, j)) + pbytes(*c) < usize::MAX);
        assert((off + k) * W <= c.pw * W) by (nonlinear_arith) requires off + k <= c.pw, W > 0;
    }
    let page = c.base.with_addr(s);
    proof { assert(page == fptr(*c, fpg(h, j))); }
    rd(page, off + k, Ghost((fpg(h, j), off + k)), Tracked(fp))
}


// ---------------------------------------------------------------------------
// The weak pass.

/// The heap during the weak pass keeps every object's class tag and id.
pub open spec fn same_cids(h: H, h2: H) -> bool {
    &&& h2.loc == h.loc && h2.addr == h.addr && h2.objs.len() == h.objs.len()
    &&& forall|y: int| #![trigger obj(h2, y)] 0 <= y < h.objs.len() ==> hcid(hdr(obj(h2, y))) == hcid(hdr(obj(h, y)))
            && htag(hdr(obj(h2, y))) == htag(hdr(obj(h, y)))
    &&& forall|y: int| #![trigger size(h2, y)] 0 <= y < h.objs.len() ==> size(h2, y) == size(h, y)
}

/// Nulls the dead values of from-space array `a` (at `off` of the page
/// starting at `s`): the odd elements holding an unmarked from-space object
/// that is not a tombstone (`zap_dead_values` with "alive = marked"). Every
/// marked object is black, so a marked array has no such element and does
/// not change.
pub fn zap_ip(c: &Ctx, m: &MCtx, t: &Tos, s: usize, off: usize, Ghost(stk): Ghost<Seq<usize>>, Ghost(sp): Ghost<int>,
              Ghost(hs): Ghost<H>, Ghost(hc): Ghost<H>, Ghost(a): Ghost<int>, Ghost(mk): Ghost<Mk>,
              Ghost(rptr): Ghost<*mut usize>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(rvp): Ghost<Seq<AVal>>,
              Tracked(st): Tracked<&mut St>, Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
              Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>) -> (r: (bool, Ghost<H>))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hc), heap_ok(*c, hs),
        nocopy(*c, hc, *old(st), *t, rvp), roots_ok(*c, hc, *old(st), rptr, rv, 0),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), *mb == mk.mb,
        mk_inv(*c, *m, hc, mk, rvp, stk, sp), forall|j: int| #[trigger] marked(mk, j) ==> mk.black.contains(j),
        from(hc, a), s == fs(*c, fpg(hc, a)), off == foff(hc, a), htag(hdr(obj(hc, a))) == ARRAY_TAG,
        same_cids(hs, hc), from(hs, a), zapped_arr(*c, hs, obj(hs, a), obj(hc, a)),
    ensures ({
        let h2 = r.1@;
        &&& heap_ok(*c, h2) && nocopy(*c, h2, *final(st), *t, rvp) && roots_ok(*c, h2, *final(st), rptr, rv, 0)
        &&& mk_inv(*c, *m, h2, mk, rvp, stk, sp)
        &&& same_cids(hs, h2) && same_cids(hc, h2)
        &&& forall|y: int| #![trigger obj(h2, y)] 0 <= y < hc.objs.len() && y != a ==> obj(h2, y) == obj(hc, y)
        &&& zapped_arr(*c, hs, obj(hs, a), obj(h2, a))
    }),
{
    let ghost mut hcur = hc;
    let ghost o0 = obj(hc, a);
    let ghost n = hc.objs.len() as int;
    proof {
        lemma_nocopy_from(*c, hc, *st, *t, rvp);
        lemma_from_obj(*c, hc, a);
        assert(o0.words[1] is Raw);
    }
    let w1 = oword(c, s, off, 1, Ghost(hc), Ghost(a), Tracked(&st.fp));
    proof { assert(w1 == raw(o0.words[1])); assert(lay(o0).size == 2 + w1); }
    let sz = 2 + w1;
    let mut k: usize = 3;
    let mut zapped = false;
    while k < sz
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hcur), heap_ok(*c, hs), heap_ok(*c, hc),
            nocopy(*c, hcur, *st, *t, rvp), roots_ok(*c, hcur, *st, rptr, rv, 0),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), *mb == mk.mb,
            mk_inv(*c, *m, hcur, mk, rvp, stk, sp), forall|j: int| #[trigger] marked(mk, j) ==> mk.black.contains(j),
            from(hc, a), s == fs(*c, fpg(hc, a)), off == foff(hc, a), o0 == obj(hc, a), n == hc.objs.len(),
            sz == lay(o0).size, k >= 3, k % 2 == 1,
            same_cids(hs, hcur), same_cids(hc, hcur), from(hs, a),
            forall|y: int| #![trigger obj(hcur, y)] 0 <= y < n && y != a ==> obj(hcur, y) == obj(hc, y),
            lay(obj(hcur, a)) == lay(o0), obj(hcur, a).words.len() == o0.words.len(), hdr(obj(hcur, a)) == hdr(o0),
            zapped_arr(*c, hs, obj(hs, a), obj(hcur, a)),
        decreases sz + 1 - k,
    {
        let ghost oc = obj(hcur, a);
        proof {
            lemma_nocopy_from(*c, hcur, *st, *t, rvp);
            lemma_from_obj(*c, hcur, a);
            assert(size(hcur, a) == sz);
            assert(slots_ok(*c, hcur, a));
            assert(is_ref(oc, k as int));
            assert(slot_ok(*c, n, oc.words[k as int]));
        }
        let v = oword(c, s, off, k, Ghost(hcur), Ghost(a), Tracked(&st.fp));
        let (isf, pi2, s2, off2) = locate(c, v, Ghost(hcur), Ghost(oc.words[k as int]), Tracked(ro));
        if isf {
            let ghost x = oc.words[k as int]->Ref_0;
            proof { lemma_from_obj(*c, hcur, x); }
            let mbx = mbit_at(c, m, pi2, off2, Tracked(mtp), Tracked(mb));
            proof { assert(mbit(mk.mb, fpg(hcur, x), foff(hcur, x)) <==> marked(mk, x)); }
            if !mbx {
                proof {
                    lemma_nocopy_from(*c, hcur, *st, *t, rvp);
                    assert(obj(hcur, x).words[0] is Raw);
                }
                let hd = oword(c, s2, off2, 0, Ghost(hcur), Ghost(x), Tracked(&st.fp));
                if (hd >> 6) != c.tomb_cid {
                    // The array is not marked: a marked one is black.
                    let ghost s0 = *st;
                    let ghost o2 = AObj { words: oc.words.update(k as int, AVal::Ref(c.nullid@)), ..oc };
                    proof {
                        if marked(mk, a) {
                            assert(mk.black.contains(a));
                            assert(oc.words[k as int] is Ref);
                            assert(marked(mk, x));
                        }
                        lemma_w();
                        assert(fkey(hcur, a, k as int) == (fpg(hcur, a), off + k));
                        assert(wperm_ok(st.fp, (fpg(hcur, a), off + k), fptr(*c, fpg(hcur, a)), off + k));
                        assert(fs(*c, fpg(hcur, a)) + pbytes(*c) < usize::MAX);
                        assert((off + k) * W <= c.pw * W) by (nonlinear_arith) requires off + k <= c.pw, W > 0;
                    }
                    let page = c.base.with_addr(s);
                    proof { assert(page == fptr(*c, fpg(hcur, a))); }
                    wr(page, off + k, c.null, Ghost((fpg(hcur, a), off + k)), Tracked(&mut st.fp));
                    proof {
                        let s2t = *st;
                        assert(cls_ok(*c, oc));
                        assert(o2.words[0] == oc.words[0]);
                        assert(hdr(o2) == hdr(oc));
                        assert(lay(o2) == lay(oc));
                        assert(same_shape(*c, n, oc, o2)) by {
                            assert forall|kk: int| lay(o2).lo <= kk < lay(o2).hi implies #[trigger] slot_ok(*c, n, o2.words[kk]) by {
                                if kk != k { assert(slot_ok(*c, n, oc.words[kk])); }
                            }
                            assert forall|kk: int| 0 <= kk < lay(o2).size && !(lay(o2).lo <= kk < lay(o2).hi) implies #[trigger] o2.words[kk] is Raw by {
                                assert(oc.words[kk] is Raw);
                            }
                        }
                        assert forall|i: int, kk: int| 0 <= i < c.nf && 0 <= kk < c.pw implies #[trigger] wperm_ok(s2t.fp, (i, kk), fptr(*c, i), kk) by {
                            assert(wperm_ok(s0.fp, (i, kk), fptr(*c, i), kk));
                        }
                        assert forall|q: (int, int)| !(q.0 == fpg(hcur, a) && foff(hcur, a) <= q.1 < foff(hcur, a) + size(hcur, a)) implies
                            #[trigger] s2t.fp[q] == s0.fp[q] by {}
                        assert forall|kk: int| 0 <= kk < size(hcur, a) implies (#[trigger] s2t.fp[fkey(hcur, a, kk)]).is_init()
                            && s2t.fp[fkey(hcur, a, kk)].value() == wval(o2, hcur.addr, kk) by {
                            assert(fkey(hcur, a, kk) == (fpg(hcur, a), off + kk));
                            if kk != k { assert(s0.fp[fkey(hcur, a, kk)].is_init()); }
                        }
                        lemma_nocopy_from(*c, hcur, s0, *t, rvp);
                        lemma_modify(*c, hcur, s0, s2t, *t, 0, 0, rv, rvp, rptr, 0, a, o2);
                        let h2 = with_obj(hcur, a, o2);
                        lemma_mk_change(*c, *m, hcur, h2, mk, rvp, stk, sp, a);
                        // Zapped relative to the hidden heap.
                        assert(zapped_arr(*c, hs, obj(hs, a), o2)) by {
                            assert forall|kk: int| 0 <= kk < obj(hs, a).words.len() implies #[trigger] o2.words[kk] == obj(hs, a).words[kk]
                                || (2 <= kk && (kk - 2) % 2 == 1 && o2.words[kk] == AVal::Ref(c.nullid@) && obj(hs, a).words[kk] is Ref
                                    && 0 <= obj(hs, a).words[kk]->Ref_0 < hs.objs.len() && hcid(hdr(obj(hs, obj(hs, a).words[kk]->Ref_0))) != c.tomb_cid) by {
                                if kk == k {
                                    assert(oc.words[kk] == obj(hs, a).words[kk] || oc.words[kk] == AVal::Ref(c.nullid@));
                                    assert(!from(hcur, c.nullid@));
                                    assert(oc.words[kk] == obj(hs, a).words[kk]);
                                    assert(hd == hdr(obj(hcur, x)));
                                    assert(hcid(hdr(obj(hcur, x))) == hcid(hdr(obj(hs, x))));
                                }
                            }
                        }
                        assert(same_cids(hs, h2)) by {
                            assert forall|y: int| #![trigger obj(h2, y)] 0 <= y < hs.objs.len() implies hcid(hdr(obj(h2, y))) == hcid(hdr(obj(hs, y)))
                                && htag(hdr(obj(h2, y))) == htag(hdr(obj(hs, y))) by {
                                assert(obj(hcur, y) == obj(h2, y) || y == a);
                            }
                            assert forall|y: int| #![trigger size(h2, y)] 0 <= y < hs.objs.len() implies size(h2, y) == size(hs, y) by {
                                assert(size(hcur, y) == size(h2, y));
                            }
                        }
                        assert(same_cids(hc, h2)) by {
                            assert forall|y: int| #![trigger obj(h2, y)] 0 <= y < hc.objs.len() implies hcid(hdr(obj(h2, y))) == hcid(hdr(obj(hc, y)))
                                && htag(hdr(obj(h2, y))) == htag(hdr(obj(hc, y))) by {
                                assert(obj(hcur, y) == obj(h2, y) || y == a);
                            }
                            assert forall|y: int| #![trigger size(h2, y)] 0 <= y < hc.objs.len() implies size(h2, y) == size(hc, y) by {
                                assert(size(hcur, y) == size(h2, y));
                            }
                        }
                        assert forall|y: int| #![trigger obj(h2, y)] 0 <= y < n && y != a implies obj(h2, y) == obj(hc, y) by {
                            assert(obj(h2, y) == obj(hcur, y));
                        }
                        assert(obj(h2, a) == o2);
                        assert(st.order.len() == 0);
                        hcur = h2;
                    }
                    zapped = true;
                }
            }
        }
        k += 2;
    }
    (zapped, Ghost(hcur))
}
} // verus!
