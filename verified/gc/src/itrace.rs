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

/// `zapped_arr` is reflexive for arrays.
pub proof fn lemma_zapped_refl(c: Ctx, h: H, o: AObj)
    requires htag(hdr(o)) == ARRAY_TAG,
    ensures zapped_arr(c, h, o, o),
{
}

/// The weak pass's state relative to the hidden heap: every object
/// unchanged, a hidden map restored or reset, or an array of a hidden map's
/// backing list zapped.
pub open spec fn wstate(c: Ctx, hs: H, hc: H, nodes2: Seq<Node>, ncb: int) -> bool {
    &&& same_cids(hs, hc)
    &&& forall|x: int| 0 <= x < hs.objs.len() ==> #[trigger] wchanged(c, hs, hc, nodes2, ncb, x)
}

/// The dead values of the backing array of the map whose backing field
/// holds `bk` (the word `bkw`; node `m0` hides it): if `bk` is a from-space
/// list whose array field holds a from-space array, that array is zapped
/// (`zap_ip`). Returns whether a value was nulled.
pub fn weak_backing(c: &Ctx, m: &MCtx, t: &Tos, bkw: usize, Ghost(stk): Ghost<Seq<usize>>, Ghost(sp): Ghost<int>,
                    Ghost(hs): Ghost<H>, Ghost(hc): Ghost<H>, Ghost(nodes2): Ghost<Seq<Node>>, Ghost(ncb): Ghost<int>, Ghost(m0): Ghost<int>,
                    Ghost(mk): Ghost<Mk>,
                    Ghost(rptr): Ghost<*mut usize>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(rvp): Ghost<Seq<AVal>>,
                    Tracked(st): Tracked<&mut St>, Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                    Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>) -> (r: (bool, Ghost<H>))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hc), heap_ok(*c, hs),
        nocopy(*c, hc, *old(st), *t, rvp), roots_ok(*c, hc, *old(st), rptr, rv, 0),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), *mb == mk.mb,
        mk_inv(*c, *m, hc, mk, rvp, stk, sp), forall|j: int| #[trigger] marked(mk, j) ==> mk.black.contains(j),
        wstate(*c, hs, hc, nodes2, ncb), c.map_cid != c.list_cid,
        0 <= m0 < ncb, nodes2[m0].hid, bkw == enc(hc.addr, nodes2[m0].bk), slot_ok(*c, hc.objs.len() as int, nodes2[m0].bk),
        forall|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid ==> nodes2[m2].key is Ref && from(hs, nodes2[m2].key->Ref_0)
            && hcid(hdr(obj(hs, nodes2[m2].key->Ref_0))) == c.map_cid && htag(hdr(obj(hs, nodes2[m2].key->Ref_0))) == INSTANCE_TAG,
    ensures ({
        let h2 = r.1@;
        &&& heap_ok(*c, h2) && nocopy(*c, h2, *final(st), *t, rvp) && roots_ok(*c, h2, *final(st), rptr, rv, 0)
        &&& mk_inv(*c, *m, h2, mk, rvp, stk, sp)
        &&& wstate(*c, hs, h2, nodes2, ncb) && same_cids(hc, h2)
        &&& forall|y: int| #![trigger obj(h2, y)] 0 <= y < hc.objs.len() && obj(h2, y) != obj(hc, y) ==>
                htag(hdr(obj(hc, y))) == ARRAY_TAG
    }),
{
    let ghost n = hc.objs.len() as int;
    let ghost bk = nodes2[m0].bk;
    proof { lemma_nocopy_from(*c, hc, *st, *t, rvp); }
    let (isl, lpi, ls, loff) = locate(c, bkw, Ghost(hc), Ghost(bk), Tracked(ro));
    if !isl {
        return (false, Ghost(hc));
    }
    let ghost l = bk->Ref_0;
    proof {
        lemma_from_obj(*c, hc, l);
        assert(obj(hc, l).words[0] is Raw);
        lemma_raw_at(*c, hc, st.fp, l);
        assert(fs(*c, lpi as int) + pbytes(*c) < usize::MAX);
    }
    let lhd = oword(c, ls, loff, 0, Ghost(hc), Ghost(l), Tracked(&st.fp));
    let lpage = c.base.with_addr(ls);
    proof { assert(lpage == fptr(*c, lpi as int)); }
    let (lsz, llo, lhi) = obj_layout(c, lpage, loff, Ghost(lpi as int), Tracked(&st.fp), Ghost(obj(hc, l)), Ghost(c.pw as int), Tracked(&ro.ctp));
    if !((lhd >> 1) & 15 == INSTANCE_TAG && (lhd >> 6) == c.list_cid && llo == 1 && lhi >= 2) {
        return (false, Ghost(hc));
    }
    // The list is not a hidden map (its class is the list class), nor an
    // array: it is as in the hidden heap.
    proof {
        assert(lhd == hdr(obj(hc, l)));
        assert(wchanged(*c, hs, hc, nodes2, ncb, l));
        assert(hcid(hdr(obj(hc, l))) == hcid(hdr(obj(hs, l))) && htag(hdr(obj(hc, l))) == htag(hdr(obj(hs, l))));
        if obj(hc, l) != obj(hs, l) {
            if exists|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid && nodes2[m2].key == AVal::Ref(l) {
                let m2 = choose|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid && nodes2[m2].key == AVal::Ref(l);
                assert(hcid(hdr(obj(hs, l))) == c.map_cid);
            } else {
                assert(zapped_arr(*c, hs, obj(hs, l), obj(hc, l)));
            }
        }
        assert(obj(hc, l) == obj(hs, l));
        assert(lay(obj(hc, l)).lo == 1 && lay(obj(hc, l)).hi >= 2);
        assert(slots_ok(*c, hc, l));
        assert(slot_ok(*c, n, obj(hc, l).words[1]));
    }
    let aw = oword(c, ls, loff, 1, Ghost(hc), Ghost(l), Tracked(&st.fp));
    let ghost av = obj(hc, l).words[1];
    let (isa, api, as_, aoff) = locate(c, aw, Ghost(hc), Ghost(av), Tracked(ro));
    if !isa {
        return (false, Ghost(hc));
    }
    let ghost a = av->Ref_0;
    proof {
        lemma_from_obj(*c, hc, a);
        assert(obj(hc, a).words[0] is Raw);
    }
    let ahd = oword(c, as_, aoff, 0, Ghost(hc), Ghost(a), Tracked(&st.fp));
    if (ahd >> 1) & 15 != ARRAY_TAG {
        return (false, Ghost(hc));
    }
    proof {
        assert(ahd == hdr(obj(hc, a)));
        assert(backing(*c, hs, bk, a));
        assert(wchanged(*c, hs, hc, nodes2, ncb, a));
        assert(htag(hdr(obj(hs, a))) == ARRAY_TAG);
        if obj(hc, a) == obj(hs, a) {
            lemma_zapped_refl(*c, hs, obj(hs, a));
        } else if exists|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid && nodes2[m2].key == AVal::Ref(a)
            && (obj(hc, a) == unhide(obj(hs, a), nodes2[m2].ix, nodes2[m2].bk) || obj(hc, a) == killed(obj(hs, a), c.nullid@, true)) {
            let m2 = choose|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid && nodes2[m2].key == AVal::Ref(a);
            assert(hcid(hdr(obj(hs, a))) == c.map_cid);
            assert(htag(hdr(obj(hs, a))) == INSTANCE_TAG);
        }
        assert(zapped_arr(*c, hs, obj(hs, a), obj(hc, a)));
    }
    let (z, h2r) = zap_ip(c, m, t, as_, aoff, Ghost(stk), Ghost(sp), Ghost(hs), Ghost(hc), Ghost(a), Ghost(mk), Ghost(rptr), Ghost(rv), Ghost(rvp),
                          Tracked(st), Tracked(ro), Tracked(mtp), Tracked(mb));
    let ghost h2 = h2r@;
    proof {
        assert forall|x: int| 0 <= x < hs.objs.len() implies #[trigger] wchanged(*c, hs, h2, nodes2, ncb, x) by {
            if x == a {
                assert(from(hs, a) && zapped_arr(*c, hs, obj(hs, a), obj(h2, a)) && nodes2[m0].hid && backing(*c, hs, nodes2[m0].bk, a));
            } else {
                assert(obj(h2, x) == obj(hc, x));
                assert(wchanged(*c, hs, hc, nodes2, ncb, x));
            }
        }
    }
    (z, h2r)
}

