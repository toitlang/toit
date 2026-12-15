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
use vstd::set_lib::*;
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
use crate::plk::*;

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
        if (ahd >> 1) & 15 == INSTANCE_TAG && (ahd >> 6) == c.large_cid && c.large_cid != c.map_cid {
            // A large array: the dead values of its arraylets.
            proof {
                assert(ahd == hdr(obj(hc, a)));
                assert(obj(hs, l).words[1] == AVal::Ref(a));
            }
            return weak_large(c, m, t, api, as_, aoff, Ghost(stk), Ghost(sp), Ghost(hs), Ghost(hc), Ghost(nodes2), Ghost(ncb), Ghost(m0),
                              Ghost(l), Ghost(a), Ghost(mk), Ghost(rptr), Ghost(rv), Ghost(rvp), Tracked(st), Tracked(ro), Tracked(mtp), Tracked(mb));
        }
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

/// An array during the weak pass is its hidden-heap self, zapped.
pub proof fn lemma_arr_hs(c: Ctx, hs: H, h: H, nodes2: Seq<Node>, ncb: int, x: int)
    requires
        wstate(c, hs, h, nodes2, ncb), 0 <= x < hs.objs.len(), htag(hdr(obj(h, x))) == ARRAY_TAG, heap_ok(c, hs),
        forall|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid ==> nodes2[m2].key is Ref && from(hs, nodes2[m2].key->Ref_0)
            && hcid(hdr(obj(hs, nodes2[m2].key->Ref_0))) == c.map_cid && htag(hdr(obj(hs, nodes2[m2].key->Ref_0))) == INSTANCE_TAG,
    ensures
        zapped_arr(c, hs, obj(hs, x), obj(h, x)),
        obj(h, x).words.len() == obj(hs, x).words.len(),
        obj(h, x).words[0] == obj(hs, x).words[0], obj(h, x).words[1] == obj(hs, x).words[1],
{
    assert(wchanged(c, hs, h, nodes2, ncb, x));
    assert(htag(hdr(obj(hs, x))) == ARRAY_TAG);
    if obj(h, x) == obj(hs, x) {
        lemma_zapped_refl(c, hs, obj(hs, x));
    } else if exists|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid && nodes2[m2].key == AVal::Ref(x)
        && (obj(h, x) == unhide(obj(hs, x), nodes2[m2].ix, nodes2[m2].bk) || obj(h, x) == killed(obj(hs, x), c.nullid@, true)) {
        let m2 = choose|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid && nodes2[m2].key == AVal::Ref(x);
        assert(htag(hdr(obj(hs, x))) == INSTANCE_TAG);
    }
    assert(obj_ok(obj(hs, x)));
    assert(obj(hs, x).words.len() >= 2);
    assert(obj(h, x).words[0] == obj(hs, x).words[0]);
    assert(obj(h, x).words[1] == obj(hs, x).words[1]);
}

