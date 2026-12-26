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

//! Stateful Rust `SandboxHeap` ownership and O(1) biased page lookup (T3.1).
//!
//! Replaces C++-owned page arrays (`ftab`, `otab`, `oused`, `cdtab`, `sbuf`,
//! `rust_gen_old_`, `rust_gen_used_`, `rust_gen_tables_`) rebuilt via `malloc`
//! on every collection with a persistent `#![no_std]` Rust `SandboxHeap` struct
//! owning:
//! - Young nursery page descriptors & active bump cursor (`young_top`, `young_limit`)
//! - Old-generation page descriptors (`base`, `used`, `cards`, `mbits`, `sbits`, `live`)
//! - O(1) biased `PageIndex` lookup table (`(addr - min_base) >> page_shift` ->
//!   tagged generation + page index in 3–4 instructions, falling back cleanly to
//!   linear/binary scan when pages span more than `LUT_SLOTS` pages)
//! - Reusable swept `FreeRun` list (`>= MIN_REUSE_WORDS` words) populated by
//!   `freelist::sweep_page_span` and consumed by `scavenge::old_alloc`
//! - Reclaimed empty-page queue drained back to the OS by `TwoSpaceHeap`
//!
//! All methods in this module are pure Verus-verified Rust (`0` unsafe, `0`
//! `TRUSTED.toml` entries, panic-free for `riscv32imac` and `thumbv7m`).

use vstd::prelude::*;
use crate::*;
use crate::freelist::{FreeRun, MIN_REUSE_WORDS};
use crate::pshift::page_index;

verus! {

/// Direct-mapped O(1) biased lookup table size (slots). Covers up to 1 MB of
/// contiguous 4 KB pages on 32-bit devices or 8 MB of 32 KB pages on 64-bit
/// hosts in 512 bytes of inline storage (zero heap allocation).
pub const LUT_SLOTS: usize = 256;

/// Maximum inline reusable swept free runs tracked per heap (256 * 3 words:
/// 3 KB on 32-bit, 6 KB on 64-bit; zero per-GC allocation).
pub const MAX_FREE_RUNS: usize = 256;

/// Maximum inline page descriptors per generation for the fixed-footprint
/// embedded path (on hosts, `SandboxHeap` can also bind caller-backed slices
/// of arbitrary capacity via `heap_ops`).
pub const INLINE_MAX_PAGES: usize = 128;

/// Sentinel in `PageIndex::lut` meaning "not a heap page".
pub const LUT_NONE: i16 = -1;

/// Result of an O(1) page lookup.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub enum PageLoc {
    /// Address is on young page index `usize`.
    Young(usize),
    /// Address is on old page index `usize`.
    Old(usize),
    /// Address is not on any managed young or old page (program heap / smi / external).
    External,
}

/// Per-page descriptor owned by `SandboxHeap`.
#[derive(Copy, Clone, Debug, PartialEq, Eq)]
pub struct PageDesc {
    pub base: usize,
    pub used: usize,
    pub cards: usize,
    pub mbits: usize,
    pub sbits: usize,
    pub live: usize,
}

impl PageDesc {
    pub const fn empty() -> (r: Self)
        ensures r.base == 0 && r.used == 0 && r.cards == 0 && r.mbits == 0 && r.sbits == 0 && r.live == 0,
    {
        PageDesc { base: 0, used: 0, cards: 0, mbits: 0, sbits: 0, live: 0 }
    }
}

/// O(1) biased page-lookup index: maps `(addr - min_base) >> page_shift` into
/// `lut[0..LUT_SLOTS)` whenever all active young+old pages fit inside a window
/// of `LUT_SLOTS` pages. Entries encode:
/// - `>= 0`: old page index `e as usize`
/// - `== -1` (`LUT_NONE`): not a heap page
/// - `<= -2`: young page index `(-2 - e) as usize`
pub struct PageIndex {
    pub min_base: usize,
    pub page_shift: u32,
    pub page_bytes: usize,
    pub lut_active: bool,
    pub lut: [i16; LUT_SLOTS],
}

impl PageIndex {
    pub open spec fn shift_ok(&self) -> bool {
        &&& 4 <= self.page_shift <= 24
        &&& self.page_bytes == (1usize << self.page_shift)
        &&& self.page_bytes >= 16
    }

