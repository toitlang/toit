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

//! Multi-word `FreeListRegion` sweep, full-word live-span bitmaps, and
//! reusable free-run tracking (T3.1).
//!
//! 1. **Full-word live spans (`mark_span`, `span_bits_ok`)**: During trace,
//!    right after `obj_layout` has already decoded a live object's size `sz`,
//!    `mark_span` sets all `sz` bits `[off, off + sz)` in the page's span
//!    bitmap `sb` using word-level bitmasks (typically a single `|=` store).
//! 2. **Header-free sweep (`sweep_page_span`)**: Walks only `sb` using
//!    `u32::trailing_zeros` (`next_marked_tz` / `next_clear_tz`) with **zero**
//!    `obj_layout` calls and **zero** heap-header reads.
//! 3. **O(1) multi-word `FreeListRegion` gaps (`write_free_run`)**: Dead gaps
//!    of `>= 3` words receive a 3-word C++-compatible `FreeListRegion` header
//!    (`FREE_LIST_REGION_TAG = 9`, byte length `len * W`, `next = 0`) instead
//!    of filling every dead word with 1-word fillers; gaps of 1–2 words get
//!    1-word fillers (`SINGLE_FREE_WORD_TAG = 10`).
//! 4. **Reusable free runs (`FreeRun`)**: Every dead gap of `>= MIN_REUSE_WORDS`
//!    (8 words) is recorded in the heap's free-run list so object-granular
//!    minor scavenging (`scavenge.rs`) allocates young survivors directly into
//!    swept holes as well as open old-page tails.
//! 5. **Region tiling (`rtiled`, `rtiled_from`)**: Generalizes `gscan::otiled`
//!    to allow multi-word `FreeListRegion` skips in O(1) without inspecting
//!    unwritten interior gap words `o + 3 .. o + len`.
//! 6. **The statement**: `collect_sw_fl` ensures `sweepst::sw_fl_done` (the
//!    old sweep's statement with `rswept` pages and the recorded runs
//!    `runs_swept`: dead gaps in (page, offset) order); `run_free` /
//!    `runs_free` / `runs_regions` state the runs for a minor collection
//!    (`sweepst::lemma_sw_fl_old`).

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::copy::*;
use crate::places::*;
use crate::swlive::*;
use crate::itrace::*;
use crate::fin::*;
use crate::weak::*;
use crate::cheney::*;
use crate::collect::*;
use crate::statement::*;
use crate::tiling::*;
use crate::mark::*;
use crate::mscan::*;
use crate::tail::*;
use crate::sweep::*;
use crate::gscan::*;

verus! {

/// Minimum size (in words) of a multi-word `FreeListRegion` (`FreeListRegion::MINIMUM_SIZE / W`).
pub const FREE_REGION_MIN_WORDS: usize = 3;

/// Minimum size (in words) of a swept free run recorded for minor-GC reuse.
pub const MIN_REUSE_WORDS: usize = 8;

/// The C++ multi-word free-region header (`FREE_LIST_REGION_CLASS_ID = -1`,
/// `FREE_LIST_REGION_TAG = 9`, encoded as a smi `((-1 << 5) | 9) << 1 == -46`).
pub open spec fn free_region_word() -> usize { (usize::MAX - 45) as usize }

/// A multi-word `FreeListRegion` of `len >= 3` words starting at `(p, o)`:
/// word 0 is `free_region_word()`, word 1 is byte size `len * W`, word 2 is `0`.
pub open spec fn free_region(fp: Map<(int, int), PointsTo<usize>>, p: int, o: int, len: int) -> bool {
    &&& len >= FREE_REGION_MIN_WORDS as int
    &&& fp.contains_key((p, o)) && fp[(p, o)].is_init() && fp[(p, o)].value() == free_region_word()
    &&& fp.contains_key((p, o + 1)) && fp[(p, o + 1)].is_init() && fp[(p, o + 1)].value() == (len * W) as usize
    &&& fp.contains_key((p, o + 2)) && fp[(p, o + 2)].is_init() && fp[(p, o + 2)].value() == 0usize
}

/// The free-region word has tag 9 (not any real object tag 0..=8) and differs
/// from the one-word filler (tag 10).
pub proof fn lemma_free_region_tag()
    ensures
        htag(free_region_word()) == 9,
        free_region_word() != filler_word(),
{
    assert(((usize::MAX - 45) as usize >> 1usize) & 15usize == 9usize) by (bit_vector);
}

/// A reusable swept free run in an old page.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct FreeRun {
    pub page: usize,
    pub off: usize,
    pub len: usize,
}

// ---------------------------------------------------------------------------
// Generalized region tiling (`rtiled_from` / `rtiled`).

/// No old object in `ol` starts in `[a, b)` of page `p`.
pub open spec fn ono_obj_in(ol: Map<int, (int, int)>, p: int, a: int, b: int) -> bool {
    forall|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p ==> !(a <= ooff(ol, j) < b)
}

/// Page `p` is tiled from offset `o` to `oend(oc, p)` by live old objects,
/// one-word fillers, and multi-word `FreeListRegion`s. Interior words
/// `o + 3 .. o + len` of a `FreeListRegion` are never read, so sweep writes
/// only 3 words in O(1) regardless of gap length.
pub open spec fn rtiled_from(oc: OCtx, h: H, ol: Map<int, (int, int)>,
                             op: Map<(int, int), PointsTo<usize>>, p: int, o: int) -> bool
    decreases (oend(oc, p) - o) as int
{
    if o >= oend(oc, p) {
        o == oend(oc, p)
    } else if oobj_at(ol, p, o) {
        exists|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o
            && 1 <= size(h, j) && o + size(h, j) <= oend(oc, p)
            && rtiled_from(oc, h, ol, op, p, o + size(h, j))
    } else if ofiller(op, p, o) {
        rtiled_from(oc, h, ol, op, p, o + 1)
    } else {
        exists|len: int| #[trigger] free_region(op, p, o, len)
            && o + len <= oend(oc, p)
            && ono_obj_in(ol, p, o, o + len)
            && rtiled_from(oc, h, ol, op, p, o + len)
    }
}

/// Every old page in `oc` is region-tiled from offset 0 to `oend(oc, p)`.
pub open spec fn rtiled(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>,
                        op: Map<(int, int), PointsTo<usize>>) -> bool {
    forall|p: int| 0 <= p < oc.no ==> #[trigger] rtiled_from(oc, h, ol, op, p, 0)
}

/// Any page tiled in the legacy 1-word-filler sense (`gscan::otiled`, e.g.
/// after `collect_ip`) is immediately region-tiled (`rtiled`).
pub proof fn lemma_otiled_from_to_rtiled(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>,
                                        op: Map<(int, int), PointsTo<usize>>, p: int, o: int)
    requires
        0 <= p < oc.no, 0 <= o <= oend(oc, p),
        otiled(c, oc, h, ol, op),
        forall|j: int| #[trigger] ol.contains_key(j) ==>
            0 <= opg(ol, j) < oc.no && 0 <= ooff(ol, j) && 1 <= size(h, j)
            && ooff(ol, j) + size(h, j) <= oend(oc, opg(ol, j)),
        forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 ==>
            opg(ol, j1) != opg(ol, j2) || ooff(ol, j1) + size(h, j1) <= ooff(ol, j2)
            || ooff(ol, j2) + size(h, j2) <= ooff(ol, j1),
        o < oend(oc, p) ==> ostart_ok(ol, op, p, o) && !oinside(h, ol, p, o),
    ensures rtiled_from(oc, h, ol, op, p, o),
    decreases oend(oc, p) - o,
{
    if o == oend(oc, p) {
        return;
    }
    if oobj_at(ol, p, o) {
        let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o;
        let next = o + size(h, j);
        assert(next == oend(oc, p) || ostart_ok(ol, op, p, next));
        if next < oend(oc, p) {
            assert(!oinside(h, ol, p, next)) by {
                if oinside(h, ol, p, next) {
                    let j2 = choose|j2: int| #[trigger] ol.contains_key(j2) && opg(ol, j2) == p
                        && ooff(ol, j2) < next < ooff(ol, j2) + size(h, j2);
                    assert(j2 != j);
                }
            }
        }
        lemma_otiled_from_to_rtiled(c, oc, h, ol, op, p, next);
    } else {
        assert(ofiller(op, p, o));
        let next = o + 1;
        assert(next == oend(oc, p) || ostart_ok(ol, op, p, next));
        if next < oend(oc, p) {
            assert(!oinside(h, ol, p, next)) by {
                if oinside(h, ol, p, next) {
                    let j2 = choose|j2: int| #[trigger] ol.contains_key(j2) && opg(ol, j2) == p
                        && ooff(ol, j2) < next < ooff(ol, j2) + size(h, j2);
                    if ooff(ol, j2) == o { assert(oobj_at(ol, p, o)); }
                    if ooff(ol, j2) < o { assert(oinside(h, ol, p, o)); }
                }
            }
        }
        lemma_otiled_from_to_rtiled(c, oc, h, ol, op, p, next);
    }
}

pub proof fn lemma_otiled_implies_rtiled(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>,
                                       op: Map<(int, int), PointsTo<usize>>)
    requires
        otiled(c, oc, h, ol, op),
        forall|j: int| #[trigger] ol.contains_key(j) ==>
            0 <= opg(ol, j) < oc.no && 0 <= ooff(ol, j) && 1 <= size(h, j)
            && ooff(ol, j) + size(h, j) <= oend(oc, opg(ol, j)),
        forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 ==>
            opg(ol, j1) != opg(ol, j2) || ooff(ol, j1) + size(h, j1) <= ooff(ol, j2)
            || ooff(ol, j2) + size(h, j2) <= ooff(ol, j1),
    ensures rtiled(c, oc, h, ol, op),
{
    assert forall|p: int| 0 <= p < oc.no implies #[trigger] rtiled_from(oc, h, ol, op, p, 0) by {
        if oend(oc, p) > 0 {
            assert(ostart_ok(ol, op, p, 0));
            assert(!oinside(h, ol, p, 0));
        }
        lemma_otiled_from_to_rtiled(c, oc, h, ol, op, p, 0);
    }
}

