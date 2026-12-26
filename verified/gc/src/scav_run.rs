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

//! Executable object-granular Cheney minor scavenger (`scavenge_minor`) and
//! header-free span-bitmap sweep driver (`sweep_pages_span`) (T3.1).
//!
//! Composes the Verus-verified building blocks of `freelist.rs`, `fin.rs`,
//! `scavenge.rs`, and `heap.rs`:
//! - Direct dirty-card forwarding over `rtiled` old pages (O(1) `FreeListRegion`
//!   skip, zero `sbuf` overflow buffer, zero `MINOR_FULL` aborts).
//! - Object-granular evacuation of live young objects into swept `FreeRun`s,
//!   open old-page tails, and fresh old pages via `OldPageSource`.
//! - Young weak-map hiding/zapping (inline `Array_` and `LargeArray_` backings).
//! - Native generational finalizers (`fin::fate_gen` / `find_old_page`): old
//!   keys of all kinds (`KIND_TOIT`, `KIND_WEAK`, `KIND_VM`) get `KEEP`
//!   natively with zero `KIND_TOIT_QUEUED` spoofing.
//! - Full young-nursery reclamation and old card clearing.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::tail::*;
use crate::freelist::*;
use crate::fin::*;
use crate::scavenge::*;
use crate::gscan::CARD_WORDS;

verus! {

/// Outcome of an object-granular minor scavenge.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum ScavOutcome {
    /// All surviving young objects were evacuated into old space (free runs,
    /// open tails, and fresh old pages); all young pages can be reclaimed empty.
    Done,
    /// `old_alloc` exhausted free runs, open tails, and `OldPageSource` (caller
    /// must reserve enough pages before calling `scavenge_minor`, or run full GC).
    OutOfOldSpace,
}

/// Decodes `(size, lo, hi)` of a well-formed Toit object header at `(pg, off)`
/// directly from page memory `m` and class table `ctp`, returning `None` if
/// the decoded bounds would exceed `lim` (defensive, panic-free check).
pub fn decode_obj_checked(
    c: &Ctx, page: *mut usize, off: usize, lim: usize,
    Ghost(pg): Ghost<int>,
    Tracked(m): Tracked<&Map<(int, int), PointsTo<usize>>>,
    Tracked(ctp): Tracked<&Map<int, PointsTo<u16>>>,
) -> (r: Option<(usize, usize, usize)>)
    requires
        ctx_ok(*c), ctab_ok(*c, *ctp),
        lim <= c.pw, off < lim,
        page@.addr + c.pw * W <= usize::MAX,
        forall|k: int| 0 <= k < c.pw ==> #[trigger] wperm_ok(*m, (pg, k), page, k) && m[(pg, k)].is_init(),
    ensures
        match r {
            Some((sz, lo, hi)) => 1 <= sz && off + sz <= lim && lo <= hi && hi <= sz,
            None => true,
        },
{
    proof {
        lemma_w();
        assert(off * W <= c.pw * W) by (nonlinear_arith) requires off <= c.pw, W > 0;
        assert(wperm_ok(*m, (pg, off as int), page, off as int));
    }
    let h = rd(page, off, Ghost((pg, off as int)), Tracked(m));
    let t = (h >> 1) & 15;
    if t == INSTANCE_TAG || t == TASK_TAG || t == ODDBALL_TAG {
        let cid = h >> 6;
        if cid >= c.ncls {
            return None;
        }
        let b = class_bits(c, cid, Tracked(ctp));
        let s = ((b >> 5) & 0x7ff) as usize;
        if s < 1 || s > lim - off {
            return None;
        }
        if t == ODDBALL_TAG { Some((s, s, s)) } else { Some((s, 1, s)) }
    } else if t == ARRAY_TAG {
        if lim - off < 2 {
            return None;
        }
        proof {
            assert((off + 1) * W <= c.pw * W) by (nonlinear_arith) requires off + 1 <= c.pw, W > 0;
            assert(wperm_ok(*m, (pg, off + 1), page, off + 1));
        }
        let len = rd(page, off + 1, Ghost((pg, off + 1)), Tracked(m));
        if len > lim - off - 2 {
            return None;
        }
        Some((2 + len, 2, 2 + len))
    } else if t == STRING_TAG {
        if lim - off < 2 {
            return None;
        }
        proof {
            assert((off + 1) * W <= c.pw * W) by (nonlinear_arith) requires off + 1 <= c.pw, W > 0;
            assert(wperm_ok(*m, (pg, off + 1), page, off + 1));
        }
        let w1 = rd(page, off + 1, Ghost((pg, off + 1)), Tracked(m));
        let slen = (w1 >> STRING_LENGTH_SHIFT) & 0xffff;
        proof {
            assert(slen <= 0xffffusize) by (bit_vector) requires slen == ((w1 >> STRING_LENGTH_SHIFT) & 0xffffusize);
        }
        let sz = if slen == STRING_SENTINEL {
            EXTERNAL_WORDS
        } else {
            let bytes = CONTENT_BYTE + slen + 1;
            (bytes + W - 1) / W
        };
        if sz < 1 || sz > lim - off {
            return None;
        }
        Some((sz, sz, sz))
    } else if t == BYTE_ARRAY_TAG {
        if lim - off < 2 {
            return None;
        }
        proof {
            assert((off + 1) * W <= c.pw * W) by (nonlinear_arith) requires off + 1 <= c.pw, W > 0;
            assert(wperm_ok(*m, (pg, off + 1), page, off + 1));
        }
        let w1 = rd(page, off + 1, Ghost((pg, off + 1)), Tracked(m));
        let blen = w1 as isize;
        let sz = if blen < 0 {
            EXTERNAL_WORDS
        } else {
            let u = blen as usize;
            if u > c.pw * W {
                return None;
            }
            let bytes = CONTENT_BYTE + u;
            (bytes + W - 1) / W
        };
        if sz < 1 || sz > lim - off {
            return None;
        }
        Some((sz, sz, sz))
    } else if t == DOUBLE_TAG || t == LARGE_INTEGER_TAG {
        let sz = 1 + VALUE_WORDS;
        if sz > lim - off {
            return None;
        }
        Some((sz, sz, sz))
    } else if t == STACK_TAG {
        if lim - off < 4 || c.sw > lim - off {
            return None;
        }
        proof {
            assert((off + 2) * W <= c.pw * W) by (nonlinear_arith) requires off + 2 <= c.pw, W > 0;
            assert((off + 3) * W <= c.pw * W) by (nonlinear_arith) requires off + 3 <= c.pw, W > 0;
            assert(wperm_ok(*m, (pg, off + 2), page, off + 2));
            assert(wperm_ok(*m, (pg, off + 3), page, off + 3));
        }
        let len = rd(page, off + 2, Ghost((pg, off + 2)), Tracked(m));
        let top = rd(page, off + 3, Ghost((pg, off + 3)), Tracked(m));
        if len > lim - off - c.sw || top > len {
            return None;
        }
        Some((c.sw + len, c.sw + top, c.sw + len))
    } else {
        None
    }
}

/// All words of young pages `0..c.nf` are initialized.
pub open spec fn fp_init(c: Ctx, fp: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& fshape(c, fp)
    &&& forall|p: int, k: int| 0 <= p < c.nf && 0 <= k < c.pw ==> #[trigger] fp[(p, k)].is_init()
}

/// All words of old pages `0..no` are initialized.
pub open spec fn op_init(base: *mut usize, old_bases: Seq<usize>, no: int, pw: int,
                         op: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& old_shape(base, old_bases, no, pw, op)
    &&& forall|p: int, k: int| 0 <= p < no && 0 <= k < pw ==> #[trigger] op[(p, k)].is_init()
}

