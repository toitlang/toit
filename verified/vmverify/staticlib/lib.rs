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

//! The one Rust static library the VM links (Cargo.toml): no code of its
//! own. It links toit_vmverify, whose C entry points (and those of the
//! verified core) are the library's exported symbols.

#![no_std]

extern crate toit_vmverify;

// The in-place collector of sandboxed heaps (feature `sandbox-gc`): its C
// entry `toit_gc_collect_inplace` (verified/gc/src/entry.rs).
#[cfg(feature = "sandbox-gc")]
extern crate toit_gc;
