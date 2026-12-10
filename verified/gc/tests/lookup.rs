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

//! Tests of the page lookups (src/space.rs `find_page`, src/pbracket.rs
//! `find_bracket`) against a linear scan, on page tables with the layouts
//! measured on hosts (LOOKUP.md): contiguous, scattered one-page holes,
//! runs of several heaps interleaved, and far-apart clusters.

use toit_gc::model::Ctx;
use toit_gc::pbracket::find_bracket;
use toit_gc::space::find_page;
use vstd::prelude::*;

const W: usize = std::mem::size_of::<usize>();

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        self.0 ^= self.0 >> 12;
        self.0 ^= self.0 << 25;
        self.0 ^= self.0 >> 27;
        self.0.wrapping_mul(0x2545_f491_4f6c_dd1d)
    }
    fn below(&mut self, n: u64) -> u64 {
        self.next() % n
    }
}

fn ctx(ftab: &mut Vec<usize>, pw: usize, fused: &mut Vec<usize>, cb: &mut Vec<u16>) -> Ctx {
    Ctx { base: ftab.as_mut_ptr(), ftab: ftab.as_mut_ptr(), nf: ftab.len(), pw, ctab: cb.as_mut_ptr(), ncls: cb.len(), sw: 4,
          null: 1, nullid: Ghost::assume_new(), fused: fused.as_mut_ptr(), tail: false, smin: usize::MAX,
          map_cid: 0, list_cid: 0, tomb_cid: 0, large_cid: 0, fss: Ghost::assume_new(), cbs: Ghost::assume_new() }
}

/// A page table of `n` pages of `pb` bytes from `base`: before page `i`
/// a gap of `gap(i)` pages.
fn table(n: usize, pb: usize, base: usize, mut gap: impl FnMut(usize) -> usize) -> Vec<usize> {
    let mut t = Vec::with_capacity(n);
    let mut a = base;
    for i in 0..n {
        a += gap(i) * pb;
        t.push(a);
        a += pb;
    }
    t
}

fn check(mut t: Vec<usize>, pw: usize, rng: &mut Rng, words: usize) {
    let pb = pw * W;
    let mut fused = vec![0usize; t.len().max(1)];
    let mut cb = vec![0u16; 1];
    let first = t.first().copied().unwrap_or(0);
    let last = t.last().copied().unwrap_or(0);
    let lin = |t: &Vec<usize>, w: usize| t.iter().position(|&s| s < w && w < s + pb).unwrap_or(t.len());
    let probe_words: Vec<usize> = (0..words)
        .map(|k| match k % 4 {
            // A word in a random page.
            0 if !t.is_empty() => t[rng.below(t.len() as u64) as usize] + 1 + W * rng.below(pw as u64 - 1) as usize,
            // Anywhere in the span and a bit around it.
            _ => (first.saturating_sub(4 * pb)) + rng.below((last - first + 8 * pb) as u64) as usize,
        })
        .chain([0, 1, first, first + 1, first + pb - 1, first + pb, last, last + 1, last + pb - 1, last + pb, last + pb + 1, usize::MAX])
        .collect();
    let c = ctx(&mut t, pw, &mut fused, &mut cb);
    for &w in &probe_words {
        let want = lin(&t, w);
        if !t.is_empty() {
            // find_bracket requires a page (find_page calls it only then).
            assert_eq!(find_bracket(&c, w, Tracked::assume_new()), want, "find_bracket word {:#x}", w);
        }
        assert_eq!(find_page(&c, w, Tracked::assume_new()), want, "find_page word {:#x}", w);
    }
}

#[test]
fn lookups_match_a_linear_scan() {
    let mut rng = Rng(0x9e37_79b9_7f4a_7c15);
    for &pw in &[4096 / W, 32768 / W, 1000] {
        let pb = pw * W;
        let base = 0x10_0000 * W;
        for &n in &[0usize, 1, 2, 3, 17, 271, 4228] {
            // Contiguous.
            check(table(n, pb, base, |_| 0), pw, &mut rng, 2000);
            // Scattered one-page holes (about 1 in 20 pages).
            let mut r2 = Rng(n as u64 + 7);
            check(table(n, pb, base, |_| if r2.below(20) == 0 { 1 } else { 0 }), pw, &mut rng, 2000);
            // Runs of 1-30 pages with gaps of 1-100 pages (heaps interleaved).
            let mut r3 = Rng(n as u64 + 11);
            let mut left = 0;
            check(table(n, pb, base, |_| if left == 0 { left = 1 + r3.below(30) as usize; 1 + r3.below(100) as usize } else { left -= 1; 0 }),
                  pw, &mut rng, 2000);
            // Two far-apart clusters (on 64-bit farther than the interpolation
            // multiplies: it halves).
            let far = if W == 8 { 1 << 20 } else { 1 << 12 };
            check(table(n, pb, base, |i| if i == n / 2 { far } else { 0 }), pw, &mut rng, 2000);
        }
    }
}