/// Monotonic old-space growth across any scavenging step (existing pages keep
/// their base & card addresses and never shrink `old_used`).
pub open spec fn old_grows(ob0: Seq<usize>, ou0: Seq<usize>, oc0: Seq<usize>, n0: int,
                           ob1: Seq<usize>, ou1: Seq<usize>, oc1: Seq<usize>, n1: int) -> bool {
    &&& 0 <= n0 <= n1 <= ob1.len()
    &&& ob1.len() == ob0.len() && ou1.len() == ou0.len() && oc1.len() == oc0.len()
    &&& ou1.len() == ob1.len() && oc1.len() == ob1.len()
    &&& (forall|i: int| 0 <= i < n0 ==> #[trigger] ob1[i] == ob0[i])
    &&& (forall|i: int| 0 <= i < n0 ==> #[trigger] oc1[i] == oc0[i])
    &&& (forall|i: int| 0 <= i < n0 ==> #[trigger] ou1[i] >= ou0[i])
}

proof fn lemma_old_grows_trans(
    ob0: Seq<usize>, ou0: Seq<usize>, oc0: Seq<usize>, n0: int,
    ob1: Seq<usize>, ou1: Seq<usize>, oc1: Seq<usize>, n1: int,
    ob2: Seq<usize>, ou2: Seq<usize>, oc2: Seq<usize>, n2: int,
)
    requires
        old_grows(ob0, ou0, oc0, n0, ob1, ou1, oc1, n1),
        old_grows(ob1, ou1, oc1, n1, ob2, ou2, oc2, n2),
    ensures
        old_grows(ob0, ou0, oc0, n0, ob2, ou2, oc2, n2),
{
    assert forall|i: int| 0 <= i < n0 implies #[trigger] ob2[i] == ob0[i] by { assert(ob2[i] == ob1[i]); }
    assert forall|i: int| 0 <= i < n0 implies #[trigger] oc2[i] == oc0[i] by { assert(oc2[i] == oc1[i]); }
    assert forall|i: int| 0 <= i < n0 implies #[trigger] ou2[i] >= ou0[i] by { assert(ou2[i] >= ou1[i]); }
}

/// Forwards a single tagged word `w` from young space into old space (free
/// runs `< unlock_page`, open old tails, or fresh old pages via `src`).
/// If `w` is not a young pointer, returns `Some(w)` unchanged.
/// If `w` points to an already-forwarded young object (header word has
/// `HEAP_TAG`), returns `Some(forwarding_addr)`.
/// Otherwise copies the object to old space, installs the forwarding header,
/// queues its segment for Cheney draining, and returns `Some(new_addr)`.
pub fn scav_forward<S: OldPageSource>(
    c: &Ctx, cbase: *mut u8, w: usize, unlock_page: usize,
    old_bases: &mut [usize], old_used: &mut [usize], old_cards: &mut [usize], no: &mut usize,
    runs: &mut [FreeRun], nruns: &mut usize, tail_pg: &mut usize,
    segs: &mut [Seg; MAX_SEGS], seg_cnt: &mut usize, scan_seg: usize,
    src: &mut S,
    Tracked(ro): Tracked<&Ro>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(cp): Tracked<&mut Map<(int, int), PointsTo<u8>>>,
) -> (r: Option<usize>)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
        fp_init(*c, *old(fp)),
        op_init(c.base, old(old_bases)@, *old(no) as int, c.pw as int, *old(op)),
        old_cards_shape(cbase, old(old_cards)@, *old(no) as int, c.pw as int, *old(cp)),
        *old(no) <= old(old_bases).len(),
        old(old_used).len() == old(old_bases).len(),
        old(old_cards).len() == old(old_bases).len(),
        forall|p: int| 0 <= p < *old(no) ==> #[trigger] old(old_used)[p] <= c.pw - 1,
        runs_ok(old(runs)@, *old(nruns) as int, old(old_used)@, *old(no) as int),
        segs_ok(old(segs)@, *old(seg_cnt) as int, scan_seg as int, old(old_used)@, *old(no) as int, c.pw as int),
        old(src).src_inv(c.base, cbase, c.pw as int),
    ensures
        fp_init(*c, *final(fp)),
        op_init(c.base, final(old_bases)@, *final(no) as int, c.pw as int, *final(op)),
        old_cards_shape(cbase, final(old_cards)@, *final(no) as int, c.pw as int, *final(cp)),
        old_grows(old(old_bases)@, old(old_used)@, old(old_cards)@, *old(no) as int,
                  final(old_bases)@, final(old_used)@, final(old_cards)@, *final(no) as int),
        forall|p: int| 0 <= p < *final(no) ==> #[trigger] final(old_used)[p] <= c.pw - 1,
        runs_ok(final(runs)@, *final(nruns) as int, final(old_used)@, *final(no) as int),
        segs_ok(final(segs)@, *final(seg_cnt) as int, scan_seg as int, final(old_used)@, *final(no) as int, c.pw as int),
        segs_grows(old(segs)@, *old(seg_cnt) as int, final(segs)@, *final(seg_cnt) as int),
        final(src).src_inv(c.base, cbase, c.pw as int),
{
    proof { lemma_w(); }
    if (w & 1) == 0 {
        return Some(w);
    }
    let yp = find_page(c, w, Tracked(&ro.ftp));
    if yp >= c.nf {
        return Some(w);
    }
    let ys = ftab_at(c, yp, Tracked(&ro.ftp));
    if w <= ys {
        return Some(w);
    }
    let diff = w - 1 - ys;
    let yoff = diff / W;
    if yoff >= c.pw - 1 {
        return Some(w);
    }
    let ypage = c.base.with_addr(ys);
    proof {
        crate::tiling::lemma_fs_room(*c, yp as int);
        assert(ypage == fptr(*c, yp as int));
        assert(ys + c.pw * W < usize::MAX);
        assert(yoff * W <= c.pw * W) by (nonlinear_arith) requires yoff <= c.pw, W > 0;
        assert(wperm_ok(*fp, (yp as int, yoff as int), ypage, yoff as int));
    }
    let hd = rd(ypage, yoff, Ghost((yp as int, yoff as int)), Tracked(&*fp));
    if (hd & 1) == 1 {
        return Some(hd);
    }
    let dec = decode_obj_checked(c, ypage, yoff, c.pw - 1, Ghost(yp as int), Tracked(&*fp), Tracked(&ro.ctp));
    let (sz, _lo, _hi) = match dec {
        Some(v) => v,
        None => return Some(w),
    };
    let prev_no = *no;
    let alloc = old_alloc(
        c.base, cbase, c.pw, sz, unlock_page,
        old_bases, old_used, old_cards, no,
        runs, nruns, tail_pg,
        segs, seg_cnt, scan_seg,
        src, Tracked(op), Tracked(cp),
    );
    let (opg_i, ooff_i) = match alloc {
        Some(v) => v,
        None => {
            // Note: old_alloc only adds a fresh page on Some, so op_init holds on None!
            proof { assert(*no == prev_no); }
            return None;
        }
    };
    // If a fresh old page was added, zero-initialize any uninitialized words so `op_init` holds.
    if *no > prev_no {
        let new_pg = prev_no;
        if new_pg >= old_bases.len() {
            return None;
        }
        let ns = old_bases[new_pg];
        let npage = c.base.with_addr(ns);
        let mut wi: usize = 0;
        while wi < c.pw
            invariant
                wi <= c.pw, new_pg == prev_no, new_pg + 1 == *no, *no <= old_bases.len(),
                old_shape(c.base, old_bases@, *no as int, c.pw as int, *op),
                ns == old_bases[new_pg as int], npage == c.base.with_addr(ns),
                ns + c.pw * W < usize::MAX,
                forall|p: int, k: int| 0 <= p < prev_no && 0 <= k < c.pw ==> #[trigger] op[(p, k)].is_init(),
                forall|k: int| 0 <= k < wi ==> #[trigger] op[(new_pg as int, k)].is_init(),
            decreases c.pw - wi,
        {
            proof {
                assert(wi * W <= c.pw * W) by (nonlinear_arith) requires wi <= c.pw, W > 0;
                assert(wperm_ok(*op, (new_pg as int, wi as int), npage, wi as int));
            }
            let ghost op_step = *op;
            wr(npage, wi, 0usize, Ghost((new_pg as int, wi as int)), Tracked(op));
            proof {
                assert forall|i: int, k: int| 0 <= i < *no && 0 <= k < c.pw implies
                    #[trigger] wperm_ok(*op, (i, k), c.base.with_addr(old_bases[i]), k) by {
                    assert(wperm_ok(op_step, (i, k), c.base.with_addr(old_bases[i]), k));
                }
                assert forall|p: int, k: int| 0 <= p < prev_no && 0 <= k < c.pw implies #[trigger] op[(p, k)].is_init() by {
                    assert(op_step[(p, k)].is_init());
                }
            }
            wi = wi + 1;
        }
        proof {
            assert forall|p: int, k: int| 0 <= p < *no && 0 <= k < c.pw implies #[trigger] op[(p, k)].is_init() by {
                if p < prev_no { assert(op[(p, k)].is_init()); }
                else { assert(p == new_pg as int && op[(new_pg as int, k)].is_init()); }
            }
        }
    }
    let ghost op_pre_copy = *op;
    let ghost fp_pre_copy = *fp;
    let fwd = copy_young_to_old(c, yp, ys, yoff, sz, old_bases, *no, opg_i, ooff_i, Tracked(fp), Tracked(op));
    proof {
        assert forall|p: int, k: int| 0 <= p < c.nf && 0 <= k < c.pw implies #[trigger] fp[(p, k)].is_init() by {
            if !(p == yp as int && k == yoff as int) { assert(fp[(p, k)] == fp_pre_copy[(p, k)]); }
        }
        assert forall|p: int, k: int| 0 <= p < *no && 0 <= k < c.pw implies #[trigger] op[(p, k)].is_init() by {
            if p == opg_i as int && ooff_i <= k < ooff_i + sz {
                assert(op[(opg_i as int, ooff_i + (k - ooff_i))].is_init());
            } else {
                assert(op[(p, k)] == op_pre_copy[(p, k)]);
            }
        }
    }
    Some(fwd)
}

/// Scans one dirty old page `p` up to `orig_used`: skips 1-word fillers and
/// multi-word `FreeListRegion`s in O(1), and forwards young references in
/// objects on dirty cards directly in place (zero `sbuf`!).
pub fn scav_old_page<S: OldPageSource>(
    c: &Ctx, cbase: *mut u8, p: usize, orig_used: usize,
    old_bases: &mut [usize], old_used: &mut [usize], old_cards: &mut [usize], no: &mut usize,
    runs: &mut [FreeRun], nruns: &mut usize, tail_pg: &mut usize,
    segs: &mut [Seg; MAX_SEGS], seg_cnt: &mut usize, scan_seg: usize,
    src: &mut S,
    Tracked(ro): Tracked<&Ro>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(cp): Tracked<&mut Map<(int, int), PointsTo<u8>>>,
) -> (ok: bool)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
        fp_init(*c, *old(fp)),
        op_init(c.base, old(old_bases)@, *old(no) as int, c.pw as int, *old(op)),
        old_cards_shape(cbase, old(old_cards)@, *old(no) as int, c.pw as int, *old(cp)),
        p < *old(no), orig_used <= old(old_used)[p as int],
        *old(no) <= old(old_bases).len(),
        old(old_used).len() == old(old_bases).len(),
        old(old_cards).len() == old(old_bases).len(),
        forall|i: int| 0 <= i < *old(no) ==> #[trigger] old(old_used)[i] <= c.pw - 1,
        runs_ok(old(runs)@, *old(nruns) as int, old(old_used)@, *old(no) as int),
        segs_ok(old(segs)@, *old(seg_cnt) as int, scan_seg as int, old(old_used)@, *old(no) as int, c.pw as int),
        old(src).src_inv(c.base, cbase, c.pw as int),
    ensures
        fp_init(*c, *final(fp)),
        op_init(c.base, final(old_bases)@, *final(no) as int, c.pw as int, *final(op)),
        old_cards_shape(cbase, final(old_cards)@, *final(no) as int, c.pw as int, *final(cp)),
        old_grows(old(old_bases)@, old(old_used)@, old(old_cards)@, *old(no) as int,
                  final(old_bases)@, final(old_used)@, final(old_cards)@, *final(no) as int),
        forall|i: int| 0 <= i < *final(no) ==> #[trigger] final(old_used)[i] <= c.pw - 1,
        runs_ok(final(runs)@, *final(nruns) as int, final(old_used)@, *final(no) as int),
        segs_ok(final(segs)@, *final(seg_cnt) as int, scan_seg as int, final(old_used)@, *final(no) as int, c.pw as int),
        final(src).src_inv(c.base, cbase, c.pw as int),
{
    proof { lemma_w(); }
    if old_page_clean(cbase, old_cards, *no, c.pw, p, Tracked(&*cp)) {
        return true;
    }
    let fw: usize = usize::MAX - 107;
    let frw: usize = usize::MAX - 45;
    if p >= old_bases.len() || p >= old_cards.len() {
        return true;
    }
    let s = old_bases[p];
    let cd = old_cards[p];
    let page = c.base.with_addr(s);
    let ghost n0 = *no as int;
    let ghost ob0 = old_bases@;
    let ghost oc0 = old_cards@;
    let ghost ou0 = old_used@;
    let mut o: usize = 0;

    while o < orig_used
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
            fp_init(*c, *fp),
            op_init(c.base, old_bases@, *no as int, c.pw as int, *op),
            old_cards_shape(cbase, old_cards@, *no as int, c.pw as int, *cp),
            n0 == *old(no), ob0 == old(old_bases)@, oc0 == old(old_cards)@, ou0 == old(old_used)@,
            old_grows(ob0, ou0, oc0, n0, old_bases@, old_used@, old_cards@, *no as int),
            forall|i: int| 0 <= i < *no ==> #[trigger] old_used[i] <= c.pw - 1,
            p < n0, s == old_bases[p as int], cd == old_cards[p as int], page == c.base.with_addr(s),
            orig_used <= old_used[p as int], o <= orig_used,
            runs_ok(runs@, *nruns as int, old_used@, *no as int),
            segs_ok(segs@, *seg_cnt as int, scan_seg as int, old_used@, *no as int, c.pw as int),
            src.src_inv(c.base, cbase, c.pw as int),
        decreases orig_used - o,
    {
        proof {
            assert(o * W <= c.pw * W) by (nonlinear_arith) requires o <= c.pw, W > 0;
            assert(wperm_ok(*op, (p as int, o as int), page, o as int));
        }
        let hd = rd(page, o, Ghost((p as int, o as int)), Tracked(&*op));
        if hd == fw {
            o = o + 1;
        } else if hd == frw {
            // O(1) FreeListRegion skip!
            if o + 1 >= orig_used {
                break;
            }
            proof {
                assert((o + 1) * W <= c.pw * W) by (nonlinear_arith) requires o + 1 <= c.pw, W > 0;
                assert(wperm_ok(*op, (p as int, o + 1), page, o + 1));
            }
            let bytes = rd(page, o + 1, Ghost((p as int, o + 1)), Tracked(&*op));
            let skip = bytes / W;
            if skip < FREE_REGION_MIN_WORDS || skip > orig_used - o {
                break;
            }
            o = o + skip;
        } else {
            let dec = decode_obj_checked(c, page, o, orig_used, Ghost(p as int), Tracked(&*op), Tracked(&ro.ctp));
            let (sz, lo, hi) = match dec {
                Some(v) => v,
                None => break,
            };
            let q = o / CARD_WORDS;
            proof {
                vstd::arithmetic::div_mod::lemma_div_is_ordered(o as int, c.pw as int - 1, CARD_WORDS as int);
                vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, CARD_WORDS as int);
                vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int - 1, CARD_WORDS as int);
                assert(q < c.pw / CARD_WORDS);
                assert(cp.contains_key((p as int, q as int)));
            }
            let card_ptr = cbase.with_addr(cd + q);
            let b: u8 = *ptr_ref(card_ptr, Tracked(cp.tracked_borrow((p as int, q as int))));
            if b != 0 {
                let mut si = lo;
                while si < hi
                    invariant
                        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
                        fp_init(*c, *fp),
                        op_init(c.base, old_bases@, *no as int, c.pw as int, *op),
                        old_cards_shape(cbase, old_cards@, *no as int, c.pw as int, *cp),
                        n0 == *old(no), ob0 == old(old_bases)@, oc0 == old(old_cards)@, ou0 == old(old_used)@,
                        old_grows(ob0, ou0, oc0, n0, old_bases@, old_used@, old_cards@, *no as int),
                        forall|i: int| 0 <= i < *no ==> #[trigger] old_used[i] <= c.pw - 1,
                        p < n0, s == old_bases[p as int], cd == old_cards[p as int], page == c.base.with_addr(s),
                        orig_used <= old_used[p as int], o + sz <= orig_used,
                        lo <= si <= hi, hi <= sz,
                        runs_ok(runs@, *nruns as int, old_used@, *no as int),
                        segs_ok(segs@, *seg_cnt as int, scan_seg as int, old_used@, *no as int, c.pw as int),
                        src.src_inv(c.base, cbase, c.pw as int),
                    decreases hi - si,
                {
                    let slot_off = o + si;
                    proof {
                        assert(slot_off * W <= c.pw * W) by (nonlinear_arith) requires slot_off <= c.pw, W > 0;
                        assert(wperm_ok(*op, (p as int, slot_off as int), page, slot_off as int));
                    }
                    let w = rd(page, slot_off, Ghost((p as int, slot_off as int)), Tracked(&*op));
                    let ghost (ob1, ou1, oc1, n1) = (old_bases@, old_used@, old_cards@, *no as int);
                    let nw = scav_forward(
                        c, cbase, w, p,
                        old_bases, old_used, old_cards, no,
                        runs, nruns, tail_pg,
                        segs, seg_cnt, scan_seg,
                        src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp),
                    );
                    proof {
                        lemma_old_grows_trans(ob0, ou0, oc0, n0, ob1, ou1, oc1, n1, old_bases@, old_used@, old_cards@, *no as int);
                    }
                    let nw = match nw {
                        Some(v) => v,
                        None => return false,
                    };
                    proof {
                        assert(old_bases[p as int] == s);
                        assert(page == c.base.with_addr(old_bases[p as int]));
                    }
                    if nw != w {
                        proof {
                            assert(slot_off * W <= c.pw * W) by (nonlinear_arith) requires slot_off <= c.pw, W > 0;
                            assert(wperm_ok(*op, (p as int, slot_off as int), page, slot_off as int));
                        }
                        let ghost op_prev = *op;
                        wr(page, slot_off, nw, Ghost((p as int, slot_off as int)), Tracked(op));
                        proof {
                            assert forall|i: int, k: int| 0 <= i < *no && 0 <= k < c.pw implies
                                #[trigger] wperm_ok(*op, (i, k), c.base.with_addr(old_bases[i]), k)
                                && op[(i, k)].is_init() by {
                                assert(wperm_ok(op_prev, (i, k), c.base.with_addr(old_bases[i]), k));
                                assert(op_prev[(i, k)].is_init());
                            }
                        }
                    }
                    si = si + 1;
                }
            }
            o = o + sz;
        }
    }
    true
}

