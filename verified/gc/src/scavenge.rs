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

//! Object-granular Cheney minor scavenger (T3.1).
//!
//! Replaces whole-page young promotion (`gmin.rs` -> `icollect::collect_ip`)
//! with object-granular evacuation of surviving young objects directly into:
//! 1. Reusable swept `FreeRun`s (`freelist.rs`, `>= MIN_REUSE_WORDS` words)
//!    inside existing old pages, updating any remainder in place with an O(1)
//!    `FreeListRegion` or 1–2 `filler_word()`s so the page stays tiled (by design; not proved).
//! 2. Open tails of existing old pages (`old_used[p] .. pw - 1`).
//! 3. Pre-reserved spare pages from `OldPageSource`, filled in order (a fresh
//!    one only when the object does not fit the last), never exhausted after
//!    `scav_run::minor_capacity_ok` passed (`cap_ok`, `lemma_cap_take`).
//! Runs and tails are used while the segment queue has a slot (or the copy
//! extends the last segment); the spares are scanned by their own cursor.
//!
//! Dirty old cards are scanned directly in place over the tiled old pages (jumping over
//! `FreeListRegion`s in O(1)) and forwarding young references immediately,
//! eliminating the fixed-size `sbuf`/`rcap` overflow buffer and `MINOR_FULL`
//! aborts. During card scanning of page `p`, free runs on pages `>= p` are
//! held back until page `p` finishes scanning so newly promoted objects never
//! interfere with the linear card walk.
//!
//! Every surviving young object is copied to old space and every young page
//! is left empty (that the old pages stay tiled is not proved; the placeholder
//! `entry::scav_heap_wf` names the shape of the assumption). The finalizer pass is `scav_run::scav_fin_pass`.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::tail::*;
use crate::freelist::*;
use crate::fin::*;
use crate::gscan::*;

verus! {

/// Maximum disjoint promoted segments tracked on the stack during a minor
/// scavenge. Once full, allocations coalesce into the current open tail or
/// fresh old page without growing `seg_cnt`, guaranteeing zero overflow and
/// zero heap allocation.
pub const MAX_SEGS: usize = 128;

/// A contiguous promoted segment `[off, end)` in old page `page` queued for
/// Cheney scanning.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct Seg {
    pub page: usize,
    pub off: usize,
    pub end: usize,
}

/// Page source for fresh old pages needed during minor scavenging.
/// Returns `Some((page_base_addr, card_base_addr))` with permissions for the
/// `pw` page words and `pw / CARD_WORDS` card bytes, or `None` if no page
/// can be allocated.
pub trait OldPageSource {
    spec fn src_inv(&self, base: *mut usize, cbase: *mut u8, pw: int) -> bool;

    /// The number of pages the source still hands out: `take_old` succeeds
    /// while it is positive (the minor scavenger's capacity pre-check counts
    /// on it, `scav_run::minor_capacity_ok`).
    spec fn avail(&self) -> int;

    fn remaining(&self) -> (r: usize)
        ensures r as int == self.avail();

    fn take_old(&mut self, base: *mut usize, cbase: *mut u8, pw: usize,
                Ghost(next_p): Ghost<int>) -> (r: Option<(usize, usize,
                    Tracked<Map<(int, int), PointsTo<usize>>>,
                    Tracked<Map<(int, int), PointsTo<u8>>>)>)
        requires
            old(self).src_inv(base, cbase, pw as int),
            pw >= 4, pw % CARD_WORDS == 0,
            pw * W < usize::MAX,
        ensures
            final(self).src_inv(base, cbase, pw as int),
            old(self).avail() > 0 ==> r is Some,
            r is Some ==> final(self).avail() == old(self).avail() - 1,
            match r {
                Some((addr, caddr, op, cp)) =>
                    addr % W == 0 && addr + pw * W < usize::MAX
                    && caddr + pw / CARD_WORDS <= usize::MAX
                    && (forall|key: (int, int)| #[trigger] op@.contains_key(key) ==> key.0 == next_p)
                    && (forall|key: (int, int)| #[trigger] cp@.contains_key(key) ==> key.0 == next_p)
                    && (forall|k: int| 0 <= k < pw ==>
                            #[trigger] op@.contains_key((next_p, k))
                            && op@[(next_p, k)].ptr() == at(base.with_addr(addr), k))
                    && (forall|q: int| 0 <= q < (pw / CARD_WORDS) as int ==>
                            #[trigger] cp@.contains_key((next_p, q))
                            && cp@[(next_p, q)].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
                                addr: (caddr + q) as usize,
                                provenance: cbase@.provenance,
                                metadata: (),
                            })),
                None => true,
            };
}

/// Abstract old-page word permissions shape: every page `0..no` has `pw`
/// word permissions at `base.with_addr(old_bases[p])`.
pub open spec fn old_shape(base: *mut usize, old_bases: Seq<usize>, no: int, pw: int,
                           op: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& 0 <= no <= old_bases.len()
    &&& pw >= 4 && pw % (CARD_WORDS as int) == 0 && pw * W < usize::MAX
    &&& forall|p: int| 0 <= p < no ==>
            #[trigger] old_bases[p] % W == 0
            && old_bases[p] + pw * W < usize::MAX
    &&& forall|p: int, k: int| 0 <= p < no && 0 <= k < pw ==>
            #[trigger] wperm_ok(op, (p, k), base.with_addr(old_bases[p]), k)
}

/// Abstract card-byte permissions shape for old pages `0..no`.
pub open spec fn old_cards_shape(cbase: *mut u8, old_cards: Seq<usize>, no: int, pw: int,
                                 cp: Map<(int, int), PointsTo<u8>>) -> bool {
    &&& 0 <= no <= old_cards.len()
    &&& pw % (CARD_WORDS as int) == 0
    &&& forall|p: int| 0 <= p < no ==>
            #[trigger] old_cards[p] + pw / (CARD_WORDS as int) <= usize::MAX
    &&& forall|p: int, q: int| 0 <= p < no && 0 <= q < pw / (CARD_WORDS as int) ==>
            #[trigger] cp.contains_key((p, q))
            && cp[(p, q)].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
                addr: (old_cards[p] + q) as usize,
                provenance: cbase@.provenance,
                metadata: (),
            })
            && cp[(p, q)].is_init()
}

/// Whether tagged address `w` lies inside old page `p` (`[base, base + pw * W)`).
pub open spec fn in_old_page(old_bases: Seq<usize>, pw: int, p: int, w: usize) -> bool {
    w % 2 == 1 && old_bases[p] < w && w < old_bases[p] + pw * W
}

/// Zero-bounds-check mask lemma for `MAX_SEGS = 128` (matches `mark::lemma_mask`).
pub proof fn lemma_seg_mask(i: usize)
    requires i < MAX_SEGS,
    ensures (i & ((MAX_SEGS - 1) as usize)) == i,
{
    assert((i & 127usize) == i) by (bit_vector) requires i < 128usize;
}