/// The dead values of the arraylets of the large array `la` (page `pi`,
/// starting at `s`, offset `off`), the array of the list `l` that the
/// hidden backing of node `m0` holds: if `la` has the large array's two
/// fields and its vector (field 1) is a from-space array, every element of
/// the vector that is a from-space array is zapped (`zap_ip`), each in
/// turn. One pass over the vector, nothing else is followed: a vector that
/// holds the large array itself or the vector is walked once like any
/// other (src/heap_roots.cc, `zap_dead_values_in_backing`). Returns whether
/// a value was nulled.
pub fn weak_large(c: &Ctx, m: &MCtx, t: &Tos, pi: usize, s: usize, off: usize, Ghost(stk): Ghost<Seq<usize>>, Ghost(sp): Ghost<int>,
                  Ghost(hs): Ghost<H>, Ghost(hc): Ghost<H>, Ghost(nodes2): Ghost<Seq<Node>>, Ghost(ncb): Ghost<int>, Ghost(m0): Ghost<int>,
                  Ghost(l): Ghost<int>, Ghost(la): Ghost<int>, Ghost(mk): Ghost<Mk>,
                  Ghost(rptr): Ghost<*mut usize>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(rvp): Ghost<Seq<AVal>>,
                  Tracked(st): Tracked<&mut St>, Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                  Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>) -> (r: (bool, Ghost<H>))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hc), heap_ok(*c, hs),
        nocopy(*c, hc, *old(st), *t, rvp), roots_ok(*c, hc, *old(st), rptr, rv, 0),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), *mb == mk.mb,
        mk_inv(*c, *m, hc, mk, rvp, stk, sp), forall|j: int| #[trigger] marked(mk, j) ==> mk.black.contains(j),
        wstate(*c, hs, hc, nodes2, ncb),
        0 <= m0 < ncb, nodes2[m0].hid, nodes2[m0].bk == AVal::Ref(l),
        forall|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid ==> nodes2[m2].key is Ref && from(hs, nodes2[m2].key->Ref_0)
            && hcid(hdr(obj(hs, nodes2[m2].key->Ref_0))) == c.map_cid && htag(hdr(obj(hs, nodes2[m2].key->Ref_0))) == INSTANCE_TAG,
        from(hs, l), htag(hdr(obj(hs, l))) == INSTANCE_TAG, hcid(hdr(obj(hs, l))) == c.list_cid,
        lay(obj(hs, l)).lo == 1, lay(obj(hs, l)).hi >= 2, obj(hs, l).words[1] == AVal::Ref(la),
        from(hc, la), pi == fpg(hc, la), pi < c.nf, s == fs(*c, pi as int), off == foff(hc, la),
        htag(hdr(obj(hc, la))) == INSTANCE_TAG, hcid(hdr(obj(hc, la))) == c.large_cid, c.large_cid != c.map_cid,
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
    proof {
        lemma_nocopy_from(*c, hc, *st, *t, rvp);
        lemma_from_obj(*c, hc, la);
        assert(obj(hc, la).words[0] is Raw);
        lemma_raw_at(*c, hc, st.fp, la);
        assert(fs(*c, pi as int) + pbytes(*c) < usize::MAX);
        // The large array is not a hidden map (its class is not the map
        // class), nor an array: it is as in the hidden heap.
        assert(wchanged(*c, hs, hc, nodes2, ncb, la));
        assert(from(hs, la));
        if obj(hc, la) != obj(hs, la) {
            if exists|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid && nodes2[m2].key == AVal::Ref(la) {
                let m2 = choose|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid && nodes2[m2].key == AVal::Ref(la);
                assert(hcid(hdr(obj(hs, la))) == c.map_cid);
            } else {
                assert(zapped_arr(*c, hs, obj(hs, la), obj(hc, la)));
            }
        }
        assert(obj(hc, la) == obj(hs, la));
    }
    let lapage = c.base.with_addr(s);
    proof { assert(lapage == fptr(*c, pi as int)); }
    let (_lsz, llo, lhi) = obj_layout(c, lapage, off, Ghost(pi as int), Tracked(&st.fp), Ghost(obj(hc, la)), Ghost(c.pw as int), Tracked(&ro.ctp));
    if !(llo == 1 && lhi >= 3) {
        return (false, Ghost(hc));
    }
    proof {
        assert(slots_ok(*c, hc, la));
        assert(slot_ok(*c, n, obj(hc, la).words[2]));
    }
    let vw = oword(c, s, off, 2, Ghost(hc), Ghost(la), Tracked(&st.fp));
    let ghost vv = obj(hc, la).words[2];
    let (isv, _vpi, vs, voff) = locate(c, vw, Ghost(hc), Ghost(vv), Tracked(ro));
    if !isv {
        return (false, Ghost(hc));
    }
    let ghost v = vv->Ref_0;
    proof {
        lemma_from_obj(*c, hc, v);
        assert(obj(hc, v).words[0] is Raw);
    }
    let vhd = oword(c, vs, voff, 0, Ghost(hc), Ghost(v), Tracked(&st.fp));
    if (vhd >> 1) & 15 != ARRAY_TAG {
        return (false, Ghost(hc));
    }
    let ghost ov = obj(hc, v);
    proof {
        assert(vhd == hdr(ov));
        assert(ov.words[1] is Raw);
    }
    let vlen = oword(c, vs, voff, 1, Ghost(hc), Ghost(v), Tracked(&st.fp));
    proof { assert(vlen == raw(ov.words[1])); assert(lay(ov).size == 2 + vlen); }
    let vsz = 2 + vlen;
    let mut k: usize = 2;
    let mut zapped = false;
    let ghost mut hcur = hc;
    proof {
        assert forall|y: int| #![trigger obj(hcur, y)] 0 <= y < n && obj(hcur, y) != obj(hc, y) implies htag(hdr(obj(hc, y))) == ARRAY_TAG by {}
        assert(same_cids(hc, hcur));
    }
    while k < vsz
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hcur), heap_ok(*c, hs), heap_ok(*c, hc),
            nocopy(*c, hcur, *st, *t, rvp), roots_ok(*c, hcur, *st, rptr, rv, 0),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), *mb == mk.mb,
            mk_inv(*c, *m, hcur, mk, rvp, stk, sp), forall|j: int| #[trigger] marked(mk, j) ==> mk.black.contains(j),
            wstate(*c, hs, hcur, nodes2, ncb), same_cids(hc, hcur), n == hc.objs.len(),
            wstate(*c, hs, hc, nodes2, ncb),
            forall|y: int| #![trigger obj(hcur, y)] 0 <= y < n && obj(hcur, y) != obj(hc, y) ==> htag(hdr(obj(hc, y))) == ARRAY_TAG,
            0 <= m0 < ncb, nodes2[m0].hid, nodes2[m0].bk == AVal::Ref(l),
            forall|m2: int| 0 <= m2 < ncb && (#[trigger] nodes2[m2]).hid ==> nodes2[m2].key is Ref && from(hs, nodes2[m2].key->Ref_0)
                && hcid(hdr(obj(hs, nodes2[m2].key->Ref_0))) == c.map_cid && htag(hdr(obj(hs, nodes2[m2].key->Ref_0))) == INSTANCE_TAG,
            from(hs, l), htag(hdr(obj(hs, l))) == INSTANCE_TAG, hcid(hdr(obj(hs, l))) == c.list_cid,
            lay(obj(hs, l)).lo == 1, lay(obj(hs, l)).hi >= 2, obj(hs, l).words[1] == AVal::Ref(la),
            from(hs, la), obj(hs, la) == obj(hc, la),
            htag(hdr(obj(hs, la))) == INSTANCE_TAG, hcid(hdr(obj(hs, la))) == c.large_cid, c.large_cid != c.map_cid,
            lay(obj(hs, la)).lo == 1, lay(obj(hs, la)).hi >= 3, obj(hs, la).words[2] == AVal::Ref(v),
            from(hc, v), vs == fs(*c, fpg(hc, v)), voff == foff(hc, v), ov == obj(hc, v), htag(hdr(ov)) == ARRAY_TAG,
            vsz == lay(ov).size, 2 <= k,
        decreases vsz - k,
    {
        let ghost oc = obj(hcur, v);
        proof {
            lemma_nocopy_from(*c, hcur, *st, *t, rvp);
            lemma_from_obj(*c, hcur, v);
            assert(size(hcur, v) == size(hc, v));
            assert(htag(hdr(oc)) == ARRAY_TAG);
            // Its length is the one read: both are zapped hidden-heap arrays.
            lemma_from_obj(*c, hc, v);
            lemma_arr_hs(*c, hs, hc, nodes2, ncb, v);
            lemma_arr_hs(*c, hs, hcur, nodes2, ncb, v);
            assert(oc.words[0] == obj(hs, v).words[0] && oc.words[1] == obj(hs, v).words[1]);
            assert(ov.words[0] == obj(hs, v).words[0] && ov.words[1] == obj(hs, v).words[1]);
            assert(lay(oc) == lay(ov));
            assert(slots_ok(*c, hcur, v));
            assert(is_ref(oc, k as int));
            assert(slot_ok(*c, n, oc.words[k as int]));
        }
        let ew = oword(c, vs, voff, k, Ghost(hcur), Ghost(v), Tracked(&st.fp));
        let ghost ev = oc.words[k as int];
        let (ise, _epi, es, eoff) = locate(c, ew, Ghost(hcur), Ghost(ev), Tracked(ro));
        if ise {
            let ghost e = ev->Ref_0;
            proof {
                lemma_from_obj(*c, hcur, e);
                assert(obj(hcur, e).words[0] is Raw);
            }
            let ehd = oword(c, es, eoff, 0, Ghost(hcur), Ghost(e), Tracked(&st.fp));
            if (ehd >> 1) & 15 == ARRAY_TAG {
                proof {
                    assert(ehd == hdr(obj(hcur, e)));
                    // The element is the hidden heap's (a nulled one is null,
                    // not in from-space): `e` is an arraylet of the map's
                    // backing in the hidden heap.
                    assert(from(hs, v));
                    assert(!from(hcur, c.nullid@));
                    assert(zapped_arr(*c, hs, obj(hs, v), oc));
                    assert(obj(hs, v).words[k as int] == ev) by {
                        assert(oc.words[k as int] == obj(hs, v).words[k as int] || oc.words[k as int] == AVal::Ref(c.nullid@));
                    }
                    assert(in_vec(hs, v, e)) by {
                        assert(2 <= k < obj(hs, v).words.len());
                        assert(obj(hs, v).words[k as int] == AVal::Ref(e));
                    }
                    assert(arraylet(*c, hs, nodes2[m0].bk, e));
                    // Its state relative to the hidden heap.
                    assert(from(hs, e));
                    lemma_arr_hs(*c, hs, hcur, nodes2, ncb, e);
                }
                let (z, h2r) = zap_ip(c, m, t, es, eoff, Ghost(stk), Ghost(sp), Ghost(hs), Ghost(hcur), Ghost(e), Ghost(mk), Ghost(rptr), Ghost(rv), Ghost(rvp),
                                      Tracked(st), Tracked(ro), Tracked(mtp), Tracked(mb));
                let ghost h2 = h2r@;
                proof {
                    assert forall|x: int| 0 <= x < hs.objs.len() implies #[trigger] wchanged(*c, hs, h2, nodes2, ncb, x) by {
                        if x == e {
                            assert(from(hs, e) && zapped_arr(*c, hs, obj(hs, e), obj(h2, e)) && nodes2[m0].hid && arraylet(*c, hs, nodes2[m0].bk, e));
                        } else {
                            assert(obj(h2, x) == obj(hcur, x));
                            assert(wchanged(*c, hs, hcur, nodes2, ncb, x));
                        }
                    }
                    assert(same_cids(hc, h2)) by {
                        assert forall|y: int| #![trigger obj(h2, y)] 0 <= y < hc.objs.len() implies hcid(hdr(obj(h2, y))) == hcid(hdr(obj(hc, y)))
                            && htag(hdr(obj(h2, y))) == htag(hdr(obj(hc, y))) by {
                            assert(hcid(hdr(obj(hcur, y))) == hcid(hdr(obj(hc, y))));
                        }
                        assert forall|y: int| #![trigger size(h2, y)] 0 <= y < hc.objs.len() implies size(h2, y) == size(hc, y) by {
                            assert(size(hcur, y) == size(hc, y));
                        }
                    }
                    assert forall|y: int| #![trigger obj(h2, y)] 0 <= y < n && obj(h2, y) != obj(hc, y) implies htag(hdr(obj(hc, y))) == ARRAY_TAG by {
                        if y == e {
                            assert(htag(hdr(obj(hcur, e))) == htag(hdr(obj(hc, e))));
                        } else {
                            assert(obj(h2, y) == obj(hcur, y));
                        }
                    }
                    hcur = h2;
                }
                if z {
                    zapped = true;
                }
            }
        }
        k += 1;
    }
    (zapped, Ghost(hcur))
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
pub fn restore_ip(c: &Ctx, m: &MCtx, lk: Lk, t: &Tos, s: usize, off: usize, ixw: usize, bkw: usize,
                  stk: &mut [usize; MSTACK], sp: &mut usize, ovf: &mut bool,
                  Ghost(hc): Ghost<H>, Ghost(k): Ghost<int>, Ghost(ix): Ghost<AVal>, Ghost(bk): Ghost<AVal>,
                  Ghost(rptr): Ghost<*mut usize>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(rvp): Ghost<Seq<AVal>>,
                  Tracked(st): Tracked<&mut St>, Tracked(mk): Tracked<&mut Mk>, Tracked(ro): Tracked<&Ro>,
                  Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>) -> (r: Ghost<H>)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hc),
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
    hide(fpages_ok);
    let ghost o = obj(hc, k);
    let ghost o2 = unhide(o, ix, bk);
    let ghost n = hc.objs.len() as int;
    let ghost s0 = *st;
    let ghost mk0 = *mk;
    proof {
        lemma_nocopy_from(*c, hc, *st, *t, rvp);
        lemma_from_obj(*c, hc, k);
        lemma_w();
        crate::tiling::lemma_fs_room(*c, fpg(hc, k));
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
    mark_val(c, m, lk, ixw, stk, sp, ovf, Ghost(h2), Ghost(ix), Ghost((mk1.pos[k], 3int)), Ghost(rvp),
             Ghost(c.nf as int), Ghost(0), Ghost(k), Tracked(mk), Tracked(ro), Tracked(mtp));
    let ghost mk2 = *mk;
    proof { assert(mk2.order[mk2.pos[k]] == k); assert(marked(mk1, k)); }
    mark_val(c, m, lk, bkw, stk, sp, ovf, Ghost(h2), Ghost(bk), Ghost((mk2.pos[k], 4int)), Ghost(rvp),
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
    drain_all(c, m, lk, stk, sp, ovf, Ghost(h2), Ghost(rvp), Tracked(mk), Tracked(ro), Tracked(mtp), Tracked(&st.fp));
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
pub fn weak_ip(c: &Ctx, m: &MCtx, lk: Lk, t: &Tos, nptr: *mut usize, ncb: usize, nn: usize,
               stk: &mut [usize; MSTACK], sp: &mut usize, ovf: &mut bool,
               Ghost(h): Ghost<H>, Ghost(hs): Ghost<H>, Ghost(nodes): Ghost<Seq<Node>>, Ghost(nodes2): Ghost<Seq<Node>>,
               Ghost(rptr): Ghost<*mut usize>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(rvp): Ghost<Seq<AVal>>,
               Tracked(st): Tracked<&mut St>, Tracked(mk): Tracked<&mut Mk>, Tracked(ro): Tracked<&Ro>,
               Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>)
    -> (r: (Ghost<H>, Ghost<Seq<Node>>))
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hs), heap_ok(*c, h),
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
    hide(fpages_ok);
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
            ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hs), heap_ok(*c, h), heap_ok(*c, hc),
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
                let hr = restore_ip(c, m, lk, t, ks, koff, ixw, bkw, stk, sp, ovf, Ghost(hb), Ghost(k), Ghost(nd.ix), Ghost(nd.bk),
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

// ---------------------------------------------------------------------------
// The finalizer pass.

/// A value refers to an object that survives (outside from-space, or marked).
pub open spec fn mlive(h: H, mk: Mk, v: AVal) -> bool {
    match v {
        AVal::Ref(i) => 0 <= i < h.objs.len() && (!from(h, i) || marked(mk, i)),
        _ => true,
    }
}

/// A key that dies: an unmarked from-space object.
pub open spec fn mdead(h: H, mk: Mk, v: AVal) -> bool {
    match v {
        AVal::Ref(j) => from(h, j) && !marked(mk, j),
        _ => false,
    }
}

/// The fate of a node in place (`fin::fate` with "alive = marked", before
/// the key and lambda words get the new addresses: they still hold the
/// old ones, or null for a queued Toit finalizer's dead key).
pub open spec fn ifate(c: Ctx, h0: H, h: H, mk: Mk, main: Set<int>, nd: Node, d: usize, kw: usize, lw: usize) -> bool {
    let kv = nd.key;
    let lv = nd.lam;
    if nd.kind == KIND_TOIT_QUEUED {
        d == KEEP && mlive(h, mk, kv) && kw == enc(h.addr, kv) && mlive(h, mk, lv) && lw == enc(h.addr, lv)
    } else if nd.kind == KIND_VM {
        ||| (d == KEEP && key_active(h, kv) && mlive(h, mk, kv) && kw == enc(h.addr, kv))
        ||| (d == DELETE && !key_active(h, kv))
        ||| (d == FREE && key_active(h, kv) && mdead(h, mk, kv))
    } else {
        ||| (d == (if nd.kind == KIND_WEAK && nd.zap { QUEUE } else { KEEP }) && key_active(h, kv) && mlive(h, mk, kv)
                && kw == enc(h.addr, kv) && mlive(h, mk, lv) && lw == enc(h.addr, lv))
        ||| (d == DELETE && !key_active(h, kv))
        ||| (d == QUEUE && nd.kind == KIND_TOIT && dead_main(h0, kv, main) && key_active(h0, kv)
                && obj(h, kv->Ref_0) == killed(obj(h0, kv->Ref_0), c.nullid@, false)
                && kw == c.null && mlive(h, mk, lv) && lw == enc(h.addr, lv))
        ||| (d == DELETE && nd.kind != KIND_TOIT && dead_main(h0, kv, main) && key_active(h0, kv)
                && obj(h, kv->Ref_0) == killed(obj(h0, kv->Ref_0), c.nullid@, true))
    }
}

/// The value a node's key word holds after the finalizer pass: the key, or
/// null for a queued Toit finalizer whose key died.
pub open spec fn kval(c: Ctx, nd: Node, d: usize) -> AVal {
    if nd.kind == KIND_TOIT && d == QUEUE { AVal::Ref(c.nullid@) } else { nd.key }
}

pub open spec fn inode_out(c: Ctx, h0: H, h: H, mk: Mk, main: Set<int>, np: Map<int, PointsTo<usize>>, nd: Node, i: int) -> bool {
    &&& np[6 * i].is_init() && np[6 * i].value() == nd.kind
    &&& np[6 * i + 1].is_init() && np[6 * i + 2].is_init() && np[6 * i + 3].is_init()
    &&& np[6 * i + 1].value() == enc(h.addr, kval(c, nd, np[6 * i + 3].value())) && np[6 * i + 2].value() == enc(h.addr, nd.lam)
    &&& ifate(c, h0, h, mk, main, nd, np[6 * i + 3].value(), np[6 * i + 1].value(), np[6 * i + 2].value())
}

/// A fate stays true when the marking grows and dead active keys are killed.
pub proof fn lemma_ifate_frame(c: Ctx, h0: H, h: H, mk: Mk, h2: H, mk2: Mk, main: Set<int>, nd: Node, d: usize, kw: usize, lw: usize)
    requires
        ifate(c, h0, h, mk, main, nd, d, kw, lw), nd.kind != KIND_VM, mgrow(mk, mk2),
        h2.loc == h.loc, h2.addr == h.addr, h2.objs.len() == h.objs.len(), h0.objs.len() == h.objs.len(),
        forall|x: int| 0 <= x < h.objs.len() && #[trigger] obj(h2, x) != obj(h, x) ==> active(obj(h, x)) && from(h, x) && !marked(mk, x),
        forall|x: int| 0 <= x < h0.objs.len() ==> (#[trigger] obj(h0, x)).words.len() >= 1,
        nd.key matches AVal::Ref(j) ==> 0 <= j < h.objs.len(),
    ensures ifate(c, h0, h2, mk2, main, nd, d, kw, lw),
{
    assert forall|v: AVal| #[trigger] mlive(h, mk, v) implies mlive(h2, mk2, v) by {
        if v is Ref { if marked(mk, v->Ref_0) { assert(marked(mk2, v->Ref_0)); } }
    }
    if nd.key is Ref {
        let j = nd.key->Ref_0;
        if key_active(h, nd.key) && mlive(h, mk, nd.key) {
            assert(obj(h2, j) == obj(h, j));
        }
        if !key_active(h, nd.key) && from(h, j) {
            assert(obj(h2, j) == obj(h, j));
        }
        if (d == QUEUE || d == DELETE) && dead_main(h0, nd.key, main) && key_active(h0, nd.key)
            && (obj(h, j) == killed(obj(h0, j), c.nullid@, false) || obj(h, j) == killed(obj(h0, j), c.nullid@, true)) {
            lemma_clear_bit(hdr(obj(h0, j)));
            assert(obj(h0, j).words.len() >= 1);
            if resettable(obj(h0, j)) { assert(hdr(reset(obj(h0, j), c.nullid@)) == hdr(obj(h0, j))); }
            assert(!active(obj(h, j)));
            assert(obj(h2, j) == obj(h, j));
        }
    }
}

/// The key a node word designates: in from-space (page start and offset),
/// with its finalizer bit, marked.
pub fn key_info(c: &Ctx, m: &MCtx, kw: usize, Ghost(h): Ghost<H>, Ghost(v): Ghost<AVal>, Ghost(mk): Ghost<Mk>,
                Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>,
                Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>) -> (r: (bool, bool, bool, usize, usize))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), from_ok(*c, h, *fp),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), *mb == mk.mb, bits_ok(*c, *m, h, mk),
        kw == enc(h.addr, v), slot_ok(*c, h.objs.len() as int, v),
    ensures
        r.0 == (v is Ref && from(h, v->Ref_0)),
        r.1 == key_active(h, v),
        r.0 ==> r.2 == marked(mk, v->Ref_0) && r.3 == fs(*c, fpg(h, v->Ref_0)) && r.4 == foff(h, v->Ref_0),
{
    let (isf, pi, s, off) = locate(c, kw, Ghost(h), Ghost(v), Tracked(ro));
    if !isf {
        return (false, false, false, 0, 0);
    }
    proof {
        lemma_from_obj(*c, h, v->Ref_0);
        assert(obj(h, v->Ref_0).words[0] is Raw);
    }
    let hd = oword(c, s, off, 0, Ghost(h), Ghost(v->Ref_0), Tracked(fp));
    let mkd = mbit_at(c, m, pi, off, Tracked(mtp), Tracked(mb));
    proof { assert(mbit(mk.mb, fpg(h, v->Ref_0), foff(h, v->Ref_0)) <==> marked(mk, v->Ref_0)); }
    (true, (hd / 32) % 2 == 1, mkd, s, off)
}