/// All root slots `0..rlen` have valid initialized word permissions.
pub open spec fn roots_init(rp: Map<int, PointsTo<usize>>, rptr: *mut usize, rlen: int) -> bool {
    forall|i: int| 0 <= i < rlen ==> #[trigger] wperm_ok(rp, i, rptr, i) && rp[i].is_init()
}

/// Forwards all VM roots `rptr[0..rlen]` in place (with all `FreeRun`s unlocked).
pub fn scav_roots<S: OldPageSource>(
    c: &Ctx, cbase: *mut u8, rptr: *mut usize, rlen: usize,
    old_bases: &mut [usize], old_used: &mut [usize], old_cards: &mut [usize], no: &mut usize,
    runs: &mut [FreeRun], nruns: &mut usize, tail_pg: &mut usize,
    segs: &mut [Seg; MAX_SEGS], seg_cnt: &mut usize, scan_seg: usize,
    src: &mut S,
    Tracked(ro): Tracked<&Ro>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(cp): Tracked<&mut Map<(int, int), PointsTo<u8>>>,
    Tracked(rp): Tracked<&mut Map<int, PointsTo<usize>>>,
) -> (ok: bool)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
        fp_init(*c, *old(fp)),
        op_init(c.base, old(old_bases)@, *old(no) as int, c.pw as int, *old(op)),
        old_cards_shape(cbase, old(old_cards)@, *old(no) as int, c.pw as int, *old(cp)),
        *old(no) <= old(old_bases).len(),
        old(old_used).len() == old(old_bases).len(),
        old(old_cards).len() == old(old_bases).len(),
        forall|i: int| 0 <= i < *old(no) ==> #[trigger] old(old_used)[i] <= c.pw - 1,
        runs_ok(old(runs)@, *old(nruns) as int, old(old_used)@, *old(no) as int),
        segs_ok(old(segs)@, *old(seg_cnt) as int, scan_seg as int, old(old_used)@, *old(no) as int, c.pw as int),
        old(src).src_inv(c.base, cbase, c.pw as int),
        rptr@.addr + rlen * W <= usize::MAX,
        roots_init(*old(rp), rptr, rlen as int),
    ensures
        fp_init(*c, *final(fp)),
        op_init(c.base, final(old_bases)@, *final(no) as int, c.pw as int, *final(op)),
        old_cards_shape(cbase, final(old_cards)@, *final(no) as int, c.pw as int, *final(cp)),
        old_grows(old(old_bases)@, old(old_used)@, old(old_cards)@, *old(no) as int,
                  final(old_bases)@, final(old_used)@, final(old_cards)@, *final(no) as int),
        forall|i: int| 0 <= i < *final(no) ==> #[trigger] final(old_used)[i] <= c.pw - 1,
        runs_ok(final(runs)@, *final(nruns) as int, final(old_used)@, *final(no) as int),
        segs_ok(final(segs)@, *final(seg_cnt) as int, scan_seg as int, final(old_used)@, *final(no) as int, c.pw as int),
        final(src).src_inv(c.base, cbase, c.pw as int),
        roots_init(*final(rp), rptr, rlen as int),
{
    proof { lemma_w(); }
    let ghost n0 = *no as int;
    let ghost ob0 = old_bases@;
    let ghost oc0 = old_cards@;
    let ghost ou0 = old_used@;
    let mut i: usize = 0;
    while i < rlen
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
            fp_init(*c, *fp),
            op_init(c.base, old_bases@, *no as int, c.pw as int, *op),
            old_cards_shape(cbase, old_cards@, *no as int, c.pw as int, *cp),
            n0 == *old(no), ob0 == old(old_bases)@, oc0 == old(old_cards)@, ou0 == old(old_used)@,
            old_grows(ob0, ou0, oc0, n0, old_bases@, old_used@, old_cards@, *no as int),
            forall|k: int| 0 <= k < *no ==> #[trigger] old_used[k] <= c.pw - 1,
            runs_ok(runs@, *nruns as int, old_used@, *no as int),
            segs_ok(segs@, *seg_cnt as int, scan_seg as int, old_used@, *no as int, c.pw as int),
            src.src_inv(c.base, cbase, c.pw as int),
            rptr@.addr + rlen * W <= usize::MAX, i <= rlen,
            roots_init(*rp, rptr, rlen as int),
        decreases rlen - i,
    {
        proof {
            assert(i * W <= rlen * W) by (nonlinear_arith) requires i <= rlen, W > 0;
            assert(wperm_ok(*rp, i as int, rptr, i as int));
        }
        let w = rd(rptr, i, Ghost(i as int), Tracked(&*rp));
        let ghost (ob1, ou1, oc1, n1) = (old_bases@, old_used@, old_cards@, *no as int);
        let nw = scav_forward(
            c, cbase, w, usize::MAX,
            old_bases, old_used, old_cards, no,
            runs, nruns, tail_pg,
            segs, seg_cnt, scan_seg,
            src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp),
        );
        proof {
            lemma_old_grows_trans(ob0, ou0, oc0, n0, ob1, ou1, oc1, n1, old_bases@, old_used@, old_cards@, *no as int);
        }
        let nw = match nw {
            Some(v) => v,
            None => return false,
        };
        if nw != w {
            let ghost rp_prev = *rp;
            wr(rptr, i, nw, Ghost(i as int), Tracked(rp));
            proof {
                assert forall|k: int| 0 <= k < rlen implies #[trigger] wperm_ok(*rp, k, rptr, k) && rp[k].is_init() by {
                    assert(wperm_ok(rp_prev, k, rptr, k));
                    if k != i as int { assert(rp[k] == rp_prev[k]); }
                }
            }
        }
        i = i + 1;
    }
    true
}