/// Returns the old page index `p < no` containing tagged pointer `w`, or `no`
/// if `w` is not on any old page. Used by generational `fin_pass` to detect
/// old-generation keys natively without `KIND_TOIT_QUEUED` spoofing.
pub fn find_old_page(old_bases: &[usize], no: usize, pw: usize, w: usize) -> (r: usize)
    requires
        no <= old_bases.len(),
        pw * W < usize::MAX,
        forall|p: int| 0 <= p < no ==> #[trigger] old_bases[p] + pw * W < usize::MAX,
    ensures
        r <= no,
        r < no ==> in_old_page(old_bases@, pw as int, r as int, w),
        r == no ==> forall|p: int| 0 <= p < no ==> !#[trigger] in_old_page(old_bases@, pw as int, p, w),
{
    proof { lemma_w(); }
    if (w & 1) == 0 {
        proof {
            assert(w % 2 == 0) by (bit_vector) requires (w & 1usize) == 0usize;
        }
        return no;
    }
    proof {
        assert(w % 2 == 1) by (bit_vector) requires (w & 1usize) != 0usize;
    }
    let pb = pw * W;
    let lim = if no <= old_bases.len() { no } else { old_bases.len() };
    let mut p: usize = 0;
    while p < lim
        invariant
            lim == no, no <= old_bases.len(), pw * W == pb, pb < usize::MAX,
            w % 2 == 1, p <= lim,
            forall|i: int| 0 <= i < no ==> #[trigger] old_bases[i] + pb < usize::MAX,
            forall|i: int| 0 <= i < p ==> !#[trigger] in_old_page(old_bases@, pw as int, i, w),
        decreases lim - p,
    {
        let s = old_bases[p];
        if w > s && w < s + pb {
            return p;
        }
        p = p + 1;
    }
    no
}

/// Writes a multi-word `FreeListRegion` (for `len >= 3`) or 1–2 `filler_word()`s
/// into an old page `[a, b)` after splitting a swept `FreeRun` during minor
/// scavenging. Preserves `old_shape` and touches no words outside `[a, b)`.
pub fn write_old_gap(base: *mut usize, old_bases: &[usize], no: usize, pw: usize,
                     pi: usize, a: usize, b: usize,
                     Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires
        old_shape(base, old_bases@, no as int, pw as int, *old(op)),
        pi < no, a <= b <= pw,
    ensures
        old_shape(base, old_bases@, no as int, pw as int, *final(op)),
        forall|key: (int, int)| !(key.0 == pi && a <= key.1 < b) ==> #[trigger] final(op)[key] == old(op)[key],
        forall|p: int, k: int| 0 <= p < no && 0 <= k < pw && old(op)[(p, k)].is_init() ==>
            #[trigger] final(op)[(p, k)].is_init(),
        gap_tiled(*final(op), pi as int, a as int, b as int),
{
    proof { lemma_w(); }
    let len = b - a;
    if len == 0 || pi >= old_bases.len() {
        return;
    }
    let ghost p = pi as int;
    let s = old_bases[pi];
    let page = base.with_addr(s);
    proof {
        assert(s + pw * W < usize::MAX);
    }
    if len < FREE_REGION_MIN_WORDS {
        let fw: usize = usize::MAX - 107;
        proof {
            assert(a * W <= pw * W) by (nonlinear_arith) requires a <= pw, W > 0;
            assert(wperm_ok(*op, (p, a as int), page, a as int));
        }
        let ghost op1 = *op;
        wr(page, a, fw, Ghost((p, a as int)), Tracked(op));
        proof {
            assert forall|i: int, k: int| 0 <= i < no && 0 <= k < pw implies
                #[trigger] wperm_ok(*op, (i, k), base.with_addr(old_bases[i]), k) by {
                assert(wperm_ok(op1, (i, k), base.with_addr(old_bases[i]), k));
            }
        }
        if len == 2 {
            let a1 = a + 1;
            proof {
                assert(a1 * W <= pw * W) by (nonlinear_arith) requires a1 <= pw, W > 0;
                assert(wperm_ok(*op, (p, a1 as int), page, a1 as int));
            }
            let ghost op2 = *op;
            wr(page, a1, fw, Ghost((p, a1 as int)), Tracked(op));
            proof {
                assert forall|i: int, k: int| 0 <= i < no && 0 <= k < pw implies
                    #[trigger] wperm_ok(*op, (i, k), base.with_addr(old_bases[i]), k) by {
                    assert(wperm_ok(op2, (i, k), base.with_addr(old_bases[i]), k));
                }
            }
        }
    } else {
        let frw: usize = usize::MAX - 45;
        let a1 = a + 1;
        let a2 = a + 2;
        proof {
            assert(len * W <= pw * W) by (nonlinear_arith) requires len <= pw, W > 0;
            assert(a * W <= pw * W) by (nonlinear_arith) requires a <= pw, W > 0;
            assert(a1 * W <= pw * W) by (nonlinear_arith) requires a1 <= pw, W > 0;
            assert(a2 * W <= pw * W) by (nonlinear_arith) requires a2 <= pw, W > 0;
            assert(wperm_ok(*op, (p, a as int), page, a as int));
            assert(wperm_ok(*op, (p, a1 as int), page, a1 as int));
            assert(wperm_ok(*op, (p, a2 as int), page, a2 as int));
        }
        let bytes = len * W;
        let ghost op1 = *op;
        wr(page, a, frw, Ghost((p, a as int)), Tracked(op));
        let ghost op2 = *op;
        wr(page, a1, bytes, Ghost((p, a1 as int)), Tracked(op));
        let ghost op3 = *op;
        wr(page, a2, 0usize, Ghost((p, a2 as int)), Tracked(op));
        proof {
            assert forall|i: int, k: int| 0 <= i < no && 0 <= k < pw implies
                #[trigger] wperm_ok(*op, (i, k), base.with_addr(old_bases[i]), k) by {
                assert(wperm_ok(op1, (i, k), base.with_addr(old_bases[i]), k));
                assert(wperm_ok(op2, (i, k), base.with_addr(old_bases[i]), k));
                assert(wperm_ok(op3, (i, k), base.with_addr(old_bases[i]), k));
            }
            assert(free_region(*op, p, a as int, (b - a) as int));
        }
    }
}