/// Mutating any words inside objects (leaving all non-object words unchanged)
/// preserves `rtiled_from` at every tile boundary.
pub proof fn lemma_rtiled_frame_disjoint(oc: OCtx, h: H, ol: Map<int, (int, int)>,
                                         op1: Map<(int, int), PointsTo<usize>>,
                                         op2: Map<(int, int), PointsTo<usize>>, p: int, o: int)
    requires
        0 <= p < oc.no, 0 <= o <= oend(oc, p),
        rtiled_from(oc, h, ol, op1, p, o),
        forall|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o ==>
            ooff(ol, j) + size(h, j) <= o,
        forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 ==>
            opg(ol, j1) != opg(ol, j2) || ooff(ol, j1) + size(h, j1) <= ooff(ol, j2)
            || ooff(ol, j2) + size(h, j2) <= ooff(ol, j1),
        forall|q: int| 0 <= q < oend(oc, p) ==> #[trigger] op1.contains_key((p, q)),
        forall|q: int| 0 <= q < oend(oc, p) && !oobj_at(ol, p, q) && !oinside(h, ol, p, q) ==>
            op2.contains_key((p, q)) == #[trigger] op1.contains_key((p, q))
            && (op1.contains_key((p, q)) ==> op2[(p, q)] == op1[(p, q)]),
    ensures rtiled_from(oc, h, ol, op2, p, o),
    decreases oend(oc, p) - o,
{
    if o >= oend(oc, p) {
        return;
    }
    if oobj_at(ol, p, o) {
        let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o
            && 1 <= size(h, j) && o + size(h, j) <= oend(oc, p)
            && rtiled_from(oc, h, ol, op1, p, o + size(h, j));
        assert forall|j2: int| #[trigger] ol.contains_key(j2) && opg(ol, j2) == p && ooff(ol, j2) < o + size(h, j)
            implies ooff(ol, j2) + size(h, j2) <= o + size(h, j) by {
            if j2 != j && ooff(ol, j2) >= o {
                assert(ooff(ol, j) + size(h, j) <= ooff(ol, j2) || ooff(ol, j2) + size(h, j2) <= ooff(ol, j));
            }
        }
        lemma_rtiled_frame_disjoint(oc, h, ol, op1, op2, p, o + size(h, j));
    } else if ofiller(op1, p, o) {
        assert(!oinside(h, ol, p, o));
        assert(op1.contains_key((p, o)));
        assert(op2.contains_key((p, o)) && op2[(p, o)] == op1[(p, o)]);
        assert(ofiller(op2, p, o));
        assert forall|j2: int| #[trigger] ol.contains_key(j2) && opg(ol, j2) == p && ooff(ol, j2) < o + 1
            implies ooff(ol, j2) + size(h, j2) <= o + 1 by {
            if ooff(ol, j2) == o { assert(oobj_at(ol, p, o)); }
        }
        lemma_rtiled_frame_disjoint(oc, h, ol, op1, op2, p, o + 1);
    } else {
        let len = choose|len: int| #[trigger] free_region(op1, p, o, len)
            && o + len <= oend(oc, p) && ono_obj_in(ol, p, o, o + len)
            && rtiled_from(oc, h, ol, op1, p, o + len);
        assert(!oinside(h, ol, p, o) && !oinside(h, ol, p, o + 1) && !oinside(h, ol, p, o + 2)) by {
            assert forall|k: int| 0 <= k < 3 implies !#[trigger] oinside(h, ol, p, o + k) by {
                if oinside(h, ol, p, o + k) {
                    let j2 = choose|j2: int| #[trigger] ol.contains_key(j2) && opg(ol, j2) == p
                        && ooff(ol, j2) < o + k < ooff(ol, j2) + size(h, j2);
                    if ooff(ol, j2) < o { assert(ooff(ol, j2) + size(h, j2) <= o); }
                    else { assert(o <= ooff(ol, j2) < o + len); }
                }
            }
        }
        assert(!oobj_at(ol, p, o) && !oobj_at(ol, p, o + 1) && !oobj_at(ol, p, o + 2));
        assert(op2.contains_key((p, o)) && op2[(p, o)] == op1[(p, o)]);
        assert(op2.contains_key((p, o + 1)) && op2[(p, o + 1)] == op1[(p, o + 1)]);
        assert(op2.contains_key((p, o + 2)) && op2[(p, o + 2)] == op1[(p, o + 2)]);
        assert(free_region(op2, p, o, len));
        assert(!ofiller(op2, p, o)) by { lemma_free_region_tag(); }
        assert forall|j2: int| #[trigger] ol.contains_key(j2) && opg(ol, j2) == p && ooff(ol, j2) < o + len
            implies ooff(ol, j2) + size(h, j2) <= o + len by {
            if ooff(ol, j2) >= o { assert(o <= ooff(ol, j2) < o + len); }
        }
        lemma_rtiled_frame_disjoint(oc, h, ol, op1, op2, p, o + len);
    }
}

// ---------------------------------------------------------------------------
// O(1) free-run writer (`write_free_run`).

/// A gap `[a, b)` on page `p` is properly tiled: empty, 1–2 one-word fillers,
/// or a single 3-word `FreeListRegion` header of length `b - a`.
pub open spec fn gap_tiled(fp: Map<(int, int), PointsTo<usize>>, p: int, a: int, b: int) -> bool {
    if b <= a {
        true
    } else if b - a < FREE_REGION_MIN_WORDS as int {
        forall|q: int| a <= q < b ==> #[trigger] filler(fp, p, q)
    } else {
        free_region(fp, p, a, b - a)
    }
}

/// Writes an O(1) free gap over `[a, b)` of page `pi`:
/// - `b - a == 0`: no writes
/// - `b - a == 1 or 2`: writes 1 or 2 `filler_word()`s
/// - `b - a >= 3`: writes ONLY 3 words (`free_region_word()`, `(b - a) * W`, `0`)
pub fn write_free_run(c: &Ctx, page: *mut usize, pi: usize, a: usize, b: usize,
                      Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), fshape(*c, *old(fp)), pi < c.nf, page == fptr(*c, pi as int), a <= b <= c.pw,
    ensures
        fshape(*c, *final(fp)),
        forall|key: (int, int)| !(key.0 == pi && a <= key.1 < b) ==> #[trigger] final(fp)[key] == old(fp)[key],
        gap_tiled(*final(fp), pi as int, a as int, b as int),
{
    proof { lemma_fs_room(*c, pi as int); lemma_w(); }
    let len = b - a;
    if len == 0 {
        return;
    }
    let ghost p = pi as int;
    proof {
        assert(page@.addr == fs(*c, p));
        assert(c.pw * W == pbytes(*c));
        assert(fs(*c, p) + c.pw * W < usize::MAX);
    }
    if len < FREE_REGION_MIN_WORDS {
        let fw: usize = usize::MAX - 107;
        proof {
            assert(a * W <= c.pw * W) by (nonlinear_arith) requires a <= c.pw, W > 0;
            assert(wperm_ok(*fp, (p, a as int), page, a as int));
        }
        let ghost fp1 = *fp;
        wr(page, a, fw, Ghost((p, a as int)), Tracked(fp));
        proof {
            assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw implies #[trigger] wperm_ok(*fp, (i, k), fptr(*c, i), k) by {
                assert(wperm_ok(fp1, (i, k), fptr(*c, i), k));
            }
        }
        if len == 2 {
            let a1 = a + 1;
            proof {
                assert(a1 * W <= c.pw * W) by (nonlinear_arith) requires a1 <= c.pw, W > 0;
                assert(wperm_ok(*fp, (p, a1 as int), page, a1 as int));
            }
            let ghost fp2 = *fp;
            wr(page, a1, fw, Ghost((p, a1 as int)), Tracked(fp));
            proof {
                assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw implies #[trigger] wperm_ok(*fp, (i, k), fptr(*c, i), k) by {
                    assert(wperm_ok(fp2, (i, k), fptr(*c, i), k));
                }
            }
        }
    } else {
        let frw: usize = usize::MAX - 45;
        let a1 = a + 1;
        let a2 = a + 2;
        proof {
            assert(len * W <= c.pw * W) by (nonlinear_arith) requires len <= c.pw, W > 0;
            assert(a * W <= c.pw * W) by (nonlinear_arith) requires a <= c.pw, W > 0;
            assert(a1 * W <= c.pw * W) by (nonlinear_arith) requires a1 <= c.pw, W > 0;
            assert(a2 * W <= c.pw * W) by (nonlinear_arith) requires a2 <= c.pw, W > 0;
            assert(len * W < usize::MAX);
            assert(wperm_ok(*fp, (p, a as int), page, a as int));
            assert(wperm_ok(*fp, (p, a1 as int), page, a1 as int));
            assert(wperm_ok(*fp, (p, a2 as int), page, a2 as int));
        }
        let bytes = len * W;
        let ghost fp1 = *fp;
        wr(page, a, frw, Ghost((p, a as int)), Tracked(fp));
        let ghost fp2 = *fp;
        wr(page, a1, bytes, Ghost((p, a1 as int)), Tracked(fp));
        let ghost fp3 = *fp;
        wr(page, a2, 0usize, Ghost((p, a2 as int)), Tracked(fp));
        proof {
            assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw implies #[trigger] wperm_ok(*fp, (i, k), fptr(*c, i), k) by {
                assert(wperm_ok(fp1, (i, k), fptr(*c, i), k));
                assert(wperm_ok(fp2, (i, k), fptr(*c, i), k));
                assert(wperm_ok(fp3, (i, k), fptr(*c, i), k));
            }
            assert(free_region(*fp, p, a as int, (b - a) as int));
        }
    }
}

// ---------------------------------------------------------------------------
// Full-word live-span bitmap (`mark_span`, `span_bits_ok`).