/// The root index of node `i`'s key in `fin_roots` (its lambda: one more).
pub proof fn lemma_fin_roots_at(rv: Seq<AVal>, nodes: Seq<Node>, i: int)
    requires 0 <= i < nodes.len(),
    ensures
        fin_roots(rv, nodes).len() == rv.len() + 4 * nodes.len(),
        fin_roots(rv, nodes)[rv.len() + 4 * i] == nodes[i].key,
        fin_roots(rv, nodes)[rv.len() + 4 * i + 1] == nodes[i].lam,
{
    assert((4 * i) / 4 == i && (4 * i) % 4 == 0) by (nonlinear_arith) requires i >= 0;
    assert((4 * i + 1) / 4 == i && (4 * i + 1) % 4 == 1) by (nonlinear_arith) requires i >= 0;
}

/// Marks a root of the finalizer pass (a node's key or lambda) and drains.
pub fn mark_root(c: &Ctx, m: &MCtx, lk: Lk, w: usize, ri: Ghost<int>, stk: &mut [usize; MSTACK], sp: &mut usize, ovf: &mut bool,
                 Ghost(h): Ghost<H>, Ghost(v): Ghost<AVal>, Ghost(rvp): Ghost<Seq<AVal>>,
                 Tracked(mk): Tracked<&mut Mk>, Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                 Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), from_ok(*c, h, *fp),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        mquiet(*c, *m, h, *old(mk), rvp, old(stk)@, *old(sp) as int, *old(ovf)),
        w == enc(h.addr, v), slot_ok(*c, h.objs.len() as int, v),
        0 <= ri@ < rvp.len(), rvp[ri@] == v,
    ensures
        mquiet(*c, *m, h, *final(mk), rvp, final(stk)@, *final(sp) as int, *final(ovf)),
        mgrow(*old(mk), *final(mk)),
        mlive(h, *final(mk), v),
{
    let ghost mk0 = *mk;
    mark_val(c, m, lk, w, stk, sp, ovf, Ghost(h), Ghost(v), Ghost((-1 - ri@, 0int)), Ghost(rvp),
             Ghost(c.nf as int), Ghost(0), Ghost(-1), Tracked(mk), Tracked(ro), Tracked(mtp));
    let ghost mk1 = *mk;
    proof {
        assert(pend_ok(h, mk1, *ovf, c.nf as int, 0, -1));
    }
    drain_all(c, m, lk, stk, sp, ovf, Ghost(h), Ghost(rvp), Tracked(mk), Tracked(ro), Tracked(mtp), Tracked(fp));
    proof {
        lemma_mgrow_trans(mk0, mk1, *mk);
        if v is Ref && from(h, v->Ref_0) { assert(marked(mk1, v->Ref_0)); }
    }
}