/// Segment queue invariant: every queued segment `[off, end)` lies strictly
/// within `[0, old_used[page]]` of a valid old page `page < no`.
pub open spec fn segs_ok(segs: Seq<Seg>, seg_cnt: int, scan_seg: int,
                         old_used: Seq<usize>, no: int, pw: int) -> bool {
    &&& segs.len() == MAX_SEGS
    &&& 0 <= scan_seg <= seg_cnt <= MAX_SEGS
    &&& no <= old_used.len()
    &&& forall|i: int| 0 <= i < seg_cnt ==>
            (#[trigger] segs[i]).page < no
            && segs[i].off <= segs[i].end <= old_used[segs[i].page as int]
            && old_used[segs[i].page as int] <= pw - 1
}

/// Reusable free-run table invariant for minor scavenging: every run lies
/// strictly below `old_used[r.page]` and has `r.len >= MIN_REUSE_WORDS`.
pub open spec fn runs_ok(runs: Seq<FreeRun>, nruns: int, old_used: Seq<usize>, no: int) -> bool {
    &&& 0 <= nruns <= runs.len()
    &&& no <= old_used.len()
    &&& forall|i: int| 0 <= i < nruns ==>
            (#[trigger] runs[i]).page < no
            && runs[i].len >= MIN_REUSE_WORDS
            && (runs[i].off as int) + (runs[i].len as int) <= old_used[runs[i].page as int]
}

/// Capacity accounting of a minor scavenge (D1 of the review of 2026-12-29):
/// the old pages `lo..no` are the spare pages taken so far, filled in
/// order (a new one is taken only when an object does not fit the last
/// one), `avail` more can be taken, `nsp` were handed over, and `charged`
/// of the copy budget `bud` (words) is used. With `nsp * pw > 2 * bud` the
/// spares never run out while the budget holds: two consecutive spare
/// pages hold more than `pw - 1` words together, so `t` taken spares hold
/// more than `(t - 1) * pw / 2` words, all of them charged
/// (`old_alloc` keeps this, `lemma_cap_take` uses it).
pub open spec fn cap_ok(no: int, lo: int, old_used: Seq<usize>, avail: int, nsp: int, pw: int,
                        charged: int, bud: int, oblen: int) -> bool {
    &&& 0 <= lo <= no
    &&& avail >= 0 && (no - lo) + avail == nsp
    &&& oblen >= lo + nsp
    &&& nsp * pw > 2 * bud
    &&& 0 <= charged <= bud
    &&& (no > lo ==> (no - lo - 1) * pw + old_used[no - 1] <= 2 * charged)
}

/// When an object of `sz` words, already charged, does not fit the last
/// spare page (or no spare was taken yet), a spare is still available,
/// there is room in the page table, and taking one keeps `cap_ok`.
proof fn lemma_cap_take(no: int, lo: int, old_used: Seq<usize>, avail: int, nsp: int, pw: int,
                        charged: int, bud: int, oblen: int, sz: usize)
    requires
        cap_ok(no, lo, old_used, avail, nsp, pw, charged - sz, bud, oblen),
        1 <= sz <= charged <= bud, pw >= 4, 0 <= no, old_used.len() == oblen,
        no == lo || old_used[no - 1] + sz > pw - 1,
    ensures
        avail > 0, no < oblen,
        cap_ok(no + 1, lo, old_used.update(no, sz), avail - 1, nsp, pw, charged, bud, oblen),
{
    let t = no - lo;
    if t >= 1 {
        assert((t - 1) * pw + pw == t * pw) by (nonlinear_arith);
        assert(t * pw + sz <= 2 * charged);
    } else {
        assert(t * pw == 0) by (nonlinear_arith) requires t == 0;
    }
    assert(t * pw + sz <= 2 * charged);
    if t >= nsp {
        assert(t * pw >= nsp * pw) by (nonlinear_arith) requires t >= nsp, pw >= 0;
        assert(false);
    }
    let ou2 = old_used.update(no, sz);
    assert(ou2[no] == sz);
    assert((no + 1 - lo - 1) * pw == t * pw);
}

/// Monotonic segment queue growth: existing segments keep their `page` and
/// `off`, and their `end` only grows (through coalescing).
pub open spec fn segs_grows(s0: Seq<Seg>, cnt0: int, s1: Seq<Seg>, cnt1: int) -> bool {
    &&& 0 <= cnt0 <= cnt1 <= MAX_SEGS
    &&& forall|q: int| 0 <= q < cnt0 ==>
            (#[trigger] s1[q]).page == s0[q].page
            && s1[q].off == s0[q].off
            && s1[q].end >= s0[q].end
}

/// Records promoted slice `(pg, off, off + sz)` in `segs` (coalescing with
/// the tail segment when contiguous).
fn push_seg(segs: &mut [Seg; MAX_SEGS], seg_cnt: &mut usize, scan_seg: usize,
            pg: usize, off: usize, sz: usize,
            Ghost(old_used): Ghost<Seq<usize>>, Ghost(no): Ghost<int>, Ghost(pw): Ghost<int>) -> (ok: bool)
    requires
        segs_ok(old(segs)@, *old(seg_cnt) as int, scan_seg as int, old_used, no, pw),
        pg < no, 1 <= sz, off + sz <= old_used[pg as int], old_used[pg as int] <= pw - 1,
    ensures
        segs_ok(final(segs)@, *final(seg_cnt) as int, scan_seg as int, old_used, no, pw),
        segs_grows(old(segs)@, *old(seg_cnt) as int, final(segs)@, *final(seg_cnt) as int),
        (*old(seg_cnt) < MAX_SEGS
            || (*old(seg_cnt) > scan_seg
                && old(segs)[*old(seg_cnt) - 1].page == pg
                && old(segs)[*old(seg_cnt) - 1].end == off)) ==> ok,
        ok ==> *final(seg_cnt) >= *old(seg_cnt) && *final(seg_cnt) >= 1
            && (exists|k: int| scan_seg <= k < *final(seg_cnt)
                    && (#[trigger] final(segs)[k]).page == pg
                    && final(segs)[k].off <= off && off + sz <= final(segs)[k].end),
        !ok ==> final(segs)@ == old(segs)@ && *final(seg_cnt) == *old(seg_cnt),
{
    if *seg_cnt > scan_seg {
        let last_idx = *seg_cnt - 1;
        proof { lemma_seg_mask(last_idx); }
        let m_idx = last_idx & (MAX_SEGS - 1);
        let last = segs[m_idx];
        if last.page == pg && last.end == off {
            segs[m_idx] = Seg { page: pg, off: last.off, end: off + sz };
            proof {
                assert(segs[last_idx as int].page == pg && segs[last_idx as int].off <= off && off + sz <= segs[last_idx as int].end);
            }
            return true;
        }
    }
    if *seg_cnt < MAX_SEGS {
        let idx = *seg_cnt;
        proof { lemma_seg_mask(idx); }
        let m_idx = idx & (MAX_SEGS - 1);
        segs[m_idx] = Seg { page: pg, off: off, end: off + sz };
        *seg_cnt = idx + 1;
        proof {
            assert(segs[idx as int].page == pg && segs[idx as int].off <= off && off + sz <= segs[idx as int].end);
        }
        return true;
    }
    false
}

/// Object-granular destination allocator for minor scavenging:
/// 1. First tries a reusable swept `FreeRun` on a page `< unlock_page` (so
///    card-scan never walks over a newly promoted object in a free run!).
/// 2. Next tries the open tail of an old page that existed when the
///    scavenge started (`p < spare_lo`, `old_used[p] + sz <= pw - 1`).
///    Both queue a segment for the Cheney scan; they are skipped when the
///    queue is full (and the allocation does not extend its last segment).
/// 3. Otherwise the spare chain: the last spare page taken (`no - 1 >=
///    spare_lo`) if the object fits, else a fresh spare from `src`. The
///    spare chain is scanned by its own cursor (`scav_run::Ctl`), not
///    through the segment queue, and is filled in order.
///
/// It never fails: the object's words are charged to the copy budget
/// before the call (`charged`), and `cap_ok` (checked once before the
/// scavenge's first write, `scav_run::minor_capacity_ok`) guarantees a
/// spare whenever step 3 needs one (`lemma_cap_take`). A split free run
/// gets a valid `FreeListRegion` or 1–2 `filler_word()`s for its remainder.
pub fn old_alloc<S: OldPageSource>(
    base: *mut usize, cbase: *mut u8, pw: usize, sz: usize, unlock_page: usize, spare_lo: usize,
    old_bases: &mut [usize], old_used: &mut [usize], old_cards: &mut [usize], no: &mut usize,
    runs: &mut [FreeRun], nruns: &mut usize, tail_pg: &mut usize,
    segs: &mut [Seg; MAX_SEGS], seg_cnt: &mut usize, scan_seg: usize,
    src: &mut S,
    Ghost(charged): Ghost<int>, Ghost(bud): Ghost<int>, Ghost(nsp): Ghost<int>,
    Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(cp): Tracked<&mut Map<(int, int), PointsTo<u8>>>,
) -> (r: (usize, usize))
    requires
        old_shape(base, old(old_bases)@, *old(no) as int, pw as int, *old(op)),
        old_cards_shape(cbase, old(old_cards)@, *old(no) as int, pw as int, *old(cp)),
        *old(no) <= old(old_bases).len(),
        old(old_used).len() == old(old_bases).len(),
        old(old_cards).len() == old(old_bases).len(),
        forall|p: int| 0 <= p < *old(no) ==> #[trigger] old(old_used)[p] <= pw - 1,
        runs_ok(old(runs)@, *old(nruns) as int, old(old_used)@, *old(no) as int),
        segs_ok(old(segs)@, *old(seg_cnt) as int, scan_seg as int, old(old_used)@, *old(no) as int, pw as int),
        old(src).src_inv(base, cbase, pw as int),
        1 <= sz <= pw - 1,
        sz <= charged <= bud,
        cap_ok(*old(no) as int, spare_lo as int, old(old_used)@, old(src).avail(), nsp, pw as int,
               charged - sz, bud, old(old_bases).len() as int),
    ensures
        old_shape(base, final(old_bases)@, *final(no) as int, pw as int, *final(op)),
        old_cards_shape(cbase, final(old_cards)@, *final(no) as int, pw as int, *final(cp)),
        *old(no) <= *final(no) <= final(old_bases).len(),
        final(old_bases).len() == old(old_bases).len(),
        final(old_used).len() == old(old_used).len(),
        final(old_cards).len() == old(old_cards).len(),
        forall|p: int| 0 <= p < *old(no) ==> #[trigger] final(old_bases)[p] == old(old_bases)[p],
        forall|p: int| 0 <= p < *old(no) ==> #[trigger] final(old_cards)[p] == old(old_cards)[p],
        forall|p: int| 0 <= p < *old(no) ==> #[trigger] final(old_used)[p] >= old(old_used)[p],
        forall|p: int| 0 <= p < *final(no) ==> #[trigger] final(old_used)[p] <= pw - 1,
        runs_ok(final(runs)@, *final(nruns) as int, final(old_used)@, *final(no) as int),
        segs_ok(final(segs)@, *final(seg_cnt) as int, scan_seg as int, final(old_used)@, *final(no) as int, pw as int),
        segs_grows(old(segs)@, *old(seg_cnt) as int, final(segs)@, *final(seg_cnt) as int),
        final(src).src_inv(base, cbase, pw as int),
        *final(no) <= *old(no) + 1,
        forall|p: int, k: int| 0 <= p < *old(no) && 0 <= k < pw && old(op)[(p, k)].is_init() ==>
            #[trigger] final(op)[(p, k)].is_init(),
        cap_ok(*final(no) as int, spare_lo as int, final(old_used)@, final(src).avail(), nsp, pw as int,
               charged, bud, final(old_bases).len() as int),
        r.0 < *final(no) && r.1 + sz <= final(old_used)[r.0 as int]
            && (r.0 < *old(no) && r.1 < old(old_used)[r.0 as int] ==> r.0 < unlock_page),
{
    proof { lemma_w(); }
    let n0 = *no;
    let ghost ob0 = old_bases@;
    let ghost ou0 = old_used@;
    let ghost oc0 = old_cards@;
    let ghost op0 = *op;
    let ghost segs0 = segs@;
    let ghost seg_cnt0 = *seg_cnt as int;
    let ghost av0 = src.avail();

    // 1. Try a reusable swept FreeRun on an already-unlocked page (< unlock_page)
    //    while the segment queue has room.
    if *seg_cnt < MAX_SEGS {
        let mut ri: usize = 0;
        let nr = if *nruns <= runs.len() { *nruns } else { runs.len() };
        while ri < nr
            invariant
                nr == *nruns, *nruns <= runs.len(), ri <= nr,
                n0 == *no, *no == *old(no), *no <= old_bases.len(),
                ob0 == old(old_bases)@, ou0 == old(old_used)@, oc0 == old(old_cards)@, op0 == *old(op),
                segs0 == old(segs)@, seg_cnt0 == *old(seg_cnt),
                old_bases@ == ob0, old_used@ == ou0, old_cards@ == oc0, *op == op0,
                segs@ == segs0, *seg_cnt == seg_cnt0,
                old_used.len() == old_bases.len(), old_cards.len() == old_bases.len(),
                old_shape(base, old_bases@, *no as int, pw as int, *op),
                old_cards_shape(cbase, old_cards@, *no as int, pw as int, *cp),
                forall|p: int| 0 <= p < *no ==> #[trigger] old_used[p] <= pw - 1,
                runs_ok(runs@, *nruns as int, old_used@, *no as int),
                segs_ok(segs@, *seg_cnt as int, scan_seg as int, old_used@, *no as int, pw as int),
                src.src_inv(base, cbase, pw as int), src.avail() == av0, av0 == old(src).avail(),
                sz <= charged <= bud, old_bases.len() == old(old_bases).len(),
                cap_ok(*no as int, spare_lo as int, old_used@, src.avail(), nsp, pw as int, charged - sz, bud, old_bases.len() as int),
                *seg_cnt < MAX_SEGS, 1 <= sz <= pw - 1,
            decreases nr - ri,
        {
            let run = runs[ri];
            if run.page < unlock_page && run.len >= sz {
                let pg = run.page;
                let off = run.off;
                let rem_start = off + sz;
                let rem_end = off + run.len;
                let rem = run.len - sz;
                // Write O(1) FreeListRegion / 1-2 fillers for the remainder so `rtiled` stays valid.
                write_old_gap(base, old_bases, *no, pw, pg, rem_start, rem_end, Tracked(op));
                if rem >= MIN_REUSE_WORDS {
                    runs[ri] = FreeRun { page: pg, off: rem_start, len: rem };
                } else {
                    let last = nr - 1;
                    runs[ri] = runs[last];
                    *nruns = last;
                }
                let ok = push_seg(segs, seg_cnt, scan_seg, pg, off, sz, Ghost(old_used@), Ghost(*no as int), Ghost(pw as int));
                proof { assert(ok); }
                return (pg, off);
            }
            ri = ri + 1;
        }
    }
    // 2. Try the open tail of an old page that existed when the scavenge
    //    started (pages `< spare_lo`, starting at `tail_pg`).
    if spare_lo > 0 && spare_lo <= n0 {
        let lim = spare_lo;
        let start_p = if *tail_pg < lim { *tail_pg } else { 0 };
        let mut step: usize = 0;
        while step < lim
            invariant
                n0 == *no, *no == *old(no), 0 < lim, lim == spare_lo, lim <= n0, start_p < lim, step <= lim,
                *no <= old_bases.len(), old_used.len() == old_bases.len(), old_cards.len() == old_bases.len(),
                ob0 == old(old_bases)@, ou0 == old(old_used)@, oc0 == old(old_cards)@, op0 == *old(op),
                segs0 == old(segs)@, seg_cnt0 == *old(seg_cnt),
                old_bases@ == ob0, old_used@ == ou0, old_cards@ == oc0, *op == op0,
                segs@ == segs0, *seg_cnt == seg_cnt0,
                old_shape(base, old_bases@, *no as int, pw as int, *op),
                old_cards_shape(cbase, old_cards@, *no as int, pw as int, *cp),
                forall|p: int| 0 <= p < *no ==> #[trigger] old_used[p] <= pw - 1,
                runs_ok(runs@, *nruns as int, old_used@, *no as int),
                segs_ok(segs@, *seg_cnt as int, scan_seg as int, old_used@, *no as int, pw as int),
                src.src_inv(base, cbase, pw as int), src.avail() == av0, av0 == old(src).avail(),
                sz <= charged <= bud, old_bases.len() == old(old_bases).len(),
                cap_ok(*no as int, spare_lo as int, old_used@, src.avail(), nsp, pw as int, charged - sz, bud, old_bases.len() as int),
                1 <= sz <= pw - 1,
            decreases lim - step,
        {
            let pg = if step < lim - start_p { start_p + step } else { step - (lim - start_p) };
            if pg >= old_used.len() || pg >= old_bases.len() {
                proof { assert(false); }  // pg < lim <= no: no bounds check for rustc.
                return (0, 0);
            }
            let u = old_used[pg];
            if u <= pw - 1 - sz {
                // Check whether segment queue can record (pg, u, sz) BEFORE mutating old_used!
                let can_coalesce = if *seg_cnt > scan_seg {
                    let prev_i = *seg_cnt - 1;
                    proof { lemma_seg_mask(prev_i); }
                    let pm = prev_i & (MAX_SEGS - 1);
                    segs[pm].page == pg && segs[pm].end == u
                } else {
                    false
                };
                if can_coalesce || *seg_cnt < MAX_SEGS {
                    let new_u = u + sz;
                    let s = old_bases[pg];
                    let page = base.with_addr(s);
                    proof {
                        assert(new_u * W <= pw * W) by (nonlinear_arith) requires new_u <= pw, W > 0;
                        assert(wperm_ok(*op, (pg as int, new_u as int), page, new_u as int));
                    }
                    let ghost op1 = *op;
                    wr(page, new_u, 0usize, Ghost((pg as int, new_u as int)), Tracked(op));
                    old_used[pg] = new_u;
                    *tail_pg = pg;
                    proof {
                        assert forall|i: int, k: int| 0 <= i < *no && 0 <= k < pw implies
                            #[trigger] wperm_ok(*op, (i, k), base.with_addr(old_bases[i]), k) by {
                            assert(wperm_ok(op1, (i, k), base.with_addr(old_bases[i]), k));
                        }
                        assert forall|i: int, k: int| 0 <= i < n0 && 0 <= k < pw && op1[(i, k)].is_init() implies
                            #[trigger] op[(i, k)].is_init() by {
                            if !(i == pg as int && k == new_u as int) { assert(op[(i, k)] == op1[(i, k)]); }
                        }
                        if n0 > spare_lo {
                            assert(old_used@[n0 - 1] == ou0[n0 - 1]);
                        }
                    }
                    let ok = push_seg(segs, seg_cnt, scan_seg, pg, u, sz, Ghost(old_used@), Ghost(*no as int), Ghost(pw as int));
                    proof { assert(ok); }
                    return (pg, u);
                }
            }
            step = step + 1;
        }
    }

    // 3. The spare chain: the last spare page taken, if the object fits.
    if n0 > spare_lo && n0 - 1 < old_used.len() && n0 - 1 < old_bases.len() {
        let cur = n0 - 1;
        let u = old_used[cur];
        if u <= pw - 1 - sz {
            let new_u = u + sz;
            let s = old_bases[cur];
            let page = base.with_addr(s);
            proof {
                assert(new_u * W <= pw * W) by (nonlinear_arith) requires new_u <= pw, W > 0;
                assert(wperm_ok(*op, (cur as int, new_u as int), page, new_u as int));
            }
            let ghost op1 = *op;
            wr(page, new_u, 0usize, Ghost((cur as int, new_u as int)), Tracked(op));
            old_used[cur] = new_u;
            proof {
                assert forall|i: int, k: int| 0 <= i < *no && 0 <= k < pw implies
                    #[trigger] wperm_ok(*op, (i, k), base.with_addr(old_bases[i]), k) by {
                    assert(wperm_ok(op1, (i, k), base.with_addr(old_bases[i]), k));
                }
                assert forall|i: int, k: int| 0 <= i < n0 && 0 <= k < pw && op1[(i, k)].is_init() implies
                    #[trigger] op[(i, k)].is_init() by {
                    if !(i == cur as int && k == new_u as int) { assert(op[(i, k)] == op1[(i, k)]); }
                }
                assert(segs_ok(segs@, *seg_cnt as int, scan_seg as int, old_used@, *no as int, pw as int)) by {
                    assert forall|i: int| 0 <= i < *seg_cnt implies
                        (#[trigger] segs[i]).page < *no
                        && segs[i].off <= segs[i].end <= old_used[segs[i].page as int]
                        && old_used[segs[i].page as int] <= pw - 1 by {
                        assert(old_used[segs[i].page as int] >= ou0[segs[i].page as int]);
                    }
                }
                assert(runs_ok(runs@, *nruns as int, old_used@, *no as int)) by {
                    assert forall|i: int| 0 <= i < *nruns implies
                        (#[trigger] runs[i]).page < *no
                        && runs[i].len >= MIN_REUSE_WORDS
                        && (runs[i].off as int) + (runs[i].len as int) <= old_used[runs[i].page as int] by {
                        assert(old_used[runs[i].page as int] >= ou0[runs[i].page as int]);
                    }
                }
            }
            return (cur, u);
        }
    }

    // 4. A fresh spare page from `src`: one is left (`lemma_cap_take`).
    proof {
        lemma_cap_take(n0 as int, spare_lo as int, ou0, av0, nsp, pw as int, charged, bud, old_bases.len() as int, sz);
    }
    let taken = src.take_old(base, cbase, pw, Ghost(n0 as int));
    match taken {
        None => {
            proof { assert(false); }
            (0, 0)
        },
        Some((addr, caddr, new_op_t, new_cp_t)) => {
            let pg = n0;
            if pg >= old_bases.len() || pg >= old_used.len() || pg >= old_cards.len() {
                proof { assert(false); }  // `lemma_cap_take`: no < oblen.
                return (0, 0);
            }
            old_bases[pg] = addr;
            old_used[pg] = sz;
            old_cards[pg] = caddr;
            *no = pg + 1;
            *tail_pg = pg;
            proof {
                let ghost op_prev = *op;
                let ghost cp_prev = *cp;
                let tracked new_op = new_op_t.get();
                let tracked new_cp = new_cp_t.get();
                op.tracked_union_prefer_right(new_op);
                cp.tracked_union_prefer_right(new_cp);
                assert forall|i: int, k: int| 0 <= i < *no && 0 <= k < pw implies
                    #[trigger] wperm_ok(*op, (i, k), base.with_addr(old_bases[i]), k) by {
                    if i < pg {
                        assert(!new_op.contains_key((i, k)));
                        assert(wperm_ok(op_prev, (i, k), base.with_addr(old_bases[i]), k));
                    } else {
                        assert(new_op.contains_key((pg as int, k)));
                    }
                }
                assert forall|i: int, k: int| 0 <= i < pg && 0 <= k < pw implies
                    #[trigger] op[(i, k)] == op_prev[(i, k)] by {
                    assert(wperm_ok(op_prev, (i, k), base.with_addr(old_bases[i]), k));
                    assert(!new_op.contains_key((i, k)));
                }
                assert forall|i: int, qq: int| 0 <= i < pg && 0 <= qq < (pw / CARD_WORDS) as int implies
                    #[trigger] cp.contains_key((i, qq))
                    && cp[(i, qq)].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
                        addr: (old_cards[i] + qq) as usize,
                        provenance: cbase@.provenance,
                        metadata: (),
                    })
                    && cp[(i, qq)].is_init() by {
                    assert(!new_cp.contains_key((i, qq)));
                    assert(cp_prev.contains_key((i, qq)));
                    assert(cp[(i, qq)] == cp_prev[(i, qq)]);
                }
            }
            // Write zero sentinel at `sz` and zero all card bytes of the fresh old page!
            let page = base.with_addr(addr);
            proof {
                assert(sz * W <= pw * W) by (nonlinear_arith) requires sz <= pw, W > 0;
                assert(wperm_ok(*op, (pg as int, sz as int), page, sz as int));
            }
            let ghost op2 = *op;
            wr(page, sz, 0usize, Ghost((pg as int, sz as int)), Tracked(op));
            // Zero card bytes of the new page so `old_cards_shape` has `is_init()`.
            let nc = pw / CARD_WORDS;
            let mut q: usize = 0;
            while q < nc
                invariant
                    pg + 1 == *no, *no <= old_cards.len(),
                    pw % CARD_WORDS == 0,
                    nc == pw / CARD_WORDS,
                    old_cards[pg as int] == caddr, caddr + nc <= usize::MAX,
                    q <= nc,
                    forall|i: int| 0 <= i < pg ==> #[trigger] old_cards[i] + nc <= usize::MAX,
                    forall|i: int, qq: int| 0 <= i < pg && 0 <= qq < nc ==>
                        #[trigger] cp.contains_key((i, qq))
                        && cp[(i, qq)].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
                            addr: (old_cards[i] + qq) as usize,
                            provenance: cbase@.provenance,
                            metadata: (),
                        })
                        && cp[(i, qq)].is_init(),
                    forall|qq: int| 0 <= qq < nc ==>
                        #[trigger] cp.contains_key((pg as int, qq))
                        && cp[(pg as int, qq)].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
                            addr: (caddr + qq) as usize,
                            provenance: cbase@.provenance,
                            metadata: (),
                        })
                        && (qq < q ==> cp[(pg as int, qq)].is_init()),
                decreases nc - q,
            {
                let cptr_q = cbase.with_addr(caddr + q);
                let ghost cp_step = *cp;
                proof { assert(cp.contains_key((pg as int, q as int))); }
                ptr_mut_write(cptr_q, Tracked(cp.tracked_borrow_mut((pg as int, q as int))), 0u8);
                proof {
                    assert forall|i: int, qq: int| 0 <= i < pg && 0 <= qq < nc implies
                        #[trigger] cp.contains_key((i, qq))
                        && cp[(i, qq)].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
                            addr: (old_cards[i] + qq) as usize,
                            provenance: cbase@.provenance,
                            metadata: (),
                        })
                        && cp[(i, qq)].is_init() by {
                        assert(cp_step.contains_key((i, qq)));
                        assert(cp[(i, qq)] == cp_step[(i, qq)]);
                    }
                    assert forall|qq: int| 0 <= qq < nc && qq != q as int implies
                        #[trigger] cp.contains_key((pg as int, qq)) && cp[(pg as int, qq)] == cp_step[(pg as int, qq)] by {
                        assert(cp_step.contains_key((pg as int, qq)));
                    }
                }
                q = q + 1;
            }
            proof {
                assert(old_cards_shape(cbase, old_cards@, *no as int, pw as int, *cp)) by {
                    assert forall|i: int| 0 <= i < *no implies #[trigger] old_cards[i] + nc <= usize::MAX by {
                        if i < pg { assert(old_cards[i] + nc <= usize::MAX); }
                        else { assert(i == pg as int && old_cards[i] == caddr); }
                    }
                    assert forall|i: int, qq: int| 0 <= i < *no && 0 <= qq < nc implies
                        #[trigger] cp.contains_key((i, qq))
                        && cp[(i, qq)].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
                            addr: (old_cards[i] + qq) as usize,
                            provenance: cbase@.provenance,
                            metadata: (),
                        })
                        && cp[(i, qq)].is_init() by {
                        if i < pg { assert(cp.contains_key((i, qq))); }
                        else { assert(i == pg as int && cp.contains_key((pg as int, qq))); }
                    }
                }
            }
            proof {
                assert forall|i: int, k: int| 0 <= i < *no && 0 <= k < pw implies
                    #[trigger] wperm_ok(*op, (i, k), base.with_addr(old_bases[i]), k) by {
                    assert(wperm_ok(op2, (i, k), base.with_addr(old_bases[i]), k));
                }
                assert forall|i: int, k: int| 0 <= i < n0 && 0 <= k < pw && op0[(i, k)].is_init() implies
                    #[trigger] op[(i, k)].is_init() by {
                    assert(op[(i, k)] == op2[(i, k)]);
                    assert(op2[(i, k)] == op0[(i, k)]);
                }
            }
            proof {
                assert(segs_ok(segs@, *seg_cnt as int, scan_seg as int, old_used@, *no as int, pw as int)) by {
                    assert forall|i: int| 0 <= i < *seg_cnt implies
                        (#[trigger] segs[i]).page < *no
                        && segs[i].off <= segs[i].end <= old_used[segs[i].page as int]
                        && old_used[segs[i].page as int] <= pw - 1 by {
                        assert(segs[i].page < n0);
                        assert(old_used[segs[i].page as int] == ou0[segs[i].page as int]);
                    }
                }
                assert(runs_ok(runs@, *nruns as int, old_used@, *no as int)) by {
                    assert forall|i: int| 0 <= i < *nruns implies
                        (#[trigger] runs[i]).page < *no
                        && runs[i].len >= MIN_REUSE_WORDS
                        && (runs[i].off as int) + (runs[i].len as int) <= old_used[runs[i].page as int] by {
                        assert(runs[i].page < n0);
                        assert(old_used[runs[i].page as int] == ou0[runs[i].page as int]);
                    }
                }
                assert(old_used@ == ou0.update(n0 as int, sz));
            }
            (pg, 0)
        }
    }
}