/// Full-word live-span bitmap invariant: bit `(p, q)` is set iff word `q`
/// of page `p` belongs to a marked object (`mcov`).
pub open spec fn span_bits_ok(c: Ctx, sm: MCtx, h: H, mk: Mk, sb: Map<(int, int), PointsTo<u32>>) -> bool {
    &&& mshape(c, sm, sb)
    &&& forall|p: int, q: int| 0 <= p < c.nf && 0 <= q < c.pw ==>
            (#[trigger] mbit(sb, p, q) <==> mcov(h, mk, p, q))
}

/// Bitmask with bits `[lo, hi)` set (`0 <= lo <= hi <= 32`).
pub open spec fn range_mask_spec(lo: int, hi: int) -> u32 {
    let hi_m: u32 = if hi == 32 { 0xffff_ffffu32 } else { ((1u32 << (hi as u32)) - 1u32) as u32 };
    let lo_m: u32 = ((1u32 << (lo as u32)) - 1u32) as u32;
    hi_m & !lo_m
}

proof fn lemma_range_mask(lo: u32, hi: u32, b: u32)
    requires lo <= hi <= 32, b < 32,
    ensures
        bit(range_mask_spec(lo as int, hi as int), b as int) <==> (lo <= b && b < hi),
{
    let hi_m: u32 = if hi == 32 { 0xffff_ffffu32 } else { sub(1u32 << hi, 1u32) };
    let lo_m: u32 = sub(1u32 << lo, 1u32);
    let m: u32 = hi_m & !lo_m;
    assert((((m >> b) & 1u32) == 1u32) <==> (lo <= b && b < hi)) by (bit_vector)
        requires
            lo <= hi, hi <= 32u32, b < 32u32,
            hi_m == (if hi == 32u32 { 0xffff_ffffu32 } else { sub(1u32 << hi, 1u32) }),
            lo_m == sub(1u32 << lo, 1u32),
            m == (hi_m & !lo_m);
}

proof fn lemma_or_bit(x: u32, m: u32, b: u32)
    requires b < 32,
    ensures bit(x | m, b as int) <==> (bit(x, b as int) || bit(m, b as int)),
{
    assert(((((x | m) >> b) & 1u32) == 1u32) <==> ((((x >> b) & 1u32) == 1u32) || (((m >> b) & 1u32) == 1u32))) by (bit_vector)
        requires b < 32u32;
}

proof fn lemma_all_ones_bit(b: u32)
    requires b < 32,
    ensures bit(0xffff_ffffu32, b as int),
{
    assert(((0xffff_ffffu32 >> b) & 1u32) == 1u32) by (bit_vector) requires b < 32u32;
}

proof fn lemma_shl_ge1(b: u32)
    requires b < 32,
    ensures (1u32 << b) >= 1u32,
{
    assert((1u32 << b) >= 1u32) by (bit_vector) requires b < 32u32;
}

/// Sets every bit in `[off, off + sz)` of page `pi` in the span bitmap `sb`,
/// using word-level bitmask OR (a single `|=` for most objects).
pub fn mark_span(c: &Ctx, sm: &MCtx, pi: usize, sms: usize, off: usize, sz: usize,
                 Tracked(sb): Tracked<&mut Map<(int, int), PointsTo<u32>>>)
    requires
        ctx_ok(*c), mctx_ok(*c, *sm), mshape(*c, *sm, *old(sb)),
        pi < c.nf, sms == sm.mss@[pi as int],
        1 <= sz, off + sz <= c.pw,
    ensures
        mshape(*c, *sm, *final(sb)),
        forall|p2: int, q: int| 0 <= p2 < c.nf && 0 <= q < c.pw ==>
            (#[trigger] mbit(*final(sb), p2, q) <==>
                (mbit(*old(sb), p2, q) || (p2 == pi as int && off <= q < off + sz))),
{
    let ghost sb0 = *sb;
    let ghost p = pi as int;
    let end = off + sz;
    let w0 = off / 32;
    let b0 = (off % 32) as u32;
    let w1 = (end - 1) / 32;
    let b1 = ((end - 1) % 32 + 1) as u32;

    proof {
        vstd::arithmetic::div_mod::lemma_div_is_ordered((end - 1) as int, c.pw as int - 1, 32);
        vstd::arithmetic::div_mod::lemma_div_is_ordered(off as int, (end - 1) as int, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int - 1, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(off as int, 32);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod((end - 1) as int, 32);
        assert(w0 <= w1 && w1 < mwords(*c));
        assert(off == 32 * w0 + b0 && end == 32 * w1 + b1);
    }

    if w0 == w1 {
        proof {
            lemma_shl_ge1(b0);
            if b1 < 32 { lemma_shl_ge1(b1); }
            assert(sb.contains_key((p, w0 as int)));
        }
        let hi_m: u32 = if b1 == 32 { 0xffff_ffffu32 } else { (1u32 << b1) - 1u32 };
        let lo_m: u32 = (1u32 << b0) - 1u32;
        let mask: u32 = hi_m & !lo_m;
        let ptr = sm.mbase.with_addr(sms + 4 * w0);
        proof { assert(ptr == mptr(*sm, p, w0 as int)); }
        let x: u32 = *ptr_ref(ptr, Tracked(sb.tracked_borrow((p, w0 as int))));
        ptr_mut_write(ptr, Tracked(sb.tracked_borrow_mut((p, w0 as int))), x | mask);
        proof {
            assert forall|i: int, w: int| 0 <= i < c.nf && 0 <= w < mwords(*c) implies
                #[trigger] sb.contains_key((i, w)) && sb[(i, w)].ptr() == mptr(*sm, i, w) && sb[(i, w)].is_init() by {
                assert(sb0.contains_key((i, w)));
                if !(i == p && w == w0 as int) { assert(sb[(i, w)] == sb0[(i, w)]); }
            }
            assert(mask == range_mask_spec(b0 as int, b1 as int));
            assert forall|p2: int, q: int| 0 <= p2 < c.nf && 0 <= q < c.pw implies
                (#[trigger] mbit(*sb, p2, q) <==> (mbit(sb0, p2, q) || (p2 == p && off <= q < end))) by {
                if p2 == p && q / 32 == w0 as int {
                    let b = (q % 32) as u32;
                    lemma_or_bit(x, mask, b);
                    lemma_range_mask(b0, b1, b);
                    assert(q == 32 * (w0 as int) + (b as int));
                } else {
                    assert(sb[(p2, q / 32)] == sb0[(p2, q / 32)]);
                }
            }
        }
        return;
    }

    proof {
        lemma_shl_ge1(b0);
        assert(sb.contains_key((p, w0 as int)));
    }
    let lo_m: u32 = (1u32 << b0) - 1u32;
    let first_mask: u32 = !lo_m;
    let ptr0 = sm.mbase.with_addr(sms + 4 * w0);
    proof { assert(ptr0 == mptr(*sm, p, w0 as int)); }
    let x0: u32 = *ptr_ref(ptr0, Tracked(sb.tracked_borrow((p, w0 as int))));
    ptr_mut_write(ptr0, Tracked(sb.tracked_borrow_mut((p, w0 as int))), x0 | first_mask);
    proof {
        assert forall|i: int, w: int| 0 <= i < c.nf && 0 <= w < mwords(*c) implies
            #[trigger] sb.contains_key((i, w)) && sb[(i, w)].ptr() == mptr(*sm, i, w) && sb[(i, w)].is_init() by {
            assert(sb0.contains_key((i, w)));
            if !(i == p && w == w0 as int) { assert(sb[(i, w)] == sb0[(i, w)]); }
        }
        assert(first_mask == range_mask_spec(b0 as int, 32)) by (bit_vector)
            requires first_mask == !lo_m, lo_m == sub(1u32 << b0, 1u32);
        assert forall|p2: int, q: int| 0 <= p2 < c.nf && 0 <= q < c.pw implies
            (#[trigger] mbit(*sb, p2, q) <==> (mbit(sb0, p2, q) || (p2 == p && off <= q < 32 * (w0 as int + 1)))) by {
            if p2 == p && q / 32 == w0 as int {
                let b = (q % 32) as u32;
                lemma_or_bit(x0, first_mask, b);
                lemma_range_mask(b0, 32u32, b);
                assert(q == 32 * (w0 as int) + (b as int));
            } else {
                assert(sb[(p2, q / 32)] == sb0[(p2, q / 32)]);
            }
        }
    }

    let mut wi = w0 + 1;
    while wi < w1
        invariant
            ctx_ok(*c), mctx_ok(*c, *sm), mshape(*c, *sm, *sb), mshape(*c, *sm, sb0),
            pi < c.nf, p == pi as int, sms == sm.mss@[p],
            w0 < wi <= w1, w1 < mwords(*c),
            off == 32 * w0 + b0, end == 32 * w1 + b1, b0 < 32, 1 <= b1 <= 32,
            forall|p2: int, q: int| 0 <= p2 < c.nf && 0 <= q < c.pw ==>
                (#[trigger] mbit(*sb, p2, q) <==>
                    (mbit(sb0, p2, q) || (p2 == p && off <= q < 32 * (wi as int)))),
        decreases w1 - wi,
    {
        let ghost sb_prev = *sb;
        let ptr = sm.mbase.with_addr(sms + 4 * wi);
        proof {
            assert(sb.contains_key((p, wi as int)));
            assert(ptr == mptr(*sm, p, wi as int));
        }
        ptr_mut_write(ptr, Tracked(sb.tracked_borrow_mut((p, wi as int))), 0xffff_ffffu32);
        proof {
            assert forall|i: int, w: int| 0 <= i < c.nf && 0 <= w < mwords(*c) implies
                #[trigger] sb.contains_key((i, w)) && sb[(i, w)].ptr() == mptr(*sm, i, w) && sb[(i, w)].is_init() by {
                assert(sb_prev.contains_key((i, w)));
                if !(i == p && w == wi as int) { assert(sb[(i, w)] == sb_prev[(i, w)]); }
            }
            assert forall|p2: int, q: int| 0 <= p2 < c.nf && 0 <= q < c.pw implies
                (#[trigger] mbit(*sb, p2, q) <==>
                    (mbit(sb0, p2, q) || (p2 == p && off <= q < 32 * (wi as int + 1)))) by {
                if p2 == p && q / 32 == wi as int {
                    let b = (q % 32) as u32;
                    assert(q == 32 * (wi as int) + (b as int));
                    assert(off < 32 * (w0 as int + 1) <= 32 * (wi as int));
                    lemma_all_ones_bit(b);
                } else {
                    assert(sb[(p2, q / 32)] == sb_prev[(p2, q / 32)]);
                    assert(mbit(*sb, p2, q) == mbit(sb_prev, p2, q));
                    if p2 == p && 32 * (wi as int) <= q < 32 * (wi as int + 1) {
                        assert(q / 32 == wi as int);
                    }
                }
            }
        }
        wi = wi + 1;
    }

    proof {
        if b1 < 32 { lemma_shl_ge1(b1); }
        assert(sb.contains_key((p, w1 as int)));
    }
    let last_mask: u32 = if b1 == 32 { 0xffff_ffffu32 } else { (1u32 << b1) - 1u32 };
    let ghost sb_pre_last = *sb;
    let ptr1 = sm.mbase.with_addr(sms + 4 * w1);
    proof { assert(ptr1 == mptr(*sm, p, w1 as int)); }
    let x1: u32 = *ptr_ref(ptr1, Tracked(sb.tracked_borrow((p, w1 as int))));
    ptr_mut_write(ptr1, Tracked(sb.tracked_borrow_mut((p, w1 as int))), x1 | last_mask);
    proof {
        assert forall|i: int, w: int| 0 <= i < c.nf && 0 <= w < mwords(*c) implies
            #[trigger] sb.contains_key((i, w)) && sb[(i, w)].ptr() == mptr(*sm, i, w) && sb[(i, w)].is_init() by {
            assert(sb_pre_last.contains_key((i, w)));
            if !(i == p && w == w1 as int) { assert(sb[(i, w)] == sb_pre_last[(i, w)]); }
        }
        assert(last_mask == range_mask_spec(0, b1 as int)) by (bit_vector)
            requires
                1u32 <= b1 <= 32u32,
                last_mask == (if b1 == 32u32 { 0xffff_ffffu32 } else { sub(1u32 << b1, 1u32) });
        assert forall|p2: int, q: int| 0 <= p2 < c.nf && 0 <= q < c.pw implies
            (#[trigger] mbit(*sb, p2, q) <==> (mbit(sb0, p2, q) || (p2 == p && off <= q < end))) by {
            if p2 == p && q / 32 == w1 as int {
                let b = (q % 32) as u32;
                lemma_or_bit(x1, last_mask, b);
                lemma_range_mask(0u32, b1, b);
                assert(q == 32 * (w1 as int) + (b as int));
                assert(off < 32 * (w0 as int + 1) <= 32 * (w1 as int));
                assert(mbit(sb_pre_last, p2, q) <==> mbit(sb0, p2, q));
            } else {
                assert(sb[(p2, q / 32)] == sb_pre_last[(p2, q / 32)]);
                assert(mbit(*sb, p2, q) == mbit(sb_pre_last, p2, q));
                if p2 == p && 32 * (w1 as int) <= q < end {
                    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(q, 32);
                    assert(q / 32 == w1 as int);
                }
            }
        }
    }
}

// ---------------------------------------------------------------------------
// Header-free span-bitmap sweep (`next_clear_tz`, `sweep_page_span`, `rswept`).