/// The marking state between the passes: the stack empty, no overflow,
/// every marked object black.
pub open spec fn mquiet(c: Ctx, m: MCtx, h: H, mk: Mk, rvp: Seq<AVal>, stk: Seq<usize>, sp: int, ovf: bool) -> bool {
    &&& mk_inv(c, m, h, mk, rvp, stk, sp)
    &&& sp == 0 && !ovf
    &&& forall|j: int| #[trigger] marked(mk, j) ==> mk.black.contains(j)
}

/// A marked weak map gets its hidden fields back (`ix`, `bk`: the words
/// `ixw`, `bkw`), they are marked as its slots 3 and 4, and the marking is
/// drained.
pub fn restore_ip(c: &Ctx, m: &MCtx, t: &Tos, s: usize, off: usize, ixw: usize, bkw: usize,
                  stk: &mut [usize; MSTACK], sp: &mut usize, ovf: &mut bool,
                  Ghost(hc): Ghost<H>, Ghost(k): Ghost<int>, Ghost(ix): Ghost<AVal>, Ghost(bk): Ghost<AVal>,
                  Ghost(rptr): Ghost<*mut usize>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(rvp): Ghost<Seq<AVal>>,
                  Tracked(st): Tracked<&mut St>, Tracked(mk): Tracked<&mut Mk>, Tracked(ro): Tracked<&Ro>,
                  Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>) -> (r: Ghost<H>)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hc),
        nocopy(*c, hc, *old(st), *t, rvp), roots_ok(*c, hc, *old(st), rptr, rv, 0),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        mquiet(*c, *m, hc, *old(mk), rvp, old(stk)@, *old(sp) as int, *old(ovf)),
        from(hc, k), marked(*old(mk), k), s == fs(*c, fpg(hc, k)), off == foff(hc, k),
        lay(obj(hc, k)).lo == 1, lay(obj(hc, k)).hi >= 5,
        obj(hc, k).words[3] == AVal::Raw(0), obj(hc, k).words[4] == AVal::Raw(0),
        ixw == enc(hc.addr, ix), bkw == enc(hc.addr, bk),
        slot_ok(*c, hc.objs.len() as int, ix), slot_ok(*c, hc.objs.len() as int, bk),
    ensures ({
        let h2 = r@;
        &&& h2 == with_obj(hc, k, unhide(obj(hc, k), ix, bk))
        &&& heap_ok(*c, h2) && nocopy(*c, h2, *final(st), *t, rvp) && roots_ok(*c, h2, *final(st), rptr, rv, 0)
        &&& mquiet(*c, *m, h2, *final(mk), rvp, final(stk)@, *final(sp) as int, *final(ovf))
        &&& mgrow(*old(mk), *final(mk))
        &&& ix is Ref && from(h2, ix->Ref_0) ==> marked(*final(mk), ix->Ref_0)
        &&& bk is Ref && from(h2, bk->Ref_0) ==> marked(*final(mk), bk->Ref_0)
    }),
{
    let ghost o = obj(hc, k);
    let ghost o2 = unhide(o, ix, bk);
    let ghost n = hc.objs.len() as int;
    let ghost s0 = *st;
    let ghost mk0 = *mk;
    proof {
        lemma_nocopy_from(*c, hc, *st, *t, rvp);
        lemma_from_obj(*c, hc, k);
        lemma_w();
        assert(fs(*c, fpg(hc, k)) + pbytes(*c) < usize::MAX);
        assert(fkey(hc, k, 3) == (fpg(hc, k), off + 3));
        assert(fkey(hc, k, 4) == (fpg(hc, k), off + 4));
        assert(wperm_ok(st.fp, (fpg(hc, k), off + 3), fptr(*c, fpg(hc, k)), off + 3));
        assert(wperm_ok(st.fp, (fpg(hc, k), off + 4), fptr(*c, fpg(hc, k)), off + 4));
        assert((off + 4) * W <= c.pw * W) by (nonlinear_arith) requires off + 4 <= c.pw, W > 0;
        assert((off + 3) * W <= c.pw * W) by (nonlinear_arith) requires off + 3 <= c.pw, W > 0;
    }
    let page = c.base.with_addr(s);
    proof { assert(page == fptr(*c, fpg(hc, k))); }
    wr(page, off + 3, ixw, Ghost((fpg(hc, k), off + 3)), Tracked(&mut st.fp));
    proof { assert(wperm_ok(st.fp, (fpg(hc, k), off + 4), fptr(*c, fpg(hc, k)), off + 4)); }
    wr(page, off + 4, bkw, Ghost((fpg(hc, k), off + 4)), Tracked(&mut st.fp));
    let ghost h2 = with_obj(hc, k, o2);
    proof {
        let s2 = *st;
        assert(lay(o2) == lay(o));
        assert(o2.words[0] == o.words[0]);
        assert(cls_ok(*c, o));
        assert(same_shape(*c, n, o, o2)) by {
            assert(obj_ok(o));
            assert forall|kk: int| lay(o2).lo <= kk < lay(o2).hi implies #[trigger] slot_ok(*c, n, o2.words[kk]) by {
                if kk != 3 && kk != 4 { assert(slots_ok(*c, hc, k)); assert(slot_ok(*c, n, o.words[kk])); }
            }
            assert forall|kk: int| 0 <= kk < lay(o2).size && !(lay(o2).lo <= kk < lay(o2).hi) implies #[trigger] o2.words[kk] is Raw by {
                assert(o.words[kk] is Raw);
            }
        }
        assert forall|i: int, kk: int| 0 <= i < c.nf && 0 <= kk < c.pw implies #[trigger] wperm_ok(s2.fp, (i, kk), fptr(*c, i), kk) by {
            assert(wperm_ok(s0.fp, (i, kk), fptr(*c, i), kk));
        }
        assert forall|q: (int, int)| !(q.0 == fpg(hc, k) && foff(hc, k) <= q.1 < foff(hc, k) + size(hc, k)) implies
            #[trigger] s2.fp[q] == s0.fp[q] by {}
        assert forall|kk: int| 0 <= kk < size(hc, k) implies (#[trigger] s2.fp[fkey(hc, k, kk)]).is_init()
            && s2.fp[fkey(hc, k, kk)].value() == wval(o2, hc.addr, kk) by {
            assert(fkey(hc, k, kk) == (fpg(hc, k), off + kk));
            if kk != 3 && kk != 4 { assert(s0.fp[fkey(hc, k, kk)].is_init()); }
        }
        lemma_nocopy_from(*c, hc, s0, *t, rvp);
        lemma_modify(*c, hc, s0, s2, *t, 0, 0, rv, rvp, rptr, 0, k, o2);
        assert forall|y: int| #![trigger obj(h2, y)] 0 <= y < n && y != k implies obj(h2, y) == obj(hc, y) by {}
        assert forall|ss: int| 0 <= ss < o.words.len() && ss != 3 && ss != 4 implies #[trigger] o2.words[ss] == o.words[ss] by {}
        assert(!mk.sid.contains(k)) by { if mk.sid.contains(k) { let q = choose|q: int| 0 <= q < mk.sid.len() && mk.sid[q] == k; } }
        lemma_mk_restore(*c, *m, hc, h2, mk0, rvp, stk@, *sp as int, k);
        mk.black = mk0.black.remove(k);
        let mk1 = *mk;
        assert(pend_ok(h2, mk1, *ovf, c.nf as int, 0, k)) by {
            assert forall|jj: int| #[trigger] marked(mk1, jj) && !mk1.black.contains(jj) && jj != k implies
                mk1.sid.contains(jj) || *ovf || after(h2, jj, c.nf as int, 0) by {
                assert(marked(mk0, jj) && mk0.black.contains(jj));
            }
        }
        assert(mk1.order[mk1.pos[k]] == k);
        assert(obj(h2, k) == o2);
        assert(is_ref(o2, 3) && is_ref(o2, 4));
        lemma_nocopy_from(*c, h2, *st, *t, rvp);
    }
    let ghost mk1 = *mk;
    mark_val(c, m, ixw, stk, sp, ovf, Ghost(h2), Ghost(ix), Ghost((mk1.pos[k], 3int)), Ghost(rvp),
             Ghost(c.nf as int), Ghost(0), Ghost(k), Tracked(mk), Tracked(ro), Tracked(mtp));
    let ghost mk2 = *mk;
    proof { assert(mk2.order[mk2.pos[k]] == k); assert(marked(mk1, k)); }
    mark_val(c, m, bkw, stk, sp, ovf, Ghost(h2), Ghost(bk), Ghost((mk2.pos[k], 4int)), Ghost(rvp),
             Ghost(c.nf as int), Ghost(0), Ghost(k), Tracked(mk), Tracked(ro), Tracked(mtp));
    proof {
        let mk3 = *mk;
        lemma_mgrow_trans(mk1, mk2, mk3);
        assert(marked(mk3, k));
        if ix is Ref && from(h2, ix->Ref_0) { assert(marked(mk2, ix->Ref_0)); }
        // k is black again: its slots 3 and 4 are marked now, the others were.
        mk.black = mk3.black.insert(k);
        let mk4 = *mk;
        assert(black_ok(h2, mk4)) by {
            assert forall|jj: int| #[trigger] mk4.black.contains(jj) implies marked(mk4, jj) by {
                if jj != k { assert(mk3.black.contains(jj)); }
            }
            assert forall|jj: int, ss: int| mk4.black.contains(jj) && is_ref(obj(h2, jj), ss) && #[trigger] obj(h2, jj).words[ss] is Ref
                && from(h2, obj(h2, jj).words[ss]->Ref_0) implies marked(mk4, obj(h2, jj).words[ss]->Ref_0) by {
                if jj == k {
                    if ss != 3 && ss != 4 {
                        assert(o2.words[ss] == o.words[ss]);
                        assert(mk0.black.contains(k));
                        assert(obj(hc, k).words[ss] is Ref);
                        assert(from(hc, obj(hc, k).words[ss]->Ref_0));
                        assert(marked(mk0, obj(hc, k).words[ss]->Ref_0));
                        assert(marked(mk1, obj(hc, k).words[ss]->Ref_0));
                    } else if ss == 3 {
                        assert(marked(mk2, ix->Ref_0));
                    }
                } else {
                    assert(mk3.black.contains(jj));
                }
            }
        }
        assert(stack_ok(h2, mk4, stk@, *sp as int)) by {
            assert forall|q: int| 0 <= q < *sp implies marked(mk4, #[trigger] mk4.sid[q]) && !mk4.black.contains(mk4.sid[q])
                && stk@[q] == h2.addr[mk4.sid[q]] by {
                assert(mk4.sid[q] != k) by {
                    // Only objects newly marked were pushed; k was marked before.
                    assert(mk0.sid.len() == 0);
                    assert(marked(mk3, mk3.sid[q]) && !mk3.black.contains(mk3.sid[q]));
                    if mk3.sid[q] == k {
                        assert(q < mk3.sid.len());
                        if q < mk2.sid.len() {
                            assert(mk2.sid[q] == k);
                            assert(mk1.sid.len() == 0);
                            assert(!marked(mk1, mk2.sid[mk2.sid.len() - 1]));
                        } else {
                            assert(!marked(mk2, mk3.sid[mk3.sid.len() - 1]));
                        }
                    }
                }
            }
        }
        assert(mpar_ok(h2, mk4, rvp)) by {
            assert forall|kk: int| 0 <= kk < mk4.order.len() implies #[trigger] mparent_ok(h2, mk4, rvp, kk) by {
                assert(mparent_ok(h2, mk3, rvp, kk));
            }
        }
        assert(mbk_ok(h2, mk4)) by {
            assert forall|jj: int| #[trigger] marked(mk4, jj) implies 0 <= mk4.pos[jj] < mk4.order.len() && mk4.order[mk4.pos[jj]] == jj by {
                assert(marked(mk3, jj));
            }
            assert forall|kk: int| 0 <= kk < mk4.order.len() implies from(h2, #[trigger] mk4.order[kk]) && mk4.pos.contains_key(mk4.order[kk])
                && mk4.pos[mk4.order[kk]] == kk by {
                assert(mk3.order[kk] == mk4.order[kk]);
            }
        }
        assert(bits_ok(*c, *m, h2, mk4));
        assert(pend_ok(h2, mk4, *ovf, c.nf as int, 0, -1)) by {
            assert forall|jj: int| #[trigger] marked(mk4, jj) && !mk4.black.contains(jj) && jj != -1 implies
                mk4.sid.contains(jj) || *ovf || after(h2, jj, c.nf as int, 0) by {
                assert(jj != k);
                assert(marked(mk3, jj) && !mk3.black.contains(jj));
            }
        }
    }
    let ghost mk4 = *mk;
    proof {
        lemma_mgrow_trans(mk1, mk2, *mk);
        assert(mgrow(mk0, mk4)) by {
            assert forall|kk: int| 0 <= kk < mk0.order.len() implies mk4.order[kk] == mk0.order[kk] && mk4.parent[kk] == mk0.parent[kk] by {
                assert(mk1.order[kk] == mk0.order[kk]);
            }
            assert forall|jj: int| #[trigger] marked(mk0, jj) implies marked(mk4, jj) && mk4.pos[jj] == mk0.pos[jj] by {
                assert(marked(mk1, jj));
            }
            assert(mk0.black.subset_of(mk4.black)) by {
                assert forall|jj: int| mk0.black.contains(jj) implies mk4.black.contains(jj) by {
                    if jj != k { assert(mk1.black.contains(jj)); }
                }
            }
        }
        lemma_nocopy_from(*c, h2, *st, *t, rvp);
    }
    drain_all(c, m, stk, sp, ovf, Ghost(h2), Ghost(rvp), Tracked(mk), Tracked(ro), Tracked(mtp), Tracked(&st.fp));
    proof {
        lemma_mgrow_trans(mk0, mk4, *mk);
        if ix is Ref && from(h2, ix->Ref_0) { assert(marked(mk4, ix->Ref_0)); }
        if bk is Ref && from(h2, bk->Ref_0) { assert(marked(mk4, bk->Ref_0)); }
    }
    Ghost(h2)
}

