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

//! What the page lookup knows about a collection's page table (crate
//! feature `page-bounds`, hosts; TIME.md fix 2, LOOKUP.md section 10): the
//! bounds of the from-space pages and whether the guess is worth trying,
//! computed once by the collection from its checked page table (`make_lk`)
//! and passed to the lookups as an explicit argument (`Lk`, with the
//! invariant `lk_ok` tying it to the table). Nothing comes from the glue:
//! `Ctx` is unchanged, the values are the table's.
//!
//! - A word at or below the first page's start or at or above the last
//!   page's end is in no page (the table is sorted, `fpages_ok`): decided
//!   by two compares, without a table read or a call. The marker and the
//!   updates meet such words wherever an object refers to the program heap
//!   (`null`).
//! - When at least half the pages are where the guess from the first page
//!   looks (a single heap, contiguous or with holes): the guess (the
//!   quotient by the page size, a shift) checked against the table, and on
//!   a miss the bracketed search out of line (`pbracket::find_bracket`).
//! - Otherwise (several processes' pages interleaved: the guess would not
//!   hit): the binary search at once, inline.
//!
//! The choice counts the guessed pages, a loop over the table once per
//! collection; it only chooses the search, every answer is the table's.
//! Without the feature `Lk` has no fields and `lk_ok` holds: the device
//! code passes an empty value and looks up as before.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::space::*;

verus! {

/// The collection's knowledge of its page table (`lk_ok`): the bounds `lo`
/// (the first page's start) and `hi` (the last page's end), and `sh`, the
/// page size's log2 when the guess is worth trying, else 0 (the binary
/// search).
#[derive(Clone, Copy)]
pub struct Lk {
    #[cfg(feature = "page-bounds")]
    pub lo: usize,
    #[cfg(feature = "page-bounds")]
    pub hi: usize,
    #[cfg(feature = "page-bounds")]
    pub sh: usize,
}

/// `lk` describes the page table of `c`.
#[cfg(feature = "page-bounds")]
pub open spec fn lk_ok(c: Ctx, lk: Lk) -> bool {
    &&& c.nf == 0 ==> lk.lo == 0 && lk.hi == 0 && lk.sh == 0
    &&& c.nf >= 1 ==> lk.lo == fs(c, 0) && lk.hi == fs(c, c.nf - 1) + pbytes(c)
    &&& lk.sh < 32
}

/// Without the feature: no knowledge.
#[cfg(not(feature = "page-bounds"))]
pub open spec fn lk_ok(c: Ctx, lk: Lk) -> bool {
    true
}

/// A word at or below the first page's start or at or above the last
/// page's end is in no page.
pub proof fn lemma_outside(c: Ctx, w: usize)
    requires
        ctx_ok(c), fpages_ok(c), c.nf >= 1,
        w <= fs(c, 0) || w >= fs(c, c.nf - 1) + pbytes(c),
    ensures forall|i: int| 0 <= i < c.nf ==> !#[trigger] in_fpage(c, i, w),
{
    assert forall|i: int| 0 <= i < c.nf implies !#[trigger] in_fpage(c, i, w) by {
        if i > 0 { assert(fs(c, 0) + pbytes(c) <= fs(c, i)); }
        if i < c.nf - 1 { assert(fs(c, i) + pbytes(c) <= fs(c, c.nf - 1)); }
    }
}

/// Computes the knowledge from the checked table (once per collection).
#[cfg(feature = "page-bounds")]
pub fn make_lk(c: &Ctx, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>) -> (lk: Lk)
    requires ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c),
    ensures lk_ok(*c, lk),
{
    let nf = c.nf;
    if nf == 0 {
        return Lk { lo: 0, hi: 0, sh: 0 };
    }
    let pb = page_bytes(c);
    let s0 = ftab_at(c, 0, Tracked(ftp));
    let sl = ftab_at(c, nf - 1, Tracked(ftp));
    let hi = sl + pb;
    let mut sh: usize = if pb == 32768 { 15 } else if pb == 4096 { 12 } else { 0 };
    if sh != 0 && 2 * guessed(c, s0, sh, Tracked(ftp)) < nf {
        sh = 0;
    }
    Lk { lo: s0, hi, sh }
}