/// Copies `sz` words of young object `(yp, yoff)` to old destination
/// `(opg, ooff)` and writes the tagged forwarding pointer `(old_bases[opg] + ooff * W) | HEAP_TAG`
/// into young word 0 (`(yp, yoff)`).
pub fn copy_young_to_old(
    c: &Ctx, yp: usize, ys: usize, yoff: usize, sz: usize,
    old_bases: &[usize], no: usize, opg_i: usize, ooff_i: usize,
    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
    Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
) -> (fwd: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), fshape(*c, *old(fp)),
        yp < c.nf, ys == fs(*c, yp as int), 1 <= sz, yoff + sz <= c.pw - 1,
        forall|k: int| 0 <= k < sz ==> #[trigger] old(fp)[(yp as int, yoff + k)].is_init(),
        old_shape(c.base, old_bases@, no as int, c.pw as int, *old(op)),
        opg_i < no, ooff_i + sz <= c.pw - 1,
    ensures
        fshape(*c, *final(fp)),
        old_shape(c.base, old_bases@, no as int, c.pw as int, *final(op)),
        fwd == old_bases[opg_i as int] + ooff_i * W + HEAP_TAG,
        fwd % 2 == 1,
        final(fp)[(yp as int, yoff as int)].is_init(),
        final(fp)[(yp as int, yoff as int)].value() == fwd,
        forall|key: (int, int)| key != (yp as int, yoff as int) ==> #[trigger] final(fp)[key] == old(fp)[key],
        forall|key: (int, int)| !(key.0 == opg_i as int && ooff_i <= key.1 < ooff_i + sz) ==>
            #[trigger] final(op)[key] == old(op)[key],
        forall|k: int| 0 <= k < sz ==>
            #[trigger] final(op)[(opg_i as int, ooff_i + k)].is_init()
            && final(op)[(opg_i as int, ooff_i + k)].value() == old(fp)[(yp as int, yoff + k)].value(),
{
    proof {
        lemma_w();
        crate::tiling::lemma_fs_room(*c, yp as int);
    }
    let ypage = c.base.with_addr(ys);
    let os = if opg_i < old_bases.len() { old_bases[opg_i] } else { return 0; };
    let opage = c.base.with_addr(os);
    let ghost fp0 = *fp;
    let ghost op0 = *op;

    let mut k: usize = 0;
    while k < sz
        invariant
            ctx_ok(*c), fpages_ok(*c), fshape(*c, *fp), *fp == fp0,
            old_shape(c.base, old_bases@, no as int, c.pw as int, *op),
            yp < c.nf, ys == fs(*c, yp as int), ypage == fptr(*c, yp as int),
            ys + pbytes(*c) < usize::MAX,
            opg_i < no, os == old_bases[opg_i as int], opage == c.base.with_addr(os),
            os + c.pw * W < usize::MAX,
            1 <= sz, yoff + sz <= c.pw - 1, ooff_i + sz <= c.pw - 1, k <= sz,
            forall|t: int| 0 <= t < sz ==> #[trigger] fp0[(yp as int, yoff + t)].is_init(),
            forall|key: (int, int)| !(key.0 == opg_i as int && ooff_i <= key.1 < ooff_i + k) ==>
                #[trigger] op[key] == op0[key],
            forall|t: int| 0 <= t < k ==>
                #[trigger] op[(opg_i as int, ooff_i + t)].is_init()
                && op[(opg_i as int, ooff_i + t)].value() == fp0[(yp as int, yoff + t)].value(),
        decreases sz - k,
    {
        proof {
            assert((yoff + k) * W <= c.pw * W) by (nonlinear_arith) requires yoff + k <= c.pw, W > 0;
            assert((ooff_i + k) * W <= c.pw * W) by (nonlinear_arith) requires ooff_i + k <= c.pw, W > 0;
            assert(wperm_ok(*fp, (yp as int, yoff + k), ypage, yoff + k));
            assert(wperm_ok(*op, (opg_i as int, ooff_i + k), opage, ooff_i + k));
        }
        let w = rd(ypage, yoff + k, Ghost((yp as int, yoff + k)), Tracked(&*fp));
        let ghost op_step = *op;
        wr(opage, ooff_i + k, w, Ghost((opg_i as int, ooff_i + k)), Tracked(op));
        proof {
            assert forall|i: int, t: int| 0 <= i < no && 0 <= t < c.pw implies
                #[trigger] wperm_ok(*op, (i, t), c.base.with_addr(old_bases[i]), t) by {
                assert(wperm_ok(op_step, (i, t), c.base.with_addr(old_bases[i]), t));
            }
            assert forall|t: int| 0 <= t < k + 1 implies
                #[trigger] op[(opg_i as int, ooff_i + t)].is_init()
                && op[(opg_i as int, ooff_i + t)].value() == fp0[(yp as int, yoff + t)].value() by {
                if t < k {
                    assert(op_step[(opg_i as int, ooff_i + t)].is_init());
                    assert(op[(opg_i as int, ooff_i + t)] == op_step[(opg_i as int, ooff_i + t)]);
                }
            }
        }
        k = k + 1;
    }

    proof {
        assert(ooff_i * W < c.pw * W) by (nonlinear_arith) requires ooff_i < c.pw, W > 0;
        assert(os + ooff_i * W + HEAP_TAG <= os + c.pw * W);
        assert((os + ooff_i * W) % 2 == 0) by (nonlinear_arith) requires os % W == 0, W % 2 == 0;
    }
    let fwd = os + ooff_i * W + HEAP_TAG;
    proof {
        assert(yoff * W <= c.pw * W) by (nonlinear_arith) requires yoff <= c.pw, W > 0;
        assert(wperm_ok(*fp, (yp as int, yoff as int), ypage, yoff as int));
    }
    wr(ypage, yoff, fwd, Ghost((yp as int, yoff as int)), Tracked(fp));
    proof {
        assert forall|i: int, t: int| 0 <= i < c.nf && 0 <= t < c.pw implies
            #[trigger] wperm_ok(*fp, (i, t), fptr(*c, i), t) by {
            assert(wperm_ok(fp0, (i, t), fptr(*c, i), t));
        }
    }
    fwd
}