/// Cheney scan drain of promoted segments `segs[*scan_seg .. *seg_cnt]`.
/// Only reuses `FreeRun`s on pages `< unlock_page`. Resets `*scan_seg = 0`
/// and `*seg_cnt = 0` once fully drained so the fixed segment queue never
/// fills up across many scattered free runs.
/// Bounded fuel guarantees panic-free termination since every promoted object
/// consumes at least 1 word in young space.
pub fn scav_drain<S: OldPageSource>(
    c: &Ctx, cbase: *mut u8, unlock_page: usize,
    old_bases: &mut [usize], old_used: &mut [usize], old_cards: &mut [usize], no: &mut usize,
    runs: &mut [FreeRun], nruns: &mut usize, tail_pg: &mut usize,
    segs: &mut [Seg; MAX_SEGS], seg_cnt: &mut usize, scan_seg: &mut usize,
    src: &mut S,
    Tracked(ro): Tracked<&Ro>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(cp): Tracked<&mut Map<(int, int), PointsTo<u8>>>,
) -> (ok: bool)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
        fp_init(*c, *old(fp)),
        op_init(c.base, old(old_bases)@, *old(no) as int, c.pw as int, *old(op)),
        old_cards_shape(cbase, old(old_cards)@, *old(no) as int, c.pw as int, *old(cp)),
        *old(no) <= old(old_bases).len(),
        old(old_used).len() == old(old_bases).len(),
        old(old_cards).len() == old(old_bases).len(),
        forall|i: int| 0 <= i < *old(no) ==> #[trigger] old(old_used)[i] <= c.pw - 1,
        runs_ok(old(runs)@, *old(nruns) as int, old(old_used)@, *old(no) as int),
        segs_ok(old(segs)@, *old(seg_cnt) as int, *old(scan_seg) as int, old(old_used)@, *old(no) as int, c.pw as int),
        old(src).src_inv(c.base, cbase, c.pw as int),
    ensures
        fp_init(*c, *final(fp)),
        op_init(c.base, final(old_bases)@, *final(no) as int, c.pw as int, *final(op)),
        old_cards_shape(cbase, final(old_cards)@, *final(no) as int, c.pw as int, *final(cp)),
        old_grows(old(old_bases)@, old(old_used)@, old(old_cards)@, *old(no) as int,
                  final(old_bases)@, final(old_used)@, final(old_cards)@, *final(no) as int),
        forall|i: int| 0 <= i < *final(no) ==> #[trigger] final(old_used)[i] <= c.pw - 1,
        runs_ok(final(runs)@, *final(nruns) as int, final(old_used)@, *final(no) as int),
        segs_ok(final(segs)@, *final(seg_cnt) as int, *final(scan_seg) as int, final(old_used)@, *final(no) as int, c.pw as int),
        final(src).src_inv(c.base, cbase, c.pw as int),
{
    proof { lemma_w(); }
    let ghost n0 = *no as int;
    let ghost ob0 = old_bases@;
    let ghost oc0 = old_cards@;
    let ghost ou0 = old_used@;
    // Upper bound on total promoted words (every promoted object came from young space `c.nf * c.pw`).
    let mut fuel: usize = if c.nf <= 0x10_0000 && c.pw <= 0x10_0000 {
        c.nf.saturating_mul(c.pw).saturating_add(4 * MAX_SEGS)
    } else {
        usize::MAX
    };

    while *scan_seg < *seg_cnt && fuel > 0
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
            fp_init(*c, *fp),
            op_init(c.base, old_bases@, *no as int, c.pw as int, *op),
            old_cards_shape(cbase, old_cards@, *no as int, c.pw as int, *cp),
            n0 == *old(no), ob0 == old(old_bases)@, oc0 == old(old_cards)@, ou0 == old(old_used)@,
            old_grows(ob0, ou0, oc0, n0, old_bases@, old_used@, old_cards@, *no as int),
            forall|k: int| 0 <= k < *no ==> #[trigger] old_used[k] <= c.pw - 1,
            runs_ok(runs@, *nruns as int, old_used@, *no as int),
            segs_ok(segs@, *seg_cnt as int, *scan_seg as int, old_used@, *no as int, c.pw as int),
            src.src_inv(c.base, cbase, c.pw as int),
        decreases fuel,
    {
        let cur_idx = *scan_seg;
        proof { lemma_seg_mask(cur_idx); }
        let cur_m = cur_idx & (MAX_SEGS - 1);
        fuel = fuel - 1;
        let ghost fuel_after_dec = fuel;
        let pg = segs[cur_m].page;
        let mut off = segs[cur_m].off;
        // Note: `segs[cur_idx].end` may grow while scanning if `cur_idx == *seg_cnt - 1`
        // and new promotions coalesce onto its tail!
        while off < segs[cur_m].end && fuel > 0
            invariant
                ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
                fp_init(*c, *fp),
                op_init(c.base, old_bases@, *no as int, c.pw as int, *op),
                old_cards_shape(cbase, old_cards@, *no as int, c.pw as int, *cp),
                n0 == *old(no), ob0 == old(old_bases)@, oc0 == old(old_cards)@, ou0 == old(old_used)@,
                old_grows(ob0, ou0, oc0, n0, old_bases@, old_used@, old_cards@, *no as int),
                forall|k: int| 0 <= k < *no ==> #[trigger] old_used[k] <= c.pw - 1,
                runs_ok(runs@, *nruns as int, old_used@, *no as int),
                segs_ok(segs@, *seg_cnt as int, *scan_seg as int, old_used@, *no as int, c.pw as int),
                src.src_inv(c.base, cbase, c.pw as int),
                cur_idx == *scan_seg, cur_idx < *seg_cnt, cur_m == cur_idx,
                pg == segs[cur_idx as int].page, pg < *no,
                off <= segs[cur_idx as int].end,
                fuel <= fuel_after_dec,
            decreases fuel,
        {
            fuel = fuel - 1;
            let end_now = segs[cur_m].end;
            if pg >= old_bases.len() {
                break;
            }
            let s = old_bases[pg];
            let page = c.base.with_addr(s);
            let dec = decode_obj_checked(c, page, off, end_now, Ghost(pg as int), Tracked(&*op), Tracked(&ro.ctp));
            let (sz, lo, hi) = match dec {
                Some(v) => v,
                None => break,
            };
            let mut si = lo;
            while si < hi
                invariant
                    ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
                    fp_init(*c, *fp),
                    op_init(c.base, old_bases@, *no as int, c.pw as int, *op),
                    old_cards_shape(cbase, old_cards@, *no as int, c.pw as int, *cp),
                    n0 == *old(no), ob0 == old(old_bases)@, oc0 == old(old_cards)@, ou0 == old(old_used)@,
                    old_grows(ob0, ou0, oc0, n0, old_bases@, old_used@, old_cards@, *no as int),
                    forall|k: int| 0 <= k < *no ==> #[trigger] old_used[k] <= c.pw - 1,
                    runs_ok(runs@, *nruns as int, old_used@, *no as int),
                    segs_ok(segs@, *seg_cnt as int, *scan_seg as int, old_used@, *no as int, c.pw as int),
                    src.src_inv(c.base, cbase, c.pw as int),
                    cur_idx == *scan_seg, cur_idx < *seg_cnt,
                    pg == segs[cur_idx as int].page, pg < *no, s == old_bases[pg as int], page == c.base.with_addr(s),
                    off + sz <= segs[cur_idx as int].end,
                    lo <= si <= hi, hi <= sz,
                decreases hi - si,
            {
                let slot_off = off + si;
                proof {
                    assert(slot_off * W <= c.pw * W) by (nonlinear_arith) requires slot_off <= c.pw, W > 0;
                    assert(wperm_ok(*op, (pg as int, slot_off as int), page, slot_off as int));
                }
                let w = rd(page, slot_off, Ghost((pg as int, slot_off as int)), Tracked(&*op));
                let ghost (ob1, ou1, oc1, n1) = (old_bases@, old_used@, old_cards@, *no as int);
                let nw = scav_forward(
                    c, cbase, w, unlock_page,
                    old_bases, old_used, old_cards, no,
                    runs, nruns, tail_pg,
                    segs, seg_cnt, *scan_seg,
                    src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp),
                );
                proof {
                    lemma_old_grows_trans(ob0, ou0, oc0, n0, ob1, ou1, oc1, n1, old_bases@, old_used@, old_cards@, *no as int);
                }
                let nw = match nw {
                    Some(v) => v,
                    None => return false,
                };
                proof {
                    assert(old_bases[pg as int] == s);
                    assert(page == c.base.with_addr(old_bases[pg as int]));
                }
                if nw != w {
                    proof {
                        assert(slot_off * W <= c.pw * W) by (nonlinear_arith) requires slot_off <= c.pw, W > 0;
                        assert(wperm_ok(*op, (pg as int, slot_off as int), page, slot_off as int));
                    }
                    let ghost op_prev = *op;
                    wr(page, slot_off, nw, Ghost((pg as int, slot_off as int)), Tracked(op));
                    proof {
                        assert forall|i: int, k: int| 0 <= i < *no && 0 <= k < c.pw implies
                            #[trigger] wperm_ok(*op, (i, k), c.base.with_addr(old_bases[i]), k)
                            && op[(i, k)].is_init() by {
                            assert(wperm_ok(op_prev, (i, k), c.base.with_addr(old_bases[i]), k));
                            assert(op_prev[(i, k)].is_init());
                        }
                    }
                }
                si = si + 1;
            }
            off = off + sz;
        }
        *scan_seg = cur_idx + 1;
        if fuel > 0 {
            fuel = fuel - 1;
        }
    }
    // Reset queue once drained so subsequent passes (weak maps / finalizers) have full MAX_SEGS capacity.
    if *scan_seg == *seg_cnt {
        *scan_seg = 0;
        *seg_cnt = 0;
    }
    true
}

/// Helper: hides the index (word 3) and backing (word 4) fields of young
/// weak-map callback nodes `0..ncb` before tracing, storing them in node
/// words 4 and 5 and marking word 3 with `HIDDEN`. Old weak maps stay
/// unhidden (always live in a minor collection).
pub fn scav_hide_weak_maps(
    c: &Ctx, nptr: *mut usize, ncb: usize, nn: usize,
    Tracked(ro): Tracked<&Ro>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>,
)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
        fp_init(*c, *old(fp)),
        ncb <= nn,
        nodes_mem(*old(np), nptr, nn as int),
        forall|q: int| 0 <= q < 6 * nn ==> #[trigger] old(np)[q].is_init(),
    ensures
        fp_init(*c, *final(fp)),
        nodes_mem(*final(np), nptr, nn as int),
        forall|q: int| 0 <= q < 6 * nn ==> #[trigger] final(np)[q].is_init(),
{
    proof { lemma_w(); }
    let mut m: usize = 0;
    while m < ncb
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
            fp_init(*c, *fp),
            m <= ncb, ncb <= nn,
            nodes_mem(*np, nptr, nn as int),
            forall|q: int| 0 <= q < 6 * nn ==> #[trigger] np[q].is_init(),
        decreases ncb - m,
    {
        let kind = nword(nptr, 6 * m, Ghost(nn as int), Tracked(&*np));
        let mut hid = false;
        if kind == KIND_WEAK || kind == KIND_WEAK_QUEUED {
            let kw = nword(nptr, 6 * m + 1, Ghost(nn as int), Tracked(&*np));
            if (kw & 1) == 1 {
                let yp = find_page(c, kw, Tracked(&ro.ftp));
                if yp < c.nf {
                    let ys = ftab_at(c, yp, Tracked(&ro.ftp));
                    if kw > ys {
                        let yoff = (kw - 1 - ys) / W;
                        if yoff < c.pw - 1 {
                            let ypage = c.base.with_addr(ys);
                            proof {
                                crate::tiling::lemma_fs_room(*c, yp as int);
                                assert(ypage == fptr(*c, yp as int));
                                assert(yoff * W <= c.pw * W) by (nonlinear_arith) requires yoff <= c.pw, W > 0;
                                assert(wperm_ok(*fp, (yp as int, yoff as int), ypage, yoff as int));
                            }
                            let hd = rd(ypage, yoff, Ghost((yp as int, yoff as int)), Tracked(&*fp));
                            if (hd & 1) == 0 && ((hd >> 1) & 15) == INSTANCE_TAG
                                && ((hd >> 5) & 1) != 0 && (hd >> 6) == c.map_cid
                            {
                                if let Some((_sz, lo, hi)) = decode_obj_checked(c, ypage, yoff, c.pw - 1, Ghost(yp as int), Tracked(&*fp), Tracked(&ro.ctp)) {
                                    if lo == 1 && hi >= 5 {
                                        proof {
                                            assert((yoff + 3) * W <= c.pw * W) by (nonlinear_arith) requires yoff + 3 <= c.pw, W > 0;
                                            assert((yoff + 4) * W <= c.pw * W) by (nonlinear_arith) requires yoff + 4 <= c.pw, W > 0;
                                            assert(wperm_ok(*fp, (yp as int, yoff + 3), ypage, yoff + 3));
                                            assert(wperm_ok(*fp, (yp as int, yoff + 4), ypage, yoff + 4));
                                        }
                                        let ix = rd(ypage, yoff + 3, Ghost((yp as int, yoff + 3)), Tracked(&*fp));
                                        let bk = rd(ypage, yoff + 4, Ghost((yp as int, yoff + 4)), Tracked(&*fp));
                                        let ghost np_prev = *np;
                                        set_nword(nptr, 6 * m + 4, ix, Ghost(nn as int), Tracked(np));
                                        set_nword(nptr, 6 * m + 5, bk, Ghost(nn as int), Tracked(np));
                                        proof {
                                            assert forall|q: int| 0 <= q < 6 * nn implies #[trigger] np[q].is_init() by {
                                                if q != 6 * m + 4 && q != 6 * m + 5 { assert(np_prev[q].is_init()); }
                                            }
                                        }
                                        let ghost fp_prev = *fp;
                                        wr(ypage, yoff + 3, 0usize, Ghost((yp as int, yoff + 3)), Tracked(fp));
                                        wr(ypage, yoff + 4, 0usize, Ghost((yp as int, yoff + 4)), Tracked(fp));
                                        proof {
                                            assert forall|p2: int, k: int| 0 <= p2 < c.nf && 0 <= k < c.pw implies
                                                #[trigger] wperm_ok(*fp, (p2, k), fptr(*c, p2), k) && fp[(p2, k)].is_init() by {
                                                assert(wperm_ok(fp_prev, (p2, k), fptr(*c, p2), k) && fp_prev[(p2, k)].is_init());
                                            }
                                        }
                                        hid = true;
                                    }
                                }
                            }
                        }
                    }
                }
            }
        }
        let ghost np_prev2 = *np;
        set_nword(nptr, 6 * m + 3, if hid { HIDDEN } else { 0usize }, Ghost(nn as int), Tracked(np));
        proof {
            assert forall|q: int| 0 <= q < 6 * nn implies #[trigger] np[q].is_init() by {
                if q != 6 * m + 3 { assert(np_prev2[q].is_init()); }
            }
        }
        m = m + 1;
    }
}

