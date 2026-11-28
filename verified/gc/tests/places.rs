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

//! Tests of the placement phase of the in-place collector (src/places.rs)
//! and of the popcount it uses (src/pop.rs).

use toit_gc::pop::popcount_below;

#[test]
fn popcount_below_matches_count_ones() {
    let mut x: u64 = 0x9e37_79b9_7f4a_7c15;
    let mut words: Vec<u32> = vec![0, 1, 0x8000_0000, 0xffff_ffff, 0x5555_5555, 0xaaaa_aaaa, 0x0f0f_0f0f];
    for _ in 0..2000 {
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        words.push((x.wrapping_mul(0x2545_f491_4f6c_dd1d) >> 32) as u32);
    }
    for &w in &words {
        for b in 0..=32u32 {
            let want = if b == 32 { w.count_ones() } else { (w & ((1u32 << b) - 1)).count_ones() };
            assert_eq!(popcount_below(w, b), want, "word {:#x} below {}", w, b);
        }
    }
}