/// Clears all card bytes of old pages `0..no` to `0` after minor scavenge
/// completes (since 100% of surviving young objects are now in old space and
/// all young pages are empty, no old object references any young object).
pub fn clear_old_cards(cbase: *mut u8, old_cards: &[usize], no: usize, pw: usize,
                       Tracked(cp): Tracked<&mut Map<(int, int), PointsTo<u8>>>)
    requires
        old_cards_shape(cbase, old_cards@, no as int, pw as int, *old(cp)),
    ensures
        old_cards_shape(cbase, old_cards@, no as int, pw as int, *final(cp)),
        forall|p: int, q: int| 0 <= p < no && 0 <= q < (pw / CARD_WORDS) as int ==>
            #[trigger] final(cp)[(p, q)].value() == 0u8,
{
    let nc = pw / CARD_WORDS;
    let lim = if no <= old_cards.len() { no } else { old_cards.len() };
    let mut p: usize = 0;
    while p < lim
        invariant
            old_cards_shape(cbase, old_cards@, no as int, pw as int, *cp),
            nc == pw / CARD_WORDS, p <= lim, lim == no, no <= old_cards.len(),
            forall|p2: int, q2: int| 0 <= p2 < p && 0 <= q2 < nc ==>
                #[trigger] cp[(p2, q2)].value() == 0u8,
        decreases lim - p,
    {
        let cd = old_cards[p];
        let mut q: usize = 0;
        while q < nc
            invariant
                old_cards_shape(cbase, old_cards@, no as int, pw as int, *cp),
                nc == pw / CARD_WORDS, p < no, cd == old_cards[p as int],
                cd + nc <= usize::MAX, q <= nc,
                forall|p2: int, q2: int| 0 <= p2 < p && 0 <= q2 < nc ==>
                    #[trigger] cp[(p2, q2)].value() == 0u8,
                forall|q2: int| 0 <= q2 < q ==> #[trigger] cp[(p as int, q2)].value() == 0u8,
            decreases nc - q,
        {
            let ghost cp_prev = *cp;
            let ptr = cbase.with_addr(cd + q);
            proof { assert(cp.contains_key((p as int, q as int))); }
            ptr_mut_write(ptr, Tracked(cp.tracked_borrow_mut((p as int, q as int))), 0u8);
            proof {
                assert forall|p2: int, q2: int| 0 <= p2 < no && 0 <= q2 < nc && !(p2 == p as int && q2 == q as int) implies
                    #[trigger] cp.contains_key((p2, q2)) && cp[(p2, q2)] == cp_prev[(p2, q2)] by {
                    assert(cp_prev.contains_key((p2, q2)));
                }
            }
            q = q + 1;
        }
        p = p + 1;
    }
}