/// Zaps dead young values (odd element indices holding unforwarded young
/// non-tombstone objects) in unforwarded young array `(ap, as_, aoff)`.
fn scav_zap_array(
    c: &Ctx, ap: usize, as_: usize, aoff: usize,
    Tracked(ro): Tracked<&Ro>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
) -> (zapped: bool)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
        fp_init(*c, *old(fp)),
        ap < c.nf, as_ == fs(*c, ap as int), aoff + 2 <= c.pw - 1,
    ensures
        fp_init(*c, *final(fp)),
{
    proof {
        lemma_w();
        crate::tiling::lemma_fs_room(*c, ap as int);
    }
    let apage = c.base.with_addr(as_);
    proof {
        assert(apage == fptr(*c, ap as int));
        assert((aoff + 1) * W <= c.pw * W) by (nonlinear_arith) requires aoff + 1 <= c.pw, W > 0;
        assert(wperm_ok(*fp, (ap as int, aoff + 1), apage, aoff + 1));
    }
    let len = rd(apage, aoff + 1, Ghost((ap as int, aoff + 1)), Tracked(&*fp));
    if len > c.pw - 1 - aoff - 2 {
        return false;
    }
    let mut zapped = false;
    let mut i: usize = 1;
    while i < len
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
            fp_init(*c, *fp),
            ap < c.nf, as_ == fs(*c, ap as int), apage == fptr(*c, ap as int),
            as_ + c.pw * W < usize::MAX,
            aoff + 2 + len <= c.pw - 1, 1 <= i <= len + 1,
        decreases len + 1 - i,
    {
        let elem_off = aoff + 2 + i;
        proof {
            assert(elem_off * W <= c.pw * W) by (nonlinear_arith) requires elem_off <= c.pw, W > 0;
            assert(wperm_ok(*fp, (ap as int, elem_off as int), apage, elem_off as int));
        }
        let vw = rd(apage, elem_off, Ghost((ap as int, elem_off as int)), Tracked(&*fp));
        if (vw & 1) == 1 {
            let vp = find_page(c, vw, Tracked(&ro.ftp));
            if vp < c.nf {
                let vs = ftab_at(c, vp, Tracked(&ro.ftp));
                if vw > vs {
                    let voff = (vw - 1 - vs) / W;
                    if voff < c.pw - 1 {
                        let vpage = c.base.with_addr(vs);
                        proof {
                            crate::tiling::lemma_fs_room(*c, vp as int);
                            assert(vpage == fptr(*c, vp as int));
                            assert(voff * W <= c.pw * W) by (nonlinear_arith) requires voff <= c.pw, W > 0;
                            assert(wperm_ok(*fp, (vp as int, voff as int), vpage, voff as int));
                        }
                        let vh = rd(vpage, voff, Ghost((vp as int, voff as int)), Tracked(&*fp));
                        if (vh & 1) == 0 && (vh >> 6) != c.tomb_cid {
                            let ghost fp_prev = *fp;
                            wr(apage, elem_off, c.null, Ghost((ap as int, elem_off as int)), Tracked(fp));
                            proof {
                                assert forall|p2: int, k: int| 0 <= p2 < c.nf && 0 <= k < c.pw implies
                                    #[trigger] wperm_ok(*fp, (p2, k), fptr(*c, p2), k) && fp[(p2, k)].is_init() by {
                                    assert(wperm_ok(fp_prev, (p2, k), fptr(*c, p2), k) && fp_prev[(p2, k)].is_init());
                                }
                            }
                            zapped = true;
                        }
                    }
                }
            }
        }
        i = i + 2;
    }
    zapped
}

/// Zaps dead young values in a surviving young weak map's hidden backing
/// list `bkw` (handles both inline `Array_` and `LargeArray_` vector of arraylets).
fn scav_zap_backing(
    c: &Ctx, bkw: usize,
    Tracked(ro): Tracked<&Ro>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
) -> (zapped: bool)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
        fp_init(*c, *old(fp)),
    ensures
        fp_init(*c, *final(fp)),
{
    proof { lemma_w(); }
    if (bkw & 1) == 0 {
        return false;
    }
    let lp = find_page(c, bkw, Tracked(&ro.ftp));
    if lp >= c.nf {
        return false;
    }
    let ls = ftab_at(c, lp, Tracked(&ro.ftp));
    if bkw <= ls {
        return false;
    }
    let loff = (bkw - 1 - ls) / W;
    if loff >= c.pw - 1 {
        return false;
    }
    let lpage = c.base.with_addr(ls);
    proof {
        crate::tiling::lemma_fs_room(*c, lp as int);
        assert(lpage == fptr(*c, lp as int));
        assert(loff * W <= c.pw * W) by (nonlinear_arith) requires loff <= c.pw, W > 0;
        assert(wperm_ok(*fp, (lp as int, loff as int), lpage, loff as int));
    }
    let lhd = rd(lpage, loff, Ghost((lp as int, loff as int)), Tracked(&*fp));
    if (lhd & 1) != 0 || ((lhd >> 1) & 15) != INSTANCE_TAG || (lhd >> 6) != c.list_cid {
        return false;
    }
    let (_lsz, llo, lhi) = match decode_obj_checked(c, lpage, loff, c.pw - 1, Ghost(lp as int), Tracked(&*fp), Tracked(&ro.ctp)) {
        Some(v) => v,
        None => return false,
    };
    if !(llo == 1 && lhi >= 2) {
        return false;
    }
    proof {
        assert((loff + 1) * W <= c.pw * W) by (nonlinear_arith) requires loff + 1 <= c.pw, W > 0;
        assert(wperm_ok(*fp, (lp as int, loff + 1), lpage, loff + 1));
    }
    let aw = rd(lpage, loff + 1, Ghost((lp as int, loff + 1)), Tracked(&*fp));
    if (aw & 1) == 0 {
        return false;
    }
    let ap = find_page(c, aw, Tracked(&ro.ftp));
    if ap >= c.nf {
        return false;
    }
    let as_ = ftab_at(c, ap, Tracked(&ro.ftp));
    if aw <= as_ {
        return false;
    }
    let aoff = (aw - 1 - as_) / W;
    if aoff + 2 > c.pw - 1 {
        return false;
    }
    let apage = c.base.with_addr(as_);
    proof {
        crate::tiling::lemma_fs_room(*c, ap as int);
        assert(apage == fptr(*c, ap as int));
        assert(aoff * W <= c.pw * W) by (nonlinear_arith) requires aoff <= c.pw, W > 0;
        assert(wperm_ok(*fp, (ap as int, aoff as int), apage, aoff as int));
    }
    let ahd = rd(apage, aoff, Ghost((ap as int, aoff as int)), Tracked(&*fp));
    if (ahd & 1) != 0 {
        return false;
    }
    let atag = (ahd >> 1) & 15;
    if atag == ARRAY_TAG {
        return scav_zap_array(c, ap, as_, aoff, Tracked(ro), Tracked(fp));
    }
    if atag == INSTANCE_TAG && (ahd >> 6) == c.large_cid && c.large_cid != c.map_cid {
        let (_lasz, lalo, lahi) = match decode_obj_checked(c, apage, aoff, c.pw - 1, Ghost(ap as int), Tracked(&*fp), Tracked(&ro.ctp)) {
            Some(v) => v,
            None => return false,
        };
        if !(lalo == 1 && lahi >= 3) {
            return false;
        }
        proof {
            assert((aoff + 2) * W <= c.pw * W) by (nonlinear_arith) requires aoff + 2 <= c.pw, W > 0;
            assert(wperm_ok(*fp, (ap as int, aoff + 2), apage, aoff + 2));
        }
        let vw = rd(apage, aoff + 2, Ghost((ap as int, aoff + 2)), Tracked(&*fp));
        if (vw & 1) == 0 {
            return false;
        }
        let vp = find_page(c, vw, Tracked(&ro.ftp));
        if vp >= c.nf {
            return false;
        }
        let vs = ftab_at(c, vp, Tracked(&ro.ftp));
        if vw <= vs {
            return false;
        }
        let voff = (vw - 1 - vs) / W;
        if voff + 2 > c.pw - 1 {
            return false;
        }
        let vpage = c.base.with_addr(vs);
        proof {
            crate::tiling::lemma_fs_room(*c, vp as int);
            assert(vpage == fptr(*c, vp as int));
            assert(voff * W <= c.pw * W) by (nonlinear_arith) requires voff <= c.pw, W > 0;
            assert((voff + 1) * W <= c.pw * W) by (nonlinear_arith) requires voff + 1 <= c.pw, W > 0;
            assert(wperm_ok(*fp, (vp as int, voff as int), vpage, voff as int));
            assert(wperm_ok(*fp, (vp as int, voff + 1), vpage, voff + 1));
        }
        let vhd = rd(vpage, voff, Ghost((vp as int, voff as int)), Tracked(&*fp));
        if (vhd & 1) != 0 || ((vhd >> 1) & 15) != ARRAY_TAG {
            return false;
        }
        let vlen = rd(vpage, voff + 1, Ghost((vp as int, voff + 1)), Tracked(&*fp));
        if vlen > c.pw - 1 - voff - 2 {
            return false;
        }
        let mut zapped = false;
        let mut vi: usize = 0;
        while vi < vlen
            invariant
                ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
                fp_init(*c, *fp),
                vp < c.nf, vs == fs(*c, vp as int), vpage == fptr(*c, vp as int),
                vs + c.pw * W < usize::MAX,
                voff + 2 + vlen <= c.pw - 1, vi <= vlen,
            decreases vlen - vi,
        {
            let el_off = voff + 2 + vi;
            proof {
                assert(el_off * W <= c.pw * W) by (nonlinear_arith) requires el_off <= c.pw, W > 0;
                assert(wperm_ok(*fp, (vp as int, el_off as int), vpage, el_off as int));
            }
            let ew = rd(vpage, el_off, Ghost((vp as int, el_off as int)), Tracked(&*fp));
            if (ew & 1) == 1 {
                let ep = find_page(c, ew, Tracked(&ro.ftp));
                if ep < c.nf {
                    let es = ftab_at(c, ep, Tracked(&ro.ftp));
                    if ew > es {
                        let eoff = (ew - 1 - es) / W;
                        if eoff + 2 <= c.pw - 1 {
                            let epage = c.base.with_addr(es);
                            proof {
                                crate::tiling::lemma_fs_room(*c, ep as int);
                                assert(epage == fptr(*c, ep as int));
                                assert(eoff * W <= c.pw * W) by (nonlinear_arith) requires eoff <= c.pw, W > 0;
                                assert(wperm_ok(*fp, (ep as int, eoff as int), epage, eoff as int));
                            }
                            let ehd = rd(epage, eoff, Ghost((ep as int, eoff as int)), Tracked(&*fp));
                            if (ehd & 1) == 0 && ((ehd >> 1) & 15) == ARRAY_TAG {
                                if scav_zap_array(c, ep, es, eoff, Tracked(ro), Tracked(fp)) {
                                    zapped = true;
                                }
                            }
                        }
                    }
                }
            }
            vi = vi + 1;
        }
        return zapped;
    }
    false
}

