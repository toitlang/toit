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

//! The page lookup without the contiguity assumption (crate feature
//! `page-bracket`, hosts; LOOKUP.md): a search of the sorted page table that
//! keeps the binary search's bracket `lo..hi` but probes where the page
//! would be if the pages between the last probe and the word were
//! contiguous, and narrows the bracket by the page size on both sides.
//!
//! The pages are sorted and disjoint (`fpages_ok`), so the pages `j < k`
//! are at least `k - j` pages apart (`lemma_spread`). A probe at `m` whose
//! page lies below the word excludes every page above `m + (w - s) / pb`;
//! one whose page lies above the word excludes every page below
//! `m - ceil((s - w) / pb)`.
//!
//! The probes: first page 0; while no probe above the word is known, the
//! bracket's high end (the page the word is in if the pages from the last
//! probe on are contiguous: on contiguous pages this second probe is the
//! old guess, `pguess`, and hits); after the first probe above the word,
//! the bracket's low end (the same guess from above: a few scattered holes
//! cost one probe); then the interpolation between the last probes below
//! and above the word (`interpolate`: pages of several heaps interleaved).
//! After `PROBES` probes the search halves the bracket (the binary search's
//! worst case). The choice of the probe is only a heuristic: every probe is
//! in the bracket, and the bracket's invariant is the binary search's.
//! Nothing new is read or trusted: the table is the one `check_ftab`
//! checked (E1), the answer is the table's.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::space::*;

verus! {

/// Interpolation probes before the search halves the bracket.
pub const PROBES: usize = 4;

/// Pages `j <= k` are at least `k - j` pages apart.
pub proof fn lemma_spread(c: Ctx, j: int, k: int)
    requires fpages_ok(c), 0 <= j <= k < c.nf,
    ensures fs(c, j) + (k - j) * pbytes(c) <= fs(c, k),
    decreases k - j,
{
    if j < k {
        lemma_spread(c, j, k - 1);
        assert(fs(c, k - 1) + pbytes(c) <= fs(c, k));
        assert((k - j) * pbytes(c) == (k - 1 - j) * pbytes(c) + pbytes(c)) by (nonlinear_arith);
    } else {
        assert((k - j) * pbytes(c) == 0) by (nonlinear_arith) requires k == j;
    }
}

/// A probe at `m` whose page starts at or above `w`, with `e` at least the
/// distance in pages: every page below `m - e` ends at or below `w`.
pub proof fn lemma_below(c: Ctx, w: int, m: int, e: int)
    requires
        fpages_ok(c), 0 <= m < c.nf, 0 <= e, w <= fs(c, m),
        e * pbytes(c) >= fs(c, m) - w,
    ensures forall|i: int| 0 <= i < m - e ==> #[trigger] fs(c, i) + pbytes(c) <= w,
{
    assert forall|i: int| 0 <= i < m - e implies #[trigger] fs(c, i) + pbytes(c) <= w by {
        lemma_spread(c, i, m);
        let pb = pbytes(c);
        assert((m - i) * pb >= e * pb + pb) by (nonlinear_arith) requires m - i >= e + 1, pb >= 0;
    }
}

/// A probe at `m` whose page ends at or below `w`, with `d` the distance in
/// pages rounded down: every page from `m + d + 1` starts above `w`.
pub proof fn lemma_above(c: Ctx, w: int, m: int, d: int)
    requires
        fpages_ok(c), 0 <= m < c.nf, 0 <= d, fs(c, m) < w,
        w - fs(c, m) < d * pbytes(c) + pbytes(c),
    ensures forall|i: int| m + d + 1 <= i < c.nf ==> w <= #[trigger] fs(c, i),
{
    assert forall|i: int| m + d + 1 <= i < c.nf implies w <= #[trigger] fs(c, i) by {
        lemma_spread(c, m, i);
        let pb = pbytes(c);
        assert((i - m) * pb >= d * pb + pb) by (nonlinear_arith) requires i - m >= d + 1, pb >= 0;
    }
}

/// The quotient bounds of `page_index` used by the search.
proof fn lemma_quot(q: int, pb: int, e: int)
    requires 0 <= q, 0 < pb, e == q / pb,
    ensures e * pb <= q, q < e * pb + pb, 0 <= e,
{
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(q, pb);
    assert(0 <= q % pb < pb);
    assert(e * pb <= q && q < e * pb + pb) by (nonlinear_arith)
        requires q == pb * e + q % pb, 0 <= q % pb < pb;
    assert(0 <= e) by (nonlinear_arith) requires q == pb * e + q % pb, q % pb < pb, 0 <= q, 0 < pb;
}

