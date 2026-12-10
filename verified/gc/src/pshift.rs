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

//! The page index of the O(1) page guess without a division (crate feature
//! `page-shift`, hosts; PAUSE.md section 4): `pguess::guess_page` divides
//! a byte distance by the page size for every reference the marker, the
//! update and the slide follow, and a division costs 10-40 cycles. The
//! page sizes of the builds are powers of two, so the quotient is a shift;
//! other sizes divide as before. The result is the quotient exactly.

use vstd::prelude::*;

verus! {

/// `d / pb`: a shift for 32 kB and 4 kB pages, else the division.
#[inline(always)]
pub fn page_index(d: usize, pb: usize) -> (g: usize)
    requires pb > 0,
    ensures g == d / pb,
{
    if pb == 32768 {
        proof { assert(d >> 15usize == d / 32768usize) by (bit_vector); }
        d >> 15
    } else if pb == 4096 {
        proof { assert(d >> 12usize == d / 4096usize) by (bit_vector); }
        d >> 12
    } else {
        d / pb
    }
}

} // verus!