/// Restores hidden weak-map fields for surviving young weak maps after the
/// main Cheney drain, zapping dead young values first and draining newly
/// promoted backing/entries.
pub fn scav_weak_pass<S: OldPageSource>(
    c: &Ctx, cbase: *mut u8, nptr: *mut usize, ncb: usize, nn: usize,
    old_bases: &mut [usize], old_used: &mut [usize], old_cards: &mut [usize], no: &mut usize,
    runs: &mut [FreeRun], nruns: &mut usize, tail_pg: &mut usize,
    segs: &mut [Seg; MAX_SEGS], seg_cnt: &mut usize, scan_seg: &mut usize,
    src: &mut S,
    Tracked(ro): Tracked<&Ro>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(cp): Tracked<&mut Map<(int, int), PointsTo<u8>>>,
    Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>,
) -> (ok: bool)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
        fp_init(*c, *old(fp)),
        op_init(c.base, old(old_bases)@, *old(no) as int, c.pw as int, *old(op)),
        old_cards_shape(cbase, old(old_cards)@, *old(no) as int, c.pw as int, *old(cp)),
        *old(no) <= old(old_bases).len(),
        old(old_used).len() == old(old_bases).len(),
        old(old_cards).len() == old(old_bases).len(),
        forall|i: int| 0 <= i < *old(no) ==> #[trigger] old(old_used)[i] <= c.pw - 1,
        runs_ok(old(runs)@, *old(nruns) as int, old(old_used)@, *old(no) as int),
        segs_ok(old(segs)@, *old(seg_cnt) as int, *old(scan_seg) as int, old(old_used)@, *old(no) as int, c.pw as int),
        old(src).src_inv(c.base, cbase, c.pw as int),
        ncb <= nn,
        nodes_mem(*old(np), nptr, nn as int),
        forall|q: int| 0 <= q < 6 * nn ==> #[trigger] old(np)[q].is_init(),
    ensures
        fp_init(*c, *final(fp)),
        op_init(c.base, final(old_bases)@, *final(no) as int, c.pw as int, *final(op)),
        old_cards_shape(cbase, final(old_cards)@, *final(no) as int, c.pw as int, *final(cp)),
        old_grows(old(old_bases)@, old(old_used)@, old(old_cards)@, *old(no) as int,
                  final(old_bases)@, final(old_used)@, final(old_cards)@, *final(no) as int),
        forall|i: int| 0 <= i < *final(no) ==> #[trigger] final(old_used)[i] <= c.pw - 1,
        runs_ok(final(runs)@, *final(nruns) as int, final(old_used)@, *final(no) as int),
        segs_ok(final(segs)@, *final(seg_cnt) as int, *final(scan_seg) as int, final(old_used)@, *final(no) as int, c.pw as int),
        final(src).src_inv(c.base, cbase, c.pw as int),
        nodes_mem(*final(np), nptr, nn as int),
        forall|q: int| 0 <= q < 6 * nn ==> #[trigger] final(np)[q].is_init(),
{
    proof { lemma_w(); }
    let ghost n0 = *no as int;
    let ghost ob0 = old_bases@;
    let ghost oc0 = old_cards@;
    let ghost ou0 = old_used@;
    let mut m: usize = 0;
    while m < ncb
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
            fp_init(*c, *fp),
            op_init(c.base, old_bases@, *no as int, c.pw as int, *op),
            old_cards_shape(cbase, old_cards@, *no as int, c.pw as int, *cp),
            n0 == *old(no), ob0 == old(old_bases)@, oc0 == old(old_cards)@, ou0 == old(old_used)@,
            old_grows(ob0, ou0, oc0, n0, old_bases@, old_used@, old_cards@, *no as int),
            forall|k: int| 0 <= k < *no ==> #[trigger] old_used[k] <= c.pw - 1,
            runs_ok(runs@, *nruns as int, old_used@, *no as int),
            segs_ok(segs@, *seg_cnt as int, *scan_seg as int, old_used@, *no as int, c.pw as int),
            src.src_inv(c.base, cbase, c.pw as int),
            m <= ncb, ncb <= nn,
            nodes_mem(*np, nptr, nn as int),
            forall|q: int| 0 <= q < 6 * nn ==> #[trigger] np[q].is_init(),
        decreases ncb - m,
    {
        let mark_w = nword(nptr, 6 * m + 3, Ghost(nn as int), Tracked(&*np));
        if mark_w == HIDDEN {
            let kw = nword(nptr, 6 * m + 1, Ghost(nn as int), Tracked(&*np));
            let ix = nword(nptr, 6 * m + 4, Ghost(nn as int), Tracked(&*np));
            let bk = nword(nptr, 6 * m + 5, Ghost(nn as int), Tracked(&*np));
            let mut dst: usize = 0;
            if (kw & 1) == 1 {
                let yp = find_page(c, kw, Tracked(&ro.ftp));
                if yp < c.nf {
                    let ys = ftab_at(c, yp, Tracked(&ro.ftp));
                    if kw > ys {
                        let yoff = (kw - 1 - ys) / W;
                        if yoff < c.pw - 1 {
                            let ypage = c.base.with_addr(ys);
                            proof {
                                crate::tiling::lemma_fs_room(*c, yp as int);
                                assert(ypage == fptr(*c, yp as int));
                                assert(yoff * W <= c.pw * W) by (nonlinear_arith) requires yoff <= c.pw, W > 0;
                                assert(wperm_ok(*fp, (yp as int, yoff as int), ypage, yoff as int));
                            }
                            let hd = rd(ypage, yoff, Ghost((yp as int, yoff as int)), Tracked(&*fp));
                            if (hd & 1) == 1 {
                                dst = hd;
                            }
                        }
                    }
                }
            }
            if dst != 0 {
                let zapped = scav_zap_backing(c, bk, Tracked(ro), Tracked(fp));
                let ghost (ob1, ou1, oc1, n1) = (old_bases@, old_used@, old_cards@, *no as int);
                let ix2 = scav_forward(c, cbase, ix, usize::MAX, old_bases, old_used, old_cards, no, runs, nruns, tail_pg, segs, seg_cnt, *scan_seg, src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp));
                proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob1, ou1, oc1, n1, old_bases@, old_used@, old_cards@, *no as int); }
                let ix2 = match ix2 { Some(v) => v, None => return false };
                let ghost (ob2, ou2, oc2, n2) = (old_bases@, old_used@, old_cards@, *no as int);
                let bk2 = scav_forward(c, cbase, bk, usize::MAX, old_bases, old_used, old_cards, no, runs, nruns, tail_pg, segs, seg_cnt, *scan_seg, src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp));
                proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob2, ou2, oc2, n2, old_bases@, old_used@, old_cards@, *no as int); }
                let bk2 = match bk2 { Some(v) => v, None => return false };
                let opg = find_old_page(old_bases, *no, c.pw, dst);
                if opg < *no && opg < old_bases.len() {
                    let os = old_bases[opg];
                    if dst > os {
                        let ooff = (dst - 1 - os) / W;
                        if ooff + 5 <= c.pw - 1 {
                            let opage = c.base.with_addr(os);
                            proof {
                                assert((ooff + 3) * W <= c.pw * W) by (nonlinear_arith) requires ooff + 3 <= c.pw, W > 0;
                                assert((ooff + 4) * W <= c.pw * W) by (nonlinear_arith) requires ooff + 4 <= c.pw, W > 0;
                                assert(wperm_ok(*op, (opg as int, ooff + 3), opage, ooff + 3));
                                assert(wperm_ok(*op, (opg as int, ooff + 4), opage, ooff + 4));
                            }
                            let ghost op_prev = *op;
                            wr(opage, ooff + 3, ix2, Ghost((opg as int, ooff + 3)), Tracked(op));
                            wr(opage, ooff + 4, bk2, Ghost((opg as int, ooff + 4)), Tracked(op));
                            proof {
                                assert forall|i: int, k: int| 0 <= i < *no && 0 <= k < c.pw implies
                                    #[trigger] wperm_ok(*op, (i, k), c.base.with_addr(old_bases[i]), k) && op[(i, k)].is_init() by {
                                    assert(wperm_ok(op_prev, (i, k), c.base.with_addr(old_bases[i]), k) && op_prev[(i, k)].is_init());
                                }
                            }
                        }
                    }
                }
                let ghost (ob3, ou3, oc3, n3) = (old_bases@, old_used@, old_cards@, *no as int);
                let drained = scav_drain(c, cbase, usize::MAX, old_bases, old_used, old_cards, no, runs, nruns, tail_pg, segs, seg_cnt, scan_seg, src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp));
                proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob3, ou3, oc3, n3, old_bases@, old_used@, old_cards@, *no as int); }
                if !drained {
                    return false;
                }
                let ghost np_prev = *np;
                set_nword(nptr, 6 * m + 3, if zapped { ZAPPED } else { 0usize }, Ghost(nn as int), Tracked(np));
                proof {
                    assert forall|q: int| 0 <= q < 6 * nn implies #[trigger] np[q].is_init() by {
                        if q != 6 * m + 3 { assert(np_prev[q].is_init()); }
                    }
                }
            } else {
                let ghost np_prev = *np;
                set_nword(nptr, 6 * m + 3, 0usize, Ghost(nn as int), Tracked(np));
                proof {
                    assert forall|q: int| 0 <= q < 6 * nn implies #[trigger] np[q].is_init() by {
                        if q != 6 * m + 3 { assert(np_prev[q].is_init()); }
                    }
                }
            }
        }
        m = m + 1;
    }
    true
}

