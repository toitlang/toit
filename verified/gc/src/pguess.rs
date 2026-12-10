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

//! The O(1) page lookup (SWEEP.md section 8): the page that would hold a
//! word if the heap's pages were contiguous from the first one, checked
//! against the page table. A heap's pages are sorted by address (checked,
//! `space::check_ftab`) and, on the measured hosts, contiguous, so the
//! guess hits; when it misses, `space::find_page` goes on with its binary
//! search. Nothing is trusted: the guess is only an index, and the answer
//! is the table's.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::space::*;

verus! {

/// The page that holds the tagged word `w` if the pages are contiguous
/// from the first: a page index whose page holds `w`, or `nf` (no claim).
#[inline(always)]
pub fn guess_page(c: &Ctx, w: usize, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>) -> (r: usize)
    requires ctx_ok(*c), ftab_ok(*c, *ftp), c.nf >= 1,
    ensures r <= c.nf, r < c.nf ==> in_fpage(*c, r as int, w),
{
    let pb = page_bytes(c);
    let s0 = ftab_at(c, 0, Tracked(ftp));
    if w <= s0 {
        return c.nf;
    }
    // With the crate feature `page-shift` (hosts): the same quotient by a
    // shift (`pshift::page_index`).
    #[cfg(not(feature = "page-shift"))]
    let g = (w - s0) / pb;
    #[cfg(feature = "page-shift")]
    let g = crate::pshift::page_index(w - s0, pb);
    if g >= c.nf {
        return c.nf;
    }
    let s = ftab_at(c, g, Tracked(ftp));
    if w > s && w - s < pb {
        g
    } else {
        c.nf
    }
}

} // verus!