proof fn lemma_not_bit(x: u32, b: u32)
    requires b < 32,
    ensures bit(!x, b as int) <==> !bit(x, b as int),
{
    assert((((!x >> b) & 1u32) == 1u32) <==> (((x >> b) & 1u32) != 1u32)) by (bit_vector)
        requires b < 32u32;
}

/// First clear bit of page `pi` in `sb` at or after `k0` (or `c.pw`), using
/// whole-word `trailing_zeros` on `!x`. Zero heap reads.
pub fn next_clear_tz(c: &Ctx, sm: &MCtx, pi: usize, sms: usize, k0: usize,
                     Tracked(sb): Tracked<&Map<(int, int), PointsTo<u32>>>) -> (r: usize)
    requires
        ctx_ok(*c), mctx_ok(*c, *sm), mshape(*c, *sm, *sb), pi < c.nf, sms == sm.mss@[pi as int], k0 <= c.pw,
    ensures
        k0 <= r <= c.pw,
        forall|q: int| k0 <= q < r ==> #[trigger] mbit(*sb, pi as int, q),
        r < c.pw ==> !mbit(*sb, pi as int, r as int),
{
    let mut k = k0;
    while k < c.pw
        invariant
            ctx_ok(*c), mctx_ok(*c, *sm), mshape(*c, *sm, *sb), pi < c.nf, sms == sm.mss@[pi as int],
            k0 <= k <= c.pw,
            forall|q: int| k0 <= q < k ==> #[trigger] mbit(*sb, pi as int, q),
        decreases c.pw - k,
    {
        let wi = k / 32;
        let b = (k % 32) as u32;
        proof {
            vstd::arithmetic::div_mod::lemma_fundamental_div_mod(k as int, 32);
            vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
            assert(wi < mwords(*c)) by (nonlinear_arith)
                requires k < c.pw, k == 32 * wi + b, b < 32, c.pw == 32 * mwords(*c);
        }
        let ptr = sm.mbase.with_addr(sms + 4 * wi);
        proof {
            assert(sb.contains_key((pi as int, wi as int)));
            assert(ptr == mptr(*sm, pi as int, wi as int));
        }
        let x: u32 = *ptr_ref(ptr, Tracked(sb.tracked_borrow((pi as int, wi as int))));
        let inv: u32 = !x;
        let y: u32 = inv >> b;
        if y != 0u32 {
            let t = y.trailing_zeros();
            proof {
                lemma_next_bit(inv, b, t);
                lemma_not_bit(x, (b + t) as u32);
                assert(k + (t as usize) < c.pw) by (nonlinear_arith)
                    requires k == 32 * wi + b, b + t < 32, wi < mwords(*c), c.pw == 32 * mwords(*c);
                assert forall|q: int| k0 <= q < k + t implies #[trigger] mbit(*sb, pi as int, q) by {
                    if q >= k {
                        let qq = (q - 32 * (wi as int)) as u32;
                        assert(b <= qq < b + t);
                        assert(!bit(inv, qq as int));
                        lemma_not_bit(x, qq);
                        assert(q / 32 == wi as int && q % 32 == qq as int);
                    }
                }
                assert((k + t) / 32 == wi as int && (k + t) % 32 == (b + t) as int);
            }
            return k + (t as usize);
        }
        let step = 32 - (b as usize);
        proof {
            assert(k + step <= c.pw) by (nonlinear_arith)
                requires k == 32 * wi + b, step == 32 - b, wi < mwords(*c), c.pw == 32 * mwords(*c);
            assert forall|q: int| k <= q < k + step implies #[trigger] mbit(*sb, pi as int, q) by {
                let qq = (q - 32 * (wi as int)) as u32;
                assert(b <= qq < 32);
                let d = (qq - b) as u32;
                assert(((inv >> b) >> d) & 1u32 == 0u32) by (bit_vector) requires y == 0u32, y == (inv >> b), d < 32u32;
                crate::mscan::lemma_shr_bit(inv, b, d);
                assert(!bit(inv, qq as int));
                lemma_not_bit(x, qq);
                assert(q / 32 == wi as int && q % 32 == qq as int);
            }
        }
        k = k + step;
    }
    k
}

/// Region-swept tiling over `[0, e)` of page `p`: every position `o` up to `e`
/// is tiled by live marked objects (`mcov` start), 1-word fillers, or
/// multi-word `FreeListRegion`s disjoint from `mcov`.
pub open spec fn rswept_from(h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, p: int, o: int, e: int) -> bool
    decreases (e - o) as int
{
    if o >= e {
        o == e
    } else if exists|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) == o {
        exists|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) == o
            && 1 <= size(h, j) && o + size(h, j) <= e
            && rswept_from(h, mk, fp, p, o + size(h, j), e)
    } else if filler(fp, p, o) {
        !mcov(h, mk, p, o) && rswept_from(h, mk, fp, p, o + 1, e)
    } else {
        exists|len: int| #[trigger] free_region(fp, p, o, len)
            && o + len <= e
            && (forall|q: int| o <= q < o + len ==> !#[trigger] mcov(h, mk, p, q))
            && rswept_from(h, mk, fp, p, o + len, e)
    }
}

/// A page swept by `sweep_page_span`: zero sentinel at `e`, every marked object
/// ends at or below `e`, and `[0, e)` is region-tiled by marked objects,
/// 1-word fillers, and multi-word `FreeListRegion`s.
pub open spec fn rswept(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, p: int, e: int) -> bool {
    &&& 0 <= e <= c.pw - 1
    &&& fp[(p, e)].is_init() && fp[(p, e)].value() == 0
    &&& forall|j: int| #[trigger] pobj(h, mk, p, j) ==> foff(h, j) + size(h, j) <= e
    &&& rswept_from(h, mk, fp, p, 0, e)
}

/// Every marked object inside `[a, b)` starts with a marked object and has all
/// its words inside `[a, b)` whenever `[a, b)` is a maximal run of `mcov` bits.
proof fn lemma_live_run_tiled(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>,
                              p: int, a: int, b: int, e: int)
    requires
        ctx_ok(c), heap_ok(c, h), 0 <= p < c.nf, 0 <= a <= b <= e,
        forall|q: int| a <= q < b ==> #[trigger] mcov(h, mk, p, q),
        a == 0 || !mcov(h, mk, p, a - 1),
        !mcov(h, mk, p, b),
        rswept_from(h, mk, fp, p, b, e),
    ensures
        rswept_from(h, mk, fp, p, a, e),
    decreases b - a,
{
    if a == b {
        return;
    }
    assert(mcov(h, mk, p, a));
    let j = choose|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) <= a < foff(h, j) + size(h, j);
    lemma_from_obj(c, h, j);
    if foff(h, j) < a {
        assert(mcov(h, mk, p, a - 1)) by {
            assert(foff(h, j) <= a - 1 < foff(h, j) + size(h, j));
        }
        assert(false);
    }
    assert(foff(h, j) == a);
    let next = a + size(h, j);
    if next > b {
        assert(mcov(h, mk, p, b)) by {
            assert(foff(h, j) <= b < foff(h, j) + size(h, j));
        }
        assert(false);
    }
    assert(next <= b);
    if next < b {
        assert(mcov(h, mk, p, next));
        let j2 = choose|j2: int| #[trigger] pobj(h, mk, p, j2) && foff(h, j2) <= next < foff(h, j2) + size(h, j2);
        assert(j2 != j);
        assert(fdisjoint(h, j, j2));
        assert(foff(h, j2) == next);
        lemma_live_run_tiled_from_obj(c, h, mk, fp, p, next, b, e, j2);
    }
    assert(rswept_from(h, mk, fp, p, next, e));
}

proof fn lemma_live_run_tiled_from_obj(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>,
                                       p: int, a: int, b: int, e: int, j: int)
    requires
        ctx_ok(c), heap_ok(c, h), 0 <= p < c.nf, 0 <= a < b <= e,
        pobj(h, mk, p, j), foff(h, j) == a,
        forall|q: int| a <= q < b ==> #[trigger] mcov(h, mk, p, q),
        !mcov(h, mk, p, b),
        rswept_from(h, mk, fp, p, b, e),
    ensures
        rswept_from(h, mk, fp, p, a, e),
    decreases b - a,
{
    lemma_from_obj(c, h, j);
    let next = a + size(h, j);
    if next > b {
        assert(mcov(h, mk, p, b)) by {
            assert(foff(h, j) <= b < foff(h, j) + size(h, j));
        }
        assert(false);
    }
    if next < b {
        assert(mcov(h, mk, p, next));
        let j2 = choose|j2: int| #[trigger] pobj(h, mk, p, j2) && foff(h, j2) <= next < foff(h, j2) + size(h, j2);
        assert(j2 != j);
        assert(fdisjoint(h, j, j2));
        assert(foff(h, j2) == next);
        lemma_live_run_tiled_from_obj(c, h, mk, fp, p, next, b, e, j2);
    }
    assert(rswept_from(h, mk, fp, p, next, e));
}

/// Appending a gap `[a, b)` followed by a live run `[b, e)` preserves region-tiling.
proof fn lemma_gap_to_rswept(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>,
                             p: int, a: int, b: int, e: int)
    requires
        ctx_ok(c), heap_ok(c, h), 0 <= p < c.nf, 0 <= a <= b <= e,
        gap_tiled(fp, p, a, b),
        forall|q: int| a <= q < b ==> !#[trigger] mcov(h, mk, p, q),
        rswept_from(h, mk, fp, p, b, e),
    ensures
        rswept_from(h, mk, fp, p, a, e),
{
    if a == b {
        return;
    }
    assert forall|j: int| #[trigger] pobj(h, mk, p, j) implies !(a <= foff(h, j) < b) by {
        if a <= foff(h, j) < b {
            lemma_from_obj(c, h, j);
            assert(mcov(h, mk, p, foff(h, j)));
        }
    }
    if b - a < FREE_REGION_MIN_WORDS as int {
        if b - a == 1 {
            assert(filler(fp, p, a));
        } else {
            assert(b - a == 2);
            assert(filler(fp, p, a));
            assert(filler(fp, p, a + 1));
            assert(rswept_from(h, mk, fp, p, a + 1, e));
        }
    } else {
        lemma_free_region_tag();
        assert(free_region(fp, p, a, b - a));
        assert(!filler(fp, p, a));
    }
}

/// Concatenation lemma for `rswept_from`: if `[o, mid)` is tiled in `fp`
/// (ending at `mid`) and `[mid, e)` is tiled in `fp`, then `[o, e)` is tiled.
proof fn lemma_rswept_concat(h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>,
                             p: int, o: int, mid: int, e: int)
    requires
        0 <= o <= mid <= e,
        rswept_from(h, mk, fp, p, o, mid),
        rswept_from(h, mk, fp, p, mid, e),
    ensures
        rswept_from(h, mk, fp, p, o, e),
    decreases mid - o,
{
    if o == mid {
        return;
    }
    if exists|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) == o {
        let j = choose|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) == o
            && 1 <= size(h, j) && o + size(h, j) <= mid
            && rswept_from(h, mk, fp, p, o + size(h, j), mid);
        lemma_rswept_concat(h, mk, fp, p, o + size(h, j), mid, e);
    } else if filler(fp, p, o) {
        lemma_rswept_concat(h, mk, fp, p, o + 1, mid, e);
    } else {
        let len = choose|len: int| #[trigger] free_region(fp, p, o, len)
            && o + len <= mid
            && (forall|q: int| o <= q < o + len ==> !#[trigger] mcov(h, mk, p, q))
            && rswept_from(h, mk, fp, p, o + len, mid);
        lemma_rswept_concat(h, mk, fp, p, o + len, mid, e);
    }
}