/// Checks if every card byte of old page `p` is zero (clean page skip).
pub fn old_page_clean(cbase: *mut u8, old_cards: &[usize], no: usize, pw: usize, p: usize,
                      Tracked(cp): Tracked<&Map<(int, int), PointsTo<u8>>>) -> (r: bool)
    requires
        old_cards_shape(cbase, old_cards@, no as int, pw as int, *cp),
        p < no,
    ensures
        r ==> forall|q: int| 0 <= q < (pw / CARD_WORDS) as int ==> #[trigger] cp[(p as int, q)].value() == 0u8,
{
    let nc = pw / CARD_WORDS;
    if p >= old_cards.len() {
        return true;
    }
    let cd = old_cards[p];
    let mut q: usize = 0;
    while q < nc
        invariant
            old_cards_shape(cbase, old_cards@, no as int, pw as int, *cp),
            nc == pw / CARD_WORDS, p < no, cd == old_cards[p as int],
            cd + nc <= usize::MAX, q <= nc,
            forall|q2: int| 0 <= q2 < q ==> #[trigger] cp[(p as int, q2)].value() == 0u8,
        decreases nc - q,
    {
        let ptr = cbase.with_addr(cd + q);
        proof { assert(cp.contains_key((p as int, q as int))); }
        let b: u8 = *ptr_ref(ptr, Tracked(cp.tracked_borrow((p as int, q as int))));
        if b != 0 {
            return false;
        }
        q = q + 1;
    }
    true
}