/// The pages the guess finds (those whose start is at the guessed page
/// index from page 0): only a heuristic for the choice of the search.
#[cfg(feature = "page-bounds")]
fn guessed(c: &Ctx, s0: usize, sh: usize, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>) -> (n: usize)
    requires ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), c.nf >= 1, s0 == fs(*c, 0), sh == 12 || sh == 15,
    ensures n <= c.nf,
{
    let mut n: usize = 0;
    let mut i: usize = 1;
    while i < c.nf
        invariant
            ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), c.nf >= 1, s0 == fs(*c, 0), sh == 12 || sh == 15,
            1 <= i <= c.nf, n < i,
        decreases c.nf - i,
    {
        let s = ftab_at(c, i, Tracked(ftp));
        proof { assert(fs(*c, 0) + pbytes(*c) <= fs(*c, i as int)); }
        if (s - s0) >> sh == i {
            n += 1;
        }
        i += 1;
    }
    n + 1
}

/// Without the feature: the empty value.
#[cfg(not(feature = "page-bounds"))]
#[inline(always)]
pub fn make_lk(c: &Ctx, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>) -> (lk: Lk)
    requires ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c),
    ensures lk_ok(*c, lk),
{
    Lk {}
}

/// The binary search of the whole table (interleaved pages: no guess;
/// inline, as the search of `space::find_page` without `page-bracket`).
#[cfg(feature = "page-bounds")]
#[inline(always)]
pub fn find_bin(c: &Ctx, w: usize, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>) -> (r: usize)
    requires ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c),
    ensures
        r <= c.nf,
        r < c.nf ==> in_fpage(*c, r as int, w),
        r == c.nf ==> forall|i: int| 0 <= i < c.nf ==> !#[trigger] in_fpage(*c, i, w),
{
    let pb = page_bytes(c);
    let mut lo: usize = 0;
    let mut hi: usize = c.nf;
    while lo < hi
        invariant
            ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), pb == pbytes(*c),
            lo <= hi <= c.nf,
            forall|i: int| 0 <= i < lo ==> #[trigger] fs(*c, i) + pb <= w,
            forall|i: int| hi <= i < c.nf ==> w <= #[trigger] fs(*c, i),
        decreases hi - lo,
    {
        let mid = lo + (hi - lo) / 2;
        let s = ftab_at(c, mid, Tracked(ftp));
        if w <= s {
            proof {
                assert forall|i: int| mid <= i < c.nf implies w <= #[trigger] fs(*c, i) by {
                    if i > mid { assert(fs(*c, mid as int) + pb <= fs(*c, i)); }
                }
            }
            hi = mid;
        } else if w - s >= pb {
            proof {
                assert forall|i: int| 0 <= i <= mid implies #[trigger] fs(*c, i) + pb <= w by {
                    if i < mid { assert(fs(*c, i) + pb <= fs(*c, mid as int)); }
                }
            }
            lo = mid + 1;
        } else {
            return mid;
        }
    }
    proof {
        assert forall|i: int| 0 <= i < c.nf implies !#[trigger] in_fpage(*c, i, w) by {
            if i < lo { assert(fs(*c, i) + pb <= w); } else { assert(w <= fs(*c, i)); }
        }
    }
    c.nf
}

/// The from-space page that holds the tagged word `w`, or `nf`: the
/// contract of `space::find_page`, deciding by the collection's knowledge
/// `lk`.
#[cfg(feature = "page-bounds")]
#[inline(always)]
pub fn find_page_lk(c: &Ctx, lk: Lk, w: usize, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>) -> (r: usize)
    requires ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), lk_ok(*c, lk),
    ensures
        r <= c.nf,
        r < c.nf ==> in_fpage(*c, r as int, w),
        r == c.nf ==> forall|i: int| 0 <= i < c.nf ==> !#[trigger] in_fpage(*c, i, w),
{
    // Outside the bounds: in no page.
    if w <= lk.lo || w >= lk.hi {
        proof {
            if c.nf >= 1 { lemma_outside(*c, w); }
        }
        return c.nf;
    }
    if lk.sh != 0 {
        // The guess: the page if the pages were contiguous from the first,
        // checked against the table; on a miss the bracketed search.
        let g = (w - lk.lo) >> lk.sh;
        if g < c.nf {
            let pb = page_bytes(c);
            let s = ftab_at(c, g, Tracked(ftp));
            if w > s && w - s < pb {
                return g;
            }
        }
        return crate::pbracket::find_bracket(c, w, Tracked(ftp));
    }
    find_bin(c, w, Tracked(ftp))
}

} // verus!