/// Frame lemma: modifying words at or above `mid` preserves `rswept_from(.., o, mid)`.
proof fn lemma_rswept_prefix_frame(h: H, mk: Mk, fp1: Map<(int, int), PointsTo<usize>>,
                                   fp2: Map<(int, int), PointsTo<usize>>,
                                   p: int, o: int, mid: int)
    requires
        0 <= o <= mid,
        rswept_from(h, mk, fp1, p, o, mid),
        forall|q: int| 0 <= q < mid ==> #[trigger] fp2[(p, q)] == fp1[(p, q)] && fp2.contains_key((p, q)) == fp1.contains_key((p, q)),
    ensures
        rswept_from(h, mk, fp2, p, o, mid),
    decreases mid - o,
{
    if o == mid {
        return;
    }
    if exists|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) == o {
        let j = choose|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) == o
            && 1 <= size(h, j) && o + size(h, j) <= mid
            && rswept_from(h, mk, fp1, p, o + size(h, j), mid);
        lemma_rswept_prefix_frame(h, mk, fp1, fp2, p, o + size(h, j), mid);
    } else if filler(fp1, p, o) {
        assert(fp2[(p, o)] == fp1[(p, o)]);
        lemma_rswept_prefix_frame(h, mk, fp1, fp2, p, o + 1, mid);
    } else {
        let len = choose|len: int| #[trigger] free_region(fp1, p, o, len)
            && o + len <= mid
            && (forall|q: int| o <= q < o + len ==> !#[trigger] mcov(h, mk, p, q))
            && rswept_from(h, mk, fp1, p, o + len, mid);
        assert(fp2[(p, o)] == fp1[(p, o)] && fp2[(p, o + 1)] == fp1[(p, o + 1)] && fp2[(p, o + 2)] == fp1[(p, o + 2)]);
        assert(free_region(fp2, p, o, len));
        lemma_free_region_tag();
        lemma_rswept_prefix_frame(h, mk, fp1, fp2, p, o + len, mid);
    }
}

/// Every recorded `FreeRun` on page `p` is a valid reusable `FreeListRegion`
/// strictly below `e`, disjoint from all marked objects and from earlier runs.
pub open spec fn free_run_valid(h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>,
                                r: FreeRun, p: int, e: int) -> bool {
    &&& r.page as int == p
    &&& r.len >= MIN_REUSE_WORDS
    &&& (r.off as int) + (r.len as int) <= e
    &&& free_region(fp, p, r.off as int, r.len as int)
    &&& forall|q: int| r.off as int <= q < (r.off as int) + (r.len as int) ==> !#[trigger] mcov(h, mk, p, q)
}

/// Run `a` lies before run `b`: on an earlier page, or on the same page
/// ending at or before `b`'s start. Runs in this order are disjoint.
pub open spec fn run_before(a: FreeRun, b: FreeRun) -> bool {
    a.page < b.page || (a.page == b.page && (a.off as int) + (a.len as int) <= b.off as int)
}

/// THE RUNS A SWEEP RECORDED: each is a dead gap of at least
/// `MIN_REUSE_WORDS` words of one page below that page's new top
/// (`tus[page]`), holding a `FreeListRegion` header of its length, with no
/// word of a marked object in it (`free_run_valid`); and they are in
/// (page, offset) order, hence pairwise disjoint.
pub open spec fn runs_swept(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>, tus: Seq<int>, runs: Seq<FreeRun>) -> bool {
    &&& forall|i: int| 0 <= i < runs.len() ==> (#[trigger] runs[i]).page < c.nf
            && free_run_valid(h, mk, fp, runs[i], runs[i].page as int, tus[runs[i].page as int])
    &&& forall|i: int, k: int| 0 <= i < k < runs.len() ==> run_before(#[trigger] runs[i], #[trigger] runs[k])
}

/// A FREE RUN OF THE OLD PAGES (`gscan::OCtx` vocabulary, as `rtiled`): run
/// `r` lies in old page `r.page`, below that page's used words
/// (`oend`), has at least `MIN_REUSE_WORDS` words, and no old object of
/// `ol` (with the sizes of `h`) has a word in it. Writing into such a run
/// overwrites no old object.
pub open spec fn run_free(oc: OCtx, h: H, ol: Map<int, (int, int)>, r: FreeRun) -> bool {
    &&& (r.page as int) < oc.no
    &&& r.len >= MIN_REUSE_WORDS
    &&& (r.off as int) + (r.len as int) <= oend(oc, r.page as int)
    &&& forall|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == r.page as int ==>
            ooff(ol, j) + size(h, j) <= r.off as int || (r.off as int) + (r.len as int) <= ooff(ol, j)
}

/// Two runs share no word (other pages, or one ends before the other starts).
pub open spec fn runs_disjoint(a: FreeRun, b: FreeRun) -> bool {
    a.page != b.page || (a.off as int) + (a.len as int) <= b.off as int
        || (b.off as int) + (b.len as int) <= a.off as int
}

/// THE FREE RUNS OF THE OLD PAGES: every run free (`run_free`), and the
/// runs pairwise disjoint (in no particular order: a minor collection's
/// `old_alloc` moves the last run into an exhausted one's slot; a sweep's
/// runs are in (page, offset) order, `run_before`, which implies it). What a
/// minor collection that promotes into the runs needs of them (review
/// defect D4; `entry::scav_runs_dead`).
pub open spec fn runs_free(oc: OCtx, h: H, ol: Map<int, (int, int)>, runs: Seq<FreeRun>) -> bool {
    &&& forall|i: int| 0 <= i < runs.len() ==> #[trigger] run_free(oc, h, ol, runs[i])
    &&& forall|i: int, k: int| 0 <= i < runs.len() && 0 <= k < runs.len() && i != k ==>
            runs_disjoint(#[trigger] runs[i], #[trigger] runs[k])
}

/// Every run is one `FreeListRegion` of its length in the old pages' words
/// `op` (a tile of `rtiled`).
pub open spec fn runs_regions(op: Map<(int, int), PointsTo<usize>>, runs: Seq<FreeRun>) -> bool {
    forall|i: int| 0 <= i < runs.len() ==> #[trigger] free_region(op, runs[i].page as int, runs[i].off as int, runs[i].len as int)
}

/// HEADER-FREE SPAN-BITMAP SWEEP OF ONE PAGE:
/// Walks ONLY the full-word span bitmap `sb` using `next_marked_tz` and
/// `next_clear_tz` (zero `obj_layout` calls, zero heap-header reads!).
/// Writes 3-word `FreeListRegion`s for dead gaps `>= 3` words, 1–2 word fillers
/// for smaller gaps, records reusable runs `>= MIN_REUSE_WORDS` into `runs`,
/// and writes the `0` sentinel at `new_top`. Returns `(new_top, live_words)`.
pub fn sweep_page_span(c: &Ctx, sm: &MCtx, pi: usize, sms: usize,
                       runs: &mut [FreeRun], run_cnt: &mut usize,
                       Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
                       Tracked(ro): Tracked<&Ro>,
                       Tracked(sb): Tracked<&Map<(int, int), PointsTo<u32>>>,
                       Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>) -> (r: (usize, usize))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h),
        mctx_ok(*c, *sm), span_bits_ok(*c, *sm, h, mk, *sb),
        fshape(*c, *old(fp)), pi < c.nf, sms == sm.mss@[pi as int],
        *old(run_cnt) <= old(runs).len(),
    ensures
        pframe(*c, h, mk, *old(fp), *final(fp), pi as int),
        rswept(*c, h, mk, *final(fp), pi as int, r.0 as int),
        r.1 <= r.0,
        *old(run_cnt) <= *final(run_cnt) <= final(runs).len(),
        final(runs).len() == old(runs).len(),
        forall|i: int| 0 <= i < *old(run_cnt) ==> #[trigger] final(runs)[i] == old(runs)[i],
        forall|i: int| *old(run_cnt) <= i < *final(run_cnt) ==>
            #[trigger] free_run_valid(h, mk, *final(fp), final(runs)[i], pi as int, r.0 as int),
        forall|i: int, j: int| *old(run_cnt) <= i < j < *final(run_cnt) ==>
            (#[trigger] final(runs)[i]).off + final(runs)[i].len <= (#[trigger] final(runs)[j]).off,
{
    let ghost fp0 = *fp;
    let ghost p = pi as int;
    let ghost rc0 = *run_cnt as int;
    let ghost runs0 = runs@;
    proof { lemma_fs_room(*c, p); lemma_w(); }
    let s = ftab_at(c, pi, Tracked(&ro.ftp));
    let page = c.base.with_addr(s);
    proof { assert(page == fptr(*c, p)); }

    let mut e: usize = 0;
    let mut lv: usize = 0;
    loop
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h),
            mctx_ok(*c, *sm), span_bits_ok(*c, *sm, h, mk, *sb),
            pi < c.nf, p == pi as int, sms == sm.mss@[p],
            s == fs(*c, p), page == fptr(*c, p), fs(*c, p) + pbytes(*c) < usize::MAX,
            e <= c.pw - 1, lv <= e,
            e == 0 || !mcov(h, mk, p, e as int),
            pframe(*c, h, mk, fp0, *fp, p),
            rswept_from(h, mk, *fp, p, 0, e as int),
            rc0 <= *run_cnt <= runs.len(), runs.len() == runs0.len(),
            forall|i: int| 0 <= i < rc0 ==> #[trigger] runs[i] == runs0[i],
            forall|i: int| rc0 <= i < *run_cnt ==>
                #[trigger] free_run_valid(h, mk, *fp, runs[i], p, e as int),
            forall|i: int, j: int| rc0 <= i < j < *run_cnt ==>
                (#[trigger] runs[i]).off + runs[i].len <= (#[trigger] runs[j]).off,
        ensures
            forall|q: int| e <= q < c.pw ==> !#[trigger] mbit(*sb, p, q),
        decreases c.pw - e,
    {
        let k = next_marked_tz(c, sm, pi, sms, e, Tracked(sb));
        if k >= c.pw {
            break;
        }
        // Marked object cannot reach sentinel word `c.pw - 1`.
        proof {
            assert(mbit(*sb, p, k as int));
            assert(mcov(h, mk, p, k as int));
            let j0 = choose|j0: int| #[trigger] pobj(h, mk, p, j0) && foff(h, j0) <= k < foff(h, j0) + size(h, j0);
            lemma_from_obj(*c, h, j0);
            assert(k < c.pw - 1);
            assert forall|q: int| e <= q < k implies !#[trigger] mcov(h, mk, p, q) by {
                assert(!mbit(*sb, p, q));
            }
        }
        let ghost fp1 = *fp;
        let ghost runs_prev = runs@;
        let ghost rc_prev = *run_cnt as int;
        write_free_run(c, page, pi, e, k, Tracked(fp));
        if k - e >= MIN_REUSE_WORDS && *run_cnt < runs.len() {
            let idx = *run_cnt;
            runs[idx] = FreeRun { page: pi, off: e, len: k - e };
            *run_cnt = idx + 1;
            proof {
                assert forall|i: int, j: int| rc0 <= i < j < *run_cnt implies
                    (#[trigger] runs[i]).off + runs[i].len <= (#[trigger] runs[j]).off by {
                    if j == idx as int {
                        assert(runs[i] == runs_prev[i]);
                        assert(free_run_valid(h, mk, fp1, runs_prev[i], p, e as int));
                    } else {
                        assert(runs[i] == runs_prev[i] && runs[j] == runs_prev[j]);
                    }
                }
            }
        }
        let e2 = next_clear_tz(c, sm, pi, sms, k, Tracked(sb));
        proof {
            // Every marked object ends at or below `c.pw - 1`, so bit `c.pw - 1` is clear!
            assert(!mcov(h, mk, p, c.pw as int - 1)) by {
                if mcov(h, mk, p, c.pw as int - 1) {
                    let jj = choose|jj: int| #[trigger] pobj(h, mk, p, jj) && foff(h, jj) <= c.pw - 1 < foff(h, jj) + size(h, jj);
                    lemma_from_obj(*c, h, jj);
                }
            }
            assert(!mbit(*sb, p, c.pw as int - 1));
            assert(e2 <= c.pw - 1) by {
                if e2 > c.pw - 1 {
                    assert(mbit(*sb, p, c.pw as int - 1));
                }
            }
            assert(k < e2) by {
                if e2 == k { assert(!mbit(*sb, p, k as int)); }
            }
            assert(!mcov(h, mk, p, e2 as int)) by {
                assert(!mbit(*sb, p, e2 as int));
            }
            assert forall|q: int| k <= q < e2 implies #[trigger] mcov(h, mk, p, q) by {
                assert(mbit(*sb, p, q));
            }
            // Frame: pframe and prefix rswept_from(0, e) preserved.
            assert forall|key: (int, int)| key.0 != p implies #[trigger] fp[key] == fp0[key] by {
                assert(fp[key] == fp1[key]);
            }
            assert forall|q: int| #[trigger] mcov(h, mk, p, q) implies fp[(p, q)] == fp0[(p, q)] by {
                assert(!(e <= q < k));
                assert(fp[(p, q)] == fp1[(p, q)]);
            }
            assert forall|q: int| 0 <= q < e implies
                #[trigger] fp[(p, q)] == fp1[(p, q)] && fp.contains_key((p, q)) == fp1.contains_key((p, q)) by {
                assert(wperm_ok(*fp, (p, q), fptr(*c, p), q));
                assert(wperm_ok(fp1, (p, q), fptr(*c, p), q));
                assert(!(e <= q < k));
            }
            lemma_rswept_prefix_frame(h, mk, fp1, *fp, p, 0, e as int);
            assert(rswept_from(h, mk, *fp, p, e2 as int, e2 as int));
            lemma_live_run_tiled(*c, h, mk, *fp, p, k as int, e2 as int, e2 as int);
            lemma_gap_to_rswept(*c, h, mk, *fp, p, e as int, k as int, e2 as int);
            lemma_rswept_concat(h, mk, *fp, p, 0, e as int, e2 as int);
            // Existing and newly pushed free runs are valid below `e2`.
            assert forall|i: int| rc0 <= i < *run_cnt implies #[trigger] free_run_valid(h, mk, *fp, runs[i], p, e2 as int) by {
                if i < rc_prev {
                    assert(runs[i] == runs_prev[i]);
                    assert(free_run_valid(h, mk, fp1, runs_prev[i], p, e as int));
                    let roff = runs[i].off as int;
                    assert(0 <= roff && roff + 2 < e);
                    assert(fp[(p, roff)] == fp1[(p, roff)]);
                    assert(fp[(p, roff + 1)] == fp1[(p, roff + 1)]);
                    assert(fp[(p, roff + 2)] == fp1[(p, roff + 2)]);
                } else {
                    assert(runs[i].page == pi && runs[i].off == e && runs[i].len == k - e);
                    assert(k - e >= MIN_REUSE_WORDS);
                    assert(free_region(*fp, p, e as int, (k - e) as int));
                }
            }
        }
        lv = lv + (e2 - k);
        e = e2;
    }

    // No marked object has any word at or above `e`.
    proof {
        assert forall|j: int| #[trigger] pobj(h, mk, p, j) implies foff(h, j) + size(h, j) <= e by {
            lemma_from_obj(*c, h, j);
            if foff(h, j) + size(h, j) > e {
                let q = foff(h, j) + size(h, j) - 1;
                assert(e <= q < c.pw);
                assert(mcov(h, mk, p, q));
                assert(mbit(*sb, p, q));
            }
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
        assert forall|q: int| 0 <= q < e implies
            #[trigger] fp[(p, q)] == fp2[(p, q)] && fp.contains_key((p, q)) == fp2.contains_key((p, q)) by {
            assert(wperm_ok(*fp, (p, q), fptr(*c, p), q));
            assert(wperm_ok(fp2, (p, q), fptr(*c, p), q));
        }
        lemma_rswept_prefix_frame(h, mk, fp2, *fp, p, 0, e as int);
        assert forall|i: int| rc0 <= i < *run_cnt implies #[trigger] free_run_valid(h, mk, *fp, runs[i], p, e as int) by {
            assert(free_run_valid(h, mk, fp2, runs[i], p, e as int));
            let roff = runs[i].off as int;
            assert(0 <= roff && roff + 2 < e);
            assert(fp[(p, roff)] == fp2[(p, roff)]);
            assert(fp[(p, roff + 1)] == fp2[(p, roff + 1)]);
            assert(fp[(p, roff + 2)] == fp2[(p, roff + 2)]);
        }
    }
    (e, lv)
}