/// Ghost helper: re-keys a per-word map `0..n` to `(pg, k)` keys.
proof fn rekey_words<V>(tracked mut m: Map<int, V>, pg: int, n: int) -> (tracked out: Map<(int, int), V>)
    requires
        n >= 0,
        forall|k: int| 0 <= k < n ==> #[trigger] m.contains_key(k),
    ensures
        forall|key: (int, int)| #[trigger] out.contains_key(key) ==> key.0 == pg && 0 <= key.1 < n,
        forall|k: int| 0 <= k < n ==> #[trigger] out.contains_key((pg, k)) && out[(pg, k)] == m[k],
    decreases n,
{
    if n == 0 {
        Map::tracked_empty()
    } else {
        let tracked v = m.tracked_remove(n - 1);
        let tracked mut rest = rekey_words(m, pg, n - 1);
        rest.tracked_insert((pg, n - 1), v);
        rest
    }
}

/// Pre-reserved slice-backed `OldPageSource`: pops fresh old pages from
/// caller-provided `bases[0..len]` and `cards[0..len]` slices with ZERO
/// callbacks, ZERO `unsafe`, and ZERO `external_body`.
pub struct SlicePageSource<'a> {
    pub bases: &'a [usize],
    pub cards: &'a [usize],
    pub taken: usize,
    pub ops: Tracked<Map<int, Map<int, PointsTo<usize>>>>,
    pub cps: Tracked<Map<int, Map<int, PointsTo<u8>>>>,
}