/// The node words the weak pass reads, as `hide_maps` left them.
pub open spec fn wnodes_in(np: Map<int, PointsTo<usize>>, h: H, nodes: Seq<Node>, nodes2: Seq<Node>, ncb: int) -> bool {
    &&& forall|m: int| 0 <= m < ncb ==> (#[trigger] np[6 * m + 1]).is_init() && np[6 * m + 1].value() == enc(h.addr, nodes[m].key)
    &&& forall|m: int| 0 <= m < ncb ==> (#[trigger] np[6 * m + 3]).is_init()
            && np[6 * m + 3].value() == (if nodes2[m].hid { HIDDEN } else { 0 })
    &&& forall|m: int| 0 <= m < ncb && (#[trigger] nodes2[m]).hid ==>
            np[6 * m + 4].is_init() && np[6 * m + 4].value() == enc(h.addr, nodes2[m].ix)
            && np[6 * m + 5].is_init() && np[6 * m + 5].value() == enc(h.addr, nodes2[m].bk)
}

/// THE WEAK PASS IN PLACE: for each callback node whose weak map is hidden,
/// a marked map gets its backing array's dead values nulled and its fields
/// back (marked, and the marking drained); an unmarked one is reset. The
/// node's mark word says whether values were nulled.
pub fn weak_ip(c: &Ctx, m: &MCtx, t: &Tos, nptr: *mut usize, ncb: usize, nn: usize,
               stk: &mut [usize; MSTACK], sp: &mut usize, ovf: &mut bool,
               Ghost(h): Ghost<H>, Ghost(hs): Ghost<H>, Ghost(nodes): Ghost<Seq<Node>>, Ghost(nodes2): Ghost<Seq<Node>>,
               Ghost(rptr): Ghost<*mut usize>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(rvp): Ghost<Seq<AVal>>,
               Tracked(st): Tracked<&mut St>, Tracked(mk): Tracked<&mut Mk>, Tracked(ro): Tracked<&Ro>,
               Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>)
    -> (r: (Ghost<H>, Ghost<Seq<Node>>))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hs), heap_ok(*c, h),
        nocopy(*c, hs, *old(st), *t, rvp), roots_ok(*c, hs, *old(st), rptr, rv, 0),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        mquiet(*c, *m, hs, *old(mk), rvp, old(stk)@, *old(sp) as int, *old(ovf)),
        c.map_cid != c.list_cid, ncb <= nn, nodes.len() == nn,
        hide_ok(*c, h, hs, nodes, nodes2, ncb as int), keys_ok(h, nodes, ncb as int),
        forall|m2: int| 0 <= m2 < nn ==> slot_ok(*c, h.objs.len() as int, (#[trigger] nodes[m2]).key),
        nodes_mem(*old(np), nptr, nn as int), wnodes_in(*old(np), h, nodes, nodes2, ncb as int),
    ensures ({
        let hw = r.0@;
        let nodesw = r.1@;
        &&& heap_ok(*c, hw) && nocopy(*c, hw, *final(st), *t, rvp) && roots_ok(*c, hw, *final(st), rptr, rv, 0)
        &&& mquiet(*c, *m, hw, *final(mk), rvp, final(stk)@, *final(sp) as int, *final(ovf))
        &&& mgrow(*old(mk), *final(mk))
        &&& weak_ok(*c, hs, hw, nodes2, nodesw, ncb as int) && same_cids(hs, hw)
        &&& nodes_mem(*final(np), nptr, nn as int)
        &&& forall|q: int| !mark_word(q, ncb as int) ==> #[trigger] final(np)[q] == old(np)[q]
        &&& forall|m2: int| 0 <= m2 < ncb ==> (#[trigger] final(np)[6 * m2 + 3]).is_init()
                && (final(np)[6 * m2 + 3].value() == ZAPPED) == nodesw[m2].zap
    }),
{
    let ghost np0 = *np;
    let ghost mk0 = *mk;
    let ghost mut hc = hs;
    let ghost mut nc = nodes2.map_values(|nd: Node| Node { zap: false, ..nd });
    let ghost n = hs.objs.len() as int;
    proof {
        assert forall|x: int| 0 <= x < hs.objs.len() implies #[trigger] wchanged(*c, hs, hc, nodes2, ncb as int, x) by {}
        assert forall|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid implies nodes2[m2].key is Ref && from(hs, nodes2[m2].key->Ref_0)
            && hcid(hdr(obj(hs, nodes2[m2].key->Ref_0))) == c.map_cid && htag(hdr(obj(hs, nodes2[m2].key->Ref_0))) == INSTANCE_TAG by {
            assert(obj(hs, nodes2[m2].key->Ref_0) == hidden(obj(h, nodes2[m2].key->Ref_0)));
            assert(nodes2[m2] == (Node { ix: nodes2[m2].ix, bk: nodes2[m2].bk, hid: nodes2[m2].hid, ..nodes[m2] }));
        }
    }
    let mut i: usize = 0;
    while i < ncb
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hs), heap_ok(*c, h), heap_ok(*c, hc),
            nocopy(*c, hc, *st, *t, rvp), roots_ok(*c, hc, *st, rptr, rv, 0),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
            mquiet(*c, *m, hc, *mk, rvp, stk@, *sp as int, *ovf), mgrow(mk0, *mk),
            c.map_cid != c.list_cid, ncb <= nn, nodes.len() == nn, nc.len() == nn, i <= ncb, n == hs.objs.len(),
            hide_ok(*c, h, hs, nodes, nodes2, ncb as int), keys_ok(h, nodes, ncb as int),
            forall|m2: int| 0 <= m2 < nn ==> slot_ok(*c, h.objs.len() as int, (#[trigger] nodes[m2]).key),
            forall|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid ==> nodes2[m2].key is Ref && from(hs, nodes2[m2].key->Ref_0)
                && hcid(hdr(obj(hs, nodes2[m2].key->Ref_0))) == c.map_cid && htag(hdr(obj(hs, nodes2[m2].key->Ref_0))) == INSTANCE_TAG,
            wstate(*c, hs, hc, nodes2, ncb as int),
            forall|m2: int| 0 <= m2 < nn ==> #[trigger] nc[m2] == (Node { zap: nc[m2].zap, ..nodes2[m2] }),
            forall|m2: int| 0 <= m2 < nn && (#[trigger] nc[m2]).zap ==> nodes2[m2].hid && m2 < i,
            forall|m2: int| i <= m2 < ncb && (#[trigger] nodes2[m2]).hid ==> obj(hc, nodes2[m2].key->Ref_0) == obj(hs, nodes2[m2].key->Ref_0),
            forall|m2: int| 0 <= m2 < i && (#[trigger] nodes2[m2]).hid ==>
                obj(hc, nodes2[m2].key->Ref_0) == unhide(obj(hs, nodes2[m2].key->Ref_0), nodes2[m2].ix, nodes2[m2].bk)
                || obj(hc, nodes2[m2].key->Ref_0) == killed(obj(hs, nodes2[m2].key->Ref_0), c.nullid@, true),
            nodes_mem(*np, nptr, nn as int),
            forall|q: int| !mark_word(q, ncb as int) ==> #[trigger] np[q] == np0[q],
            forall|m2: int| i <= m2 < ncb ==> #[trigger] np[6 * m2 + 3] == np0[6 * m2 + 3],
            forall|m2: int| 0 <= m2 < i ==> (#[trigger] np[6 * m2 + 3]).is_init() && (np[6 * m2 + 3].value() == ZAPPED) == nc[m2].zap,
            wnodes_in(np0, h, nodes, nodes2, ncb as int),
        decreases ncb - i,
    {
        let ghost ii = i as int;
        proof {
            assert(np[6 * ii + 3] == np0[6 * ii + 3]);
            assert(np0[6 * ii + 3].is_init());
        }
        let mw = nword(nptr, 6 * i + 3, Ghost(nn as int), Tracked(&*np));
        if mw == HIDDEN {
            let ghost nd = nodes2[ii];
            let ghost k = nd.key->Ref_0;
            let ghost oj = obj(h, k);
            let ghost h1 = hc;
            proof {
                assert(nd.hid);
                assert(nodes2[ii] == (Node { ix: nd.ix, bk: nd.bk, hid: nd.hid, ..nodes[ii] }));
                assert(obj(hc, k) == obj(hs, k));
                assert(obj(hs, k) == hidden(oj));
                lemma_from_obj(*c, h, k);
                assert(slots_ok(*c, h, k));
                assert(weak_map(*c, oj));
                assert(lay(oj).lo == 1 && lay(oj).hi >= 5);
                assert(slot_ok(*c, h.objs.len() as int, oj.words[3]) && slot_ok(*c, h.objs.len() as int, oj.words[4]));
                assert(!mark_word(6 * ii + 1, ncb as int));
                assert(np[6 * ii + 1] == np0[6 * ii + 1]);
                assert(!mark_word(6 * ii + 4, ncb as int));
                assert(np[6 * ii + 4] == np0[6 * ii + 4]);
                assert(!mark_word(6 * ii + 5, ncb as int));
                assert(np[6 * ii + 5] == np0[6 * ii + 5]);
                assert(nd.key == nodes[ii].key);
                assert(hc.addr == h.addr);
            }
            let kw = nword(nptr, 6 * i + 1, Ghost(nn as int), Tracked(&*np));
            let ixw = nword(nptr, 6 * i + 4, Ghost(nn as int), Tracked(&*np));
            let bkw = nword(nptr, 6 * i + 5, Ghost(nn as int), Tracked(&*np));
            let (isk, kpi, ks, koff) = locate(c, kw, Ghost(hc), Ghost(nd.key), Tracked(ro));
            proof { assert(isk); lemma_from_obj(*c, hc, k); }
            let mkd = mbit_at(c, m, kpi, koff, Tracked(mtp), Tracked(&mk.mb));
            proof { assert(mbit(mk.mb, fpg(hc, k), foff(hc, k)) <==> marked(*mk, k)); }
            let ghost h2: H;
            let z: bool;
            if mkd {
                let (zz, hbr) = weak_backing(c, m, t, bkw, Ghost(stk@), Ghost(*sp as int), Ghost(hs), Ghost(hc), Ghost(nodes2), Ghost(ncb as int), Ghost(ii),
                                             Ghost(*mk), Ghost(rptr), Ghost(rv), Ghost(rvp), Tracked(st), Tracked(ro), Tracked(mtp), Tracked(&mk.mb));
                let ghost hb = hbr@;
                proof {
                    assert(htag(hdr(obj(hc, k))) == INSTANCE_TAG);
                    assert(obj(hb, k) == obj(hc, k));
                    assert(from(hb, k));
                    assert(lay(hidden(oj)) == lay(oj));
                }
                let hr = restore_ip(c, m, t, ks, koff, ixw, bkw, stk, sp, ovf, Ghost(hb), Ghost(k), Ghost(nd.ix), Ghost(nd.bk),
                                    Ghost(rptr), Ghost(rv), Ghost(rvp), Tracked(st), Tracked(mk), Tracked(ro), Tracked(mtp));
                proof {
                    h2 = hr@;
                    assert(obj(h2, k) == unhide(obj(hs, k), nd.ix, nd.bk));
                    assert forall|x: int| 0 <= x < hs.objs.len() implies #[trigger] wchanged(*c, hs, h2, nodes2, ncb as int, x) by {
                        if x == k {
                            assert(0 <= ii < ncb && nodes2[ii].hid && nodes2[ii].key == AVal::Ref(x));
                        } else {
                            assert(obj(h2, x) == obj(hb, x));
                            assert(wchanged(*c, hs, hb, nodes2, ncb as int, x));
                        }
                    }
                    assert(same_cids(hs, h2)) by {
                        assert forall|y: int| #![trigger obj(h2, y)] 0 <= y < hs.objs.len() implies hcid(hdr(obj(h2, y))) == hcid(hdr(obj(hs, y)))
                            && htag(hdr(obj(h2, y))) == htag(hdr(obj(hs, y))) by {
                            assert(obj(h2, y) == obj(hb, y) || y == k);
                        }
                        assert forall|y: int| #![trigger size(h2, y)] 0 <= y < hs.objs.len() implies size(h2, y) == size(hs, y) by {
                            assert(size(hb, y) == size(hs, y));
                            if y == k { assert(lay(obj(h2, k)) == lay(obj(hb, k))); }
                        }
                    }
                    assert forall|y: int| #![trigger obj(h2, y)] 0 <= y < n && y != k && obj(h2, y) != obj(hc, y) implies
                        htag(hdr(obj(hc, y))) == ARRAY_TAG by {
                        assert(obj(h2, y) == obj(hb, y));
                    }
                }
                z = zz;
            } else {
                proof {
                    lemma_nocopy_from(*c, hc, *st, *t, rvp);
                    assert(active(oj));
                    assert(hdr(hidden(oj)) == hdr(oj));
                    assert(active(obj(hc, k)));
                    assert(!copied(*st, k));
                }
                let ghost mkq = *mk;
                kill_key(c, ks, koff, true, Ghost(hc), Ghost(k), Ghost(*t), Ghost(0), Ghost(0), Ghost(rv), Ghost(rvp), Ghost(rptr), Ghost(0),
                         Tracked(st), Tracked(ro));
                proof {
                    h2 = with_obj(hc, k, killed(obj(hc, k), c.nullid@, true));
                    assert(st.order.len() == 0);
                    lemma_mk_change(*c, *m, hc, h2, *mk, rvp, stk@, *sp as int, k);
                    lemma_clear_bit(hdr(obj(hc, k)));
                    if resettable(obj(hc, k)) { assert(hdr(reset(obj(hc, k), c.nullid@)) == hdr(obj(hc, k))); }
                    assert(hdr(obj(h2, k)) == (hdr(obj(hc, k)) - 32) as usize);
                    assert forall|x: int| 0 <= x < hs.objs.len() implies #[trigger] wchanged(*c, hs, h2, nodes2, ncb as int, x) by {
                        if x == k {
                            assert(0 <= ii < ncb && nodes2[ii].hid && nodes2[ii].key == AVal::Ref(x));
                        } else {
                            assert(obj(h2, x) == obj(hc, x));
                            assert(wchanged(*c, hs, hc, nodes2, ncb as int, x));
                        }
                    }
                    assert(same_cids(hs, h2)) by {
                        assert forall|y: int| #![trigger obj(h2, y)] 0 <= y < hs.objs.len() implies hcid(hdr(obj(h2, y))) == hcid(hdr(obj(hs, y)))
                            && htag(hdr(obj(h2, y))) == htag(hdr(obj(hs, y))) by {
                            assert(obj(h2, y) == obj(hc, y) || y == k);
                        }
                        assert forall|y: int| #![trigger size(h2, y)] 0 <= y < hs.objs.len() implies size(h2, y) == size(hs, y) by {
                            assert(size(hc, y) == size(hs, y));
                        }
                    }
                    assert(mquiet(*c, *m, h2, *mk, rvp, stk@, *sp as int, *ovf));
                    lemma_mgrow_refl_mk(*mk);
                }
                z = false;
            }
            let ghost np1 = *np;
            proof { assert(wperm_ok(*np, 6 * ii + 3, nptr, 6 * ii + 3)); }
            set_nword(nptr, 6 * i + 3, if z { ZAPPED } else { 0 }, Ghost(nn as int), Tracked(np));
            proof {
                let nc2 = nc.update(ii, Node { zap: z, ..nd });
                assert forall|m2: int| 0 <= m2 < nn implies #[trigger] nc2[m2] == (Node { zap: nc2[m2].zap, ..nodes2[m2] }) by {
                    if m2 != ii { assert(nc[m2] == (Node { zap: nc[m2].zap, ..nodes2[m2] })); }
                }
                assert forall|m2: int| 0 <= m2 < nn && (#[trigger] nc2[m2]).zap implies nodes2[m2].hid && m2 < i + 1 by {
                    if m2 != ii { assert(nc[m2].zap); }
                }
                assert forall|q: int| !mark_word(q, ncb as int) implies #[trigger] np[q] == np0[q] by {
                    assert(np1[q] == np0[q]);
                    assert(q != 6 * ii + 3) by { if q == 6 * ii + 3 { assert(mark_word(q, ncb as int)); } }
                }
                assert forall|m2: int| i + 1 <= m2 < ncb implies #[trigger] np[6 * m2 + 3] == np0[6 * m2 + 3] by {
                    assert(np1[6 * m2 + 3] == np0[6 * m2 + 3]);
                }
                assert forall|m2: int| 0 <= m2 < i + 1 implies (#[trigger] np[6 * m2 + 3]).is_init() && (np[6 * m2 + 3].value() == ZAPPED) == nc2[m2].zap by {
                    if m2 < i { assert(np[6 * m2 + 3] == np1[6 * m2 + 3]); }
                }
                // Keys are distinct: the other hidden maps did not change.
                assert forall|m2: int| i + 1 <= m2 < ncb && (#[trigger] nodes2[m2]).hid implies obj(h2, nodes2[m2].key->Ref_0) == obj(hs, nodes2[m2].key->Ref_0) by {
                    let k2 = nodes2[m2].key->Ref_0;
                    assert(nodes2[m2] == (Node { ix: nodes2[m2].ix, bk: nodes2[m2].bk, hid: nodes2[m2].hid, ..nodes[m2] }));
                    assert(nodes[m2].key != nodes[ii].key);
                    assert(k2 != k);
                    assert(htag(hdr(obj(hs, k2))) == INSTANCE_TAG);
                    assert(obj(hc, k2) == obj(hs, k2));
                    assert(0 <= k2 < n);
                }
                assert forall|m2: int| 0 <= m2 < i + 1 && (#[trigger] nodes2[m2]).hid implies
                    obj(h2, nodes2[m2].key->Ref_0) == unhide(obj(hs, nodes2[m2].key->Ref_0), nodes2[m2].ix, nodes2[m2].bk)
                    || obj(h2, nodes2[m2].key->Ref_0) == killed(obj(hs, nodes2[m2].key->Ref_0), c.nullid@, true) by {
                    if m2 < i {
                        let k2 = nodes2[m2].key->Ref_0;
                        assert(nodes2[m2] == (Node { ix: nodes2[m2].ix, bk: nodes2[m2].bk, hid: nodes2[m2].hid, ..nodes[m2] }));
                        assert(nodes[m2].key != nodes[ii].key);
                        assert(htag(hdr(obj(hc, k2))) == htag(hdr(obj(hs, k2))));
                        assert(htag(hdr(obj(hs, k2))) == INSTANCE_TAG);
                        assert(0 <= k2 < n);
                        assert(obj(h2, k2) == obj(hc, k2));
                    }
                }
                hc = h2;
                nc = nc2;
            }
        } else {
            proof {
                assert(!nodes2[ii].hid);
                assert(!nc[ii].zap);
                assert(np[6 * ii + 3].value() == 0);
            }
        }
        i += 1;
    }
    proof {
        assert(weak_ok(*c, hs, hc, nodes2, nc, ncb as int));
    }
    (Ghost(hc), Ghost(nc))
}

pub proof fn lemma_mgrow_refl_mk(mk: Mk)
    ensures mgrow(mk, mk),
{
}
} // verus!