/// The probe interpolated between the last probes below (`jb`, page start
/// `sb`) and above (`ja`, `sa`) the word, by page counts, clamped into the
/// bracket `lo..hi`; halving when the distance is too large for the product.
#[inline(always)]
fn interpolate(w: usize, pb: usize, jb: usize, sb: usize, ja: usize, sa: usize, lo: usize, hi: usize) -> (m: usize)
    requires 0 < pb, jb < lo < hi <= ja <= 0x1_0000, sb < w <= sa,
    ensures lo <= m < hi,
{
    let num = crate::pshift::page_index(w - sb, pb);
    let den = crate::pshift::page_index(sa - sb, pb);
    if num <= 0xFFFF && den > 0 {
        let n = ja - jb;
        assert(num * n <= 0xFFFF_0000) by (nonlinear_arith) requires num <= 0xFFFF, n <= 0x1_0000;
        let q = num * n / den;
        if q < lo - jb {
            lo
        } else if q >= hi - jb {
            hi - 1
        } else {
            jb + q
        }
    } else {
        lo + (hi - lo) / 2
    }
}

/// The from-space page that holds the tagged word `w`, or `nf`: the
/// contract of `space::find_page`. The first two probes inline (page 0 and
/// the contiguity guess: on contiguous pages the old guess's code), the
/// rest in `search`.
#[inline(always)]
pub fn find_bracket(c: &Ctx, w: usize, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>) -> (r: usize)
    requires ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), c.nf >= 1,
    ensures
        r <= c.nf,
        r < c.nf ==> in_fpage(*c, r as int, w),
        r == c.nf ==> forall|i: int| 0 <= i < c.nf ==> !#[trigger] in_fpage(*c, i, w),
{
    let pb = page_bytes(c);
    let s0 = ftab_at(c, 0, Tracked(ftp));
    if w <= s0 {
        proof {
            assert forall|i: int| 0 <= i < c.nf implies !#[trigger] in_fpage(*c, i, w) by {
                if i > 0 { assert(fs(*c, 0) + pb <= fs(*c, i)); }
            }
        }
        return c.nf;
    }
    let g = crate::pshift::page_index(w - s0, pb);
    if g < c.nf {
        let s = ftab_at(c, g, Tracked(ftp));
        if w > s && w - s < pb {
            return g;
        }
    }
    search_from(c, w, Tracked(ftp), pb, s0, g)
}

/// After the first two probes missed: page 0 starts at `s0` below the word,
/// `g` is the contiguity guess, its page (if any) does not hold the word.
#[inline(never)]
fn search_from(c: &Ctx, w: usize, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>, pb: usize, s0: usize, g: usize) -> (r: usize)
    requires
        ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), c.nf >= 1, pb == pbytes(*c),
        s0 == fs(*c, 0), s0 < w, g == (w - s0) as int / pb as int,
        g < c.nf ==> !in_fpage(*c, g as int, w),
    ensures
        r <= c.nf,
        r < c.nf ==> in_fpage(*c, r as int, w),
        r == c.nf ==> forall|i: int| 0 <= i < c.nf ==> !#[trigger] in_fpage(*c, i, w),
{
    proof { lemma_quot((w - s0) as int, pb as int, g as int); }
    if g < c.nf {
        let s = ftab_at(c, g, Tracked(ftp));
        // Page g starts at s0 + g * pb or above and the word lies below
        // s0 + (g + 1) * pb: it is above the word; so g >= 1, and page 0
        // lies below the word.
        proof {
            lemma_spread(*c, 0, g as int);
            assert(w <= s);
            assert(g >= 1);
            assert(g * pb >= pb) by (nonlinear_arith) requires g >= 1, pb >= 0;
            assert forall|i: int| g <= i < c.nf implies w <= #[trigger] fs(*c, i) by {
                if i > g { assert(fs(*c, g as int) + pb <= fs(*c, i)); }
            }
        }
        let mut lo: usize = 1;
        assert(fs(*c, g as int) + pb < usize::MAX);
        let e = crate::pshift::page_index(s - w + pb - 1, pb);
        if g - 1 > e {
            proof {
                lemma_quot((s - w + pb - 1) as int, pb as int, e as int);
                lemma_below(*c, w as int, g as int, e as int);
            }
            lo = g - e;
        }
        search(c, w, Tracked(ftp), pb, lo, g, s0, g, s, 1, true)
    } else {
        proof {
            assert(g * pb >= pb) by (nonlinear_arith) requires g >= 1, pb >= 0;
        }
        search(c, w, Tracked(ftp), pb, 1, c.nf, s0, c.nf, 0, 0, false)
    }
}