impl<'a> OldPageSource for SlicePageSource<'a> {
    open spec fn src_inv(&self, base: *mut usize, cbase: *mut u8, pw: int) -> bool {
        &&& self.bases.len() == self.cards.len()
        &&& self.taken <= self.bases.len()
        &&& pw >= 4 && pw % (CARD_WORDS as int) == 0 && pw * W < usize::MAX
        &&& (forall|i: int| self.taken <= i < self.bases.len() ==>
                (#[trigger] self.bases[i]) % W == 0
                && self.bases[i] + pw * W < usize::MAX
                && self.cards[i] + pw / (CARD_WORDS as int) <= usize::MAX
                && self.ops@.contains_key(i)
                && self.cps@.contains_key(i)
                && (forall|k: int| 0 <= k < pw ==>
                        #[trigger] self.ops@[i].contains_key(k)
                        && self.ops@[i][k].ptr() == at(base.with_addr(self.bases[i]), k))
                && (forall|q: int| 0 <= q < pw / (CARD_WORDS as int) ==>
                        #[trigger] self.cps@[i].contains_key(q)
                        && self.cps@[i][q].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
                            addr: (self.cards[i] + q) as usize,
                            provenance: cbase@.provenance,
                            metadata: (),
                        })))
    }

    open spec fn avail(&self) -> int {
        if self.taken <= self.bases.len() { self.bases.len() - self.taken } else { 0 }
    }

    fn remaining(&self) -> (r: usize) {
        if self.taken <= self.bases.len() { self.bases.len() - self.taken } else { 0 }
    }

    fn take_old(&mut self, base: *mut usize, cbase: *mut u8, pw: usize,
                Ghost(next_p): Ghost<int>) -> (r: Option<(usize, usize,
                    Tracked<Map<(int, int), PointsTo<usize>>>,
                    Tracked<Map<(int, int), PointsTo<u8>>>)>)
    {
        if self.taken >= self.bases.len() || self.taken >= self.cards.len() {
            return None;
        }
        let idx = self.taken;
        let addr = self.bases[idx];
        let caddr = self.cards[idx];
        self.taken = idx + 1;
        let tracked (op_rekeyed, cp_rekeyed);
        proof {
            assert(old(self).bases[idx as int] % W == 0);
            let tracked op_raw = self.ops.borrow_mut().tracked_remove(idx as int);
            let tracked cp_raw = self.cps.borrow_mut().tracked_remove(idx as int);
            op_rekeyed = rekey_words(op_raw, next_p, pw as int);
            cp_rekeyed = rekey_words(cp_raw, next_p, (pw / CARD_WORDS) as int);
            assert forall|k: int| 0 <= k < pw implies
                #[trigger] op_rekeyed.contains_key((next_p, k))
                && op_rekeyed[(next_p, k)].ptr() == at(base.with_addr(addr), k) by {
                assert(old(self).ops@[idx as int].contains_key(k));
            }
            assert forall|q: int| 0 <= q < (pw / CARD_WORDS) as int implies
                #[trigger] cp_rekeyed.contains_key((next_p, q))
                && cp_rekeyed[(next_p, q)].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
                    addr: (caddr + q) as usize,
                    provenance: cbase@.provenance,
                    metadata: (),
                }) by {
                assert(old(self).cps@[idx as int].contains_key(q));
            }
        }
        Some((addr, caddr, Tracked(op_rekeyed), Tracked(cp_rekeyed)))
    }
}

/// Marks the card byte of `(run_p, run_o)` dirty (1u8) if `run_p < no` and
/// `run_o < pw`, preserving `old_cards_shape` (used for the running stack
/// before minor scavenge).
pub fn mark_old_card(cbase: *mut u8, old_cards: &[usize], no: usize, pw: usize,
                     run_p: usize, run_o: usize,
                     Tracked(cp): Tracked<&mut Map<(int, int), PointsTo<u8>>>)
    requires
        old_cards_shape(cbase, old_cards@, no as int, pw as int, *old(cp)),
    ensures
        old_cards_shape(cbase, old_cards@, no as int, pw as int, *final(cp)),
{
    if run_p >= no || run_p >= old_cards.len() || run_o >= pw {
        return;
    }
    let q = run_o / CARD_WORDS;
    let nc = pw / CARD_WORDS;
    proof {
        vstd::arithmetic::div_mod::lemma_div_is_ordered(run_o as int, pw as int - 1, CARD_WORDS as int);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(pw as int, CARD_WORDS as int);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(pw as int - 1, CARD_WORDS as int);
        assert(q < nc);
    }
    let cd = old_cards[run_p];
    let ghost cp_prev = *cp;
    let ptr = cbase.with_addr(cd + q);
    proof { assert(cp.contains_key((run_p as int, q as int))); }
    ptr_mut_write(ptr, Tracked(cp.tracked_borrow_mut((run_p as int, q as int))), 1u8);
    proof {
        assert forall|p2: int, q2: int| 0 <= p2 < no && 0 <= q2 < nc && !(p2 == run_p as int && q2 == q as int) implies
            #[trigger] cp.contains_key((p2, q2)) && cp[(p2, q2)] == cp_prev[(p2, q2)] by {
            assert(cp_prev.contains_key((p2, q2)));
        }
    }
}

} // verus!