/// Bridge lemma: any page satisfying `rswept` immediately satisfies `rtiled_from`
/// for the next object-granular minor collection!
proof fn lemma_rswept_from_to_rtiled(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>,
                                     oc: OCtx, h2: H, ol: Map<int, (int, int)>,
                                     op: Map<(int, int), PointsTo<usize>>, p: int, o: int)
    requires
        ctx_ok(c), heap_ok(c, h), 0 <= p < c.nf, oc.no == c.nf,
        0 <= o <= oend(oc, p),
        rswept_from(h, mk, fp, p, o, oend(oc, p)),
        forall|q: int| 0 <= q < oend(oc, p) ==> #[trigger] fp.contains_key((p, q)),
        forall|j: int| #[trigger] ol.contains_key(j) <==> marked(mk, j) && from(h, j),
        forall|j: int| #[trigger] ol.contains_key(j) ==> ol[j] == h.loc[j] && size(h2, j) == size(h, j),
        forall|q: int| 0 <= q < oend(oc, p) ==> op.contains_key((p, q)) == #[trigger] fp.contains_key((p, q)) && (fp.contains_key((p, q)) ==> op[(p, q)] == fp[(p, q)]),
    ensures
        rtiled_from(oc, h2, ol, op, p, o),
    decreases oend(oc, p) - o,
{
    let e = oend(oc, p);
    if o == e {
        return;
    }
    if exists|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) == o {
        let j = choose|j: int| #[trigger] pobj(h, mk, p, j) && foff(h, j) == o
            && 1 <= size(h, j) && o + size(h, j) <= e
            && rswept_from(h, mk, fp, p, o + size(h, j), e);
        assert(marked(mk, j) && from(h, j));
        assert(ol.contains_key(j));
        assert(ol[j] == h.loc[j]);
        assert(opg(ol, j) == p && ooff(ol, j) == o);
        assert(oobj_at(ol, p, o));
        lemma_rswept_from_to_rtiled(c, h, mk, fp, oc, h2, ol, op, p, o + size(h, j));
    } else if filler(fp, p, o) {
        assert(!oobj_at(ol, p, o)) by {
            if oobj_at(ol, p, o) {
                let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o;
                assert(pobj(h, mk, p, j) && foff(h, j) == o);
            }
        }
        assert(fp.contains_key((p, o)));
        assert(op[(p, o)] == fp[(p, o)]);
        assert(ofiller(op, p, o));
        lemma_rswept_from_to_rtiled(c, h, mk, fp, oc, h2, ol, op, p, o + 1);
    } else {
        let len = choose|len: int| #[trigger] free_region(fp, p, o, len)
            && o + len <= e
            && (forall|q: int| o <= q < o + len ==> !#[trigger] mcov(h, mk, p, q))
            && rswept_from(h, mk, fp, p, o + len, e);
        assert(!oobj_at(ol, p, o)) by {
            if oobj_at(ol, p, o) {
                let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o;
                assert(pobj(h, mk, p, j) && foff(h, j) == o);
            }
        }
        assert(fp.contains_key((p, o)) && fp.contains_key((p, o + 1)) && fp.contains_key((p, o + 2)));
        assert(op[(p, o)] == fp[(p, o)] && op[(p, o + 1)] == fp[(p, o + 1)] && op[(p, o + 2)] == fp[(p, o + 2)]);
        assert(free_region(op, p, o, len));
        lemma_free_region_tag();
        assert(!ofiller(op, p, o));
        assert(ono_obj_in(ol, p, o, o + len)) by {
            assert forall|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p implies !(o <= ooff(ol, j) < o + len) by {
                if o <= ooff(ol, j) < o + len {
                    assert(marked(mk, j) && from(h, j) && ol[j] == h.loc[j]);
                    assert(pobj(h, mk, p, j));
                    lemma_from_obj(c, h, j);
                    assert(foff(h, j) == ooff(ol, j));
                    assert(mcov(h, mk, p, ooff(ol, j)));
                }
            }
        }
        lemma_rswept_from_to_rtiled(c, h, mk, fp, oc, h2, ol, op, p, o + len);
    }
}

pub proof fn lemma_rswept_rtiled(c: Ctx, h: H, mk: Mk, fp: Map<(int, int), PointsTo<usize>>,
                                 oc: OCtx, h2: H, ol: Map<int, (int, int)>,
                                 op: Map<(int, int), PointsTo<usize>>)
    requires
        ctx_ok(c), heap_ok(c, h), oc.no == c.nf,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] rswept(c, h, mk, fp, p, oend(oc, p)),
        forall|p: int, q: int| 0 <= p < c.nf && 0 <= q < oend(oc, p) ==> #[trigger] fp.contains_key((p, q)),
        forall|j: int| #[trigger] ol.contains_key(j) <==> marked(mk, j) && from(h, j),
        forall|j: int| #[trigger] ol.contains_key(j) ==> ol[j] == h.loc[j] && size(h2, j) == size(h, j),
        forall|p: int, q: int| 0 <= p < c.nf && 0 <= q < oend(oc, p) ==>
            op.contains_key((p, q)) == #[trigger] fp.contains_key((p, q)) && (fp.contains_key((p, q)) ==> op[(p, q)] == fp[(p, q)]),
    ensures
        rtiled(c, oc, h2, ol, op),
{
    assert forall|p: int| 0 <= p < oc.no implies #[trigger] rtiled_from(oc, h2, ol, op, p, 0) by {
        assert(rswept(c, h, mk, fp, p, oend(oc, p)));
        lemma_rswept_from_to_rtiled(c, h, mk, fp, oc, h2, ol, op, p, 0);
    }
}