/// One callback node in place (`fin::fin_node` with "alive = marked"): a
/// queued node keeps its key and lambda alive; a node whose key has no
/// finalizer bit is deleted; a marked key keeps the node (a zapped live weak
/// map's goes to the queue) and its lambda alive; an unmarked key is killed:
/// a Toit finalizer goes to the queue with its key nulled and its lambda
/// alive, a weak map's node is deleted with the map reset.
pub fn fin_node_ip(c: &Ctx, m: &MCtx, lk: Lk, t: &Tos, nptr: *mut usize, i: usize, nn: usize,
                   stk: &mut [usize; MSTACK], sp: &mut usize, ovf: &mut bool,
                   Ghost(h0): Ghost<H>, Ghost(h): Ghost<H>, Ghost(nodes): Ghost<Seq<Node>>, Ghost(main): Ghost<Set<int>>,
                   Ghost(rptr): Ghost<*mut usize>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(rvp): Ghost<Seq<AVal>>,
                   Tracked(st): Tracked<&mut St>, Tracked(mk): Tracked<&mut Mk>, Tracked(ro): Tracked<&Ro>,
                   Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>) -> (r: Ghost<H>)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h0), heap_ok(*c, h),
        heap_from(*c, h0, h), nocopy(*c, h, *old(st), *t, rvp), roots_ok(*c, h, *old(st), rptr, rv, 0),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        mquiet(*c, *m, h, *old(mk), rvp, old(stk)@, *old(sp) as int, *old(ovf)),
        forall|j: int| #[trigger] main.contains(j) ==> marked(*old(mk), j),
        i < nn, nodes.len() == nn, nodes[i as int].kind <= KIND_WEAK_QUEUED,
        slot_ok(*c, h0.objs.len() as int, nodes[i as int].key), slot_ok(*c, h0.objs.len() as int, nodes[i as int].lam),
        rvp == fin_roots(rv, nodes),
        nodes_mem(*old(np), nptr, nn as int), node_in(*old(np), h0, nodes[i as int], i as int),
    ensures ({
        let h2 = r@;
        &&& heap_from(*c, h0, h2) && heap_ok(*c, h2) && nocopy(*c, h2, *final(st), *t, rvp) && roots_ok(*c, h2, *final(st), rptr, rv, 0)
        &&& mquiet(*c, *m, h2, *final(mk), rvp, final(stk)@, *final(sp) as int, *final(ovf))
        &&& mgrow(*old(mk), *final(mk))
        &&& forall|x: int| 0 <= x < h.objs.len() && #[trigger] obj(h2, x) != obj(h, x) ==>
                active(obj(h, x)) && from(h, x) && !marked(*old(mk), x)
                && nodes[i as int].key == AVal::Ref(x) && obj(h, x) == obj(h0, x)
                && obj(h2, x) == killed(obj(h0, x), c.nullid@, nodes[i as int].kind != KIND_TOIT)
        &&& h2.loc == h.loc && h2.addr == h.addr && h2.objs.len() == h.objs.len()
        &&& inode_out(*c, h0, h2, *final(mk), main, *final(np), nodes[i as int], i as int)
        &&& nodes_mem(*final(np), nptr, nn as int)
        &&& forall|q: int| !(6 * i <= q < 6 * i + 6) ==> #[trigger] final(np)[q] == old(np)[q]
        &&& final(np)[6 * i as int] == old(np)[6 * i as int]
    }),
{
    let ghost nd = nodes[i as int];
    let ghost ki = rv.len() + 4 * i;
    let ghost mk0 = *mk;
    let ghost n = h.objs.len() as int;
    proof {
        lemma_fin_roots_at(rv, nodes, i as int);
        assert(h.addr == h0.addr);
        lemma_nocopy_from(*c, h, *st, *t, rvp);
    }
    let kind = nword(nptr, 6 * i, Ghost(nn as int), Tracked(&*np));
    let kw = nword(nptr, 6 * i + 1, Ghost(nn as int), Tracked(&*np));
    let lw = nword(nptr, 6 * i + 2, Ghost(nn as int), Tracked(&*np));
    let zw = nword(nptr, 6 * i + 3, Ghost(nn as int), Tracked(&*np));
    let (isf, act, mkd, s, off) = key_info(c, m, kw, Ghost(h), Ghost(nd.key), Ghost(*mk), Tracked(ro), Tracked(mtp), Tracked(&mk.mb), Tracked(&st.fp));
    let ghost mut hr = h;
    let k2: usize;
    let verdict: usize;
    if kind == KIND_TOIT_QUEUED {
        mark_root(c, m, lk, kw, Ghost(ki), stk, sp, ovf, Ghost(h), Ghost(nd.key), Ghost(rvp), Tracked(mk), Tracked(ro), Tracked(mtp), Tracked(&st.fp));
        let ghost mk1 = *mk;
        mark_root(c, m, lk, lw, Ghost(ki + 1), stk, sp, ovf, Ghost(h), Ghost(nd.lam), Ghost(rvp), Tracked(mk), Tracked(ro), Tracked(mtp), Tracked(&st.fp));
        proof {
            lemma_mgrow_trans(mk0, mk1, *mk);
            if nd.key is Ref && from(h, nd.key->Ref_0) { assert(marked(mk1, nd.key->Ref_0)); }
        }
        k2 = kw;
        verdict = KEEP;
    } else if !act {
        proof { lemma_mgrow_refl_mk(*mk); }
        k2 = kw;
        verdict = DELETE;
    } else if mkd {
        mark_root(c, m, lk, lw, Ghost(ki + 1), stk, sp, ovf, Ghost(h), Ghost(nd.lam), Ghost(rvp), Tracked(mk), Tracked(ro), Tracked(mtp), Tracked(&st.fp));
        proof {
            assert(marked(*mk, nd.key->Ref_0));
            assert(zw == ZAPPED <==> nd.zap);
        }
        k2 = kw;
        verdict = if kind == KIND_WEAK && zw == ZAPPED { QUEUE } else { KEEP };
    } else {
        let ghost j = nd.key->Ref_0;
        let rst = kind != KIND_TOIT;
        proof {
            assert(isf && act);
            assert(active(obj(h, j)));
            assert(obj(h, j) == obj(h0, j));
            assert(!copied(*st, j));
        }
        kill_key(c, s, off, rst, Ghost(h), Ghost(j), Ghost(*t), Ghost(0), Ghost(0), Ghost(rv), Ghost(rvp), Ghost(rptr), Ghost(0),
                 Tracked(st), Tracked(ro));
        proof {
            hr = with_obj(h, j, killed(obj(h, j), c.nullid@, rst));
            assert(st.order.len() == 0);
            lemma_mk_change(*c, *m, h, hr, *mk, rvp, stk@, *sp as int, j);
            lemma_from_obj(*c, h, j);
            lemma_clear_bit(hdr(obj(h, j)));
            if rst && resettable(obj(h, j)) { assert(hdr(reset(obj(h, j), c.nullid@)) == hdr(obj(h, j))); }
            assert(hdr(obj(hr, j)) == (hdr(obj(h, j)) - 32) as usize);
            assert(!active(obj(hr, j)));
            assert forall|x: int| 0 <= x < hr.objs.len() implies #[trigger] obj(hr, x) == obj(h0, x) || !active(obj(hr, x)) by {
                if x != j { assert(obj(h, x) == obj(h0, x) || !active(obj(h, x))); }
            }
        }
        if kind == KIND_TOIT {
            proof { lemma_nocopy_from(*c, hr, *st, *t, rvp); }
            mark_root(c, m, lk, lw, Ghost(ki + 1), stk, sp, ovf, Ghost(hr), Ghost(nd.lam), Ghost(rvp), Tracked(mk), Tracked(ro), Tracked(mtp), Tracked(&st.fp));
            k2 = c.null;
            verdict = QUEUE;
        } else {
            proof { lemma_mgrow_refl_mk(*mk); }
            k2 = kw;
            verdict = DELETE;
        }
        proof {
            assert(!main.contains(j));
            assert(dead_main(h0, nd.key, main));
        }
    }
    set_nword(nptr, 6 * i + 1, k2, Ghost(nn as int), Tracked(np));
    set_nword(nptr, 6 * i + 3, verdict, Ghost(nn as int), Tracked(np));
    proof {
        assert(np[6 * i as int].value() == nd.kind);
        assert(np[6 * i + 2].value() == lw);
    }
    Ghost(hr)
}