/// The search from the third probe on: the bracket `lo..hi`, the last probe
/// below the word (`jb`, its page start `sb`) and above it (`ja`, `sa`;
/// `ja == nf`: none yet), the probes above it so far (`na`, counted up to
/// 2), whether the last probe was above it.
fn search(c: &Ctx, w: usize, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>, pb: usize, lo: usize, hi: usize,
          sb: usize, ja: usize, sa: usize, na: usize, last_above: bool) -> (r: usize)
    requires
        ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), pb == pbytes(*c),
        1 <= lo <= hi <= ja <= c.nf,
        forall|i: int| 0 <= i < lo ==> #[trigger] fs(*c, i) + pb <= w,
        forall|i: int| hi <= i < c.nf ==> w <= #[trigger] fs(*c, i),
        sb == fs(*c, 0) && sb + pb <= w,
        ja < c.nf ==> sa == fs(*c, ja as int) && w <= sa,
    ensures
        r <= c.nf,
        r < c.nf ==> in_fpage(*c, r as int, w),
        r == c.nf ==> forall|i: int| 0 <= i < c.nf ==> !#[trigger] in_fpage(*c, i, w),
{
    let mut lo = lo;
    let mut hi = hi;
    let mut jb: usize = 0;
    let mut sb = sb;
    let mut ja = ja;
    let mut sa = sa;
    let mut na = na;
    let mut last_above = last_above;
    let mut k: usize = 2;
    while lo < hi
        invariant
            ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), pb == pbytes(*c),
            lo <= hi <= ja <= c.nf,
            forall|i: int| 0 <= i < lo ==> #[trigger] fs(*c, i) + pb <= w,
            forall|i: int| hi <= i < c.nf ==> w <= #[trigger] fs(*c, i),
            jb < lo && sb == fs(*c, jb as int) && sb + pb <= w,
            ja < c.nf ==> sa == fs(*c, ja as int) && w <= sa,
        decreases hi - lo,
    {
        let mid = if k < PROBES {
            k += 1;
            if ja >= c.nf {
                hi - 1
            } else if last_above && na <= 1 {
                lo
            } else {
                interpolate(w, pb, jb, sb, ja, sa, lo, hi)
            }
        } else {
            lo + (hi - lo) / 2
        };
        let s = ftab_at(c, mid, Tracked(ftp));
        if w <= s {
            proof {
                assert forall|i: int| mid <= i < c.nf implies w <= #[trigger] fs(*c, i) by {
                    if i > mid { assert(fs(*c, mid as int) + pb <= fs(*c, i)); }
                }
            }
            hi = mid;
            if mid > lo {
                // s + pb < usize::MAX (fpages_ok), so no overflow.
                assert(fs(*c, mid as int) + pb < usize::MAX);
                let e = crate::pshift::page_index(s - w + pb - 1, pb);
                if mid - lo > e {
                    proof {
                        lemma_quot((s - w + pb - 1) as int, pb as int, e as int);
                        lemma_below(*c, w as int, mid as int, e as int);
                    }
                    lo = mid - e;
                }
            }
            ja = mid;
            sa = s;
            if na < 2 {
                na += 1;
            }
            last_above = true;
        } else if w - s >= pb {
            proof {
                assert forall|i: int| 0 <= i <= mid implies #[trigger] fs(*c, i) + pb <= w by {
                    if i < mid { assert(fs(*c, i) + pb <= fs(*c, mid as int)); }
                }
            }
            lo = mid + 1;
            if lo < hi {
                let d = crate::pshift::page_index(w - s, pb);
                if d < hi - lo {
                    proof {
                        lemma_quot((w - s) as int, pb as int, d as int);
                        lemma_above(*c, w as int, mid as int, d as int);
                    }
                    hi = lo + d;
                }
            }
            jb = mid;
            sb = s;
            last_above = false;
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

} // verus!