// ---------------------------------------------------------------------------
// Mark-bitmap O(1) FreeListRegion sweep (`sweep_page_fl`, `sweep_pages_fl`,
// `collect_sw_fl`): reuses `itrace::trace_ip`'s start-word mark bitmap `mb`
// (zero extra bitmap RAM!), writes O(1) 3-word `FreeListRegion` headers for
// dead gaps >= 3 words, and populates reusable `FreeRun`s (>= 8 words) for
// object-granular minor scavenging!

proof fn lemma_fl_bit_obj(c: Ctx, m: MCtx, h: H, mk: Mk, pi: int, k: int) -> (j: int)
    requires ctx_ok(c), heap_ok(c, h), bits_ok(c, m, h, mk), 0 <= pi < c.nf, 0 <= k < c.pw, mbit(mk.mb, pi, k),
    ensures pobj(h, mk, pi, j), foff(h, j) == k, 1 <= size(h, j), k + size(h, j) <= c.pw - 1,
{
    let j = choose|j: int| #[trigger] from(h, j) && h.loc[j] == (pi, k);
    assert(from(h, j) && h.loc[j] == (pi, k));
    assert(mbit(mk.mb, fpg(h, j), foff(h, j)));
    lemma_from_obj(c, h, j);
    j
}

/// Sweeps one page using `mb` (start-word mark bits from `trace_ip`), writing
/// O(1) 3-word `FreeListRegion` headers for dead gaps >= 3 words and recording
/// reusable gaps >= `MIN_REUSE_WORDS` into `runs[..*run_cnt]`.
pub fn sweep_page_fl(
    c: &Ctx, m: &MCtx, pi: usize,
    runs: &mut [FreeRun], run_cnt: &mut usize,
    Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
    Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
    Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
) -> (r: (usize, usize))
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
        fshape(*c, *old(fp)), pwords(h, mk, *old(fp), pi as int), pi < c.nf,
        *old(run_cnt) <= old(runs).len(),
    ensures
        pframe(*c, h, mk, *old(fp), *final(fp), pi as int),
        rswept(*c, h, mk, *final(fp), pi as int, r.0 as int),
        r.1 <= r.0, r.1 == lsum(h, mk, pi as int, 0, c.pw as int),
        *old(run_cnt) <= *final(run_cnt) <= final(runs).len(),
        final(runs).len() == old(runs).len(),
        forall|i: int| 0 <= i < *old(run_cnt) ==> #[trigger] final(runs)[i] == old(runs)[i],
        forall|i: int| *old(run_cnt) <= i < *final(run_cnt) ==>
            #[trigger] free_run_valid(h, mk, *final(fp), final(runs)[i], pi as int, r.0 as int),
        forall|i: int, j: int| *old(run_cnt) <= i < j < *final(run_cnt) ==>
            (#[trigger] final(runs)[i]).off + final(runs)[i].len <= (#[trigger] final(runs)[j]).off,
{
    let ghost fp0 = *fp;
    let ghost p = pi as int;
    let ghost rc0 = *run_cnt as int;
    let ghost runs0 = runs@;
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
            rswept_from(h, mk, *fp, p, 0, e as int),
            rc0 <= *run_cnt <= runs.len(), runs.len() == runs0.len(),
            forall|i: int| 0 <= i < rc0 ==> #[trigger] runs[i] == runs0[i],
            forall|i: int| rc0 <= i < *run_cnt ==> #[trigger] free_run_valid(h, mk, *fp, runs[i], p, e as int),
            forall|i: int, j: int| rc0 <= i < j < *run_cnt ==>
                (#[trigger] runs[i]).off + runs[i].len <= (#[trigger] runs[j]).off,
        ensures
            forall|q: int| e <= q < c.pw ==> !#[trigger] mbit(mk.mb, p, q),
        decreases c.pw - e,
    {
        let k = next_marked(c, m, pi, ms, e, Tracked(mb));
        if k >= c.pw {
            break;
        }
        let ghost j = lemma_fl_bit_obj(*c, *m, h, mk, p, k as int);
        let ghost fp1 = *fp;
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
        write_free_run(c, page, pi, e, k, Tracked(fp));
        let ghost runs_prev = runs@;
        let ghost rc_prev = *run_cnt as int;
        if k - e >= MIN_REUSE_WORDS && *run_cnt < runs.len() {
            let idx = *run_cnt;
            runs[idx] = FreeRun { page: pi, off: e, len: k - e };
            *run_cnt = idx + 1;
        }
        let ghost o = obj(h, j);
        proof {
            // The runs stay in order: a new run starts at `e`, where every
            // earlier one of this page has ended.
            assert forall|i: int, j2: int| rc0 <= i < j2 < *run_cnt implies
                (#[trigger] runs[i]).off + runs[i].len <= (#[trigger] runs[j2]).off by {
                assert(runs[i] == runs_prev[i]);
                if j2 < rc_prev {
                    assert(runs[j2] == runs_prev[j2]);
                } else {
                    assert(free_run_valid(h, mk, fp1, runs_prev[i], p, e as int));
                }
            }
            lemma_from_obj(*c, h, j);
            assert forall|key: (int, int)| key.0 != p implies #[trigger] fp[key] == fp0[key] by {
                assert(fp[key] == fp1[key]);
            }
            assert forall|q: int| #[trigger] mcov(h, mk, p, q) implies fp[(p, q)] == fp0[(p, q)] by {
                assert(!(e <= q < k));
                assert(fp[(p, q)] == fp1[(p, q)]);
            }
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
        let e2 = k + sz;
        proof {
            lemma_lsum_step(*c, *m, h, mk, p, e0, k as int, j);
            assert(sz == size(h, j));
            assert forall|j2: int| #[trigger] pobj(h, mk, p, j2) && foff(h, j2) < e2 implies foff(h, j2) + size(h, j2) <= e2 by {
                if j2 != j && foff(h, j2) >= e0 {
                    assert(fdisjoint(h, j, j2));
                    if foff(h, j2) < k { assert(mbit(mk.mb, fpg(h, j2), foff(h, j2))); }
                }
            }
            assert forall|q: int| 0 <= q < e0 implies
                #[trigger] fp[(p, q)] == fp1[(p, q)] && fp.contains_key((p, q)) == fp1.contains_key((p, q)) by {
                assert(wperm_ok(*fp, (p, q), fptr(*c, p), q));
                assert(wperm_ok(fp1, (p, q), fptr(*c, p), q));
            }
            lemma_rswept_prefix_frame(h, mk, fp1, *fp, p, 0, e0);
            assert(rswept_from(h, mk, *fp, p, e2 as int, e2 as int));
            assert(rswept_from(h, mk, *fp, p, k as int, e2 as int));
            lemma_gap_to_rswept(*c, h, mk, *fp, p, e0, k as int, e2 as int);
            lemma_rswept_concat(h, mk, *fp, p, 0, e0, e2 as int);
            assert forall|i: int| rc0 <= i < *run_cnt implies #[trigger] free_run_valid(h, mk, *fp, runs[i], p, e2 as int) by {
                if i < rc_prev {
                    assert(runs[i] == runs_prev[i]);
                    assert(free_run_valid(h, mk, fp1, runs_prev[i], p, e0));
                    let roff = runs[i].off as int;
                    assert(0 <= roff && roff + 2 < e0);
                    assert(fp[(p, roff)] == fp1[(p, roff)]);
                    assert(fp[(p, roff + 1)] == fp1[(p, roff + 1)]);
                    assert(fp[(p, roff + 2)] == fp1[(p, roff + 2)]);
                } else {
                    assert(runs[i].page == pi && runs[i].off == e && runs[i].len == k - e);
                    assert(free_region(*fp, p, e0, (k - e) as int));
                }
            }
        }
        e = e2;
        lv = lv + sz;
    }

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
        assert forall|q: int| 0 <= q < e implies
            #[trigger] fp[(p, q)] == fp2[(p, q)] && fp.contains_key((p, q)) == fp2.contains_key((p, q)) by {
            assert(wperm_ok(*fp, (p, q), fptr(*c, p), q));
            assert(wperm_ok(fp2, (p, q), fptr(*c, p), q));
        }
        lemma_rswept_prefix_frame(h, mk, fp2, *fp, p, 0, e as int);
        assert forall|i: int| rc0 <= i < *run_cnt implies #[trigger] free_run_valid(h, mk, *fp, runs[i], p, e as int) by {
            assert(free_run_valid(h, mk, fp2, runs[i], p, e as int));
            let roff = runs[i].off as int;
            assert(0 <= roff && roff + 2 < e);
            assert(fp[(p, roff)] == fp2[(p, roff)]);
            assert(fp[(p, roff + 1)] == fp2[(p, roff + 1)]);
            assert(fp[(p, roff + 2)] == fp2[(p, roff + 2)]);
        }
    }
    (e, lv)
}

/// All pages swept with O(1) `FreeListRegion` gaps and new tops in `tused`.
pub open spec fn rswept_all(c: Ctx, h: H, mk: Mk, fp0: Map<(int, int), PointsTo<usize>>, fp: Map<(int, int), PointsTo<usize>>,
                            tused: *mut usize, tup: Map<int, PointsTo<usize>>) -> bool {
    &&& fshape(c, fp)
    &&& forall|p: int, q: int| 0 <= p < c.nf && #[trigger] mcov(h, mk, p, q) ==> fp[(p, q)] == fp0[(p, q)]
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(tup, p, tused, p) && tup[p].is_init()
            && rswept(c, h, mk, fp, p, tup[p].value() as int)
}