/// The callback nodes `0..ncb` in place (`fin::fin_pass`'s order).
pub fn fin_ip(c: &Ctx, m: &MCtx, lk: Lk, t: &Tos, nptr: *mut usize, ncb: usize, nn: usize,
              stk: &mut [usize; MSTACK], sp: &mut usize, ovf: &mut bool,
              Ghost(h0): Ghost<H>, Ghost(nodes): Ghost<Seq<Node>>, Ghost(main): Ghost<Set<int>>,
              Ghost(rptr): Ghost<*mut usize>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(rvp): Ghost<Seq<AVal>>,
              Tracked(st): Tracked<&mut St>, Tracked(mk): Tracked<&mut Mk>, Tracked(ro): Tracked<&Ro>,
              Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>) -> (r: Ghost<H>)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h0),
        nocopy(*c, h0, *old(st), *t, rvp), roots_ok(*c, h0, *old(st), rptr, rv, 0),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
        mquiet(*c, *m, h0, *old(mk), rvp, old(stk)@, *old(sp) as int, *old(ovf)),
        forall|j: int| #[trigger] main.contains(j) ==> marked(*old(mk), j),
        ncb <= nn, nodes.len() == nn,
        forall|m2: int| 0 <= m2 < ncb ==> (#[trigger] nodes[m2]).kind <= KIND_WEAK_QUEUED,
        forall|m2: int| 0 <= m2 < nn ==> slot_ok(*c, h0.objs.len() as int, (#[trigger] nodes[m2]).key)
            && slot_ok(*c, h0.objs.len() as int, nodes[m2].lam),
        rvp == fin_roots(rv, nodes),
        nodes_mem(*old(np), nptr, nn as int),
        forall|m2: int| 0 <= m2 < nn ==> #[trigger] node_in(*old(np), h0, nodes[m2], m2),
    ensures ({
        let hf = r@;
        &&& heap_from(*c, h0, hf) && heap_ok(*c, hf) && nocopy(*c, hf, *final(st), *t, rvp) && roots_ok(*c, hf, *final(st), rptr, rv, 0)
        &&& mquiet(*c, *m, hf, *final(mk), rvp, final(stk)@, *final(sp) as int, *final(ovf))
        &&& mgrow(*old(mk), *final(mk))
        &&& hf.loc == h0.loc && hf.addr == h0.addr && hf.objs.len() == h0.objs.len()
        &&& forall|x: int| 0 <= x < h0.objs.len() ==> #[trigger] changed_ok(*c, h0, hf, nodes, ncb as int, main, x)
        &&& forall|m2: int| 0 <= m2 < ncb ==> #[trigger] inode_out(*c, h0, hf, *final(mk), main, *final(np), nodes[m2], m2)
        &&& forall|m2: int| ncb <= m2 < nn ==> #[trigger] node_in(*final(np), h0, nodes[m2], m2)
        &&& nodes_mem(*final(np), nptr, nn as int)
    }),
{
    let ghost mut hc = h0;
    let ghost mk0 = *mk;
    let mut i: usize = 0;
    proof {
        assert forall|x: int| 0 <= x < h0.objs.len() implies #[trigger] changed_ok(*c, h0, hc, nodes, 0, main, x) by {}
        lemma_mgrow_refl_mk(*mk);
    }
    while i < ncb
        invariant
            ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h0),
            heap_from(*c, h0, hc), heap_ok(*c, hc), nocopy(*c, hc, *st, *t, rvp), roots_ok(*c, hc, *st, rptr, rv, 0),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
            mquiet(*c, *m, hc, *mk, rvp, stk@, *sp as int, *ovf), mgrow(mk0, *mk),
            forall|j: int| #[trigger] main.contains(j) ==> marked(*mk, j),
            hc.loc == h0.loc, hc.addr == h0.addr, hc.objs.len() == h0.objs.len(),
            i <= ncb, ncb <= nn, nodes.len() == nn,
            forall|m2: int| 0 <= m2 < ncb ==> (#[trigger] nodes[m2]).kind <= KIND_WEAK_QUEUED,
            forall|m2: int| 0 <= m2 < nn ==> slot_ok(*c, h0.objs.len() as int, (#[trigger] nodes[m2]).key)
                && slot_ok(*c, h0.objs.len() as int, nodes[m2].lam),
            rvp == fin_roots(rv, nodes),
            nodes_mem(*np, nptr, nn as int),
            forall|m2: int| i <= m2 < nn ==> #[trigger] node_in(*np, h0, nodes[m2], m2),
            forall|m2: int| 0 <= m2 < i ==> #[trigger] inode_out(*c, h0, hc, *mk, main, *np, nodes[m2], m2),
            forall|x: int| 0 <= x < h0.objs.len() ==> #[trigger] changed_ok(*c, h0, hc, nodes, i as int, main, x),
        decreases ncb - i,
    {
        let ghost h1 = hc;
        let ghost mk1 = *mk;
        let ghost np1 = *np;
        proof { assert(node_in(*np, h0, nodes[i as int], i as int)); }
        let r = fin_node_ip(c, m, lk, t, nptr, i, nn, stk, sp, ovf, Ghost(h0), Ghost(hc), Ghost(nodes), Ghost(main), Ghost(rptr), Ghost(rv), Ghost(rvp),
                            Tracked(st), Tracked(mk), Tracked(ro), Tracked(mtp), Tracked(np));
        proof {
            let h2 = r@;
            let mk2 = *mk;
            lemma_mgrow_trans(mk0, mk1, mk2);
            assert forall|j: int| #[trigger] main.contains(j) implies marked(mk2, j) by { assert(marked(mk1, j)); }
            assert forall|m2: int| 0 <= m2 < i + 1 implies #[trigger] inode_out(*c, h0, h2, mk2, main, *np, nodes[m2], m2) by {
                if m2 < i {
                    assert(inode_out(*c, h0, h1, mk1, main, np1, nodes[m2], m2));
                    assert(np[6 * m2] == np1[6 * m2] && np[6 * m2 + 1] == np1[6 * m2 + 1]);
                    assert(np[6 * m2 + 2] == np1[6 * m2 + 2] && np[6 * m2 + 3] == np1[6 * m2 + 3]);
                    assert forall|x: int| 0 <= x < h0.objs.len() implies (#[trigger] obj(h0, x)).words.len() >= 1 by {
                        assert(obj_ok(obj(h0, x)));
                    }
                    lemma_ifate_frame(*c, h0, h1, mk1, h2, mk2, main, nodes[m2], np1[6 * m2 + 3].value(),
                                      np1[6 * m2 + 1].value(), np1[6 * m2 + 2].value());
                }
            }
            assert forall|m2: int| i + 1 <= m2 < nn implies #[trigger] node_in(*np, h0, nodes[m2], m2) by {
                assert(node_in(np1, h0, nodes[m2], m2));
                assert(np[6 * m2] == np1[6 * m2] && np[6 * m2 + 1] == np1[6 * m2 + 1] && np[6 * m2 + 2] == np1[6 * m2 + 2]);
                assert(np[6 * m2 + 3] == np1[6 * m2 + 3]);
            }
            assert forall|x: int| 0 <= x < h0.objs.len() implies #[trigger] changed_ok(*c, h0, h2, nodes, i + 1, main, x) by {
                if obj(h2, x) != obj(h1, x) {
                    assert(nodes[i as int].key == AVal::Ref(x));
                    if main.contains(x) { assert(marked(mk1, x)); }
                } else {
                    assert(changed_ok(*c, h0, h1, nodes, i as int, main, x));
                    if obj(h1, x) != obj(h0, x) {
                        let m3 = choose|m3: int| 0 <= m3 < i && #[trigger] nodes[m3].key == AVal::Ref(x) && nodes[m3].kind <= KIND_WEAK_QUEUED
                            && obj(h1, x) == killed(obj(h0, x), c.nullid@, nodes[m3].kind != KIND_TOIT);
                        assert(0 <= m3 < i + 1 && nodes[m3].key == AVal::Ref(x));
                    }
                }
            }
            hc = h2;
        }
        i += 1;
    }
    Ghost(hc)
}

/// One VM finalizer node in place: keep it if its key is marked, free the
/// key's external memory if it is not, delete it if the key has no
/// finalizer bit. The key word stays (it gets the new address later).
pub fn vm_node_ip(c: &Ctx, m: &MCtx, nptr: *mut usize, i: usize, nn: usize, Ghost(h): Ghost<H>, Ghost(h0): Ghost<H>, Ghost(nodes): Ghost<Seq<Node>>,
                  Ghost(mk): Ghost<Mk>, Ghost(main): Ghost<Set<int>>,
                  Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>,
                  Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>, Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), from_ok(*c, h, *fp),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), *mb == mk.mb, bits_ok(*c, *m, h, mk),
        i < nn, nodes.len() == nn, nodes[i as int].kind == KIND_VM, h.addr == h0.addr,
        slot_ok(*c, h.objs.len() as int, nodes[i as int].key),
        nodes_mem(*old(np), nptr, nn as int), node_in(*old(np), h0, nodes[i as int], i as int),
    ensures
        nodes_mem(*final(np), nptr, nn as int),
        forall|q: int| !(6 * i <= q < 6 * i + 6) ==> #[trigger] final(np)[q] == old(np)[q],
        inode_out(*c, h0, h, mk, main, *final(np), nodes[i as int], i as int),
{
    let ghost kv = nodes[i as int].key;
    let kw = nword(nptr, 6 * i + 1, Ghost(nn as int), Tracked(&*np));
    let (isf, act, mkd, _s, _off) = key_info(c, m, kw, Ghost(h), Ghost(kv), Ghost(mk), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(fp));
    let verdict = if !act { DELETE } else if !mkd { FREE } else { KEEP };
    set_nword(nptr, 6 * i + 3, verdict, Ghost(nn as int), Tracked(np));
}

/// The VM nodes `ncb..nn`.
pub fn vm_ip(c: &Ctx, m: &MCtx, nptr: *mut usize, ncb: usize, nn: usize, Ghost(h): Ghost<H>, Ghost(h0): Ghost<H>, Ghost(nodes): Ghost<Seq<Node>>,
             Ghost(mk): Ghost<Mk>, Ghost(main): Ghost<Set<int>>,
             Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>,
             Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>, Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), from_ok(*c, h, *fp),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), *mb == mk.mb, bits_ok(*c, *m, h, mk),
        ncb <= nn, nodes.len() == nn, h.addr == h0.addr,
        forall|m2: int| ncb <= m2 < nn ==> (#[trigger] nodes[m2]).kind == KIND_VM,
        forall|m2: int| 0 <= m2 < nn ==> slot_ok(*c, h.objs.len() as int, (#[trigger] nodes[m2]).key),
        nodes_mem(*old(np), nptr, nn as int),
        forall|m2: int| ncb <= m2 < nn ==> #[trigger] node_in(*old(np), h0, nodes[m2], m2),
    ensures
        nodes_mem(*final(np), nptr, nn as int),
        forall|q: int| q < 6 * ncb ==> #[trigger] final(np)[q] == old(np)[q],
        forall|m2: int| ncb <= m2 < nn ==> #[trigger] inode_out(*c, h0, h, mk, main, *final(np), nodes[m2], m2),
{
    let ghost np0 = *np;
    let mut i = ncb;
    while i < nn
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), from_ok(*c, h, *fp),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), *mb == mk.mb, bits_ok(*c, *m, h, mk),
            ncb <= i <= nn, nodes.len() == nn, h.addr == h0.addr,
            forall|m2: int| ncb <= m2 < nn ==> (#[trigger] nodes[m2]).kind == KIND_VM,
            forall|m2: int| 0 <= m2 < nn ==> slot_ok(*c, h.objs.len() as int, (#[trigger] nodes[m2]).key),
            nodes_mem(*np, nptr, nn as int),
            forall|q: int| q < 6 * i ==> q < 6 * ncb ==> #[trigger] np[q] == np0[q],
            forall|m2: int| i <= m2 < nn ==> #[trigger] np[6 * m2] == np0[6 * m2] && np[6 * m2 + 1] == np0[6 * m2 + 1]
                && np[6 * m2 + 2] == np0[6 * m2 + 2] && np[6 * m2 + 3] == np0[6 * m2 + 3],
            forall|m2: int| ncb <= m2 < nn ==> #[trigger] node_in(np0, h0, nodes[m2], m2),
            forall|m2: int| ncb <= m2 < i ==> #[trigger] inode_out(*c, h0, h, mk, main, *np, nodes[m2], m2),
        decreases nn - i,
    {
        let ghost np1 = *np;
        proof { assert(node_in(np0, h0, nodes[i as int], i as int)); }
        vm_node_ip(c, m, nptr, i, nn, Ghost(h), Ghost(h0), Ghost(nodes), Ghost(mk), Ghost(main), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(fp), Tracked(np));
        proof {
            assert forall|m2: int| ncb <= m2 < i + 1 implies #[trigger] inode_out(*c, h0, h, mk, main, *np, nodes[m2], m2) by {
                if m2 < i {
                    assert(inode_out(*c, h0, h, mk, main, np1, nodes[m2], m2));
                    assert(6 * m2 + 3 < 6 * i);
                    assert(np[6 * m2] == np1[6 * m2] && np[6 * m2 + 1] == np1[6 * m2 + 1]);
                    assert(np[6 * m2 + 2] == np1[6 * m2 + 2] && np[6 * m2 + 3] == np1[6 * m2 + 3]);
                }
            }
            assert forall|m2: int| i + 1 <= m2 < nn implies #[trigger] np[6 * m2] == np0[6 * m2] && np[6 * m2 + 1] == np0[6 * m2 + 1]
                && np[6 * m2 + 2] == np0[6 * m2 + 2] && np[6 * m2 + 3] == np0[6 * m2 + 3] by {
                assert(np[6 * m2] == np1[6 * m2]);
                assert(np[6 * m2 + 1] == np1[6 * m2 + 1]);
                assert(np[6 * m2 + 2] == np1[6 * m2 + 2]);
                assert(np[6 * m2 + 3] == np1[6 * m2 + 3]);
            }
        }
        i += 1;
    }
}

// ---------------------------------------------------------------------------
// The trace.

/// What the in-place trace delivers (heaps `hs` hidden, `hw` after the weak
/// pass, `hf` after the finalizer pass; `main` marked when the finalizer
/// pass began).
pub open spec fn traced(c: Ctx, m: MCtx, h: H, hs: H, hw: H, hf: H, mk: Mk, main: Set<int>, rv: Seq<AVal>,
                        nodes: Seq<Node>, nodes2: Seq<Node>, nodesw: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                        ncb: int, nn: int, st: St, rptr: *mut usize) -> bool {
    let rvp = fin_roots(rv, nodesw);
    &&& hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
    &&& heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf) && heap_from(c, hw, hf)
    &&& hf.loc == hw.loc && hf.addr == hw.addr && hf.objs.len() == hw.objs.len()
    &&& hw.loc == h.loc && hw.addr == h.addr && hw.objs.len() == h.objs.len()
    &&& forall|x: int| 0 <= x < hw.objs.len() ==> #[trigger] changed_ok(c, hw, hf, nodesw, ncb, main, x)
    &&& forall|j: int| from(hw, j) && !main.contains(j) ==> !#[trigger] reachable(hw, rv, j)
    &&& forall|j: int| #[trigger] main.contains(j) ==> marked(mk, j)
    &&& mark_base(c, m, hf, mk, rvp)
    &&& forall|j: int| #[trigger] from(hf, j) && reachable(hf, rv, j) ==> marked(mk, j)
    &&& forall|i: int| 0 <= i < rv.len() && #[trigger] rv[i] is Ref && from(hf, rv[i]->Ref_0) ==> marked(mk, rv[i]->Ref_0)
    &&& from_ok(c, hf, st.fp) && roots_in(c, hf, st.rp, rptr, rv)
    &&& nodesw.len() == nn
    &&& forall|q: int| 0 <= q < nn ==> #[trigger] inode_out(c, hw, hf, mk, main, nm, nodesw[q], q)
    &&& forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind
}

/// THE IN-PLACE TRACE: the weak maps hidden, the roots marked, the weak
/// pass, the finalizer pass, the VM nodes.
pub fn trace_ip(c: &Ctx, m: &MCtx, lk: Lk, rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize,
                Ghost(h): Ghost<H>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(nodes): Ghost<Seq<Node>>,
                Tracked(st): Tracked<&mut St>, Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                Tracked(mb): Tracked<Map<(int, int), PointsTo<u32>>>, Tracked(nm): Tracked<&mut Map<int, PointsTo<usize>>>)
    -> (r: (Ghost<H>, Ghost<Seq<Node>>, Ghost<H>, Ghost<Seq<Node>>, Ghost<H>, Ghost<Set<int>>, Tracked<Mk>))
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), others_ok(h, ro.others),
        from_ok(*c, h, old(st).fp), roots_in(*c, h, old(st).rp, rptr, rv), rv.len() == rlen,
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), mperm(*c, *m, mb),
        c.map_cid != c.list_cid, keys_ok(h, nodes, ncb as int),
        ncb <= nn, nodes.len() == nn,
        forall|q: int| 0 <= q < ncb ==> (#[trigger] nodes[q]).kind <= KIND_WEAK_QUEUED,
        forall|q: int| ncb <= q < nn ==> (#[trigger] nodes[q]).kind == KIND_VM,
        forall|q: int| 0 <= q < nn ==> slot_ok(*c, h.objs.len() as int, (#[trigger] nodes[q]).key)
            && slot_ok(*c, h.objs.len() as int, nodes[q].lam) && !nodes[q].hid && !nodes[q].zap,
        nodes_mem(*old(nm), nptr, nn as int),
        forall|q: int| 0 <= q < nn ==> #[trigger] node_in(*old(nm), h, nodes[q], q),
    ensures ({
        let (hs, nodes2, hw, nodesw, hf, mainx, mk) = (r.0@, r.1@, r.2@, r.3@, r.4@, r.5@, r.6@);
        &&& traced(*c, *m, h, hs, hw, hf, mk, mainx, rv, nodes, nodes2, nodesw, *final(nm), ncb as int, nn as int, *final(st), rptr)
        &&& nodes_mem(*final(nm), nptr, nn as int)
    }),
{
    let ghost rvp0 = fin_roots(rv, nodes);
    let ghost nm0 = *nm;
    proof {
        let tracked empty = Map::<(int, int), PointsTo<usize>>::tracked_empty();
        st.tp = empty;
        st.order = Seq::empty();
        st.tloc = Seq::empty();
        st.pos = Map::empty();
        st.addr2 = h.addr;
        st.used = Set::empty();
        st.words = 0;
        st.parent = Seq::empty();
        st.tss = Seq::empty();
        st.tus = Seq::empty();
    }
    let t = Tos { ttab: rptr, tused: rptr, tcap: 0, rs: 2 * c.nf + 1, mx: Ghost(c.pw as int - 1), tn: 0, top: 0, cur: 0 };
    proof {
        let s = *st;
        assert(bk_ok(h, s));
        assert(from_inv(*c, h, s));
        assert(tcopies_ok(*c, h, s, t));
        assert(tpages_ok(*c, h, s, t));
        assert(to_inv(*c, h, s, 0, 0));
        assert forall|j: int| #[trigger] from(h, j) implies size(h, j) <= t.mx@ by { lemma_from_obj(*c, h, j); }
        assert(set_int_range(0, c.nf * c.pw).len() >= 0);
        assert(cap_ok(*c, h, s, t));
        assert(par_ok(h, s, rvp0));
        assert forall|i: int| 0 <= i < rv.len() implies (#[trigger] s.rp[i]).is_init()
            && s.rp[i].value() == enc(if i < 0 { s.addr2 } else { h.addr }, rv[i]) by {
            assert(wperm_ok(s.rp, i, rptr, i) && s.rp[i].is_init());
        }
        assert forall|i: int| 0 <= i < rv.len() implies #[trigger] wperm_ok(s.rp, i, rptr, i) by {}
        assert(roots_ok(*c, h, s, rptr, rv, 0));
    }
    let (hsr, n2r) = hide_maps(c, &t, nptr, ncb, nn, Ghost(h), Ghost(nodes), Ghost(rptr), Ghost(rv), Ghost(rvp0),
                               Tracked(st), Tracked(ro), Tracked(nm));
    let ghost hs = hsr@;
    let ghost nodes2 = n2r@;
    let ghost rvp = fin_roots(rv, nodes2);
    let ghost nm1 = *nm;
    proof { lemma_inv_rvp(*c, hs, *st, t, rvp0, rvp); lemma_nocopy_from(*c, hs, *st, t, rvp); }
    // The roots.
    let tracked mut mb = mb;
    clear_bits(c, m, Tracked(mtp), Tracked(&mut mb));
    let tracked mut mk = Mk { order: Seq::empty(), pos: Map::empty(), parent: Seq::empty(), black: Set::empty(), sid: Seq::empty(), mb: mb };
    let mut stk: [usize; MSTACK] = [0usize; MSTACK];
    let mut sp: usize = 0;
    let mut ovf = false;
    proof {
        lemma_bits_empty(*c, *m, hs, mk);
        assert(stk@.len() == MSTACK);
    }
    let mut i: usize = 0;
    while i < rlen
        invariant
            ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, hs), from_ok(*c, hs, st.fp),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp),
            roots_ok(*c, hs, *st, rptr, rv, 0), rv.len() == rlen, i <= rlen, rvp == fin_roots(rv, nodes2),
            mk_inv(*c, *m, hs, mk, rvp, stk@, sp as int),
            pend_ok(hs, mk, ovf, c.nf as int, 0, -1),
            forall|i2: int| 0 <= i2 < i && #[trigger] rv[i2] is Ref && from(hs, rv[i2]->Ref_0) ==> marked(mk, rv[i2]->Ref_0),
        decreases rlen - i,
    {
        proof {
            lemma_w();
            assert(wperm_ok(st.rp, i as int, rptr, i as int));
            assert(i * W <= rlen * W) by (nonlinear_arith) requires i <= rlen, W >= 1;
            assert(st.rp[i as int].is_init());
            assert(slot_ok(*c, hs.objs.len() as int, rv[i as int]));
            assert(rvp[i as int] == rv[i as int]);
        }
        let w = rd(rptr, i, Ghost(i as int), Tracked(&st.rp));
        let ghost mk1 = mk;
        mark_val(c, m, lk, w, &mut stk, &mut sp, &mut ovf, Ghost(hs), Ghost(rv[i as int]), Ghost((-1 - i, 0int)), Ghost(rvp),
                 Ghost(c.nf as int), Ghost(0), Ghost(-1), Tracked(&mut mk), Tracked(ro), Tracked(mtp));
        proof {
            assert forall|i2: int| 0 <= i2 < i + 1 && #[trigger] rv[i2] is Ref && from(hs, rv[i2]->Ref_0) implies marked(mk, rv[i2]->Ref_0) by {
                if i2 < i { assert(marked(mk1, rv[i2]->Ref_0)); }
            }
        }
        i += 1;
    }
    let ghost mkr = mk;
    drain_all(c, m, lk, &mut stk, &mut sp, &mut ovf, Ghost(hs), Ghost(rvp), Tracked(&mut mk), Tracked(ro), Tracked(mtp), Tracked(&st.fp));
    proof {
        assert forall|q: int| 0 <= q < ncb implies (#[trigger] nm[6 * q + 1]).is_init() && nm[6 * q + 1].value() == enc(h.addr, nodes[q].key) by {
            assert(node_in(nm0, h, nodes[q], q));
            assert(nm[6 * q] == nm0[6 * q]);
            assert(nm[6 * q + 1] == nm0[6 * q + 1]);
        }
        assert(wnodes_in(*nm, h, nodes, nodes2, ncb as int));
    }
    let ghost mkd = mk;
    let (hwr, nwr) = weak_ip(c, m, lk, &t, nptr, ncb, nn, &mut stk, &mut sp, &mut ovf, Ghost(h), Ghost(hs), Ghost(nodes), Ghost(nodes2),
                             Ghost(rptr), Ghost(rv), Ghost(rvp), Tracked(st), Tracked(&mut mk), Tracked(ro), Tracked(mtp), Tracked(nm));
    let ghost hw = hwr@;
    let ghost nodesw = nwr@;
    let gmain: Ghost<Set<int>> = Ghost(mk.pos.dom());
    let ghost mkw = mk;
    proof {
        assert(fin_roots(rv, nodesw) =~= rvp) by {
            assert forall|q: int| 0 <= q < rvp.len() implies #[trigger] fin_roots(rv, nodesw)[q] == rvp[q] by {
                if q >= rv.len() {
                    let mq = (q - rv.len()) / 4;
                    assert(nodesw[mq] == (Node { zap: nodesw[mq].zap, ..nodes2[mq] }));
                }
            }
        }
        assert forall|q: int| 0 <= q < nn implies #[trigger] nodesw[q].key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind by {
            assert(nodesw[q] == (Node { zap: nodesw[q].zap, ..nodes2[q] }));
            assert(nodes2[q] == (Node { ix: nodes2[q].ix, bk: nodes2[q].bk, hid: nodes2[q].hid, ..nodes[q] }));
        }
        assert forall|q: int| 0 <= q < nn implies #[trigger] node_in(*nm, hw, nodesw[q], q) by {
            assert(node_in(nm0, h, nodes[q], q));
            assert(nodesw[q] == (Node { zap: nodesw[q].zap, ..nodes2[q] }));
            assert(nodes2[q] == (Node { ix: nodes2[q].ix, bk: nodes2[q].bk, hid: nodes2[q].hid, ..nodes[q] }));
            assert(!mark_word(6 * q, ncb as int) && !mark_word(6 * q + 1, ncb as int) && !mark_word(6 * q + 2, ncb as int));
            assert(nm[6 * q] == nm1[6 * q] && nm[6 * q + 1] == nm1[6 * q + 1] && nm[6 * q + 2] == nm1[6 * q + 2]);
            assert(nm1[6 * q] == nm0[6 * q] && nm1[6 * q + 1] == nm0[6 * q + 1] && nm1[6 * q + 2] == nm0[6 * q + 2]);
            if q >= ncb {
                assert(!mark_word(6 * q + 3, ncb as int));
                assert(nm[6 * q + 3] == nm1[6 * q + 3]);
                assert(nm1[6 * q + 3] == nm0[6 * q + 3]);
                assert(!nodesw[q].zap);
            }
        }
        // Complete in hw: what the strong roots reach is marked.
        lemma_mgrow_trans(mkr, mkd, mk);
        assert forall|i2: int| 0 <= i2 < rv.len() && #[trigger] rv[i2] is Ref && from(hw, rv[i2]->Ref_0) implies marked(mk, rv[i2]->Ref_0) by {
            assert(marked(mkr, rv[i2]->Ref_0));
        }
        lemma_mark_complete(*c, hw, mk, rv, rvp);
        assert forall|j: int| from(hw, j) && !gmain@.contains(j) implies !#[trigger] reachable(hw, rv, j) by {}
        assert forall|q: int| 0 <= q < nn implies slot_ok(*c, hw.objs.len() as int, (#[trigger] nodesw[q]).key)
            && slot_ok(*c, hw.objs.len() as int, nodesw[q].lam) by {}
        lemma_nocopy_from(*c, hw, *st, t, rvp);
    }
    let hfr = fin_ip(c, m, lk, &t, nptr, ncb, nn, &mut stk, &mut sp, &mut ovf, Ghost(hw), Ghost(nodesw), gmain, Ghost(rptr), Ghost(rv),
                     Ghost(fin_roots(rv, nodesw)), Tracked(st), Tracked(&mut mk), Tracked(ro), Tracked(mtp), Tracked(nm));
    let ghost hf = hfr@;
    let ghost nmf = *nm;
    proof { lemma_nocopy_from(*c, hf, *st, t, fin_roots(rv, nodesw)); }
    vm_ip(c, m, nptr, ncb, nn, Ghost(hf), Ghost(hw), Ghost(nodesw), Ghost(mk), gmain, Tracked(ro), Tracked(mtp), Tracked(&mk.mb),
          Tracked(&st.fp), Tracked(nm));
    proof {
        let rvf = fin_roots(rv, nodesw);
        lemma_mgrow_trans(mkr, mkw, mk);
        assert forall|i2: int| 0 <= i2 < rv.len() && #[trigger] rv[i2] is Ref && from(hf, rv[i2]->Ref_0) implies marked(mk, rv[i2]->Ref_0) by {
            assert(marked(mkr, rv[i2]->Ref_0));
        }
        lemma_mark_complete(*c, hf, mk, rv, rvf);
        assert forall|j: int| #[trigger] gmain@.contains(j) implies marked(mk, j) by { assert(marked(mkw, j)); }
        assert forall|q: int| 0 <= q < nn implies #[trigger] inode_out(*c, hw, hf, mk, gmain@, *nm, nodesw[q], q) by {
            if q < ncb {
                assert(inode_out(*c, hw, hf, mk, gmain@, nmf, nodesw[q], q));
                assert(nm[6 * q] == nmf[6 * q] && nm[6 * q + 1] == nmf[6 * q + 1] && nm[6 * q + 2] == nmf[6 * q + 2] && nm[6 * q + 3] == nmf[6 * q + 3]);
            }
        }
        // The roots are unchanged.
        assert forall|i2: int| 0 <= i2 < rv.len() implies #[trigger] wperm_ok(st.rp, i2, rptr, i2) && st.rp[i2].is_init()
            && st.rp[i2].value() == enc(hf.addr, rv[i2]) by {
            assert(wperm_ok(st.rp, i2, rptr, i2));
            assert(st.rp[i2].is_init() && st.rp[i2].value() == enc(if i2 < 0 { st.addr2 } else { hf.addr }, rv[i2]));
        }
        assert forall|i2: int| 0 <= i2 < rv.len() implies #[trigger] slot_ok(*c, hf.objs.len() as int, rv[i2]) by {}
    }
    (Ghost(hs), Ghost(nodes2), Ghost(hw), Ghost(nodesw), Ghost(hf), gmain, Tracked(mk))
}

