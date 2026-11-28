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

//! Population count of a 32-bit mark word below a bit position (the
//! in-place collector's `place`: the number of live words before an object
//! within its 32-word line).
//!
//! `pop_below(x, b)` is the specification: the number of set bits of `x`
//! below position `b`, a recursion over the bits (`mark::bit`).
//! `popcount_below` is the executable version, the usual branch-free
//! sideways addition of the masked word; `lemma_pop_full` proves the
//! sideways addition equal to the specification (one bit-vector
//! equation), `lemma_pop_masked` the mask equal to "below `b`".

use vstd::prelude::*;
use crate::mark::*;

verus! {

/// The number of set bits of `x` below position `b` (all of them for
/// `b >= 32`).
pub open spec fn pop_below(x: u32, b: int) -> int
    decreases b,
{
    if b <= 0 { 0 } else { pop_below(x, b - 1) + (if bit(x, b - 1) { 1int } else { 0int }) }
}

/// Bit `k` of `x` as a number.
pub open spec fn tb(x: u32, k: u32) -> u32 { (x >> k) & 1u32 }

/// The sum of the first `n` bits as numbers.
pub open spec fn bsum(x: u32, n: int) -> int
    decreases n,
{
    if n <= 0 { 0 } else { bsum(x, n - 1) + (tb(x, (n - 1) as u32) as int) }
}

proof fn lemma_tb_le1(x: u32, k: u32)
    requires k < 32,
    ensures tb(x, k) <= 1, (tb(x, k) == 1u32) == bit(x, k as int),
{
    assert(tb(x, k) <= 1u32) by (bit_vector);
}

pub proof fn lemma_bsum_pop(x: u32, n: int)
    requires 0 <= n <= 32,
    ensures bsum(x, n) == pop_below(x, n),
    decreases n,
{
    if n > 0 {
        lemma_bsum_pop(x, n - 1);
        lemma_tb_le1(x, (n - 1) as u32);
    }
}

/// The sideways addition, with wrapping operations as in the bit-vector
/// reading.
pub open spec fn swar(x: u32) -> u32 {
    let a = (x - ((x >> 1u32) & 0x55555555u32)) as u32;
    let b = ((a & 0x33333333u32) + ((a >> 2u32) & 0x33333333u32)) as u32;
    let c = (((b + (b >> 4u32)) as u32) & 0x0f0f0f0fu32) as u32;
    let d = (c + (c >> 8u32)) as u32;
    let e = (d + (d >> 16u32)) as u32;
    (e & 0x3fu32) as u32
}

proof fn lemma_swar_sum(x: u32)
    ensures
        swar(x) == (((x >> 0u32) & 1u32) + ((x >> 1u32) & 1u32) + ((x >> 2u32) & 1u32) + ((x >> 3u32) & 1u32)
          + ((x >> 4u32) & 1u32) + ((x >> 5u32) & 1u32) + ((x >> 6u32) & 1u32) + ((x >> 7u32) & 1u32)
          + ((x >> 8u32) & 1u32) + ((x >> 9u32) & 1u32) + ((x >> 10u32) & 1u32) + ((x >> 11u32) & 1u32)
          + ((x >> 12u32) & 1u32) + ((x >> 13u32) & 1u32) + ((x >> 14u32) & 1u32) + ((x >> 15u32) & 1u32)
          + ((x >> 16u32) & 1u32) + ((x >> 17u32) & 1u32) + ((x >> 18u32) & 1u32) + ((x >> 19u32) & 1u32)
          + ((x >> 20u32) & 1u32) + ((x >> 21u32) & 1u32) + ((x >> 22u32) & 1u32) + ((x >> 23u32) & 1u32)
          + ((x >> 24u32) & 1u32) + ((x >> 25u32) & 1u32) + ((x >> 26u32) & 1u32) + ((x >> 27u32) & 1u32)
          + ((x >> 28u32) & 1u32) + ((x >> 29u32) & 1u32) + ((x >> 30u32) & 1u32) + ((x >> 31u32) & 1u32)) as u32,
{
    assert(swar(x) == (((x >> 0u32) & 1u32) + ((x >> 1u32) & 1u32) + ((x >> 2u32) & 1u32) + ((x >> 3u32) & 1u32)
          + ((x >> 4u32) & 1u32) + ((x >> 5u32) & 1u32) + ((x >> 6u32) & 1u32) + ((x >> 7u32) & 1u32)
          + ((x >> 8u32) & 1u32) + ((x >> 9u32) & 1u32) + ((x >> 10u32) & 1u32) + ((x >> 11u32) & 1u32)
          + ((x >> 12u32) & 1u32) + ((x >> 13u32) & 1u32) + ((x >> 14u32) & 1u32) + ((x >> 15u32) & 1u32)
          + ((x >> 16u32) & 1u32) + ((x >> 17u32) & 1u32) + ((x >> 18u32) & 1u32) + ((x >> 19u32) & 1u32)
          + ((x >> 20u32) & 1u32) + ((x >> 21u32) & 1u32) + ((x >> 22u32) & 1u32) + ((x >> 23u32) & 1u32)
          + ((x >> 24u32) & 1u32) + ((x >> 25u32) & 1u32) + ((x >> 26u32) & 1u32) + ((x >> 27u32) & 1u32)
          + ((x >> 28u32) & 1u32) + ((x >> 29u32) & 1u32) + ((x >> 30u32) & 1u32) + ((x >> 31u32) & 1u32)) as u32) by (bit_vector);
}

/// The sideways addition counts all 32 bits.
pub proof fn lemma_pop_full(x: u32)
    ensures swar(x) as int == pop_below(x, 32),
{
    lemma_swar_sum(x);
    lemma_bsum_pop(x, 32);
    reveal_with_fuel(bsum, 33);
    lemma_tb_all(x, 32);
}

proof fn lemma_tb_all(x: u32, n: int)
    requires 0 <= n <= 32,
    ensures forall|j: u32| j < n ==> #[trigger] tb(x, j) <= 1u32,
    decreases n,
{
    if n > 0 {
        lemma_tb_all(x, n - 1);
        lemma_tb_le1(x, (n - 1) as u32);
    }
}

/// Bit `k` of `x` masked below `b`.
proof fn lemma_bit_masked(x: u32, b: u32, k: u32)
    requires b < 32, k < 32,
    ensures ((x & (((1u32 << b) - 1u32) as u32)) >> k) & 1u32 == 1u32 <==> (k < b && (x >> k) & 1u32 == 1u32),
{
    assert(((x & (((1u32 << b) - 1u32) as u32)) >> k) & 1u32 == 1u32 <==> (k < b && (x >> k) & 1u32 == 1u32)) by (bit_vector)
        requires b < 32, k < 32;
}

/// Words agreeing on the bits below `b` have the same count below `b`.
pub proof fn lemma_pop_agree(x: u32, y: u32, b: int)
    requires b <= 32, forall|k: int| 0 <= k < b ==> bit(x, k) == bit(y, k),
    ensures pop_below(x, b) == pop_below(y, b),
    decreases b,
{
    if b > 0 {
        lemma_pop_agree(x, y, b - 1);
    }
}

/// Bounds of the count.
pub proof fn lemma_pop_bounds(x: u32, b: int)
    requires 0 <= b,
    ensures 0 <= pop_below(x, b) <= b,
    decreases b,
{
    if b > 0 { lemma_pop_bounds(x, b - 1); }
}

/// Counting over a range of set bits.
pub proof fn lemma_pop_set(x: u32, a: int, e: int)
    requires 0 <= a <= e <= 32, forall|k: int| a <= k < e ==> bit(x, k),
    ensures pop_below(x, e) == pop_below(x, a) + (e - a),
    decreases e,
{
    if e > a { lemma_pop_set(x, a, e - 1); }
}

/// Counting over a range of clear bits.
pub proof fn lemma_pop_clear(x: u32, a: int, e: int)
    requires 0 <= a <= e <= 32, forall|k: int| a <= k < e ==> !bit(x, k),
    ensures pop_below(x, e) == pop_below(x, a),
    decreases e,
{
    if e > a { lemma_pop_clear(x, a, e - 1); }
}

/// The mask of the bits below `b` keeps exactly the count below `b`.
pub proof fn lemma_pop_masked(x: u32, b: u32)
    requires b < 32,
    ensures pop_below(x & (((1u32 << b) - 1u32) as u32), 32) == pop_below(x, b as int),
{
    let y = x & (((1u32 << b) - 1u32) as u32);
    assert forall|k: int| 0 <= k < b implies bit(y, k) == bit(x, k) by {
        lemma_bit_masked(x, b, k as u32);
    }
    assert forall|k: int| b <= k < 32 implies !bit(y, k) by {
        lemma_bit_masked(x, b, k as u32);
    }
    lemma_pop_agree(y, x, b as int);
    lemma_pop_clear(y, b as int, 32);
}

/// The number of set bits of `x` below position `b`.
#[inline(always)]
pub fn popcount_below(x: u32, b: u32) -> (r: u32)
    requires b <= 32,
    ensures r as int == pop_below(x, b as int),
{
    proof { assert(b < 32 ==> (1u32 << b) >= 1u32) by (bit_vector); }
    let m: u32 = if b == 32 { x } else { x & ((1u32 << b) - 1u32) };
    proof {
        if b == 32 {
            assert(m == x);
        } else {
            lemma_pop_masked(x, b);
        }
        lemma_pop_full(m);
    }
    // The steps cannot overflow: each partial sum stays within its fields.
    let t1: u32 = (m >> 1) & 0x55555555u32;
    proof { assert(t1 <= m) by (bit_vector) requires t1 == (m >> 1u32) & 0x55555555u32; }
    let a: u32 = m - t1;
    let a1: u32 = a & 0x33333333u32;
    let a2: u32 = (a >> 2) & 0x33333333u32;
    proof {
        assert(a1 <= 0x33333333u32) by (bit_vector) requires a1 == a & 0x33333333u32;
        assert(a2 <= 0x33333333u32) by (bit_vector) requires a2 == (a >> 2u32) & 0x33333333u32;
    }
    let b2: u32 = a1 + a2;
    proof {
        assert(b2 <= 0x66666666u32);
        assert((b2 >> 4u32) <= 0x06666666u32) by (bit_vector) requires b2 <= 0x66666666u32;
    }
    let b4: u32 = b2 + (b2 >> 4);
    let c: u32 = b4 & 0x0f0f0f0fu32;
    proof {
        assert(c <= 0x0f0f0f0fu32) by (bit_vector) requires c == b4 & 0x0f0f0f0fu32;
        assert((c >> 8u32) <= 0x000f0f0fu32) by (bit_vector) requires c <= 0x0f0f0f0fu32;
    }
    let d: u32 = c + (c >> 8);
    proof {
        assert(d <= 0x0f1e1e1eu32);
        assert((d >> 16u32) <= 0x0f1eu32) by (bit_vector) requires d <= 0x0f1e1e1eu32;
    }
    let e: u32 = d + (d >> 16);
    let r = e & 0x3f;
    proof {
        assert(swar(m) == r);
    }
    r
}

} // verus!
