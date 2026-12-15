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

//! The sweep of a page with the next marked object found from the mark
//! bits alone (crate feature `mark-scan`, hosts; TIME.md):
//! `sweep::sweep_page` looks for the next marked object from the end of
//! the current one, which needs the current one's size, read from its
//! header: every iteration waits for the previous header (a cache miss on
//! a large heap, one after the other). Here the next start is searched
//! from the word after the current start (no mark bit lies inside a marked
//! object: `swlive::lemma_inside_nostart`), so the header reads of
//! successive objects are independent and the processor overlaps them.
//! `sweep_page_d` has `sweep_page`'s contract, unchanged; `sweep_page`
//! calls it when the feature is set.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::copy::*;
use crate::mark::*;
use crate::places::*;
use crate::sweep::*;
use crate::tiling::*;
use crate::swlive::*;

verus! {

/// A set bit at `k` is the start of a marked object of the page, which no
/// other marked object overlaps (as `sweep`'s private lemma).
proof fn lemma_bit_obj_d(c: Ctx, m: MCtx, h: H, mk: Mk, pi: int, k: int) -> (j: int)
    requires ctx_ok(c), heap_ok(c, h), bits_ok(c, m, h, mk), 0 <= pi < c.nf, 0 <= k < c.pw, mbit(mk.mb, pi, k),
    ensures pobj(h, mk, pi, j), foff(h, j) == k, 1 <= size(h, j), k + size(h, j) <= c.pw - 1,
{
    let j = choose|j: int| #[trigger] from(h, j) && h.loc[j] == (pi, k);
    assert(from(h, j) && h.loc[j] == (pi, k));
    assert(mbit(mk.mb, fpg(h, j), foff(h, j)));
    lemma_from_obj(c, h, j);
    j
}

/// No mark bit inside a marked object: the next set bit after its start
/// is at or after its end.
proof fn lemma_next_after(c: Ctx, m: MCtx, h: H, mk: Mk, p: int, j: int, k2: int)
    requires
        ctx_ok(c), heap_ok(c, h), bits_ok(c, m, h, mk), 0 <= p < c.nf, pobj(h, mk, p, j),
        foff(h, j) < k2 <= c.pw, k2 < c.pw ==> mbit(mk.mb, p, k2),
        forall|q: int| foff(h, j) + 1 <= q < k2 ==> !#[trigger] mbit(mk.mb, p, q),
        foff(h, j) + size(h, j) <= c.pw - 1,
    ensures
        foff(h, j) + size(h, j) <= k2,
{
    if k2 < foff(h, j) + size(h, j) {
        let j2 = lemma_bit_obj_d(c, m, h, mk, p, k2);
        lemma_inside_nostart(c, h, mk, j, k2);
        assert(marked(mk, j2) && from(h, j2) && h.loc[j2] == (p, k2));
        assert(mstart(h, mk, fpg(h, j), k2));
    }
}

/// THE SWEEP OF ONE PAGE (`sweep::sweep_page`'s contract): the next
/// marked object is searched from the word after the current one's start.
pub fn sweep_page_d(c: &Ctx, m: &MCtx, pi: usize, Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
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
    let ghost fp0 = *fp;
    let ghost p = pi as int;
    proof { lemma_fs_room(*c, p); lemma_w(); }
    let s = ftab_at(c, pi, Tracked(&ro.ftp));
    let ms = mtab_at(c, m, pi, Tracked(mtp));
    let page = c.base.with_addr(s);
    proof { assert(page == fptr(*c, p)); }
    let mut e: usize = 0;
    let mut lv: usize = 0;
    let mut k = next_marked(c, m, pi, ms, 0, Tracked(mb));
    loop
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb, pi < c.nf, p == pi as int,
            s == fs(*c, p), ms == m.mss@[p], page == fptr(*c, p), fs(*c, p) + pbytes(*c) < usize::MAX,
            pwords(h, mk, fp0, p),
            e <= c.pw - 1, e <= k <= c.pw,
            forall|q: int| e <= q < k ==> !#[trigger] mbit(mk.mb, p, q),
            k < c.pw ==> mbit(mk.mb, p, k as int),
            lv <= e, lv == lsum(h, mk, p, 0, e as int),
            pframe(*c, h, mk, fp0, *fp, p),
            forall|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) < e ==> foff(h, j) + size(h, j) <= e,
            forall|q: int| 0 <= q < e ==> #[trigger] swq(h, mk, *fp, p, q),
        ensures
            forall|q: int| e <= q < c.pw ==> !#[trigger] mbit(mk.mb, p, q),
        decreases c.pw - e,
    {
        if k >= c.pw {
            break;
        }
        let ghost j = lemma_bit_obj_d(*c, *m, h, mk, p, k as int);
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
        // The next start, from the bits alone (independent of `sz`).
        let k2 = next_marked(c, m, pi, ms, k + 1, Tracked(mb));
        let ghost e0 = e as int;
        proof {
            lemma_lsum_step(*c, *m, h, mk, p, e0, k as int, j);
            lemma_next_after(*c, *m, h, mk, p, j, k2 as int);
        }
        e = k + sz;
        lv = lv + sz;
        k = k2;
        proof {
            assert(sz == size(h, j));
            assert forall|j2: int| #[trigger] pobj(h, mk, p, j2) && foff(h, j2) < e implies foff(h, j2) + size(h, j2) <= e by {
                if j2 != j && foff(h, j2) >= e0 {
                    assert(fdisjoint(h, j, j2));
                    if foff(h, j2) < foff(h, j) { assert(mbit(mk.mb, fpg(h, j2), foff(h, j2))); }
                }
            }
            assert forall|q: int| 0 <= q < e implies #[trigger] swq(h, mk, *fp, p, q) by {
                if q < e0 {
                    assert(swq(h, mk, fp1, p, q));
                    assert(fp[(p, q)] == fp1[(p, q)]);
                } else if q >= foff(h, j) {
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

} // verus!