/// The cleared bitmap and the empty marking: the mark invariant's bits.
pub proof fn lemma_bits_empty(c: Ctx, m: MCtx, h: H, mk: Mk)
    requires
        ctx_ok(c), heap_ok(c, h), mctx_ok(c, m), mshape(c, m, mk.mb),
        forall|i: int, w: int| 0 <= i < c.nf && 0 <= w < mwords(c) ==> (#[trigger] mk.mb[(i, w)]).value() == 0u32,
        mk.order.len() == 0, mk.pos == Map::<int, int>::empty(), mk.parent.len() == 0, mk.black == Set::<int>::empty(),
        mk.sid.len() == 0,
    ensures bits_ok(c, m, h, mk),
{
    assert forall|j: int| #[trigger] from(h, j) implies (mbit(mk.mb, fpg(h, j), foff(h, j)) <==> marked(mk, j)) by {
        lemma_from_obj(c, h, j);
        vstd::arithmetic::div_mod::lemma_div_is_ordered(foff(h, j), c.pw as int - 1, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int - 1, 32);
        assert(mk.mb[(fpg(h, j), foff(h, j) / 32)].value() == 0u32);
        lemma_zero_bits((foff(h, j) % 32) as u32);
    }
    assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw && #[trigger] mbit(mk.mb, i, k) implies
        exists|j: int| #[trigger] from(h, j) && h.loc[j] == (i, k) by {
        vstd::arithmetic::div_mod::lemma_div_is_ordered(k, c.pw as int - 1, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int - 1, 32);
        assert(mk.mb[(i, k / 32)].value() == 0u32);
        lemma_zero_bits((k % 32) as u32);
    }
}

pub proof fn lemma_set_int_range_empty()
    ensures set_int_range(0, 0) == Set::<int>::empty(),
{
    assert(set_int_range(0, 0) =~= Set::<int>::empty());
}
} // verus!
