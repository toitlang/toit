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
//! The probes: page 0 and the last page (a word outside the heap, which
//! the guess leaves to a whole binary search, is decided by them); then,
//! when the holes are few (the address span exceeds the pages by at most a
//! quarter), the guess (the page the word is in if the pages from page 0
//! on are contiguous) and the guess from above (the same from the guessed
//! page down: a run of holes costs one probe), each narrowing the bracket
//! (`narrow`); then the binary search of what is left. With many holes
//! (several heaps interleaved) the guesses do not converge and cost more
//! than binary-search iterations: the binary search at once. The choice of
//! the probes is only a heuristic: every probe is in the bracket, and the
//! bracket's invariant is the binary search's. `space::find_page` calls it
//! only after its inline guess missed (out of line, cold: the guess's hit
//! path is unchanged). Nothing new is read or trusted: the table is the
//! one `check_ftab` checked (E1), the answer is the table's.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::space::*;

verus! {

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

/// The page size's log2 for the builds' page sizes (4 KB, 32 KB), else 0
/// (the search is then the binary search).
#[inline(always)]
fn page_shift(pb: usize) -> (sh: usize)
    ensures sh == 0 || (0 < sh < 32 && pb == vstd::arithmetic::power2::pow2(sh as nat)),
{
    proof { vstd::arithmetic::power2::lemma2_to64(); }
    if pb == 32768 {
        15
    } else if pb == 4096 {
        12
    } else {
        0
    }
}

/// `d / pb` by the shift.
#[inline(always)]
fn quot(d: usize, pb: usize, sh: usize) -> (q: usize)
    requires 0 < sh < 32, pb == vstd::arithmetic::power2::pow2(sh as nat),
    ensures q == d / pb,
{
    proof { vstd::bits::lemma_usize_shr_is_div(d, sh); }
    d >> sh
}

/// The bracket after a probe at `m` (page start `s`) that does not hold
/// the word: narrowed to the side of the word and by the page distance.
/// `None`: the page holds the word.
#[inline(always)]
fn narrow(c: &Ctx, w: usize, pb: usize, sh: usize, m: usize, s: usize, lo: usize, hi: usize) -> (r: Option<(usize, usize)>)
    requires
        ctx_ok(*c), fpages_ok(*c), pb == pbytes(*c), 0 < sh < 32, pb == vstd::arithmetic::power2::pow2(sh as nat),
        lo <= m < hi <= c.nf, s == fs(*c, m as int),
        forall|i: int| 0 <= i < lo ==> #[trigger] fs(*c, i) + pb <= w,
        forall|i: int| hi <= i < c.nf ==> w <= #[trigger] fs(*c, i),
    ensures
        r is None ==> in_fpage(*c, m as int, w),
        r matches Some((l, h)) ==> lo <= l <= h <= hi
            && (forall|i: int| 0 <= i < l ==> #[trigger] fs(*c, i) + pb <= w)
            && (forall|i: int| h <= i < c.nf ==> w <= #[trigger] fs(*c, i)),
{
    if w <= s {
        proof {
            assert forall|i: int| m <= i < c.nf implies w <= #[trigger] fs(*c, i) by {
                if i > m { assert(fs(*c, m as int) + pb <= fs(*c, i)); }
            }
        }
        let mut l = lo;
        if m > lo {
            assert(fs(*c, m as int) + pb < usize::MAX);
            let e = quot(s - w + pb - 1, pb, sh);
            if m - lo > e {
                proof {
                    lemma_quot((s - w + pb - 1) as int, pb as int, e as int);
                    lemma_below(*c, w as int, m as int, e as int);
                }
                l = m - e;
            }
        }
        Some((l, m))
    } else if w - s >= pb {
        proof {
            assert forall|i: int| 0 <= i <= m implies #[trigger] fs(*c, i) + pb <= w by {
                if i < m { assert(fs(*c, i) + pb <= fs(*c, m as int)); }
            }
        }
        let l = m + 1;
        let mut h = hi;
        if l < hi {
            let d = quot(w - s, pb, sh);
            if d < hi - l {
                proof {
                    lemma_quot((w - s) as int, pb as int, d as int);
                    lemma_above(*c, w as int, m as int, d as int);
                }
                h = l + d;
            }
        }
        Some((l, h))
    } else {
        None
    }
}

/// The from-space page that holds the tagged word `w`, or `nf`: the
/// contract of `space::find_page`. Out of line and cold: `find_page` calls
/// it only when the inline guess (`pguess`) did not hit.
#[inline(never)]
#[cold]
pub fn find_bracket(c: &Ctx, w: usize, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>) -> (r: usize)
    requires ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c),
    ensures
        r <= c.nf,
        r < c.nf ==> in_fpage(*c, r as int, w),
        r == c.nf ==> forall|i: int| 0 <= i < c.nf ==> !#[trigger] in_fpage(*c, i, w),
{
    let pb = page_bytes(c);
    let nf = c.nf;
    if nf == 0 {
        return 0;
    }
    // A word outside the heap: below the first page or above the last.
    let s0 = ftab_at(c, 0, Tracked(ftp));
    if w <= s0 {
        proof {
            assert forall|i: int| 0 <= i < c.nf implies !#[trigger] in_fpage(*c, i, w) by {
                if i > 0 { assert(fs(*c, 0) + pb <= fs(*c, i)); }
            }
        }
        return nf;
    }
    if w - s0 < pb {
        return 0;
    }
    let last = nf - 1;
    let sl = ftab_at(c, last, Tracked(ftp));
    if w > sl {
        if w - sl < pb {
            return last;
        }
        proof {
            assert forall|i: int| 0 <= i < c.nf implies !#[trigger] in_fpage(*c, i, w) by {
                if i < last { assert(fs(*c, i) + pb <= fs(*c, last as int)); }
            }
        }
        return nf;
    }
    // Page 0 lies below the word, the last page above it.
    let mut lo: usize = 1;
    let mut hi: usize = last;
    proof {
        assert forall|i: int| last <= i < c.nf implies w <= #[trigger] fs(*c, i) by {}
    }
    let sh = page_shift(pb);
    // Holes few (the address span exceeds the pages by at most a quarter):
    // the guess, then the guess from above. Else (several heaps
    // interleaved: the guesses do not converge) the binary search at once.
    if sh != 0 && lo < hi && quot(sl - s0, pb, sh) <= last + last / 4 {
        let g = quot(w - s0, pb, sh);
        if lo <= g && g < hi {
            let sg = ftab_at(c, g, Tracked(ftp));
            match narrow(c, w, pb, sh, g, sg, lo, hi) {
                None => { return g; }
                Some((l, h)) => { lo = l; hi = h; }
            }
            if lo < hi && lo < g {
                let m = lo;
                let sm = ftab_at(c, m, Tracked(ftp));
                match narrow(c, w, pb, sh, m, sm, lo, hi) {
                    None => { return m; }
                    Some((l, h)) => { lo = l; hi = h; }
                }
            }
        }
    }
    // The rest of the bracket: the binary search.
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