/// Generational finalizer pass for object-granular minor scavenge (`fin::fate_gen`):
/// - Old-generation keys (`find_old_page < *no`) of ALL kinds (`KIND_TOIT`,
///   `KIND_TOIT_QUEUED`, `KIND_WEAK`, `KIND_WEAK_QUEUED`, `KIND_VM`) natively
///   receive `KEEP` (with forwarded young lambdas for callback nodes) — zero
///   `KIND_TOIT_QUEUED` spoofing and zero old VM-node omission!
/// - Young-generation keys follow `fin::fate` (`KEEP` / `QUEUE` / `DELETE` / `FREE`).
/// - Program-heap keys get `DELETE` (or `KEEP` + forwarded lambda for `KIND_TOIT_QUEUED`).
pub fn scav_fin_pass<S: OldPageSource>(
    c: &Ctx, cbase: *mut u8, nptr: *mut usize, ncb: usize, nn: usize,
    old_bases: &mut [usize], old_used: &mut [usize], old_cards: &mut [usize], no: &mut usize,
    runs: &mut [FreeRun], nruns: &mut usize, tail_pg: &mut usize,
    segs: &mut [Seg; MAX_SEGS], seg_cnt: &mut usize, scan_seg: &mut usize,
    src: &mut S,
    Tracked(ro): Tracked<&Ro>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(cp): Tracked<&mut Map<(int, int), PointsTo<u8>>>,
    Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>,
) -> (ok: bool)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
        fp_init(*c, *old(fp)),
        op_init(c.base, old(old_bases)@, *old(no) as int, c.pw as int, *old(op)),
        old_cards_shape(cbase, old(old_cards)@, *old(no) as int, c.pw as int, *old(cp)),
        *old(no) <= old(old_bases).len(),
        old(old_used).len() == old(old_bases).len(),
        old(old_cards).len() == old(old_bases).len(),
        forall|i: int| 0 <= i < *old(no) ==> #[trigger] old(old_used)[i] <= c.pw - 1,
        runs_ok(old(runs)@, *old(nruns) as int, old(old_used)@, *old(no) as int),
        segs_ok(old(segs)@, *old(seg_cnt) as int, *old(scan_seg) as int, old(old_used)@, *old(no) as int, c.pw as int),
        old(src).src_inv(c.base, cbase, c.pw as int),
        ncb <= nn,
        nodes_mem(*old(np), nptr, nn as int),
        forall|q: int| 0 <= q < 6 * nn ==> #[trigger] old(np)[q].is_init(),
    ensures
        fp_init(*c, *final(fp)),
        op_init(c.base, final(old_bases)@, *final(no) as int, c.pw as int, *final(op)),
        old_cards_shape(cbase, final(old_cards)@, *final(no) as int, c.pw as int, *final(cp)),
        old_grows(old(old_bases)@, old(old_used)@, old(old_cards)@, *old(no) as int,
                  final(old_bases)@, final(old_used)@, final(old_cards)@, *final(no) as int),
        forall|i: int| 0 <= i < *final(no) ==> #[trigger] final(old_used)[i] <= c.pw - 1,
        runs_ok(final(runs)@, *final(nruns) as int, final(old_used)@, *final(no) as int),
        segs_ok(final(segs)@, *final(seg_cnt) as int, *final(scan_seg) as int, final(old_used)@, *final(no) as int, c.pw as int),
        final(src).src_inv(c.base, cbase, c.pw as int),
        nodes_mem(*final(np), nptr, nn as int),
{
    proof { lemma_w(); }
    let ghost n0 = *no as int;
    let ghost ob0 = old_bases@;
    let ghost oc0 = old_cards@;
    let ghost ou0 = old_used@;
    let mut i: usize = 0;

    while i < nn
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
            fp_init(*c, *fp),
            op_init(c.base, old_bases@, *no as int, c.pw as int, *op),
            old_cards_shape(cbase, old_cards@, *no as int, c.pw as int, *cp),
            n0 == *old(no), ob0 == old(old_bases)@, oc0 == old(old_cards)@, ou0 == old(old_used)@,
            old_grows(ob0, ou0, oc0, n0, old_bases@, old_used@, old_cards@, *no as int),
            forall|k: int| 0 <= k < *no ==> #[trigger] old_used[k] <= c.pw - 1,
            runs_ok(runs@, *nruns as int, old_used@, *no as int),
            segs_ok(segs@, *seg_cnt as int, *scan_seg as int, old_used@, *no as int, c.pw as int),
            src.src_inv(c.base, cbase, c.pw as int),
            i <= nn, ncb <= nn,
            nodes_mem(*np, nptr, nn as int),
            forall|q: int| 0 <= q < 6 * nn ==> #[trigger] np[q].is_init(),
        decreases nn - i,
    {
        let ghost (ob_it, ou_it, oc_it, n_it) = (old_bases@, old_used@, old_cards@, *no as int);
        let kind = nword(nptr, 6 * i, Ghost(nn as int), Tracked(&*np));
        let kw = nword(nptr, 6 * i + 1, Ghost(nn as int), Tracked(&*np));
        let lw = nword(nptr, 6 * i + 2, Ghost(nn as int), Tracked(&*np));
        let mk = nword(nptr, 6 * i + 3, Ghost(nn as int), Tracked(&*np));

        let mut k2 = kw;
        let mut l2 = lw;
        let mut verdict = DELETE;

        // 1. Old-generation key: natively KEEP for ALL node kinds (no KIND_TOIT_QUEUED spoofing!).
        let old_p = find_old_page(old_bases, *no, c.pw, kw);
        if old_p < *no {
            verdict = KEEP;
            if i < ncb {
                let fl = scav_forward(
                    c, cbase, lw, usize::MAX,
                    old_bases, old_used, old_cards, no,
                    runs, nruns, tail_pg,
                    segs, seg_cnt, *scan_seg,
                    src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp),
                );
                proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob_it, ou_it, oc_it, n_it, old_bases@, old_used@, old_cards@, *no as int); }
                l2 = match fl { Some(v) => v, None => return false };
                let ghost (ob2, ou2, oc2, n2) = (old_bases@, old_used@, old_cards@, *no as int);
                let drained = scav_drain(c, cbase, usize::MAX, old_bases, old_used, old_cards, no, runs, nruns, tail_pg, segs, seg_cnt, scan_seg, src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp));
                proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob2, ou2, oc2, n2, old_bases@, old_used@, old_cards@, *no as int); }
                if !drained {
                    return false;
                }
            }
        } else if i < ncb && kind == KIND_TOIT_QUEUED {
            let fk = scav_forward(c, cbase, kw, usize::MAX, old_bases, old_used, old_cards, no, runs, nruns, tail_pg, segs, seg_cnt, *scan_seg, src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp));
            proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob_it, ou_it, oc_it, n_it, old_bases@, old_used@, old_cards@, *no as int); }
            k2 = match fk { Some(v) => v, None => return false };
            let ghost (ob2, ou2, oc2, n2) = (old_bases@, old_used@, old_cards@, *no as int);
            let fl = scav_forward(c, cbase, lw, usize::MAX, old_bases, old_used, old_cards, no, runs, nruns, tail_pg, segs, seg_cnt, *scan_seg, src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp));
            proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob2, ou2, oc2, n2, old_bases@, old_used@, old_cards@, *no as int); }
            l2 = match fl { Some(v) => v, None => return false };
            let ghost (ob3, ou3, oc3, n3) = (old_bases@, old_used@, old_cards@, *no as int);
            let drained = scav_drain(c, cbase, usize::MAX, old_bases, old_used, old_cards, no, runs, nruns, tail_pg, segs, seg_cnt, scan_seg, src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp));
            proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob3, ou3, oc3, n3, old_bases@, old_used@, old_cards@, *no as int); }
            if !drained {
                return false;
            }
            verdict = KEEP;
        } else if (kw & 1) == 1 {
            let yp = find_page(c, kw, Tracked(&ro.ftp));
            if yp < c.nf {
                let ys = ftab_at(c, yp, Tracked(&ro.ftp));
                if kw > ys {
                    let yoff = (kw - 1 - ys) / W;
                    if yoff < c.pw - 1 {
                        let ypage = c.base.with_addr(ys);
                        proof {
                            crate::tiling::lemma_fs_room(*c, yp as int);
                            assert(ypage == fptr(*c, yp as int));
                            assert(yoff * W <= c.pw * W) by (nonlinear_arith) requires yoff <= c.pw, W > 0;
                            assert(wperm_ok(*fp, (yp as int, yoff as int), ypage, yoff as int));
                        }
                        let hd = rd(ypage, yoff, Ghost((yp as int, yoff as int)), Tracked(&*fp));
                        if (hd & 1) == 1 {
                            let op_copy = find_old_page(old_bases, *no, c.pw, hd);
                            let mut is_active = false;
                            if op_copy < *no && op_copy < old_bases.len() {
                                let os = old_bases[op_copy];
                                if hd > os {
                                    let ooff = (hd - 1 - os) / W;
                                    if ooff < c.pw {
                                        let opage = c.base.with_addr(os);
                                        proof {
                                            assert(ooff * W <= c.pw * W) by (nonlinear_arith) requires ooff <= c.pw, W > 0;
                                            assert(wperm_ok(*op, (op_copy as int, ooff as int), opage, ooff as int));
                                        }
                                        let chd = rd(opage, ooff, Ghost((op_copy as int, ooff as int)), Tracked(&*op));
                                        is_active = ((chd >> 5) & 1) != 0;
                                    }
                                }
                            }
                            if is_active {
                                k2 = hd;
                                if i < ncb {
                                    let fl = scav_forward(c, cbase, lw, usize::MAX, old_bases, old_used, old_cards, no, runs, nruns, tail_pg, segs, seg_cnt, *scan_seg, src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp));
                                    proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob_it, ou_it, oc_it, n_it, old_bases@, old_used@, old_cards@, *no as int); }
                                    l2 = match fl { Some(v) => v, None => return false };
                                    let ghost (ob2, ou2, oc2, n2) = (old_bases@, old_used@, old_cards@, *no as int);
                                    let drained = scav_drain(c, cbase, usize::MAX, old_bases, old_used, old_cards, no, runs, nruns, tail_pg, segs, seg_cnt, scan_seg, src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp));
                                    proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob2, ou2, oc2, n2, old_bases@, old_used@, old_cards@, *no as int); }
                                    if !drained {
                                        return false;
                                    }
                                    verdict = if kind == KIND_WEAK && mk == ZAPPED { QUEUE } else { KEEP };
                                } else {
                                    verdict = KEEP;
                                }
                            } else {
                                verdict = DELETE;
                            }
                        } else {
                            let is_active = ((hd >> 5) & 1) != 0;
                            if !is_active {
                                verdict = DELETE;
                            } else if i >= ncb {
                                verdict = FREE;
                            } else if kind == KIND_TOIT {
                                let ghost fp_prev = *fp;
                                wr(ypage, yoff, hd & !(1usize << 5), Ghost((yp as int, yoff as int)), Tracked(fp));
                                proof {
                                    assert forall|p2: int, k: int| 0 <= p2 < c.nf && 0 <= k < c.pw implies
                                        #[trigger] wperm_ok(*fp, (p2, k), fptr(*c, p2), k) && fp[(p2, k)].is_init() by {
                                        assert(wperm_ok(fp_prev, (p2, k), fptr(*c, p2), k) && fp_prev[(p2, k)].is_init());
                                    }
                                }
                                k2 = c.null;
                                let fl = scav_forward(c, cbase, lw, usize::MAX, old_bases, old_used, old_cards, no, runs, nruns, tail_pg, segs, seg_cnt, *scan_seg, src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp));
                                proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob_it, ou_it, oc_it, n_it, old_bases@, old_used@, old_cards@, *no as int); }
                                l2 = match fl { Some(v) => v, None => return false };
                                let ghost (ob2, ou2, oc2, n2) = (old_bases@, old_used@, old_cards@, *no as int);
                                let drained = scav_drain(c, cbase, usize::MAX, old_bases, old_used, old_cards, no, runs, nruns, tail_pg, segs, seg_cnt, scan_seg, src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp));
                                proof { lemma_old_grows_trans(ob0, ou0, oc0, n0, ob2, ou2, oc2, n2, old_bases@, old_used@, old_cards@, *no as int); }
                                if !drained {
                                    return false;
                                }
                                verdict = QUEUE;
                            } else {
                                let ghost fp_prev = *fp;
                                wr(ypage, yoff, hd & !(1usize << 5), Ghost((yp as int, yoff as int)), Tracked(fp));
                                proof {
                                    assert forall|p2: int, k: int| 0 <= p2 < c.nf && 0 <= k < c.pw implies
                                        #[trigger] wperm_ok(*fp, (p2, k), fptr(*c, p2), k) && fp[(p2, k)].is_init() by {
                                        assert(wperm_ok(fp_prev, (p2, k), fptr(*c, p2), k) && fp_prev[(p2, k)].is_init());
                                    }
                                }
                                verdict = DELETE;
                            }
                        }
                    }
                }
            }
        }

        let ghost np1 = *np;
        set_nword(nptr, 6 * i + 1, k2, Ghost(nn as int), Tracked(np));
        set_nword(nptr, 6 * i + 2, l2, Ghost(nn as int), Tracked(np));
        set_nword(nptr, 6 * i + 3, verdict, Ghost(nn as int), Tracked(np));
        proof {
            assert forall|q: int| 0 <= q < 6 * nn implies #[trigger] np[q].is_init() by {
                if q != 6 * i + 1 && q != 6 * i + 2 && q != 6 * i + 3 {
                    assert(np1[q].is_init());
                }
            }
        }
        i = i + 1;
    }
    true
}