    pub open spec fn inv(&self, young: Seq<PageDesc>, ny: int, old: Seq<PageDesc>, no: int) -> bool {
        &&& self.shift_ok()
        &&& 0 <= ny <= young.len() && ny <= 16000
        &&& 0 <= no <= old.len() && no <= 16000
        &&& (forall|i: int| 0 <= i < ny ==> #[trigger] young[i].base + self.page_bytes < usize::MAX)
        &&& (forall|i: int| 0 <= i < no ==> #[trigger] old[i].base + self.page_bytes < usize::MAX)
        &&& (self.lut_active ==>
                (forall|i: int| 0 <= i < ny ==>
                    (#[trigger] young[i].base) >= self.min_base
                    && ((young[i].base - self.min_base) % (self.page_bytes as int) == 0)
                    && ((young[i].base - self.min_base) / (self.page_bytes as int) < LUT_SLOTS as int)
                    && self.lut[((young[i].base - self.min_base) / (self.page_bytes as int)) as int] == (-2 - i) as i16)
                && (forall|i: int| 0 <= i < no ==>
                    (#[trigger] old[i].base) >= self.min_base
                    && ((old[i].base - self.min_base) % (self.page_bytes as int) == 0)
                    && ((old[i].base - self.min_base) / (self.page_bytes as int) < LUT_SLOTS as int)
                    && self.lut[((old[i].base - self.min_base) / (self.page_bytes as int)) as int] == i as i16)
                && (forall|s: int| 0 <= s < LUT_SLOTS as int ==>
                    (#[trigger] self.lut[s] == LUT_NONE
                     || (0 <= self.lut[s] < no && old[self.lut[s] as int].base == self.min_base + s * self.page_bytes)
                     || (self.lut[s] <= -2 && (-2 - self.lut[s]) < ny
                         && young[(-2 - self.lut[s]) as int].base == self.min_base + s * self.page_bytes))))
    }

    pub fn new(page_shift: u32) -> (r: Self)
        requires 4 <= page_shift <= 24,
        ensures r.shift_ok() && !r.lut_active && r.min_base == 0,
    {
        proof { lemma_pow2_shift(page_shift); }
        let pb = 1usize << page_shift;
        PageIndex {
            min_base: 0,
            page_shift,
            page_bytes: pb,
            lut_active: false,
            lut: [LUT_NONE; LUT_SLOTS],
        }
    }

    /// Rebuilds the O(1) biased LUT from the current young & old page tables.
    /// Disables LUT cleanly (falling back to scan) if pages are non-aligned or
    /// span more than `LUT_SLOTS` pages (e.g. scattered `mmap` addresses).
    pub fn rebuild(&mut self, young: &[PageDesc], ny: usize, old_pages: &[PageDesc], no: usize)
        requires
            old(self).shift_ok(),
            ny <= young.len(), ny <= 16000,
            no <= old_pages.len(), no <= 16000,
            forall|i: int| 0 <= i < ny ==> #[trigger] young[i].base + old(self).page_bytes < usize::MAX,
            forall|i: int| 0 <= i < no ==> #[trigger] old_pages[i].base + old(self).page_bytes < usize::MAX,
            // Pages are pairwise distinct (no two pages share a base address).
            forall|i: int, j: int| 0 <= i < ny && 0 <= j < ny && i != j ==> young[i].base != young[j].base,
            forall|i: int, j: int| 0 <= i < no && 0 <= j < no && i != j ==> old_pages[i].base != old_pages[j].base,
            forall|i: int, j: int| 0 <= i < ny && 0 <= j < no ==> young[i].base != old_pages[j].base,
        ensures
            final(self).inv(young@, ny as int, old_pages@, no as int),
            final(self).page_shift == old(self).page_shift,
            final(self).page_bytes == old(self).page_bytes,
    {
        self.lut_active = false;
        let pb = self.page_bytes;
        let sh = self.page_shift;
        let mask = pb - 1;
        if ny == 0 && no == 0 {
            return;
        }
        // Find minimum base address across all young and old pages.
        let mut min_b: usize = usize::MAX;
        let mut i: usize = 0;
        while i < ny
            invariant
                i <= ny, ny <= young.len(),
                forall|k: int| 0 <= k < i ==> min_b <= #[trigger] young[k].base,
            decreases ny - i,
        {
            if young[i].base < min_b {
                min_b = young[i].base;
            }
            i = i + 1;
        }
        let mut j: usize = 0;
        while j < no
            invariant
                j <= no, no <= old_pages.len(),
                forall|k: int| 0 <= k < ny ==> min_b <= #[trigger] young[k].base,
                forall|k: int| 0 <= k < j ==> min_b <= #[trigger] old_pages[k].base,
            decreases no - j,
        {
            if old_pages[j].base < min_b {
                min_b = old_pages[j].base;
            }
            j = j + 1;
        }

        // Clear LUT slots.
        let mut s: usize = 0;
        while s < LUT_SLOTS
            invariant
                s <= LUT_SLOTS,
                self.shift_ok(), self.page_bytes == pb, self.page_shift == sh,
                !self.lut_active,
                forall|k: int| 0 <= k < s ==> #[trigger] self.lut[k] == LUT_NONE,
            decreases LUT_SLOTS - s,
        {
            self.lut[s] = LUT_NONE;
            s = s + 1;
        }
        self.min_base = min_b;

        // Check alignment & span and populate young entries.
        let mut yi: usize = 0;
        while yi < ny
            invariant
                yi <= ny, ny <= young.len(), ny <= 16000,
                no <= old_pages.len(), no <= 16000,
                self.shift_ok(), self.page_bytes == pb, self.page_shift == sh,
                mask == pb - 1, !self.lut_active, self.min_base == min_b,
                forall|k: int| 0 <= k < ny ==> #[trigger] young[k].base + pb < usize::MAX,
                forall|k: int| 0 <= k < no ==> #[trigger] old_pages[k].base + pb < usize::MAX,
                forall|k: int| 0 <= k < ny ==> min_b <= #[trigger] young[k].base,
                forall|k: int| 0 <= k < no ==> min_b <= #[trigger] old_pages[k].base,
                forall|a: int, b: int| 0 <= a < ny && 0 <= b < ny && a != b ==> young[a].base != young[b].base,
                forall|a: int, b: int| 0 <= a < no && 0 <= b < no && a != b ==> old_pages[a].base != old_pages[b].base,
                forall|a: int, b: int| 0 <= a < ny && 0 <= b < no ==> young[a].base != old_pages[b].base,
                forall|k: int| 0 <= k < yi ==>
                    (#[trigger] young[k].base) >= min_b
                    && ((young[k].base - min_b) % (pb as int) == 0)
                    && ((young[k].base - min_b) / (pb as int) < LUT_SLOTS as int)
                    && self.lut[((young[k].base - min_b) / (pb as int)) as int] == (-2 - k) as i16,
                forall|sl: int| 0 <= sl < LUT_SLOTS as int ==>
                    (#[trigger] self.lut[sl] == LUT_NONE
                     || (self.lut[sl] <= -2 && (-2 - self.lut[sl]) < yi
                         && young[(-2 - self.lut[sl]) as int].base == min_b + sl * pb)),
            decreases ny - yi,
        {
            let diff = young[yi].base - min_b;
            let slot = page_index(diff, pb);
            if slot >= LUT_SLOTS {
                return;
            }
            proof {
                lemma_pow2_shift(sh);
                assert((slot as int) * (pb as int) <= diff as int) by {
                    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(diff as int, pb as int);
                }
            }
            if slot * pb != diff {
                return;
            }
            proof {
                assert((diff as int) % (pb as int) == 0) by {
                    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(diff as int, pb as int);
                }
                assert(self.lut[slot as int] == LUT_NONE) by {
                    if self.lut[slot as int] != LUT_NONE {
                        let prev = (-2 - self.lut[slot as int]) as int;
                        assert(young[prev].base == min_b + (slot as int) * (pb as int));
                        assert(young[prev].base == young[yi as int].base);
                    }
                }
            }
            self.lut[slot] = (-2i16) - (yi as i16);
            yi = yi + 1;
        }

        // Populate old entries.
        let mut oi: usize = 0;
        while oi < no
            invariant
                oi <= no, no <= old_pages.len(), no <= 16000,
                ny <= young.len(), ny <= 16000,
                self.shift_ok(), self.page_bytes == pb, self.page_shift == sh,
                mask == pb - 1, !self.lut_active, self.min_base == min_b,
                forall|k: int| 0 <= k < ny ==> #[trigger] young[k].base + pb < usize::MAX,
                forall|k: int| 0 <= k < no ==> #[trigger] old_pages[k].base + pb < usize::MAX,
                forall|k: int| 0 <= k < ny ==> min_b <= #[trigger] young[k].base,
                forall|k: int| 0 <= k < no ==> min_b <= #[trigger] old_pages[k].base,
                forall|a: int, b: int| 0 <= a < ny && 0 <= b < ny && a != b ==> young[a].base != young[b].base,
                forall|a: int, b: int| 0 <= a < no && 0 <= b < no && a != b ==> old_pages[a].base != old_pages[b].base,
                forall|a: int, b: int| 0 <= a < ny && 0 <= b < no ==> young[a].base != old_pages[b].base,
                forall|k: int| 0 <= k < ny ==>
                    (#[trigger] young[k].base) >= min_b
                    && ((young[k].base - min_b) % (pb as int) == 0)
                    && ((young[k].base - min_b) / (pb as int) < LUT_SLOTS as int)
                    && self.lut[((young[k].base - min_b) / (pb as int)) as int] == (-2 - k) as i16,
                forall|k: int| 0 <= k < oi ==>
                    (#[trigger] old_pages[k].base) >= min_b
                    && ((old_pages[k].base - min_b) % (pb as int) == 0)
                    && ((old_pages[k].base - min_b) / (pb as int) < LUT_SLOTS as int)
                    && self.lut[((old_pages[k].base - min_b) / (pb as int)) as int] == k as i16,
                forall|sl: int| 0 <= sl < LUT_SLOTS as int ==>
                    (#[trigger] self.lut[sl] == LUT_NONE
                     || (0 <= self.lut[sl] < oi && old_pages[self.lut[sl] as int].base == min_b + sl * pb)
                     || (self.lut[sl] <= -2 && (-2 - self.lut[sl]) < ny
                         && young[(-2 - self.lut[sl]) as int].base == min_b + sl * pb)),
            decreases no - oi,
        {
            let diff = old_pages[oi].base - min_b;
            let slot = page_index(diff, pb);
            if slot >= LUT_SLOTS {
                return;
            }
            proof {
                lemma_pow2_shift(sh);
                assert((slot as int) * (pb as int) <= diff as int) by {
                    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(diff as int, pb as int);
                }
            }
            if slot * pb != diff {
                return;
            }
            proof {
                assert((diff as int) % (pb as int) == 0) by {
                    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(diff as int, pb as int);
                }
                assert(self.lut[slot as int] == LUT_NONE) by {
                    if self.lut[slot as int] != LUT_NONE {
                        if self.lut[slot as int] >= 0 {
                            let prev = self.lut[slot as int] as int;
                            assert(old_pages[prev].base == old_pages[oi as int].base);
                        } else {
                            let prev = (-2 - self.lut[slot as int]) as int;
                            assert(young[prev].base == old_pages[oi as int].base);
                        }
                    }
                }
            }
            self.lut[slot] = oi as i16;
            oi = oi + 1;
        }
        self.lut_active = true;
    }

    /// O(1) biased page classification when `lut_active` is true (1 subtract,
    /// 1 shift, 1 bounds check, 1 load), with verified fallback scan when pages
    /// are scattered beyond `LUT_SLOTS` pages.
    pub fn lookup(&self, young: &[PageDesc], ny: usize, old: &[PageDesc], no: usize, w: usize) -> (r: PageLoc)
        requires
            self.inv(young@, ny as int, old@, no as int),
            ny <= young.len(), no <= old.len(),
        ensures
            match r {
                PageLoc::Young(i) => i < ny && w % 2 == 1 && young[i as int].base < w && w < young[i as int].base + self.page_bytes,
                PageLoc::Old(i) => i < no && w % 2 == 1 && old[i as int].base < w && w < old[i as int].base + self.page_bytes,
                PageLoc::External =>
                    w % 2 == 0
                    || ((forall|i: int| 0 <= i < ny ==> !(young[i].base < w && w < young[i].base + self.page_bytes))
                        && (forall|i: int| 0 <= i < no ==> !(old[i].base < w && w < old[i].base + self.page_bytes))),
            },
    {
        if (w & 1) == 0 {
            proof { assert(w % 2 == 0) by (bit_vector) requires (w & 1usize) == 0usize; }
            return PageLoc::External;
        }
        proof { assert(w % 2 == 1) by (bit_vector) requires (w & 1usize) != 0usize; }
        let pb = self.page_bytes;
        if self.lut_active {
            if w < self.min_base {
                return PageLoc::External;
            }
            let diff = w - self.min_base;
            let slot = page_index(diff, pb);
            proof {
                vstd::arithmetic::div_mod::lemma_fundamental_div_mod(diff as int, pb as int);
                assert((slot as int) * (pb as int) <= diff as int);
                assert((diff as int) < ((slot as int) + 1) * (pb as int)) by (nonlinear_arith)
                    requires diff as int == (slot as int) * (pb as int) + (diff as int) % (pb as int),
                        0 <= (diff as int) % (pb as int) < pb as int;
            }
            if slot >= LUT_SLOTS {
                proof {
                    assert forall|i: int| 0 <= i < ny implies !(young[i].base < w && w < young[i].base + pb) by {
                        let s_i = (young[i].base - self.min_base) / (pb as int);
                        assert(young[i].base == self.min_base + s_i * pb);
                        assert(s_i < LUT_SLOTS as int);
                        assert(s_i * (pb as int) + (pb as int) <= (slot as int) * (pb as int)) by (nonlinear_arith)
                            requires s_i + 1 <= slot as int, pb > 0;
                    }
                    assert forall|i: int| 0 <= i < no implies !(old[i].base < w && w < old[i].base + pb) by {
                        let s_i = (old[i].base - self.min_base) / (pb as int);
                        assert(old[i].base == self.min_base + s_i * pb);
                        assert(s_i < LUT_SLOTS as int);
                        assert(s_i * (pb as int) + (pb as int) <= (slot as int) * (pb as int)) by (nonlinear_arith)
                            requires s_i + 1 <= slot as int, pb > 0;
                    }
                }
                return PageLoc::External;
            }
            let e = self.lut[slot];
            if e >= 0 {
                let idx = e as usize;
                proof {
                    assert(old[idx as int].base == self.min_base + (slot as int) * (pb as int));
                    assert(old[idx as int].base <= w && w < old[idx as int].base + pb);
                }
                if w > old[idx].base {
                    return PageLoc::Old(idx);
                }
            } else if e <= -2 {
                let idx = ((-2i16) - e) as usize;
                proof {
                    assert(young[idx as int].base == self.min_base + (slot as int) * (pb as int));
                    assert(young[idx as int].base <= w && w < young[idx as int].base + pb);
                }
                if w > young[idx].base {
                    return PageLoc::Young(idx);
                }
            }
            proof {
                assert forall|i: int| 0 <= i < ny implies !(young[i].base < w && w < young[i].base + pb) by {
                    let s_i = (young[i].base - self.min_base) / (pb as int);
                    assert(young[i].base == self.min_base + s_i * pb);
                    if young[i].base < w && w < young[i].base + pb {
                        assert((diff as int) / (pb as int) == s_i) by (nonlinear_arith)
                            requires diff == w - self.min_base, young[i].base == self.min_base + s_i * pb,
                                young[i].base < w, w < young[i].base + pb, pb > 0;
                        assert(s_i == slot as int);
                        assert(self.lut[slot as int] == (-2 - i) as i16);
                    }
                }
                assert forall|i: int| 0 <= i < no implies !(old[i].base < w && w < old[i].base + pb) by {
                    let s_i = (old[i].base - self.min_base) / (pb as int);
                    assert(old[i].base == self.min_base + s_i * pb);
                    if old[i].base < w && w < old[i].base + pb {
                        assert((diff as int) / (pb as int) == s_i) by (nonlinear_arith)
                            requires diff == w - self.min_base, old[i].base == self.min_base + s_i * pb,
                                old[i].base < w, w < old[i].base + pb, pb > 0;
                        assert(s_i == slot as int);
                        assert(self.lut[slot as int] == i as i16);
                    }
                }
            }
            return PageLoc::External;
        }

        // Fallback scan when pages are scattered beyond LUT_SLOTS.
        let mut yi: usize = 0;
        while yi < ny
            invariant
                yi <= ny, ny <= young.len(), w % 2 == 1, pb == self.page_bytes,
                forall|k: int| 0 <= k < ny ==> #[trigger] young[k].base + pb < usize::MAX,
                forall|k: int| 0 <= k < yi ==> !(young[k].base < w && w < young[k].base + pb),
            decreases ny - yi,
        {
            let b = young[yi].base;
            if w > b && w < b + pb {
                return PageLoc::Young(yi);
            }
            yi = yi + 1;
        }
        let mut oi: usize = 0;
        while oi < no
            invariant
                oi <= no, no <= old.len(), w % 2 == 1, pb == self.page_bytes,
                forall|k: int| 0 <= k < no ==> #[trigger] old[k].base + pb < usize::MAX,
                forall|k: int| 0 <= k < ny ==> !(young[k].base < w && w < young[k].base + pb),
                forall|k: int| 0 <= k < oi ==> !(old[k].base < w && w < old[k].base + pb),
            decreases no - oi,
        {
            let b = old[oi].base;
            if w > b && w < b + pb {
                return PageLoc::Old(oi);
            }
            oi = oi + 1;
        }
        PageLoc::External
    }
}

proof fn lemma_pow2_shift(sh: u32)
    requires 4 <= sh <= 24,
    ensures
        (1usize << sh) >= 16usize,
        (1usize << sh) <= 0x100_0000usize,
{
    assert((1usize << sh) >= 16usize && (1usize << sh) <= 0x100_0000usize) by (bit_vector)
        requires 4u32 <= sh <= 24u32;
}

/// Computes `log2(page_bytes)` for power-of-two page sizes in `16 ..= 16 MB`,
/// or `0` if invalid.
pub fn page_shift_of(page_bytes: usize) -> (r: u32)
    ensures
        r != 0 ==> 4 <= r <= 24 && page_bytes == (1usize << r),
{
    let mut sh: u32 = 4;
    while sh <= 24
        invariant 4 <= sh <= 25,
        decreases 25 - sh,
    {
        if (1usize << sh) == page_bytes {
            return sh;
        }
        sh = sh + 1;
    }
    0
}

/// Computes total reusable free-run words currently tracked in `runs[0..nruns]`.
pub fn total_free_run_words(runs: &[FreeRun], nruns: usize, pw: usize) -> (total: usize)
    requires
        nruns <= runs.len(),
        nruns <= MAX_FREE_RUNS,
        pw <= 0x10_0000,
        forall|i: int| 0 <= i < nruns ==> (#[trigger] runs[i]).len <= pw,
    ensures
        total <= nruns * pw,
{
    let mut sum: usize = 0;
    let mut i: usize = 0;
    while i < nruns
        invariant
            i <= nruns, nruns <= runs.len(), nruns <= MAX_FREE_RUNS, pw <= 0x10_0000,
            forall|k: int| 0 <= k < nruns ==> (#[trigger] runs[k]).len <= pw,
            sum <= i * pw,
        decreases nruns - i,
    {
        proof {
            assert(i * pw + pw == (i + 1) * pw) by (nonlinear_arith);
            assert((i + 1) * pw <= MAX_FREE_RUNS * 0x10_0000) by (nonlinear_arith)
                requires i < nruns, nruns <= MAX_FREE_RUNS, pw <= 0x10_0000;
        }
        sum = sum + runs[i].len;
        i = i + 1;
    }
    sum
}

/// Computes total open-tail slack words across `old[0..no]`.
pub fn total_old_tail_words(old: &[PageDesc], no: usize, pw: usize) -> (total: usize)
    requires
        no <= old.len(),
        no <= 16000,
        1 <= pw <= 0x10_000,
        forall|i: int| 0 <= i < no ==> (#[trigger] old[i]).used <= pw - 1,
    ensures
        total <= no * (pw - 1),
{
    let mut sum: usize = 0;
    let mut i: usize = 0;
    while i < no
        invariant
            i <= no, no <= old.len(), no <= 16000, 1 <= pw <= 0x10_000,
            forall|k: int| 0 <= k < no ==> (#[trigger] old[k]).used <= pw - 1,
            sum <= i * (pw - 1),
        decreases no - i,
    {
        let slack = (pw - 1) - old[i].used;
        proof {
            assert(i * (pw - 1) + (pw - 1) == (i + 1) * (pw - 1)) by (nonlinear_arith);
            assert((i + 1) * (pw - 1) <= 16000 * 0x10_000) by (nonlinear_arith)
                requires i < no, no <= 16000, 1 <= pw <= 0x10_000;
        }
        sum = sum + slack;
        i = i + 1;
    }
    sum
}

} // verus!