/// The inline part of `find_page` with `page-bracket`: the guess (as
/// `pguess::guess_page`), and a word it does not place decided where that
/// is cheap: below page 0, or above the last page. `(r, lo, hi)`: `r <= nf`
/// is the answer (the contract of `find_page`); else the word's page, if
/// any, is in `lo..hi`, the bracket the binary search starts from (`hi`
/// the guessed page when that lies above the word).
#[inline(always)]
pub fn guess_decide(c: &Ctx, w: usize, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>) -> (r: (usize, usize, usize))
    requires ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), c.nf >= 1,
    ensures
        r.0 <= c.nf ==> (r.0 < c.nf ==> in_fpage(*c, r.0 as int, w))
            && (r.0 == c.nf ==> forall|i: int| 0 <= i < c.nf ==> !#[trigger] in_fpage(*c, i, w)),
        r.0 > c.nf ==> r.1 <= r.2 <= c.nf
            && (forall|i: int| 0 <= i < r.1 ==> #[trigger] fs(*c, i) + pbytes(*c) <= w)
            && (forall|i: int| r.2 <= i < c.nf ==> w <= #[trigger] fs(*c, i)),
{
    let pb = page_bytes(c);
    let nf = c.nf;
    let s0 = ftab_at(c, 0, Tracked(ftp));
    if w <= s0 {
        proof {
            assert forall|i: int| 0 <= i < c.nf implies !#[trigger] in_fpage(*c, i, w) by {
                if i > 0 { assert(fs(*c, 0) + pb <= fs(*c, i)); }
            }
        }
        return (nf, 0, 0);
    }
    let g = crate::pshift::page_index(w - s0, pb);
    proof { lemma_quot((w - s0) as int, pb as int, g as int); }
    if g < nf {
        let s = ftab_at(c, g, Tracked(ftp));
        if w > s && w - s < pb {
            return (g, 0, 0);
        }
        proof {
            lemma_spread(*c, 0, g as int);
            assert(w <= s);
            assert(g >= 1);
            assert(g * pb >= pb) by (nonlinear_arith) requires g >= 1, pb >= 0;
            assert forall|i: int| g <= i < c.nf implies w <= #[trigger] fs(*c, i) by {
                if i > g { assert(fs(*c, g as int) + pb <= fs(*c, i)); }
            }
        }
        return (nf + 1, 1, g);
    }
    let last = nf - 1;
    let sl = ftab_at(c, last, Tracked(ftp));
    if w > sl {
        if w - sl < pb {
            return (last, 0, 0);
        }
        proof {
            assert forall|i: int| 0 <= i < c.nf implies !#[trigger] in_fpage(*c, i, w) by {
                if i < last { assert(fs(*c, i) + pb <= fs(*c, last as int)); }
            }
        }
        return (nf, 0, 0);
    }
    proof {
        assert(g * pb >= pb) by (nonlinear_arith) requires g >= 1, pb >= 0;
    }
    (nf + 1, 1, last)
}

} // verus!
