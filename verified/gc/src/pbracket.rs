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
//! The probes: first page 0, then the end of the bracket on the side the
//! last probe excluded: after a probe below the word its high end (the page
//! the word is in if the pages from that probe on are contiguous: the
//! second probe is the guess, `pguess`), after one above it its low end
//! (the same guess from above: a run of holes costs one probe). After
//! `PROBES` probes the rest of the bracket is binary-searched. The choice
//! of the probe is only a heuristic: every probe is in the bracket, and the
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

/// Probes at the bracket's ends before the binary search.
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
    let mut lo: usize = 0;
    let mut hi: usize = c.nf;
    // The side of the next probe: the bracket's low end after a probe
    // above the word (and first), else its high end.
    let mut up = true;
    let mut k: usize = 0;
    // Page 0's start once probed (0 before).
    let mut s0: usize = 0;
    while lo < hi && k < PROBES
        invariant
            ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), pb == pbytes(*c),
            lo <= hi <= c.nf,
            forall|i: int| 0 <= i < lo ==> #[trigger] fs(*c, i) + pb <= w,
            forall|i: int| hi <= i < c.nf ==> w <= #[trigger] fs(*c, i),
        decreases hi - lo,
    {
        k += 1;
        let mid = if up { lo } else { hi - 1 };
        let s = ftab_at(c, mid, Tracked(ftp));
        if mid == 0 {
            s0 = s;
        }
        if w <= s {
            // Dense holes below this page (more than a fifth of the address
            // span from page 0: several heaps interleaved), the guesses do
            // not converge: binary search at once.
            if s > s0 && crate::pshift::page_index(s - s0, pb) > mid + mid / 4 {
                k = PROBES;
            }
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
            up = true;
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
            up = false;
        } else {
            return mid;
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

} // verus!
