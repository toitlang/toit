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

//! The walk of the mark bits by whole words (crate feature `mark-scan`,
//! hosts; TIME.md): the next set bit of a mark word at or after bit `b` is
//! `b + (x >> b).trailing_zeros()` (one instruction on the hosts' targets)
//! instead of a loop over the bits one at a time. `mark::next_marked`
//! calls `next_marked_tz` when the feature is set; its contract is
//! `next_marked`'s, unchanged. The facts about `trailing_zeros` are vstd's
//! (`std_specs::bits`, as `count_leading_zeros` in the core crate);
//! nothing new is read or trusted.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::space::*;
use crate::mark::*;

verus! {

/// The bits of `x >> b` are the bits of `x` from `b` on, and `x >> b`
/// has no bit at or above `32 - b`.
pub proof fn lemma_shr_bit(x: u32, b: u32, j: u32)
    requires b < 32, j < 32,
    ensures
        b + j < 32 ==> (((x >> b) >> j) & 1u32 == 1u32 <==> (x >> (b + j)) & 1u32 == 1u32),
        b + j >= 32 ==> ((x >> b) >> j) & 1u32 == 0u32,
{
    assert(b + j < 32 ==> (((x >> b) >> j) & 1u32 == 1u32 <==> (x >> (b + j)) & 1u32 == 1u32)) by (bit_vector)
        requires b < 32u32, j < 32u32;
    assert(b + j >= 32 ==> ((x >> b) >> j) & 1u32 == 0u32) by (bit_vector)
        requires b < 32u32, j < 32u32;
}

/// The first set bit of `x` at or after `b` when `x >> b` is not zero:
/// `b + t` with `t = (x >> b).trailing_zeros()`, below 32; the bits from
/// `b` to it are clear.
pub proof fn lemma_next_bit(x: u32, b: u32, t: u32)
    requires b < 32, x >> b != 0u32, t == (x >> b).trailing_zeros(),
    ensures
        b + t < 32,
        bit(x, (b + t) as int),
        forall|j: int| b <= j < b + t ==> !#[trigger] bit(x, j),
{
    let y = x >> b;
    vstd::std_specs::bits::axiom_u32_trailing_zeros(y);
    assert(t < 32);
    assert((y >> t) & 1u32 == 1u32);
    lemma_shr_bit(x, b, t);
    assert(b + t < 32);
    assert forall|j: int| b <= j < b + t implies !#[trigger] bit(x, j) by {
        let jj = (j - b) as u32;
        assert((y >> jj) & 1u32 == 0u32);
        lemma_shr_bit(x, b, jj);
        assert((b + jj) as int == j);
    }
}

/// `mark::next_marked` by whole mark words: the first marked word of page
/// `pi` at or after `k0`, or `pw`.
pub fn next_marked_tz(c: &Ctx, m: &MCtx, pi: usize, ms: usize, k0: usize, Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>) -> (r: usize)
    requires
        ctx_ok(*c), mctx_ok(*c, *m), mshape(*c, *m, *mb), pi < c.nf, ms == m.mss@[pi as int], k0 <= c.pw,
    ensures
        k0 <= r <= c.pw,
        forall|q: int| k0 <= q < r ==> !#[trigger] mbit(*mb, pi as int, q),
        r < c.pw ==> mbit(*mb, pi as int, r as int),
{
    let mut k = k0;
    while k < c.pw
        invariant
            ctx_ok(*c), mctx_ok(*c, *m), mshape(*c, *m, *mb), pi < c.nf, ms == m.mss@[pi as int],
            k0 <= k <= c.pw,
            forall|q: int| k0 <= q < k ==> !#[trigger] mbit(*mb, pi as int, q),
        decreases c.pw - k,
    {
        let wi = k / 32;
        let b = (k % 32) as u32;
        proof {
            vstd::arithmetic::div_mod::lemma_fundamental_div_mod(k as int, 32);
            vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
            assert(wi < mwords(*c)) by (nonlinear_arith)
                requires k < c.pw, k == 32 * (k / 32) + k % 32, c.pw == 32 * (c.pw / 32) + c.pw % 32, c.pw % 32 == 0, 0 <= k % 32 < 32,
                    wi == k / 32, mwords(*c) == c.pw / 32;
            assert(mb.contains_key((pi as int, wi as int)));
            assert((wi + 1) * 32 <= c.pw) by (nonlinear_arith)
                requires wi < c.pw / 32, c.pw == 32 * (c.pw / 32) + c.pw % 32, c.pw % 32 == 0;
        }
        let p = mword_ptr(c, m, ms, wi, Ghost(pi as int));
        let x: u32 = *ptr_ref(p, Tracked(mb.tracked_borrow((pi as int, wi as int))));
        let y = x >> b;
        if y == 0 {
            proof {
                assert forall|q: int| k0 <= q < (wi + 1) * 32 implies !#[trigger] mbit(*mb, pi as int, q) by {
                    if q >= k {
                        lemma_word_of(k as int, q);
                        lemma_bits_zero(x, b, (q % 32) as u32);
                    }
                }
            }
            k = (wi + 1) * 32;
        } else {
            let t = y.trailing_zeros();
            proof {
                lemma_next_bit(x, b, t);
                assert(k + t < (wi + 1) * 32);
                assert forall|q: int| k0 <= q < k + t implies !#[trigger] mbit(*mb, pi as int, q) by {
                    if q >= k {
                        lemma_word_of(k as int, q);
                        assert(q % 32 == b + (q - k));
                    }
                }
                lemma_word_of(k as int, (k + t) as int);
                assert((k + t) % 32 == b + t);
            }
            return k + t as usize;
        }
    }
    k
}

