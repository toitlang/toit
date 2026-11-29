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

//! Fixture: the gc crate (verified/gc), the shapes of its escape hatches:
//! one global layout declaration per word size, a derivation point
//! (`#[verifier::external_body]`, the path form) with two `assume_new` on
//! one line (occurrences, not lines, are counted: one entry lists 2 and
//! passes, the other lists 1 and fails), and a no_mangle C entry outside
//! `verus!` (a plain Rust item). The bridge module is behind a plain cfg
//! (not a Verus cfg: no hatch).

#![no_std]

use vstd::prelude::*;

#[cfg(toit_gc_bridge)]
pub mod bridge;

verus! {

#[cfg(target_pointer_width = "64")]
global size_of usize == 8;
#[cfg(target_pointer_width = "32")]
global size_of usize == 4;

pub struct Derived {
    pub h: Ghost<int>,
    pub st: Tracked<int>,
}

#[verifier::external_body]
fn derive() -> (d: Derived)
    ensures d.h@ == 0,
{
    Derived { h: Ghost::assume_new(), st: Tracked::assume_new() }
}

#[verifier::external_body]
fn derive_miscounted() -> (d: Derived)
    ensures d.h@ == 1,
{
    Derived { h: Ghost::assume_new(), st: Tracked::assume_new() }
}

pub fn collect_inplace() -> (tn: usize) {
    let d = derive();
    0
}

} // verus!

#[no_mangle]
pub extern "C" fn toit_gc_collect_inplace() -> usize {
    collect_inplace()
}