/// Sweeps every page `0..c.nf` using `sweep_page_fl`, writing new tops to
/// `tused[0..c.nf)`, populating reusable `FreeRun`s, and returning total live words.
pub fn sweep_pages_fl(
    c: &Ctx, m: &MCtx, tused: *mut usize,
    runs: &mut [FreeRun], run_cnt: &mut usize,
    Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
    Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
    Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>,
) -> (lw: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
        from_ok(*c, h, *old(fp)),
        c.nf >= 1, tused@.addr + c.nf * W <= usize::MAX,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*old(tup), p, tused, p),
        *old(run_cnt) <= old(runs).len(),
    ensures
        rswept_all(*c, h, mk, *old(fp), *final(fp), tused, *final(tup)),
        lw == tlive(h, mk, c.pw as int, c.nf as int),
        lw <= stops(*final(tup), c.nf as int),
        stops(*final(tup), c.nf as int) <= c.nf * (c.pw - 1),
        *old(run_cnt) <= *final(run_cnt) <= final(runs).len(),
        final(runs).len() == old(runs).len(),
        forall|i: int| *old(run_cnt) <= i < *final(run_cnt) ==>
            (#[trigger] final(runs)[i]).page < c.nf
            && free_run_valid(h, mk, *final(fp), final(runs)[i], final(runs)[i].page as int, final(tup)[final(runs)[i].page as int].value() as int),
        forall|i: int, k: int| *old(run_cnt) <= i < k < *final(run_cnt) ==> run_before(#[trigger] final(runs)[i], #[trigger] final(runs)[k]),
{
    let ghost fp0 = *fp;
    let ghost rc0 = *run_cnt as int;
    proof { lemma_w(); lemma_pages_words(*c, c.nf - 1); }
    let mut pi: usize = 0;
    let mut lw: usize = 0;
    while pi < c.nf
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
            from_ok(*c, h, fp0), fshape(*c, *fp),
            c.nf >= 1, pi <= c.nf, tused@.addr + c.nf * W <= usize::MAX,
            c.nf * c.pw < usize::MAX,
            forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*tup, p, tused, p),
            forall|p: int| 0 <= p < pi ==> (#[trigger] tup[p]).is_init() && rswept(*c, h, mk, *fp, p, tup[p].value() as int),
            forall|p: int, q: int| 0 <= p < c.nf && #[trigger] mcov(h, mk, p, q) ==> fp[(p, q)] == fp0[(p, q)],
            forall|key: (int, int)| pi <= key.0 < c.nf ==> #[trigger] fp[key] == fp0[key],
            lw == tlive(h, mk, c.pw as int, pi as int),
            lw <= stops(*tup, pi as int), stops(*tup, pi as int) <= pi * (c.pw - 1),
            0 <= rc0 <= *run_cnt <= runs.len(), runs.len() == old(runs).len(),
            forall|i: int| rc0 <= i < *run_cnt ==>
                (#[trigger] runs[i]).page < pi
                && free_run_valid(h, mk, *fp, runs[i], runs[i].page as int, tup[runs[i].page as int].value() as int),
            forall|i: int, k: int| rc0 <= i < k < *run_cnt ==> run_before(#[trigger] runs[i], #[trigger] runs[k]),
        decreases c.nf - pi,
    {
        let ghost fp1 = *fp;
        let ghost rc_prev = *run_cnt as int;
        let ghost runs_prev = runs@;
        proof {
            assert forall|j: int, k: int| #[trigger] pobj(h, mk, pi as int, j) && 0 <= k < size(h, j) implies
                (#[trigger] fp[fkey(h, j, k)]).is_init() && fp[fkey(h, j, k)].value() == wval(obj(h, j), h.addr, k) by {
                assert(fkey(h, j, k).0 == pi as int);
                assert(fp[fkey(h, j, k)] == fp0[fkey(h, j, k)]);
                assert(fp0[fkey(h, j, k)].is_init());
            }
        }
        let (e, plv) = sweep_page_fl(c, m, pi, runs, run_cnt, Ghost(h), Ghost(mk), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(fp));
        let ghost tup1 = *tup;
        proof {
            assert(wperm_ok(*tup, pi as int, tused, pi as int));
            assert(pi * W <= c.nf * W) by (nonlinear_arith) requires pi <= c.nf, W > 0;
        }
        wr(tused, pi, e, Ghost(pi as int), Tracked(tup));
        proof {
            assert(pi * (c.pw - 1) + (c.pw - 1) == (pi + 1) * (c.pw - 1)) by (nonlinear_arith);
            assert((pi + 1) * (c.pw - 1) <= c.nf * c.pw) by (nonlinear_arith) requires pi + 1 <= c.nf, c.pw >= 1;
            lemma_stops_frame(tup1, *tup, pi as int);
            assert forall|p: int| 0 <= p < c.nf implies #[trigger] wperm_ok(*tup, p, tused, p) by {
                assert(wperm_ok(tup1, p, tused, p));
            }
            assert forall|p: int| 0 <= p < pi + 1 implies (#[trigger] tup[p]).is_init() && rswept(*c, h, mk, *fp, p, tup[p].value() as int) by {
                if p < pi {
                    assert(tup[p] == tup1[p]);
                    assert(rswept(*c, h, mk, fp1, p, tup1[p].value() as int));
                    assert forall|q: int| 0 <= q < tup1[p].value() as int implies
                        #[trigger] fp[(p, q)] == fp1[(p, q)] && fp.contains_key((p, q)) == fp1.contains_key((p, q)) by {
                        assert(wperm_ok(*fp, (p, q), fptr(*c, p), q));
                        assert(wperm_ok(fp1, (p, q), fptr(*c, p), q));
                    }
                    lemma_rswept_prefix_frame(h, mk, fp1, *fp, p, 0, tup1[p].value() as int);
                }
            }
            assert forall|p: int, q: int| 0 <= p < c.nf && #[trigger] mcov(h, mk, p, q) implies fp[(p, q)] == fp0[(p, q)] by {
                if p != pi { assert(fp[(p, q)] == fp1[(p, q)]); }
            }
            assert forall|key: (int, int)| pi + 1 <= key.0 < c.nf implies #[trigger] fp[key] == fp0[key] by {
                assert(fp[key] == fp1[key]);
            }
            assert forall|i: int| rc0 <= i < *run_cnt implies
                (#[trigger] runs[i]).page < pi + 1
                && free_run_valid(h, mk, *fp, runs[i], runs[i].page as int, tup[runs[i].page as int].value() as int) by {
                if i < rc_prev {
                    assert(runs[i] == runs_prev[i]);
                    let rp = runs_prev[i].page as int;
                    let roff = runs_prev[i].off as int;
                    assert(rp < pi && free_run_valid(h, mk, fp1, runs_prev[i], rp, tup1[rp].value() as int));
                    assert(tup[rp] == tup1[rp]);
                    assert(wperm_ok(*fp, (rp, roff), fptr(*c, rp), roff));
                    assert(wperm_ok(*fp, (rp, roff + 1), fptr(*c, rp), roff + 1));
                    assert(wperm_ok(*fp, (rp, roff + 2), fptr(*c, rp), roff + 2));
                    assert(fp[(rp, roff)] == fp1[(rp, roff)]);
                    assert(fp[(rp, roff + 1)] == fp1[(rp, roff + 1)]);
                    assert(fp[(rp, roff + 2)] == fp1[(rp, roff + 2)]);
                } else {
                    assert(free_run_valid(h, mk, *fp, runs[i], pi as int, e as int));
                    assert(runs[i].page == pi);
                }
            }
            // The runs stay in (page, offset) order: the earlier pages' runs
            // first, then this page's in offset order.
            assert forall|i: int, k: int| rc0 <= i < k < *run_cnt implies run_before(#[trigger] runs[i], #[trigger] runs[k]) by {
                if k < rc_prev {
                    assert(runs[i] == runs_prev[i] && runs[k] == runs_prev[k]);
                } else if i < rc_prev {
                    assert(runs[i] == runs_prev[i]);
                    assert(runs_prev[i].page < pi);
                    assert(free_run_valid(h, mk, *fp, runs[k], pi as int, e as int));
                } else {
                    assert(free_run_valid(h, mk, *fp, runs[i], pi as int, e as int));
                    assert(free_run_valid(h, mk, *fp, runs[k], pi as int, e as int));
                    assert(runs[i].off + runs[i].len <= runs[k].off);
                }
            }
        }
        lw = lw + plv;
        pi = pi + 1;
    }
    lw
}

/// Full-GC O(1) `FreeListRegion` sweep collection: checks `ftab`, runs the
/// verified `itrace::trace_ip` (weak maps + finalizers), and sweeps every page
/// with `sweep_pages_fl` (populating reusable `FreeRun`s for minor scavenging).
pub fn collect_sw_fl(
    c: &Ctx, m: &MCtx, rptr: *mut usize, rlen: usize,
    nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize,
    runs: &mut [FreeRun], run_cnt: &mut usize,
    Ghost(h): Ghost<H>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(nodes): Ghost<Seq<Node>>,
    Tracked(st): Tracked<&mut St>, Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
    Tracked(mb): Tracked<Map<(int, int), PointsTo<u32>>>, Tracked(nm): Tracked<&mut Map<int, PointsTo<usize>>>,
    Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>,
) -> (r: Option<(usize, Tracked<Mk>)>)
    requires
        ctx_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), others_ok(h, ro.others), c.smin == usize::MAX,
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
        c.nf >= 1, tused@.addr + c.nf * W <= usize::MAX,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*old(tup), p, tused, p),
        *old(run_cnt) <= old(runs).len(),
    ensures
        match r {
            Some((lw, mk)) =>
                crate::sweepst::sw_fl_done(*c, h, crate::sweepst::sw_st(*c, h, mk@, final(st).fp, final(st).rp, *final(tup)), rptr, rv, nodes,
                    *final(nm), ncb as int, nn as int, tused, mk@, lw as int,
                    final(runs)@.subrange(*old(run_cnt) as int, *final(run_cnt) as int))
                && lw <= stops(*final(tup), c.nf as int) && stops(*final(tup), c.nf as int) <= c.nf * (c.pw - 1)
                && lw < c.nf * c.pw && c.nf * c.pw < usize::MAX
                && *old(run_cnt) <= *final(run_cnt) <= final(runs).len()
                && final(runs).len() == old(runs).len(),
            None => *final(st) == *old(st) && *final(nm) == *old(nm) && *final(run_cnt) == *old(run_cnt),
        },
{
    if !check_ftab(c, Tracked(&ro.ftp)) {
        return None;
    }
    let lk = crate::plk::make_lk(c, Tracked(&ro.ftp));
    let (_hsr, _n2r, _hwr, _nwr, hfr, _mainr, Tracked(mk)) = trace_ip(
        c, m, lk, rptr, rlen, nptr, ncb, nn, Ghost(h), Ghost(rv), Ghost(nodes),
        Tracked(st), Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(nm),
    );
    let ghost hf = hfr@;
    let ghost (hs, nodes2, hw, nodesw, main) = (_hsr@, _n2r@, _hwr@, _nwr@, _mainr@);
    let ghost st0 = *st;
    let ghost rc0 = *run_cnt as int;
    let lw = sweep_pages_fl(
        c, m, tused, runs, run_cnt, Ghost(hf), Ghost(mk),
        Tracked(ro), Tracked(mtp), Tracked(&mk.mb), Tracked(&mut st.fp), Tracked(tup),
    );
    proof {
        lemma_pages_words(*c, c.nf - 1);
        assert(c.nf * (c.pw - 1) < c.nf * c.pw) by (nonlinear_arith) requires c.nf >= 1;
        // The statement: the recorded runs are those from `rc0` on.
        let rs = runs@.subrange(rc0, *run_cnt as int);
        assert forall|i: int| 0 <= i < rs.len() implies (#[trigger] rs[i]).page < c.nf
            && free_run_valid(hf, mk, st.fp, rs[i], rs[i].page as int, tup[rs[i].page as int].value() as int) by {
            assert(rs[i] == runs[rc0 + i]);
        }
        assert forall|i: int, k: int| 0 <= i < k < rs.len() implies run_before(#[trigger] rs[i], #[trigger] rs[k]) by {
            assert(rs[i] == runs[rc0 + i] && rs[k] == runs[rc0 + k]);
        }
        assert(st.rp == st0.rp);
        crate::sweepst::lemma_sw_fl_done(*c, *m, h, hs, nodes2, hw, nodesw, hf, main, mk, rv, nodes, *nm, ncb as int, nn as int,
                                         st0, st.fp, *tup, rptr, tused, lw as int, rs);
    }
    Some((lw, Tracked(mk)))
}

} // verus!