/// The next set bit at or after bit `k0` of page `pi`, searched only below
/// `lim`: `lim` if there is none in `[k0, lim)`. `places::do_line` asks
/// only whether a line has a marked object, so on a sparse page (a minor
/// collection's young pages, GENSWEEP.md 6.3) it no longer reads the mark
/// words up to the next object for every empty line.
pub fn next_marked_lim(c: &Ctx, m: &MCtx, pi: usize, ms: usize, k0: usize, lim: usize,
                       Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>) -> (r: usize)
    requires
        ctx_ok(*c), mctx_ok(*c, *m), mshape(*c, *m, *mb), pi < c.nf, ms == m.mss@[pi as int], k0 <= lim <= c.pw,
    ensures
        k0 <= r <= lim,
        forall|q: int| k0 <= q < r ==> !#[trigger] mbit(*mb, pi as int, q),
        r < lim ==> mbit(*mb, pi as int, r as int),
{
    let mut k = k0;
    while k < lim
        invariant
            ctx_ok(*c), mctx_ok(*c, *m), mshape(*c, *m, *mb), pi < c.nf, ms == m.mss@[pi as int],
            k0 <= k <= lim, lim <= c.pw,
            forall|q: int| k0 <= q < k ==> !#[trigger] mbit(*mb, pi as int, q),
        decreases lim - k,
    {
        let wi = k / 32;
        let b = (k % 32) as u32;
        proof {
            vstd::arithmetic::div_mod::lemma_fundamental_div_mod(k as int, 32);
            vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
            assert(wi < mwords(*c)) by (nonlinear_arith)
                requires k < c.pw, k == 32 * (k / 32) + k % 32, c.pw == 32 * (c.pw / 32) + c.pw % 32, c.pw % 32 == 0, 0 <= k % 32 < 32,
                    wi == k / 32, mwords(*c) == c.pw / 32;
            assert(mb.contains_key((pi as int, wi as int)));
            assert((wi + 1) * 32 <= c.pw) by (nonlinear_arith)
                requires wi < c.pw / 32, c.pw == 32 * (c.pw / 32) + c.pw % 32, c.pw % 32 == 0;
        }
        let p = mword_ptr(c, m, ms, wi, Ghost(pi as int));
        let x: u32 = *ptr_ref(p, Tracked(mb.tracked_borrow((pi as int, wi as int))));
        let y = x >> b;
        if y == 0 {
            proof {
                assert forall|q: int| k0 <= q < (wi + 1) * 32 implies !#[trigger] mbit(*mb, pi as int, q) by {
                    if q >= k {
                        lemma_word_of(k as int, q);
                        lemma_bits_zero(x, b, (q % 32) as u32);
                    }
                }
            }
            let nk = (wi + 1) * 32;
            k = if nk < lim { nk } else { lim };
        } else {
            let t = y.trailing_zeros();
            proof {
                lemma_next_bit(x, b, t);
                assert(k + t < (wi + 1) * 32);
                assert forall|q: int| k0 <= q < k + t implies !#[trigger] mbit(*mb, pi as int, q) by {
                    if q >= k {
                        lemma_word_of(k as int, q);
                        assert(q % 32 == b + (q - k));
                    }
                }
                lemma_word_of(k as int, (k + t) as int);
                assert((k + t) % 32 == b + t);
            }
            let r = k + t as usize;
            return if r < lim { r } else { lim };
        }
    }
    k
}

} // verus!