/// Top-level Verus-verified object-granular Cheney minor scavenger:
/// 1. Scans dirty old pages `0..orig_no` in place (`scav_old_page`, O(1)
///    `FreeListRegion` skip, unlocking each page's `FreeRun`s as it finishes).
/// 2. Forwards VM roots (`scav_roots`, all `FreeRun`s unlocked).
/// 3. Drains promoted segments (`scav_drain`).
/// 4. Runs generational finalizers (`scav_fin_pass`, native `KEEP` for all
///    old-key nodes without `KIND_TOIT_QUEUED` spoofing).
/// 5. Clears all old card bytes (`clear_old_cards`).
pub fn scavenge_minor<S: OldPageSource>(
    c: &Ctx, cbase: *mut u8,
    rptr: *mut usize, rlen: usize,
    nptr: *mut usize, ncb: usize, nn: usize,
    old_bases: &mut [usize], old_used: &mut [usize], old_cards: &mut [usize], no: &mut usize,
    orig_used_snap: &[usize],
    runs: &mut [FreeRun], nruns: &mut usize, tail_pg: &mut usize,
    src: &mut S,
    Tracked(ro): Tracked<&Ro>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(cp): Tracked<&mut Map<(int, int), PointsTo<u8>>>,
    Tracked(rp): Tracked<&mut Map<int, PointsTo<usize>>>,
    Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>,
) -> (r: ScavOutcome)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
        fp_init(*c, *old(fp)),
        op_init(c.base, old(old_bases)@, *old(no) as int, c.pw as int, *old(op)),
        old_cards_shape(cbase, old(old_cards)@, *old(no) as int, c.pw as int, *old(cp)),
        *old(no) <= old(old_bases).len(),
        old(old_used).len() == old(old_bases).len(),
        old(old_cards).len() == old(old_bases).len(),
        *old(no) <= orig_used_snap.len(),
        forall|i: int| 0 <= i < *old(no) ==> #[trigger] old(old_used)[i] <= c.pw - 1
            && orig_used_snap[i] == old(old_used)[i],
        runs_ok(old(runs)@, *old(nruns) as int, old(old_used)@, *old(no) as int),
        old(src).src_inv(c.base, cbase, c.pw as int),
        rptr@.addr + rlen * W <= usize::MAX,
        roots_init(*old(rp), rptr, rlen as int),
        ncb <= nn,
        nodes_mem(*old(np), nptr, nn as int),
        forall|q: int| 0 <= q < 6 * nn ==> #[trigger] old(np)[q].is_init(),
    ensures
        fp_init(*c, *final(fp)),
        op_init(c.base, final(old_bases)@, *final(no) as int, c.pw as int, *final(op)),
        old_cards_shape(cbase, final(old_cards)@, *final(no) as int, c.pw as int, *final(cp)),
        *old(no) <= *final(no) <= final(old_bases).len(),
        final(old_bases).len() == old(old_bases).len(),
        final(old_used).len() == old(old_used).len(),
        final(old_cards).len() == old(old_cards).len(),
        forall|i: int| 0 <= i < *final(no) ==> #[trigger] final(old_used)[i] <= c.pw - 1,
        runs_ok(final(runs)@, *final(nruns) as int, final(old_used)@, *final(no) as int),
        final(src).src_inv(c.base, cbase, c.pw as int),
        r == ScavOutcome::Done ==> (forall|p: int, q: int| 0 <= p < *final(no) && 0 <= q < (c.pw / CARD_WORDS) as int ==>
            #[trigger] final(cp)[(p, q)].value() == 0u8),
{
    let orig_no = *no;
    let mut segs: [Seg; MAX_SEGS] = [Seg { page: 0, off: 0, end: 0 }; MAX_SEGS];
    let mut seg_cnt: usize = 0;
    let mut scan_seg: usize = 0;
    let ghost ob0 = old_bases@;
    let ghost oc0 = old_cards@;
    let ghost ou0 = old_used@;

    // 0. Hide young weak-map index/backing fields before tracing.
    scav_hide_weak_maps(c, nptr, ncb, nn, Tracked(ro), Tracked(fp), Tracked(np));

    // 1. Direct dirty-card forwarding over old pages `0..orig_no`.
    let mut p: usize = 0;
    while p < orig_no && p < orig_used_snap.len()
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp),
            fp_init(*c, *fp),
            op_init(c.base, old_bases@, *no as int, c.pw as int, *op),
            old_cards_shape(cbase, old_cards@, *no as int, c.pw as int, *cp),
            orig_no == *old(no), ob0 == old(old_bases)@, oc0 == old(old_cards)@, ou0 == old(old_used)@,
            orig_no <= orig_used_snap.len(),
            old_grows(ob0, ou0, oc0, orig_no as int, old_bases@, old_used@, old_cards@, *no as int),
            forall|i: int| 0 <= i < orig_no ==> #[trigger] orig_used_snap[i] == ou0[i],
            forall|i: int| 0 <= i < *no ==> #[trigger] old_used[i] <= c.pw - 1,
            runs_ok(runs@, *nruns as int, old_used@, *no as int),
            segs_ok(segs@, seg_cnt as int, scan_seg as int, old_used@, *no as int, c.pw as int),
            src.src_inv(c.base, cbase, c.pw as int),
            p <= orig_no,
        decreases orig_no - p,
    {
        let ghost (ob1, ou1, oc1, n1) = (old_bases@, old_used@, old_cards@, *no as int);
        proof {
            assert(orig_used_snap[p as int] == ou0[p as int]);
            assert(old_used[p as int] >= ou0[p as int]);
        }
        let ok = scav_old_page(
            c, cbase, p, orig_used_snap[p],
            old_bases, old_used, old_cards, no,
            runs, nruns, tail_pg,
            &mut segs, &mut seg_cnt, scan_seg,
            src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp),
        );
        proof {
            lemma_old_grows_trans(ob0, ou0, oc0, orig_no as int, ob1, ou1, oc1, n1, old_bases@, old_used@, old_cards@, *no as int);
        }
        if !ok {
            return ScavOutcome::OutOfOldSpace;
        }
        if seg_cnt >= MAX_SEGS - 72 {
            let ghost (ob2, ou2, oc2, n2) = (old_bases@, old_used@, old_cards@, *no as int);
            if !scav_drain(
                c, cbase, p + 1,
                old_bases, old_used, old_cards, no,
                runs, nruns, tail_pg,
                &mut segs, &mut seg_cnt, &mut scan_seg,
                src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp),
            ) {
                return ScavOutcome::OutOfOldSpace;
            }
            proof {
                lemma_old_grows_trans(ob0, ou0, oc0, orig_no as int, ob2, ou2, oc2, n2, old_bases@, old_used@, old_cards@, *no as int);
            }
        }
        p = p + 1;
    }

    // 2. Forward VM roots (unlocking all remaining FreeRuns).
    if !scav_roots(
        c, cbase, rptr, rlen,
        old_bases, old_used, old_cards, no,
        runs, nruns, tail_pg,
        &mut segs, &mut seg_cnt, scan_seg,
        src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp), Tracked(rp),
    ) {
        return ScavOutcome::OutOfOldSpace;
    }

    // 3. Cheney drain of all promoted young objects.
    if !scav_drain(
        c, cbase, usize::MAX,
        old_bases, old_used, old_cards, no,
        runs, nruns, tail_pg,
        &mut segs, &mut seg_cnt, &mut scan_seg,
        src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp),
    ) {
        return ScavOutcome::OutOfOldSpace;
    }

    // 3.5. Young weak-map pass (zap dead values, restore & drain live maps).
    if !scav_weak_pass(
        c, cbase, nptr, ncb, nn,
        old_bases, old_used, old_cards, no,
        runs, nruns, tail_pg,
        &mut segs, &mut seg_cnt, &mut scan_seg,
        src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp), Tracked(np),
    ) {
        return ScavOutcome::OutOfOldSpace;
    }

    // 4. Generational finalizers (native KEEP for all old-key nodes).
    if !scav_fin_pass(
        c, cbase, nptr, ncb, nn,
        old_bases, old_used, old_cards, no,
        runs, nruns, tail_pg,
        &mut segs, &mut seg_cnt, &mut scan_seg,
        src, Tracked(ro), Tracked(fp), Tracked(op), Tracked(cp), Tracked(np),
    ) {
        return ScavOutcome::OutOfOldSpace;
    }

    // 5. Clear all old card bytes (all young objects are now promoted; young pages are empty).
    clear_old_cards(cbase, old_cards, *no, c.pw, Tracked(cp));
    ScavOutcome::Done
}

} // verus!
