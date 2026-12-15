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

//! The placement phase of the in-place collector (README section 16, step
//! 2): where each marked object goes.
//!
//! The specification (this first part of the file) is purely ghost. The
//! heap's pages, in table order, are cut into lines of 32 words. The
//! marked objects START in lines; the objects that start in one line go to
//! one destination page, contiguously, in address order (a "block").
//! Blocks are placed by next fit: the cursor `(dp, cur)` (destination page,
//! word offset) starts at the first page's first word; the block of a line
//! whose objects total `t` words goes at the cursor if it fits below the
//! page's capacity (`pw - 1` words: the last word is the chunk-end
//! sentinel), else at the start of the next page. `pst(n)` is the cursor
//! before line `n` (lines numbered page by page); `dest_u(j)` the
//! destination of marked object `j` in linear words (`page * pw +
//! offset`); `place_spec(j)` the same as (page, offset).
//!
//! Proved here (for any marking of from-space objects, `pl_ok`):
//! (i) the destination ranges of different marked objects are disjoint,
//! (ii) each lies in one page of the heap, within its capacity,
//! (iii) no destination is later than its object (page index smaller, or
//! the same page and the offset not larger),
//! (iv) the order of the objects is kept.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::copy::*;
use crate::mark::*;
use crate::pop::*;
use crate::dest::*;

verus! {

/// Lines per page.
pub open spec fn nl(c: Ctx) -> int { c.pw as int / 32 }

/// Words an object may use of a page.
pub open spec fn cap(c: Ctx) -> int { c.pw as int - 1 }

/// What the placement needs: the context, a well-formed heap, a marking of
/// from-space objects.
pub open spec fn pl_ok(c: Ctx, h: H, mk: Mk) -> bool {
    &&& ctx_ok(c)
    &&& c.pw % 32 == 0
    &&& heap_ok(c, h)
    &&& mbk_ok(h, mk)
}

pub proof fn lemma_marked_from(h: H, mk: Mk, j: int)
    requires mbk_ok(h, mk), marked(mk, j),
    ensures from(h, j),
{
    assert(from(h, mk.order[mk.pos[j]]));
}

// ---------------------------------------------------------------------------
// The marked objects by location.

/// A marked object starts at word `k` of page `p`.
pub open spec fn mstart(h: H, mk: Mk, p: int, k: int) -> bool {
    exists|j: int| #[trigger] marked(mk, j) && from(h, j) && h.loc[j] == (p, k)
}

/// The marked object that starts at word `k` of page `p`.
pub open spec fn oat(h: H, mk: Mk, p: int, k: int) -> int {
    choose|j: int| #[trigger] marked(mk, j) && from(h, j) && h.loc[j] == (p, k)
}

/// The size of the marked object that starts at (`p`, `k`), 0 if none.
pub open spec fn ssz(h: H, mk: Mk, p: int, k: int) -> int {
    if mstart(h, mk, p, k) { size(h, oat(h, mk, p, k)) } else { 0 }
}

/// The words of the marked objects that start in `b .. b + n` of page `p`.
pub open spec fn lsum(h: H, mk: Mk, p: int, b: int, n: int) -> int
    decreases n,
{
    if n <= 0 { 0 } else { lsum(h, mk, p, b, n - 1) + ssz(h, mk, p, b + n - 1) }
}

pub proof fn lemma_ssz(c: Ctx, h: H, mk: Mk, p: int, k: int)
    requires pl_ok(c, h, mk),
    ensures
        ssz(h, mk, p, k) >= 0,
        ssz(h, mk, p, k) > 0 ==> exists|j: int| #[trigger] marked(mk, j) && from(h, j) && h.loc[j] == (p, k)
            && size(h, j) == ssz(h, mk, p, k) && 0 <= p < c.nf && 0 <= k && k + ssz(h, mk, p, k) <= cap(c),
{
    if mstart(h, mk, p, k) {
        let j = oat(h, mk, p, k);
        lemma_marked_from(h, mk, j);
        lemma_from_obj(c, h, j);
        assert(marked(mk, j) && from(h, j) && h.loc[j] == (p, k));
    }
}

/// The size recorded at a marked object's location is its size.
pub proof fn lemma_ssz_of(c: Ctx, h: H, mk: Mk, j: int)
    requires pl_ok(c, h, mk), marked(mk, j),
    ensures
        from(h, j), mstart(h, mk, fpg(h, j), foff(h, j)), oat(h, mk, fpg(h, j), foff(h, j)) == j,
        ssz(h, mk, fpg(h, j), foff(h, j)) == size(h, j), size(h, j) >= 1,
        0 <= fpg(h, j) < c.nf, 0 <= foff(h, j), foff(h, j) + size(h, j) <= cap(c),
{
    lemma_marked_from(h, mk, j);
    lemma_from_obj(c, h, j);
    let p = fpg(h, j);
    let k = foff(h, j);
    assert(marked(mk, j) && from(h, j) && h.loc[j] == (p, k));
    let j2 = oat(h, mk, p, k);
    lemma_marked_from(h, mk, j2);
    lemma_one_obj(c, h, j, j2);
}

/// Two marked objects in one page: the earlier ends before the later starts.
pub proof fn lemma_ssz_dis(c: Ctx, h: H, mk: Mk, p: int, k1: int, k2: int)
    requires pl_ok(c, h, mk), k1 < k2, ssz(h, mk, p, k1) > 0, ssz(h, mk, p, k2) > 0,
    ensures k1 + ssz(h, mk, p, k1) <= k2,
{
    lemma_ssz(c, h, mk, p, k1);
    lemma_ssz(c, h, mk, p, k2);
    let j1 = choose|j: int| #[trigger] marked(mk, j) && from(h, j) && h.loc[j] == (p, k1)
            && size(h, j) == ssz(h, mk, p, k1) && 0 <= p < c.nf && 0 <= k1 && k1 + ssz(h, mk, p, k1) <= cap(c);
    let j2 = choose|j: int| #[trigger] marked(mk, j) && from(h, j) && h.loc[j] == (p, k2)
            && size(h, j) == ssz(h, mk, p, k2) && 0 <= p < c.nf && 0 <= k2 && k2 + ssz(h, mk, p, k2) <= cap(c);
    assert(j1 != j2);
    assert(fdisjoint(h, j1, j2));
}

pub proof fn lemma_lsum_nonneg(c: Ctx, h: H, mk: Mk, p: int, b: int, n: int)
    requires pl_ok(c, h, mk),
    ensures lsum(h, mk, p, b, n) >= 0,
    decreases n,
{
    if n > 0 {
        lemma_lsum_nonneg(c, h, mk, p, b, n - 1);
        lemma_ssz(c, h, mk, p, b + n - 1);
    }
}

/// The sum splits.
pub proof fn lemma_lsum_split(h: H, mk: Mk, p: int, b: int, m: int, r: int)
    requires m >= 0, r >= 0,
    ensures lsum(h, mk, p, b, m + r) == lsum(h, mk, p, b, m) + lsum(h, mk, p, b + m, r),
    decreases r,
{
    if r > 0 {
        lemma_lsum_split(h, mk, p, b, m, r - 1);
    }
}

/// A positive sum has a term.
pub proof fn lemma_lsum_pos(c: Ctx, h: H, mk: Mk, p: int, b: int, n: int)
    requires pl_ok(c, h, mk), lsum(h, mk, p, b, n) > 0,
    ensures exists|k: int| b <= k < b + n && #[trigger] ssz(h, mk, p, k) > 0,
    decreases n,
{
    if n > 0 {
        lemma_lsum_nonneg(c, h, mk, p, b, n - 1);
        lemma_ssz(c, h, mk, p, b + n - 1);
        if ssz(h, mk, p, b + n - 1) > 0 {
            assert(ssz(h, mk, p, b + n - 1) > 0);
        } else {
            lemma_lsum_pos(c, h, mk, p, b, n - 1);
        }
    }
}

/// THE SUM BOUND. The objects starting in `b .. b + n`, laid contiguously
/// from a cursor `c0` that is not above any of their starts, end at or
/// below any `x` that they all end at or below.
pub proof fn lemma_ls(c: Ctx, h: H, mk: Mk, p: int, b: int, n: int, c0: int, x: int)
    requires
        pl_ok(c, h, mk), n >= 0,
        forall|k: int| b <= k < b + n && #[trigger] ssz(h, mk, p, k) > 0 ==> c0 <= k && k + ssz(h, mk, p, k) <= x,
    ensures
        lsum(h, mk, p, b, n) == 0 || c0 + lsum(h, mk, p, b, n) <= x,
    decreases n,
{
    if n > 0 {
        let k = b + n - 1;
        lemma_ssz(c, h, mk, p, k);
        if ssz(h, mk, p, k) > 0 {
            assert forall|k2: int| b <= k2 < b + n - 1 && #[trigger] ssz(h, mk, p, k2) > 0 implies
                c0 <= k2 && k2 + ssz(h, mk, p, k2) <= k by {
                lemma_ssz_dis(c, h, mk, p, k2, k);
            }
            lemma_ls(c, h, mk, p, b, n - 1, c0, k);
            lemma_lsum_nonneg(c, h, mk, p, b, n - 1);
        } else {
            lemma_ls(c, h, mk, p, b, n - 1, c0, x);
        }
    }
}

// ---------------------------------------------------------------------------
// Lines and the cursor.

pub open spec fn pwi(c: Ctx) -> int { c.pw as int }

/// The words of the marked objects that start in line `n` (lines numbered
/// page by page).
pub open spec fn lt(c: Ctx, h: H, mk: Mk, n: int) -> int {
    lsum(h, mk, n / nl(c), 32 * (n % nl(c)), 32)
}

/// The cursor (destination page, word offset in it) before line `n`.
pub open spec fn pst(c: Ctx, h: H, mk: Mk, n: int) -> (int, int)
    decreases n,
{
    if n <= 0 {
        (0, 0)
    } else {
        let s = pst(c, h, mk, n - 1);
        let t = lt(c, h, mk, n - 1);
        if t == 0 { s } else if s.1 + t <= cap(c) { (s.0, s.1 + t) } else { (s.0 + 1, t) }
    }
}

/// The cursor in linear words.
pub open spec fn upst(c: Ctx, h: H, mk: Mk, n: int) -> int {
    pst(c, h, mk, n).0 * pwi(c) + pst(c, h, mk, n).1
}

/// Where the block of line `n` starts (linear words): at the cursor if it
/// fits, else at the start of the next page.
pub open spec fn bstart(c: Ctx, h: H, mk: Mk, n: int) -> int {
    let s = pst(c, h, mk, n);
    if s.1 + lt(c, h, mk, n) <= cap(c) { s.0 * pwi(c) + s.1 } else { (s.0 + 1) * pwi(c) }
}

/// The position of from-space object `j` in linear words.
pub open spec fn src_u(c: Ctx, h: H, j: int) -> int { fpg(h, j) * pwi(c) + foff(h, j) }

/// The line object `j` starts in.
pub open spec fn lid(c: Ctx, h: H, j: int) -> int { fpg(h, j) * nl(c) + foff(h, j) / 32 }

/// The destination of marked object `j`, in linear words.
pub open spec fn dest_u(c: Ctx, h: H, mk: Mk, j: int) -> int {
    bstart(c, h, mk, lid(c, h, j)) + lsum(h, mk, fpg(h, j), 32 * (foff(h, j) / 32), foff(h, j) % 32)
}

/// THE PLACEMENT: the destination page and word offset of marked object `j`.
pub open spec fn place_spec(c: Ctx, h: H, mk: Mk, j: int) -> (int, int) {
    (dest_u(c, h, mk, j) / pwi(c), dest_u(c, h, mk, j) % pwi(c))
}

proof fn lemma_mul_le(a: int, b: int, m: int)
    requires a <= b, m >= 0,
    ensures a * m <= b * m,
{
    assert(a * m <= b * m) by (nonlinear_arith) requires a <= b, m >= 0;
}

/// Linear positions: the page is not above, and on equal pages the offset.
pub proof fn lemma_lin(dp: int, cur: int, p: int, k: int, pw: int)
    requires pw > 0, 0 <= cur < pw, 0 <= k < pw, dp * pw + cur <= p * pw + k,
    ensures dp <= p, dp == p ==> cur <= k,
{
    if dp > p {
        lemma_mul_le(p + 1, dp, pw);
        assert((p + 1) * pw == p * pw + pw) by (nonlinear_arith);
    }
}

/// A later page starts above every position of an earlier one.
proof fn lemma_lin_lt(p: int, p2: int, x: int, pw: int)
    requires pw > 0, p < p2, x < pw,
    ensures p * pw + x < p2 * pw,
{
    lemma_mul_le(p + 1, p2, pw);
    assert((p + 1) * pw == p * pw + pw) by (nonlinear_arith);
}

proof fn lemma_lid_cmp(nlv: int, p1: int, l1: int, p2: int, l2: int)
    requires nlv > 0, 0 <= l1 < nlv, 0 <= l2 < nlv, p1 * nlv + l1 < p2 * nlv + l2,
    ensures p1 < p2 || (p1 == p2 && l1 < l2),
{
    if p1 > p2 {
        lemma_lin_lt(p2, p1, l2, nlv);
    }
}

/// Line facts of a word offset.
pub proof fn lemma_line_bound(c: Ctx, k: int)
    requires ctx_ok(c), c.pw % 32 == 0, 0 <= k <= cap(c),
    ensures 0 <= k / 32 < nl(c), nl(c) >= 1, 32 * (k / 32) <= k, k < 32 * (k / 32) + 32, k % 32 == k - 32 * (k / 32),
{
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(k, 32);
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
    assert(k / 32 < c.pw as int / 32) by (nonlinear_arith)
        requires k == 32 * (k / 32) + k % 32, 0 <= k % 32 < 32, c.pw as int == 32 * (c.pw as int / 32), k <= c.pw as int - 1;
}

/// Splitting a line number.
pub proof fn lemma_line_split(c: Ctx, n: int)
    requires ctx_ok(c), c.pw % 32 == 0, n >= 0,
    ensures
        n == (n / nl(c)) * nl(c) + n % nl(c), 0 <= n % nl(c) < nl(c), n / nl(c) >= 0,
{
    assert(nl(c) >= 1) by {
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
    }
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(n, nl(c));
    assert(n / nl(c) >= 0) by (nonlinear_arith)
        requires n >= 0, nl(c) >= 1, n == nl(c) * (n / nl(c)) + n % nl(c), 0 <= n % nl(c) < nl(c);
}

/// A marked object's line number splits into its page and line.
pub proof fn lemma_lid_split(c: Ctx, h: H, mk: Mk, j: int)
    requires pl_ok(c, h, mk), marked(mk, j),
    ensures
        lid(c, h, j) / nl(c) == fpg(h, j), lid(c, h, j) % nl(c) == foff(h, j) / 32,
        lid(c, h, j) >= 0,
{
    lemma_ssz_of(c, h, mk, j);
    lemma_line_bound(c, foff(h, j));
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod_converse(lid(c, h, j), nl(c), fpg(h, j), foff(h, j) / 32);
    assert(lid(c, h, j) == nl(c) * fpg(h, j) + foff(h, j) / 32) by (nonlinear_arith)
        requires lid(c, h, j) == fpg(h, j) * nl(c) + foff(h, j) / 32;
    assert(lid(c, h, j) >= 0) by (nonlinear_arith)
        requires lid(c, h, j) == fpg(h, j) * nl(c) + foff(h, j) / 32, fpg(h, j) >= 0, nl(c) >= 1, foff(h, j) / 32 >= 0;
}

/// The cursor's page and offset before a line, and what it bounds: no
/// marked object in that line or after it lies before the cursor.
pub open spec fn pst_inv(c: Ctx, h: H, mk: Mk, n: int) -> bool {
    let s = pst(c, h, mk, n);
    &&& 0 <= s.0
    &&& 0 <= s.1 <= cap(c)
    &&& forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) >= n ==> upst(c, h, mk, n) <= src_u(c, h, j)
}

/// The marked objects that start in line `n` (page `p`, line `l`) and the
/// facts the step needs about the cursor before them.
proof fn lemma_line_objs(c: Ctx, h: H, mk: Mk, n: int, k: int)
    requires
        pl_ok(c, h, mk), n >= 0, pst_inv(c, h, mk, n),
        32 * (n % nl(c)) <= k < 32 * (n % nl(c)) + 32, ssz(h, mk, n / nl(c), k) > 0,
    ensures
        pst(c, h, mk, n).0 <= n / nl(c),
        pst(c, h, mk, n).0 == n / nl(c) ==> pst(c, h, mk, n).1 <= k,
        0 <= k, k + ssz(h, mk, n / nl(c), k) <= cap(c),
{
    let p = n / nl(c);
    let l = n % nl(c);
    lemma_line_split(c, n);
    lemma_ssz(c, h, mk, p, k);
    let j = choose|j: int| #[trigger] marked(mk, j) && from(h, j) && h.loc[j] == (p, k)
            && size(h, j) == ssz(h, mk, p, k) && 0 <= p < c.nf && 0 <= k && k + ssz(h, mk, p, k) <= cap(c);
    lemma_line_bound(c, k);
    assert(k / 32 == l) by (nonlinear_arith)
        requires 32 * l <= k < 32 * l + 32, 32 * (k / 32) <= k < 32 * (k / 32) + 32;
    assert(fpg(h, j) == p && foff(h, j) == k);
    assert(lid(c, h, j) == n);
    let s = pst(c, h, mk, n);
    assert(upst(c, h, mk, n) <= src_u(c, h, j));
    lemma_lin(s.0, s.1, p, k, pwi(c));
}

/// The sum bound for line `n`.
proof fn lemma_lt_le(c: Ctx, h: H, mk: Mk, n: int, c0: int, x: int)
    requires
        pl_ok(c, h, mk), n >= 0,
        forall|k: int| 32 * (n % nl(c)) <= k < 32 * (n % nl(c)) + 32 && #[trigger] ssz(h, mk, n / nl(c), k) > 0 ==>
            c0 <= k && k + ssz(h, mk, n / nl(c), k) <= x,
    ensures lt(c, h, mk, n) == 0 || c0 + lt(c, h, mk, n) <= x,
{
    lemma_ls(c, h, mk, n / nl(c), 32 * (n % nl(c)), 32, c0, x);
}

/// The line's objects all end before an object `k2` that starts after the
/// line, and are not below the cursor `c0`.
proof fn lemma_lt_before(c: Ctx, h: H, mk: Mk, n: int, c0: int, k2: int)
    requires
        pl_ok(c, h, mk), n >= 0,
        forall|k: int| 32 * (n % nl(c)) <= k < 32 * (n % nl(c)) + 32 && #[trigger] ssz(h, mk, n / nl(c), k) > 0 ==> c0 <= k,
        32 * (n % nl(c)) + 32 <= k2, ssz(h, mk, n / nl(c), k2) > 0,
    ensures lt(c, h, mk, n) == 0 || c0 + lt(c, h, mk, n) <= k2,
{
    let p = n / nl(c);
    let l = n % nl(c);
    assert forall|k: int| 32 * l <= k < 32 * l + 32 && #[trigger] ssz(h, mk, p, k) > 0 implies
        c0 <= k && k + ssz(h, mk, p, k) <= k2 by {
        lemma_ssz_dis(c, h, mk, p, k, k2);
    }
    lemma_lt_le(c, h, mk, n, c0, k2);
}

/// One line step keeps the cursor invariant.
proof fn lemma_pst_step(c: Ctx, h: H, mk: Mk, n: int)
    requires pl_ok(c, h, mk), n >= 0, pst_inv(c, h, mk, n),
    ensures pst_inv(c, h, mk, n + 1),
{
    let p = n / nl(c);
    let l = n % nl(c);
    let pw = pwi(c);
    lemma_line_split(c, n);
    let s = pst(c, h, mk, n);
    let t = lt(c, h, mk, n);
    assert(pst(c, h, mk, n + 1) == (if t == 0 { s } else if s.1 + t <= cap(c) { (s.0, s.1 + t) } else { (s.0 + 1, t) }));
    lemma_lsum_nonneg(c, h, mk, p, 32 * l, 32);
    assert forall|k: int| 32 * l <= k < 32 * l + 32 && #[trigger] ssz(h, mk, p, k) > 0 implies
        s.0 <= p && (s.0 == p ==> s.1 <= k) && 0 <= k && k + ssz(h, mk, p, k) <= cap(c) by {
        lemma_line_objs(c, h, mk, n, k);
    }
    lemma_lt_le(c, h, mk, n, 0, cap(c));
    if t == 0 {
        assert forall|o: int| #[trigger] marked(mk, o) && lid(c, h, o) >= n + 1 implies upst(c, h, mk, n + 1) <= src_u(c, h, o) by {
            assert(lid(c, h, o) >= n);
        }
    } else {
        lemma_lsum_pos(c, h, mk, p, 32 * l, 32);
        let k0 = choose|k: int| 32 * l <= k < 32 * l + 32 && #[trigger] ssz(h, mk, p, k) > 0;
        assert(s.0 <= p);
        assert(0 <= s.1 <= cap(c) && t <= cap(c));
        if s.1 + t <= cap(c) {
            assert forall|o: int| #[trigger] marked(mk, o) && lid(c, h, o) >= n + 1 implies upst(c, h, mk, n + 1) <= src_u(c, h, o) by {
                lemma_lid_split(c, h, mk, o);
                lemma_ssz_of(c, h, mk, o);
                let p2 = fpg(h, o);
                let k2 = foff(h, o);
                lemma_line_bound(c, k2);
                lemma_lid_cmp(nl(c), p, l, p2, k2 / 32);
                assert(0 <= k2 < pw);
                if p2 > p {
                    lemma_lin_lt(s.0, p2, s.1 + t, pw);
                } else if s.0 < p {
                    lemma_lin_lt(s.0, p, s.1 + t, pw);
                } else {
                    assert(32 * l + 32 <= k2) by (nonlinear_arith) requires k2 / 32 > l, 32 * (k2 / 32) <= k2;
                    assert forall|k: int| 32 * l <= k < 32 * l + 32 && #[trigger] ssz(h, mk, p, k) > 0 implies s.1 <= k by {}
                    lemma_lt_before(c, h, mk, n, s.1, k2);
                }
            }
        } else {
            if s.0 == p {
                assert forall|k: int| 32 * l <= k < 32 * l + 32 && #[trigger] ssz(h, mk, p, k) > 0 implies
                    s.1 <= k && k + ssz(h, mk, p, k) <= cap(c) by {}
                lemma_lt_le(c, h, mk, n, s.1, cap(c));
            }
            assert(s.0 < p);
            assert forall|o: int| #[trigger] marked(mk, o) && lid(c, h, o) >= n + 1 implies upst(c, h, mk, n + 1) <= src_u(c, h, o) by {
                lemma_lid_split(c, h, mk, o);
                lemma_ssz_of(c, h, mk, o);
                let p2 = fpg(h, o);
                let k2 = foff(h, o);
                lemma_line_bound(c, k2);
                lemma_lid_cmp(nl(c), p, l, p2, k2 / 32);
                if p2 > p {
                    lemma_lin_lt(s.0 + 1, p2, t, pw);
                } else {
                    assert(32 * l + 32 <= k2) by (nonlinear_arith) requires k2 / 32 > l, 32 * (k2 / 32) <= k2;
                    assert forall|k: int| 32 * l <= k < 32 * l + 32 && #[trigger] ssz(h, mk, p, k) > 0 implies 0 <= k by {}
                    lemma_lt_before(c, h, mk, n, 0, k2);
                    lemma_mul_le(s.0 + 1, p, pw);
                }
            }
        }
    }
}

/// The cursor invariant holds before every line.
pub proof fn lemma_pst_inv(c: Ctx, h: H, mk: Mk, n: int)
    requires pl_ok(c, h, mk), n >= 0,
    ensures pst_inv(c, h, mk, n),
    decreases n,
{
    if n == 0 {
        assert(pst(c, h, mk, 0) == (0int, 0int));
        assert forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) >= 0 implies upst(c, h, mk, 0) <= src_u(c, h, j) by {
            lemma_ssz_of(c, h, mk, j);
            assert(fpg(h, j) * pwi(c) >= 0) by (nonlinear_arith) requires fpg(h, j) >= 0, pwi(c) >= 0;
        }
    } else {
        lemma_pst_inv(c, h, mk, n - 1);
        lemma_pst_step(c, h, mk, n - 1);
    }
}

// ---------------------------------------------------------------------------
// Blocks and destinations.

/// The page and offset where the block of line `n` starts.
pub open spec fn bpg(c: Ctx, h: H, mk: Mk, n: int) -> int {
    let s = pst(c, h, mk, n);
    if s.1 + lt(c, h, mk, n) <= cap(c) { s.0 } else { s.0 + 1 }
}

pub open spec fn boff(c: Ctx, h: H, mk: Mk, n: int) -> int {
    let s = pst(c, h, mk, n);
    if s.1 + lt(c, h, mk, n) <= cap(c) { s.1 } else { 0 }
}

/// The cursor never goes back, and a block starts at the cursor or later.
pub proof fn lemma_bstart(c: Ctx, h: H, mk: Mk, n: int)
    requires pl_ok(c, h, mk), n >= 0,
    ensures
        bstart(c, h, mk, n) == bpg(c, h, mk, n) * pwi(c) + boff(c, h, mk, n),
        upst(c, h, mk, n) <= bstart(c, h, mk, n),
        upst(c, h, mk, n) <= upst(c, h, mk, n + 1),
        lt(c, h, mk, n) > 0 ==> upst(c, h, mk, n + 1) == bstart(c, h, mk, n) + lt(c, h, mk, n),
        lt(c, h, mk, n) > 0 ==> boff(c, h, mk, n) + lt(c, h, mk, n) <= cap(c),
        lt(c, h, mk, n) >= 0,
{
    lemma_pst_inv(c, h, mk, n);
    lemma_line_split(c, n);
    lemma_lsum_nonneg(c, h, mk, n / nl(c), 32 * (n % nl(c)), 32);
    let s = pst(c, h, mk, n);
    let t = lt(c, h, mk, n);
    assert(pst(c, h, mk, n + 1) == (if t == 0 { s } else if s.1 + t <= cap(c) { (s.0, s.1 + t) } else { (s.0 + 1, t) }));
    assert forall|k: int| 32 * (n % nl(c)) <= k < 32 * (n % nl(c)) + 32 && #[trigger] ssz(h, mk, n / nl(c), k) > 0 implies
        0 <= k && k + ssz(h, mk, n / nl(c), k) <= cap(c) by {
        lemma_ssz(c, h, mk, n / nl(c), k);
    }
    lemma_lt_le(c, h, mk, n, 0, cap(c));
    let pw = pwi(c);
    assert(s.1 <= cap(c) && cap(c) < pw);
    assert((s.0 + 1) * pw == s.0 * pw + pw) by (nonlinear_arith);
}

/// The cursor's linear position never decreases.
pub proof fn lemma_pst_mono(c: Ctx, h: H, mk: Mk, n1: int, n2: int)
    requires pl_ok(c, h, mk), 0 <= n1 <= n2,
    ensures upst(c, h, mk, n1) <= upst(c, h, mk, n2),
    decreases n2 - n1,
{
    if n1 < n2 {
        lemma_bstart(c, h, mk, n1);
        lemma_pst_mono(c, h, mk, n1 + 1, n2);
    }
}

/// The destination of a marked object, its parts, and the bounds.
pub proof fn lemma_dest(c: Ctx, h: H, mk: Mk, j: int)
    requires pl_ok(c, h, mk), marked(mk, j),
    ensures
        ({
            let n = lid(c, h, j);
            let t = lt(c, h, mk, n);
            let pre = lsum(h, mk, fpg(h, j), 32 * (foff(h, j) / 32), foff(h, j) % 32);
            &&& 0 <= pre
            &&& pre + size(h, j) <= t
            &&& dest_u(c, h, mk, j) == bpg(c, h, mk, n) * pwi(c) + (boff(c, h, mk, n) + pre)
            &&& 0 <= boff(c, h, mk, n) && boff(c, h, mk, n) + t <= cap(c)
            &&& bpg(c, h, mk, n) <= fpg(h, j)
            &&& dest_u(c, h, mk, j) <= src_u(c, h, j)
        }),
{
    lemma_ssz_of(c, h, mk, j);
    lemma_lid_split(c, h, mk, j);
    let n = lid(c, h, j);
    let p = fpg(h, j);
    let k = foff(h, j);
    let l = k / 32;
    let b = 32 * l;
    let pw = pwi(c);
    lemma_line_bound(c, k);
    lemma_bstart(c, h, mk, n);
    lemma_pst_inv(c, h, mk, n);
    assert(n / nl(c) == p && n % nl(c) == l);
    let s = pst(c, h, mk, n);
    let t = lt(c, h, mk, n);
    let pre = lsum(h, mk, p, b, k % 32);
    lemma_lsum_nonneg(c, h, mk, p, b, k % 32);
    // pre + size <= t
    lemma_lsum_split(h, mk, p, b, k % 32, 32 - k % 32);
    lemma_lsum_split(h, mk, p, k, 1, 31 - k % 32);
    lemma_lsum_nonneg(c, h, mk, p, k + 1, 31 - k % 32);
    assert(lsum(h, mk, p, k, 0) == 0);
    assert(lsum(h, mk, p, k, 1) == ssz(h, mk, p, k));
    assert(lsum(h, mk, p, b, 0) == 0);
    assert(pre + size(h, j) <= t);
    // The cursor before the line is not above the object.
    assert(upst(c, h, mk, n) <= src_u(c, h, j));
    lemma_lin(s.0, s.1, p, k, pw);
    assert forall|k2: int| 32 * l <= k2 < 32 * l + 32 && #[trigger] ssz(h, mk, p, k2) > 0 implies
        s.0 <= p && (s.0 == p ==> s.1 <= k2) && 0 <= k2 && k2 + ssz(h, mk, p, k2) <= cap(c) by {
        lemma_line_objs(c, h, mk, n, k2);
    }
    // The objects before `j` in its line end before it.
    assert forall|k2: int| b <= k2 < b + k % 32 && #[trigger] ssz(h, mk, p, k2) > 0 implies
        (0 <= k2 && k2 + ssz(h, mk, p, k2) <= k) && (s.0 == p ==> s.1 <= k2) by {
        lemma_ssz_dis(c, h, mk, p, k2, k);
    }
    assert(s.0 <= p);
    lemma_lt_le(c, h, mk, n, 0, cap(c));
    assert(t <= cap(c) && t >= 1);
    if s.1 + t <= cap(c) {
        if s.0 < p {
            lemma_lin_lt(s.0, p, s.1 + t, pw);
        } else {
            lemma_ls(c, h, mk, p, b, k % 32, s.1, k);
        }
    } else {
        if s.0 == p {
            lemma_lt_le(c, h, mk, n, s.1, cap(c));
        }
        assert(s.0 < p);
        lemma_ls(c, h, mk, p, b, k % 32, 0, k);
        lemma_mul_le(s.0 + 1, p, pw);
    }
}

/// Objects in address order are in line order.
proof fn lemma_lid_mono(c: Ctx, h: H, mk: Mk, j1: int, j2: int)
    requires pl_ok(c, h, mk), marked(mk, j1), marked(mk, j2), src_u(c, h, j1) < src_u(c, h, j2),
    ensures
        lid(c, h, j1) <= lid(c, h, j2),
        lid(c, h, j1) == lid(c, h, j2) ==> fpg(h, j1) == fpg(h, j2) && foff(h, j1) < foff(h, j2),
{
    lemma_ssz_of(c, h, mk, j1);
    lemma_ssz_of(c, h, mk, j2);
    lemma_lid_split(c, h, mk, j1);
    lemma_lid_split(c, h, mk, j2);
    let p1 = fpg(h, j1);
    let p2 = fpg(h, j2);
    let k1 = foff(h, j1);
    let k2 = foff(h, j2);
    lemma_line_bound(c, k1);
    lemma_line_bound(c, k2);
    lemma_lin(p1, k1, p2, k2, pwi(c));
    if p1 < p2 {
        lemma_lin_lt(p1, p2, k1 / 32, nl(c));
    } else {
        assert(p1 == p2);
        assert(k1 < k2);
        assert(k1 / 32 <= k2 / 32) by { vstd::arithmetic::div_mod::lemma_div_is_ordered(k1, k2, 32); }
        assert(lid(c, h, j1) <= lid(c, h, j2));
    }
}

/// THE ORDER IS KEPT: of two marked objects in address order the earlier
/// one's destination ends before the later one's starts (in linear words).
pub proof fn lemma_place_order(c: Ctx, h: H, mk: Mk, j1: int, j2: int)
    requires pl_ok(c, h, mk), marked(mk, j1), marked(mk, j2), src_u(c, h, j1) < src_u(c, h, j2),
    ensures dest_u(c, h, mk, j1) + size(h, j1) <= dest_u(c, h, mk, j2),
{
    lemma_dest(c, h, mk, j1);
    lemma_dest(c, h, mk, j2);
    lemma_lid_mono(c, h, mk, j1, j2);
    lemma_ssz_of(c, h, mk, j1);
    lemma_ssz_of(c, h, mk, j2);
    let n1 = lid(c, h, j1);
    let n2 = lid(c, h, j2);
    let p1 = fpg(h, j1);
    let k1 = foff(h, j1);
    let k2 = foff(h, j2);
    lemma_line_bound(c, k1);
    lemma_line_bound(c, k2);
    let b1 = 32 * (k1 / 32);
    let pre1 = lsum(h, mk, p1, b1, k1 % 32);
    let pre2 = lsum(h, mk, fpg(h, j2), 32 * (k2 / 32), k2 % 32);
    lemma_bstart(c, h, mk, n1);
    lemma_bstart(c, h, mk, n2);
    lemma_lsum_nonneg(c, h, mk, fpg(h, j2), 32 * (k2 / 32), k2 % 32);
    if n1 < n2 {
        lemma_pst_mono(c, h, mk, n1 + 1, n2);
        assert(lt(c, h, mk, n1) > 0);
    } else {
        assert(fpg(h, j2) == p1 && k1 < k2);
        assert(k1 / 32 == k2 / 32) by {
            lemma_lid_split(c, h, mk, j1);
            lemma_lid_split(c, h, mk, j2);
        }
        // pre2 >= pre1 + size1
        lemma_lsum_split(h, mk, p1, b1, k1 % 32, k2 % 32 - k1 % 32);
        lemma_lsum_split(h, mk, p1, k1, 1, k2 % 32 - k1 % 32 - 1);
        lemma_lsum_nonneg(c, h, mk, p1, k1 + 1, k2 % 32 - k1 % 32 - 1);
        assert(lsum(h, mk, p1, k1, 0) == 0);
        assert(lsum(h, mk, p1, k1, 1) == ssz(h, mk, p1, k1));
        assert(pre1 + size(h, j1) <= pre2);
    }
}

/// The same, as (page, offset): the earlier object's destination page is
/// smaller, or it is the same page and the earlier range ends first.
pub proof fn lemma_place_order_lex(c: Ctx, h: H, mk: Mk, j1: int, j2: int)
    requires pl_ok(c, h, mk), marked(mk, j1), marked(mk, j2), src_u(c, h, j1) < src_u(c, h, j2),
    ensures
        ({
            let d1 = place_spec(c, h, mk, j1);
            let d2 = place_spec(c, h, mk, j2);
            d1.0 < d2.0 || (d1.0 == d2.0 && d1.1 + size(h, j1) <= d2.1)
        }),
{
    lemma_place_order(c, h, mk, j1, j2);
    lemma_place_props(c, h, mk, j1);
    lemma_place_props(c, h, mk, j2);
    lemma_ssz_of(c, h, mk, j1);
    lemma_ssz_of(c, h, mk, j2);
    let d1 = place_spec(c, h, mk, j1);
    let d2 = place_spec(c, h, mk, j2);
    let pw = pwi(c);
    assert(dest_u(c, h, mk, j1) == d1.0 * pw + d1.1);
    assert(dest_u(c, h, mk, j2) == d2.0 * pw + d2.1);
    assert(d2.1 < pw);
    if d1.0 > d2.0 {
        lemma_lin_lt(d2.0, d1.0, d2.1, pw);
        assert(d2.0 * pw + d2.1 < d1.0 * pw);
        assert(false);
    }
    if d1.0 == d2.0 {
        assert(d1.1 + size(h, j1) <= d2.1) by (nonlinear_arith)
            requires d1.0 == d2.0, dest_u(c, h, mk, j1) == d1.0 * pw + d1.1, dest_u(c, h, mk, j2) == d2.0 * pw + d2.1,
                dest_u(c, h, mk, j1) + size(h, j1) <= dest_u(c, h, mk, j2);
    }
}

/// THE DESTINATIONS ARE DISJOINT: two different marked objects go to
/// different pages or to disjoint word ranges of one page.
pub proof fn lemma_place_disjoint(c: Ctx, h: H, mk: Mk, j1: int, j2: int)
    requires pl_ok(c, h, mk), marked(mk, j1), marked(mk, j2), j1 != j2,
    ensures
        ({
            let d1 = place_spec(c, h, mk, j1);
            let d2 = place_spec(c, h, mk, j2);
            d1.0 != d2.0 || d1.1 + size(h, j1) <= d2.1 || d2.1 + size(h, j2) <= d1.1
        }),
{
    lemma_ssz_of(c, h, mk, j1);
    lemma_ssz_of(c, h, mk, j2);
    lemma_place_props(c, h, mk, j1);
    lemma_place_props(c, h, mk, j2);
    lemma_line_bound(c, foff(h, j1));
    lemma_line_bound(c, foff(h, j2));
    // Different objects are at different positions.
    if src_u(c, h, j1) == src_u(c, h, j2) {
        lemma_lin(fpg(h, j1), foff(h, j1), fpg(h, j2), foff(h, j2), pwi(c));
        lemma_lin(fpg(h, j2), foff(h, j2), fpg(h, j1), foff(h, j1), pwi(c));
        assert(h.loc[j1] == h.loc[j2]);
        lemma_one_obj(c, h, j1, j2);
    }
    if src_u(c, h, j1) < src_u(c, h, j2) {
        lemma_place_order(c, h, mk, j1, j2);
    } else {
        lemma_place_order(c, h, mk, j2, j1);
    }
    let d1 = place_spec(c, h, mk, j1);
    let d2 = place_spec(c, h, mk, j2);
    let pw = pwi(c);
    if d1.0 == d2.0 {
        assert(dest_u(c, h, mk, j1) == d1.0 * pw + d1.1);
        assert(dest_u(c, h, mk, j2) == d2.0 * pw + d2.1);
    }
}

/// THE PROPERTIES OF THE PLACEMENT, for one object: its destination lies in
/// a page of the heap, within the page's capacity, and is not later than
/// the object.
pub proof fn lemma_place_props(c: Ctx, h: H, mk: Mk, j: int)
    requires pl_ok(c, h, mk), marked(mk, j),
    ensures
        ({
            let d = place_spec(c, h, mk, j);
            &&& 0 <= d.0 < c.nf
            &&& 0 <= d.1 && d.1 + size(h, j) <= cap(c)
            &&& dest_u(c, h, mk, j) == d.0 * pwi(c) + d.1
            &&& d.0 < fpg(h, j) || (d.0 == fpg(h, j) && d.1 <= foff(h, j))
        }),
{
    lemma_dest(c, h, mk, j);
    lemma_ssz_of(c, h, mk, j);
    let n = lid(c, h, j);
    let pw = pwi(c);
    let off = boff(c, h, mk, n) + lsum(h, mk, fpg(h, j), 32 * (foff(h, j) / 32), foff(h, j) % 32);
    let u = bpg(c, h, mk, n) * pw + off;
    assert(0 <= off && off + size(h, j) <= cap(c));
    lemma_pst_inv(c, h, mk, n);
    assert(0 <= bpg(c, h, mk, n));
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod_converse(u, pw, bpg(c, h, mk, n), off);
    assert(u == dest_u(c, h, mk, j));
    assert(u == pw * bpg(c, h, mk, n) + off) by (nonlinear_arith) requires u == bpg(c, h, mk, n) * pw + off;
    // not later: on equal pages the offsets compare as the positions do
    if bpg(c, h, mk, n) == fpg(h, j) {
        assert(off <= foff(h, j)) by (nonlinear_arith)
            requires u == bpg(c, h, mk, n) * pw + off, u <= src_u(c, h, j), src_u(c, h, j) == fpg(h, j) * pw + foff(h, j),
                bpg(c, h, mk, n) == fpg(h, j);
    }
}


// ---------------------------------------------------------------------------
// Setting a range of mark bits.

/// The mask of `take` bits from bit `b` (`b + take <= 32`).
pub open spec fn rmask(b: u32, take: u32) -> u32 {
    if take == 32 { 0xffff_ffffu32 } else { (((1u32 << take) - 1u32) as u32) << b }
}

pub proof fn lemma_rmask(b: u32, take: u32, t: u32)
    requires b < 32, 1 <= take, b + take <= 32, t < 32,
    ensures (rmask(b, take) >> t) & 1u32 == 1u32 <==> (b <= t && t < b + take),
{
    if take == 32 {
        assert(b == 0);
        assert((0xffff_ffffu32 >> t) & 1u32 == 1u32) by (bit_vector) requires t < 32u32;
    } else {
        assert(((((((1u32 << take) - 1u32) as u32) << b) >> t) & 1u32 == 1u32) <==> (b <= t && t < b + take)) by (bit_vector)
            requires b < 32u32, 1u32 <= take, take < 32u32, b + take <= 32u32, t < 32u32;
    }
}

/// Setting a mask in a word sets exactly the bits of the mask.
pub proof fn lemma_or_bits(x: u32, mask: u32, t: u32)
    requires t < 32,
    ensures ((x | mask) >> t) & 1u32 == 1u32 <==> ((x >> t) & 1u32 == 1u32 || (mask >> t) & 1u32 == 1u32),
{
    assert(((x | mask) >> t) & 1u32 == 1u32 <==> ((x >> t) & 1u32 == 1u32 || (mask >> t) & 1u32 == 1u32)) by (bit_vector)
        requires t < 32u32;
}

/// Sets the mark bits of words `r + 1 .. r + z` of page `pi` (`z >= 1`,
/// word by word); no other bit changes.
pub fn fill_bits(c: &Ctx, m: &MCtx, pi: usize, ms: usize, r: usize, z: usize, Tracked(mb): Tracked<&mut Map<(int, int), PointsTo<u32>>>)
    requires
        ctx_ok(*c), mctx_ok(*c, *m), mshape(*c, *m, *old(mb)), pi < c.nf, ms == m.mss@[pi as int],
        1 <= z, r + z <= c.pw,
    ensures
        mshape(*c, *m, *final(mb)),
        forall|i: int, q: int| 0 <= i < c.nf && 0 <= q < c.pw ==>
            (#[trigger] mbit(*final(mb), i, q) <==> (mbit(*old(mb), i, q) || (i == pi && r < q < r + z))),
{
    let ghost mb0 = *mb;
    let end = r + z;
    let mut q = r + 1;
    while q < end
        invariant
            ctx_ok(*c), mctx_ok(*c, *m), mshape(*c, *m, *mb), pi < c.nf, ms == m.mss@[pi as int],
            end == r + z, end <= c.pw, r + 1 <= q <= end,
            forall|i: int, q2: int| 0 <= i < c.nf && 0 <= q2 < c.pw ==>
                (#[trigger] mbit(*mb, i, q2) <==> (mbit(mb0, i, q2) || (i == pi && r < q2 < q))),
        decreases end - q,
    {
        let wi = q / 32;
        let b = (q % 32) as u32;
        proof {
            vstd::arithmetic::div_mod::lemma_fundamental_div_mod(q as int, 32);
            vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
            assert(wi < mwords(*c)) by (nonlinear_arith)
                requires q < c.pw, q == 32 * (q / 32) + q % 32, c.pw == 32 * (c.pw / 32) + c.pw % 32, c.pw % 32 == 0, 0 <= q % 32 < 32,
                    wi == q / 32, mwords(*c) == c.pw / 32;
            assert(mb.contains_key((pi as int, wi as int)));
        }
        let room = 32 - b;
        let left = end - q;
        let take: u32 = if (left as u64) < (room as u64) { left as u32 } else { room };
        proof { assert(take < 32 ==> (1u32 << take) >= 1u32) by (bit_vector); }
        let mask: u32 = if take == 32 { 0xffff_ffffu32 } else { ((1u32 << take) - 1u32) << b };
        proof {
            assert(take >= 1 && b + take <= 32);
            assert(take <= left);
            assert(mask == rmask(b, take));
        }
        let p = mword_ptr(c, m, ms, wi, Ghost(pi as int));
        let x: u32 = *ptr_ref(p, Tracked(mb.tracked_borrow((pi as int, wi as int))));
        let nx: u32 = x | mask;
        let ghost mb1 = *mb;
        ptr_mut_write(p, Tracked(mb.tracked_borrow_mut((pi as int, wi as int))), nx);
        proof {
            assert forall|i: int, w: int| 0 <= i < c.nf && 0 <= w < mwords(*c) implies
                #[trigger] mb.contains_key((i, w)) && mb[(i, w)].ptr() == mptr(*m, i, w) && mb[(i, w)].is_init() by {
                assert(mb1.contains_key((i, w)));
                assert(mb1[(i, w)].is_init());
            }
            vstd::arithmetic::div_mod::lemma_fundamental_div_mod(q as int, 32);
            assert forall|i: int, q2: int| 0 <= i < c.nf && 0 <= q2 < c.pw implies
                (#[trigger] mbit(*mb, i, q2) <==> (mbit(mb0, i, q2) || (i == pi && r < q2 < q + take))) by {
                vstd::arithmetic::div_mod::lemma_fundamental_div_mod(q2, 32);
                if i == pi && q2 / 32 == wi {
                    let t = (q2 % 32) as u32;
                    lemma_or_bits(x, mask, t);
                    lemma_rmask(b, take, t);
                    assert(mbit(mb1, i, q2) == bit(x, t as int));
                    assert(mbit(*mb, i, q2) == bit(nx, t as int));
                    // q2 is in the range iff its bit is in the mask: q2 = 32 wi + t, q = 32 wi + b
                    assert(q == 32 * wi + b);
                    assert(q2 == 32 * wi + t);
                    assert(mbit(mb1, i, q2) <==> (mbit(mb0, i, q2) || (i == pi && r < q2 < q)));
                } else {
                    assert(mb1.contains_key((i, q2 / 32)));
                    assert(mbit(*mb, i, q2) == mbit(mb1, i, q2));
                    assert(mbit(mb1, i, q2) <==> (mbit(mb0, i, q2) || (i == pi && r < q2 < q)));
                    if i == pi {
                        assert(q2 < 32 * wi || q2 >= 32 * wi + 32) by (nonlinear_arith)
                            requires q2 == 32 * (q2 / 32) + q2 % 32, 0 <= q2 % 32 < 32, q2 / 32 != wi;
                        assert(q == 32 * wi + b);
                    }
                }
            }
        }
        q = q + take as usize;
    }
}

// ---------------------------------------------------------------------------
// The bits during the walk.

/// Word `q` of page `i` is covered by a marked object that starts before the
/// linear position `u`.
pub open spec fn cov_below(c: Ctx, h: H, mk: Mk, u: int, i: int, q: int) -> bool {
    exists|j: int| #[trigger] marked(mk, j) && fpg(h, j) == i && foff(h, j) <= q && q < foff(h, j) + size(h, j)
        && src_u(c, h, j) < u
}

/// Word `q` of page `i` is covered by a marked object.
pub open spec fn covered(h: H, mk: Mk, i: int, q: int) -> bool {
    exists|j: int| #[trigger] marked(mk, j) && fpg(h, j) == i && foff(h, j) <= q && q < foff(h, j) + size(h, j)
}

/// THE BITS WHILE WALKING: a bit is set iff a marked object starts at its
/// word, or covers it and starts before the linear position `u`.
pub open spec fn w1(c: Ctx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, u: int) -> bool {
    forall|i: int, q: int| 0 <= i < c.nf && 0 <= q < c.pw ==>
        (#[trigger] mbit(mb, i, q) <==> (mstart(h, mk, i, q) || cov_below(c, h, mk, u, i, q)))
}

/// Moving the position over no object start changes nothing.
pub proof fn lemma_w1_same(c: Ctx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, u1: int, u2: int)
    requires
        w1(c, h, mk, mb, u1),
        forall|j: int| #[trigger] marked(mk, j) ==> (src_u(c, h, j) < u1 <==> src_u(c, h, j) < u2),
    ensures w1(c, h, mk, mb, u2),
{
    assert forall|i: int, q: int| 0 <= i < c.nf && 0 <= q < c.pw implies
        (#[trigger] mbit(mb, i, q) <==> (mstart(h, mk, i, q) || cov_below(c, h, mk, u2, i, q))) by {
        assert(mbit(mb, i, q) <==> (mstart(h, mk, i, q) || cov_below(c, h, mk, u1, i, q)));
        if cov_below(c, h, mk, u1, i, q) {
            let j = choose|j: int| #[trigger] marked(mk, j) && fpg(h, j) == i && foff(h, j) <= q && q < foff(h, j) + size(h, j)
                && src_u(c, h, j) < u1;
            assert(marked(mk, j) && src_u(c, h, j) < u2);
        }
        if cov_below(c, h, mk, u2, i, q) {
            let j = choose|j: int| #[trigger] marked(mk, j) && fpg(h, j) == i && foff(h, j) <= q && q < foff(h, j) + size(h, j)
                && src_u(c, h, j) < u2;
            assert(marked(mk, j) && src_u(c, h, j) < u1);
        }
    }
}

/// A marked object whose position lies in `pi * pw + x1 .. pi * pw + x2`
/// is in page `pi` at an offset in `x1 .. x2`.
pub proof fn lemma_src_in_page(c: Ctx, h: H, mk: Mk, j: int, pi: int, x1: int, x2: int)
    requires
        pl_ok(c, h, mk), marked(mk, j), 0 <= x1, x2 <= pwi(c),
        pi * pwi(c) + x1 <= src_u(c, h, j), src_u(c, h, j) < pi * pwi(c) + x2,
    ensures fpg(h, j) == pi, x1 <= foff(h, j) < x2,
{
    lemma_ssz_of(c, h, mk, j);
    let p = fpg(h, j);
    let k = foff(h, j);
    let pw = pwi(c);
    assert(0 <= k < pw);
    if p < pi {
        lemma_lin_lt(p, pi, k, pw);
    }
    if p > pi {
        lemma_mul_le(pi + 1, p, pw);
        assert((pi + 1) * pw == pi * pw + pw) by (nonlinear_arith);
    }
}

/// The word `32 * li + t` of a page is bit `t` of mark word `li`.
pub proof fn lemma_mbit_word(mb: Map<(int, int), PointsTo<u32>>, pi: int, li: int, t: int)
    requires 0 <= t < 32, 0 <= li,
    ensures mbit(mb, pi, 32 * li + t) == bit(mb[(pi, li)].value(), t),
{
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod_converse(32 * li + t, 32, li, t);
}

/// The next set bit found is the start of a marked object, and no object
/// starts between the position and it.
pub proof fn lemma_found(c: Ctx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, pi: int, e: int, r: int)
    requires
        pl_ok(c, h, mk), 0 <= pi < c.nf, 0 <= e <= r < c.pw,
        w1(c, h, mk, mb, pi * pwi(c) + e),
        forall|j: int| #[trigger] marked(mk, j) && fpg(h, j) == pi && src_u(c, h, j) < pi * pwi(c) + e ==> foff(h, j) + size(h, j) <= e,
        forall|k: int| e <= k < r ==> !#[trigger] mbit(mb, pi, k),
        mbit(mb, pi, r),
    ensures
        mstart(h, mk, pi, r),
        forall|k: int| e <= k < r ==> #[trigger] ssz(h, mk, pi, k) == 0,
{
    assert(mbit(mb, pi, r) <==> (mstart(h, mk, pi, r) || cov_below(c, h, mk, pi * pwi(c) + e, pi, r)));
    if !mstart(h, mk, pi, r) {
        let j = choose|j: int| #[trigger] marked(mk, j) && fpg(h, j) == pi && foff(h, j) <= r && r < foff(h, j) + size(h, j)
            && src_u(c, h, j) < pi * pwi(c) + e;
        assert(foff(h, j) + size(h, j) <= e);
    }
    assert forall|k: int| e <= k < r implies #[trigger] ssz(h, mk, pi, k) == 0 by {
        assert(mbit(mb, pi, k) <==> (mstart(h, mk, pi, k) || cov_below(c, h, mk, pi * pwi(c) + e, pi, k)));
    }
}

/// The words of the marked objects that start in a line before object `j`,
/// in its line.
pub open spec fn ppre(c: Ctx, h: H, mk: Mk, j: int) -> int {
    lsum(h, mk, fpg(h, j), 32 * (foff(h, j) / 32), foff(h, j) % 32)
}

/// Line `li` of page `pi` is line number `pi * nl + li`.
pub proof fn lemma_n_split(c: Ctx, pi: int, li: int)
    requires ctx_ok(c), c.pw % 32 == 0, 0 <= li < nl(c),
    ensures (pi * nl(c) + li) / nl(c) == pi, (pi * nl(c) + li) % nl(c) == li,
{
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod_converse(pi * nl(c) + li, nl(c), pi, li);
    assert(nl(c) * pi + li == pi * nl(c) + li) by (nonlinear_arith);
}

/// A sum of non-negative terms that is zero has zero terms.
pub proof fn lemma_lsum_zero_rev(c: Ctx, h: H, mk: Mk, p: int, b: int, n: int)
    requires pl_ok(c, h, mk), lsum(h, mk, p, b, n) == 0,
    ensures forall|k: int| b <= k < b + n ==> #[trigger] ssz(h, mk, p, k) == 0,
    decreases n,
{
    if n > 0 {
        lemma_lsum_nonneg(c, h, mk, p, b, n - 1);
        lemma_ssz(c, h, mk, p, b + n - 1);
        lemma_lsum_zero_rev(c, h, mk, p, b, n - 1);
    }
}

/// Objects before the position `pi * pw + r + z` are those before
/// `pi * pw + e` and the object at `r`.
pub proof fn lemma_proc_extend(c: Ctx, h: H, mk: Mk, pi: int, e: int, r: int, z: int, o: int)
    requires
        pl_ok(c, h, mk), 0 <= e <= r, r + z <= cap(c), z >= 1,
        marked(mk, o), fpg(h, o) == pi, foff(h, o) == r, size(h, o) == z,
        forall|k: int| e <= k < r ==> #[trigger] ssz(h, mk, pi, k) == 0,
    ensures
        forall|j: int| #[trigger] marked(mk, j) ==>
            (src_u(c, h, j) < pi * pwi(c) + r + z <==> (src_u(c, h, j) < pi * pwi(c) + e || j == o)),
{
    lemma_ssz_of(c, h, mk, o);
    assert forall|j: int| #[trigger] marked(mk, j) implies
        (src_u(c, h, j) < pi * pwi(c) + r + z <==> (src_u(c, h, j) < pi * pwi(c) + e || j == o)) by {
        lemma_ssz_of(c, h, mk, j);
        if src_u(c, h, j) < pi * pwi(c) + r + z && src_u(c, h, j) >= pi * pwi(c) + e {
            lemma_src_in_page(c, h, mk, j, pi, e, r + z);
            let k = foff(h, j);
            if k < r {
                assert(ssz(h, mk, pi, k) == 0);
            } else if k == r {
                assert(oat(h, mk, pi, r) == o && oat(h, mk, pi, k) == j);
            } else {
                lemma_ssz_dis(c, h, mk, pi, r, k);
            }
        }
        if j == o {
            assert(src_u(c, h, o) == pi * pwi(c) + r);
        }
    }
}

/// The bits' cover grows by the object.
pub proof fn lemma_cov_extend(c: Ctx, h: H, mk: Mk, pi: int, e: int, r: int, z: int, o: int)
    requires
        pl_ok(c, h, mk), 0 <= e <= r, r + z <= cap(c), z >= 1,
        marked(mk, o), fpg(h, o) == pi, foff(h, o) == r, size(h, o) == z,
        forall|k: int| e <= k < r ==> #[trigger] ssz(h, mk, pi, k) == 0,
    ensures
        forall|i: int, q: int| #[trigger] cov_below(c, h, mk, pi * pwi(c) + r + z, i, q) <==>
            (cov_below(c, h, mk, pi * pwi(c) + e, i, q) || (i == pi && r <= q < r + z)),
{
    lemma_proc_extend(c, h, mk, pi, e, r, z, o);
    assert forall|i: int, q: int| #[trigger] cov_below(c, h, mk, pi * pwi(c) + r + z, i, q) <==>
        (cov_below(c, h, mk, pi * pwi(c) + e, i, q) || (i == pi && r <= q < r + z)) by {
        if cov_below(c, h, mk, pi * pwi(c) + r + z, i, q) {
            let j = choose|j: int| #[trigger] marked(mk, j) && fpg(h, j) == i && foff(h, j) <= q && q < foff(h, j) + size(h, j)
                && src_u(c, h, j) < pi * pwi(c) + r + z;
            if j != o {
                assert(src_u(c, h, j) < pi * pwi(c) + e);
            }
        }
        if cov_below(c, h, mk, pi * pwi(c) + e, i, q) {
            let j = choose|j: int| #[trigger] marked(mk, j) && fpg(h, j) == i && foff(h, j) <= q && q < foff(h, j) + size(h, j)
                && src_u(c, h, j) < pi * pwi(c) + e;
            assert(marked(mk, j) && src_u(c, h, j) < pi * pwi(c) + r + z);
        }
        if i == pi && r <= q < r + z {
            assert(marked(mk, o) && src_u(c, h, o) < pi * pwi(c) + r + z) by { lemma_ssz_of(c, h, mk, o); }
        }
    }
}

/// The invariant while the objects starting in line `li` of page `pi` are
/// placed: `e` is the scan position (the end of the last object placed, or
/// the line's start), `a` the words placed from this line, `first` that
/// none was, `strd` the set bits of the line word below its first object.
pub open spec fn inner_inv(c: Ctx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, pi: int, li: int, e: int, a: int,
                           first: bool, strd: int) -> bool {
    let b = 32 * li;
    let n = pi * nl(c) + li;
    let w = mb[(pi, li)].value();
    &&& b <= e && e <= cap(c)
    &&& a == lsum(h, mk, pi, b, e - b)
    &&& (first <==> a == 0)
    &&& w1(c, h, mk, mb, pi * pwi(c) + e)
    &&& forall|j: int| #[trigger] marked(mk, j) && fpg(h, j) == pi && src_u(c, h, j) < pi * pwi(c) + e ==>
            foff(h, j) + size(h, j) <= e && foff(h, j) < b + 32
    &&& (!first && e <= b + 32 ==> pop_below(w, e - b) == strd + a)
    &&& forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) == n && src_u(c, h, j) < pi * pwi(c) + e ==>
            pop_below(w, foff(h, j) % 32) == strd + ppre(c, h, mk, j)
}

/// Placing the object at `r` (size `z`, found by the scan) keeps the
/// invariant, with the bits it sets.
pub proof fn lemma_inner_step(c: Ctx, m: MCtx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, mb2: Map<(int, int), PointsTo<u32>>,
                              pi: int, li: int, e: int, a: int, first: bool, strd: int, r: int, z: int, strd2: int)
    requires
        pl_ok(c, h, mk), mshape(c, m, mb), mshape(c, m, mb2), 0 <= pi < c.nf, 0 <= li < nl(c),
        inner_inv(c, h, mk, mb, pi, li, e, a, first, strd),
        e <= r < 32 * li + 32, mstart(h, mk, pi, r), z == ssz(h, mk, pi, r), r + z <= cap(c),
        forall|k: int| e <= k < r ==> #[trigger] ssz(h, mk, pi, k) == 0,
        forall|k: int| e <= k < r ==> !#[trigger] mbit(mb, pi, k),
        mbit(mb, pi, r),
        forall|i: int, q: int| 0 <= i < c.nf && 0 <= q < c.pw ==>
            (#[trigger] mbit(mb2, i, q) <==> (mbit(mb, i, q) || (i == pi && r < q < r + z))),
        strd2 == if first { pop_below(mb[(pi, li)].value(), r - 32 * li) } else { strd },
    ensures
        inner_inv(c, h, mk, mb2, pi, li, r + z, a + z, false, strd2),
        a + z <= lt(c, h, mk, pi * nl(c) + li),
        a + z == lsum(h, mk, pi, 32 * li, r + z - 32 * li),
{
    let b = 32 * li;
    let n = pi * nl(c) + li;
    let w = mb[(pi, li)].value();
    let w2 = mb2[(pi, li)].value();
    let t0 = r - b;
    let o = oat(h, mk, pi, r);
    lemma_ssz(c, h, mk, pi, r);
    lemma_ssz_of(c, h, mk, o);
    assert(marked(mk, o) && h.loc[o] == (pi, r));
    assert(z >= 1 && size(h, o) == z);
    lemma_n_split(c, pi, li);
    lemma_line_bound(c, r);
    assert(r / 32 == li) by (nonlinear_arith) requires b <= r < b + 32, 32 * (r / 32) <= r < 32 * (r / 32) + 32, b == 32 * li;
    // The sums.
    lemma_lsum_split(h, mk, pi, b, e - b, r + z - e);
    lemma_lsum_split(h, mk, pi, e, r - e, z);
    lemma_lsum_split(h, mk, pi, r, 1, z - 1);
    lemma_lsum_zero(h, mk, pi, e, r - e);
    assert forall|k: int| r + 1 <= k < r + 1 + (z - 1) implies #[trigger] ssz(h, mk, pi, k) == 0 by {
        lemma_ssz(c, h, mk, pi, k);
        if ssz(h, mk, pi, k) > 0 { lemma_ssz_dis(c, h, mk, pi, r, k); }
    }
    lemma_lsum_zero(h, mk, pi, r + 1, z - 1);
    assert(lsum(h, mk, pi, r, 0) == 0);
    assert(lsum(h, mk, pi, r, 1) == ssz(h, mk, pi, r));
    assert(lsum(h, mk, pi, b, r + z - b) == a + z);
    // The preceding words of the line.
    lemma_lsum_split(h, mk, pi, b, e - b, r - e);
    assert(lsum(h, mk, pi, b, r - b) == a);
    assert(ppre(c, h, mk, o) == a);
    lemma_dest(c, h, mk, o);
    assert(lid(c, h, o) == n);
    assert(a + z <= lt(c, h, mk, n));
    // The processed objects.
    lemma_proc_extend(c, h, mk, pi, e, r, z, o);
    lemma_cov_extend(c, h, mk, pi, e, r, z, o);
    // The bits.
    assert(w1(c, h, mk, mb2, pi * pwi(c) + r + z)) by {
        assert forall|i: int, q: int| 0 <= i < c.nf && 0 <= q < c.pw implies
            (#[trigger] mbit(mb2, i, q) <==> (mstart(h, mk, i, q) || cov_below(c, h, mk, pi * pwi(c) + r + z, i, q))) by {
            assert(mbit(mb, i, q) <==> (mstart(h, mk, i, q) || cov_below(c, h, mk, pi * pwi(c) + e, i, q)));
            assert(cov_below(c, h, mk, pi * pwi(c) + r + z, i, q) <==>
                (cov_below(c, h, mk, pi * pwi(c) + e, i, q) || (i == pi && r <= q < r + z)));
        }
    }
    // The words: below r nothing changed, from r on z set bits.
    assert forall|t: int| 0 <= t < t0 implies bit(w2, t) == bit(w, t) by {
        lemma_mbit_word(mb, pi, li, t);
        lemma_mbit_word(mb2, pi, li, t);
        assert(mbit(mb2, pi, b + t) <==> (mbit(mb, pi, b + t) || (r < b + t < r + z)));
    }
    lemma_pop_agree(w2, w, t0);
    assert forall|t: int| e - b <= t < t0 implies !bit(w, t) by {
        lemma_mbit_word(mb, pi, li, t);
        assert(!mbit(mb, pi, b + t));
    }
    lemma_pop_clear(w, e - b, t0);
    assert(pop_below(w, t0) == strd2 + a) by {
        if !first { assert(e <= b + 32); }
    }
    assert(pop_below(w2, t0) == strd2 + a);
    if r + z <= b + 32 {
        assert forall|t: int| t0 <= t < t0 + z implies bit(w2, t) by {
            lemma_mbit_word(mb2, pi, li, t);
            if t == t0 { lemma_mbit_word(mb, pi, li, t); }
            assert(mbit(mb2, pi, b + t));
        }
        lemma_pop_set(w2, t0, t0 + z);
    }
    // The first object of the line: nothing before it was placed here.
    if first {
        lemma_lsum_zero_rev(c, h, mk, pi, b, e - b);
    }
    assert forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) == n && src_u(c, h, j) < pi * pwi(c) + r + z implies
        pop_below(w2, foff(h, j) % 32) == strd2 + ppre(c, h, mk, j) by {
        lemma_lid_split(c, h, mk, j);
        lemma_ssz_of(c, h, mk, j);
        assert(fpg(h, j) == pi && foff(h, j) / 32 == li);
        lemma_line_bound(c, foff(h, j));
        if j != o {
            assert(src_u(c, h, j) < pi * pwi(c) + e);
            lemma_src_in_page(c, h, mk, j, pi, 0, e);
            assert(foff(h, j) < e);
            if first {
                assert(b <= foff(h, j) < e);
                assert(ssz(h, mk, pi, foff(h, j)) == 0);
            }
            assert forall|t: int| 0 <= t < foff(h, j) % 32 implies bit(w2, t) == bit(w, t) by {
                assert(t < t0);
            }
            lemma_pop_agree(w2, w, foff(h, j) % 32);
        }
    }
}

pub proof fn lemma_line_room(c: Ctx, li: int)
    requires ctx_ok(c), c.pw % 32 == 0, 0 <= li < nl(c),
    ensures 32 * li + 32 <= pwi(c), 32 * li + 32 <= cap(c) + 1,
{
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
}

/// The destination address (untagged) of marked object `j`.
pub open spec fn paddr(c: Ctx, h: H, mk: Mk, j: int) -> int {
    fs(c, place_spec(c, h, mk, j).0) + place_spec(c, h, mk, j).1 * (W as int)
}

/// The state between two lines: the cursor, the end of the last object
/// placed in this page (`kp`), the bits, the line words of the lines
/// before.
pub open spec fn head_ok(c: Ctx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, lw: Map<(int, int), PointsTo<usize>>,
                         pi: int, li: int, dp: int, cur: int, kp: int) -> bool {
    let n = pi * nl(c) + li;
    &&& pst(c, h, mk, n) == (dp, cur)
    &&& 0 <= kp <= cap(c)
    &&& w1(c, h, mk, mb, pi * pwi(c) + 32 * li)
    &&& forall|j: int| #[trigger] marked(mk, j) && fpg(h, j) == pi && src_u(c, h, j) < pi * pwi(c) + 32 * li ==>
            foff(h, j) + size(h, j) <= kp
    &&& forall|k: int| 32 * li <= k < kp ==> #[trigger] ssz(h, mk, pi, k) == 0
    &&& forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) < n ==>
            lw[(fpg(h, j), foff(h, j) / 32)].value()
                + (W as int) * pop_below(mb[(fpg(h, j), foff(h, j) / 32)].value(), foff(h, j) % 32) == paddr(c, h, mk, j)
}

/// The place of an object: its block's page and offset, plus the words
/// before it in its line.
pub proof fn lemma_place_parts(c: Ctx, h: H, mk: Mk, j: int)
    requires pl_ok(c, h, mk), marked(mk, j),
    ensures
        place_spec(c, h, mk, j) == (bpg(c, h, mk, lid(c, h, j)), boff(c, h, mk, lid(c, h, j)) + ppre(c, h, mk, j)),
{
    lemma_dest(c, h, mk, j);
    lemma_ssz_of(c, h, mk, j);
    let n = lid(c, h, j);
    lemma_pst_inv(c, h, mk, n);
    let off = boff(c, h, mk, n) + ppre(c, h, mk, j);
    assert(0 <= bpg(c, h, mk, n));
    assert(off + size(h, j) <= cap(c));
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod_converse(dest_u(c, h, mk, j), pwi(c), bpg(c, h, mk, n), off);
    assert(dest_u(c, h, mk, j) == pwi(c) * bpg(c, h, mk, n) + off) by (nonlinear_arith)
        requires dest_u(c, h, mk, j) == bpg(c, h, mk, n) * pwi(c) + off;
}

/// From the state between lines to the invariant inside the line.
pub proof fn lemma_head_inner(c: Ctx, m: MCtx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, lw: Map<(int, int), PointsTo<usize>>,
                              pi: int, li: int, dp: int, cur: int, kp: int, e: int)
    requires
        pl_ok(c, h, mk), 0 <= pi < c.nf, 0 <= li < nl(c), head_ok(c, h, mk, mb, lw, pi, li, dp, cur, kp),
        e == if kp > 32 * li { kp } else { 32 * li },
    ensures inner_inv(c, h, mk, mb, pi, li, e, 0, true, 0),
{
    let b = 32 * li;
    lemma_line_room(c, li);
    assert forall|k: int| b <= k < e implies #[trigger] ssz(h, mk, pi, k) == 0 by {}
    lemma_lsum_zero(h, mk, pi, b, e - b);
    assert forall|j: int| #[trigger] marked(mk, j) implies
        (src_u(c, h, j) < pi * pwi(c) + b <==> src_u(c, h, j) < pi * pwi(c) + e) by {
        if src_u(c, h, j) < pi * pwi(c) + e && src_u(c, h, j) >= pi * pwi(c) + b {
            lemma_src_in_page(c, h, mk, j, pi, b, e);
            lemma_ssz_of(c, h, mk, j);
            assert(ssz(h, mk, pi, foff(h, j)) == 0);
        }
    }
    lemma_w1_same(c, h, mk, mb, pi * pwi(c) + b, pi * pwi(c) + e);
    assert forall|j: int| #[trigger] marked(mk, j) && fpg(h, j) == pi && src_u(c, h, j) < pi * pwi(c) + e implies
        foff(h, j) + size(h, j) <= e && foff(h, j) < b + 32 by {
        lemma_src_in_page(c, h, mk, j, pi, 0, b);
    }
    assert forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) == pi * nl(c) + li && src_u(c, h, j) < pi * pwi(c) + e implies
        false by {
        lemma_lid_split(c, h, mk, j);
        lemma_n_split(c, pi, li);
        lemma_ssz_of(c, h, mk, j);
        lemma_line_bound(c, foff(h, j));
        lemma_src_in_page(c, h, mk, j, pi, 0, b);
    }
}

/// From the invariant inside the line, with no object start left in it, to
/// the state before the next line.
pub proof fn lemma_inner_head(c: Ctx, m: MCtx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, lw: Map<(int, int), PointsTo<usize>>,
                              pi: int, li: int, dp: int, cur: int, e: int, a: int, first: bool, strd: int)
    requires
        pl_ok(c, h, mk), mshape(c, m, mb), 0 <= pi < c.nf, 0 <= li < nl(c),
        inner_inv(c, h, mk, mb, pi, li, e, a, first, strd),
        forall|k: int| e <= k < 32 * li + 32 ==> !#[trigger] mbit(mb, pi, k),
        forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) < pi * nl(c) + li ==>
            lw[(fpg(h, j), foff(h, j) / 32)].value()
                + (W as int) * pop_below(mb[(fpg(h, j), foff(h, j) / 32)].value(), foff(h, j) % 32) == paddr(c, h, mk, j),
    ensures
        a == lt(c, h, mk, pi * nl(c) + li),
        forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) == pi * nl(c) + li ==> src_u(c, h, j) < pi * pwi(c) + e,
        w1(c, h, mk, mb, pi * pwi(c) + 32 * (li + 1)),
        forall|j: int| #[trigger] marked(mk, j) && fpg(h, j) == pi && src_u(c, h, j) < pi * pwi(c) + 32 * (li + 1) ==>
            foff(h, j) + size(h, j) <= e,
        forall|k: int| 32 * (li + 1) <= k < e ==> #[trigger] ssz(h, mk, pi, k) == 0,
{
    let b = 32 * li;
    let n = pi * nl(c) + li;
    lemma_n_split(c, pi, li);
    lemma_line_room(c, li);
    assert(e <= cap(c));
    // No start between the scan position and the line's end, or between
    // the line's end and the scan position.
    assert forall|k: int| e <= k < b + 32 implies #[trigger] ssz(h, mk, pi, k) == 0 by {
        assert(w1(c, h, mk, mb, pi * pwi(c) + e));
        assert(mbit(mb, pi, k) <==> (mstart(h, mk, pi, k) || cov_below(c, h, mk, pi * pwi(c) + e, pi, k)));
        assert(0 <= k < c.pw);
    }
    assert forall|k: int| b + 32 <= k < e implies #[trigger] ssz(h, mk, pi, k) == 0 by {
        lemma_ssz(c, h, mk, pi, k);
        if ssz(h, mk, pi, k) > 0 {
            assert(mstart(h, mk, pi, k));
            let j = oat(h, mk, pi, k);
            lemma_ssz_of(c, h, mk, j);
            assert(src_u(c, h, j) < pi * pwi(c) + e);
        }
    }
    // The line's total is what was placed.
    if e <= b + 32 {
        lemma_lsum_split(h, mk, pi, b, e - b, b + 32 - e);
        lemma_lsum_zero(h, mk, pi, e, b + 32 - e);
    } else {
        lemma_lsum_split(h, mk, pi, b, 32, e - b - 32);
        lemma_lsum_zero(h, mk, pi, b + 32, e - b - 32);
    }
    assert(a == lt(c, h, mk, n));
    assert forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) == n implies src_u(c, h, j) < pi * pwi(c) + e by {
        lemma_lid_split(c, h, mk, j);
        lemma_ssz_of(c, h, mk, j);
        lemma_line_bound(c, foff(h, j));
        assert(fpg(h, j) == pi && foff(h, j) / 32 == li);
        lemma_line_bound(c, foff(h, j));
        assert(foff(h, j) < b + 32);
        if foff(h, j) >= e { assert(ssz(h, mk, pi, foff(h, j)) == 0); }
    }
    // The next line's threshold passes no object.
    assert forall|j: int| #[trigger] marked(mk, j) implies
        (src_u(c, h, j) < pi * pwi(c) + e <==> src_u(c, h, j) < pi * pwi(c) + b + 32) by {
        lemma_ssz_of(c, h, mk, j);
        if e <= b + 32 {
            if src_u(c, h, j) < pi * pwi(c) + b + 32 && src_u(c, h, j) >= pi * pwi(c) + e {
                lemma_src_in_page(c, h, mk, j, pi, e, b + 32);
                assert(ssz(h, mk, pi, foff(h, j)) == 0);
            }
        } else {
            if src_u(c, h, j) < pi * pwi(c) + e && src_u(c, h, j) >= pi * pwi(c) + b + 32 {
                lemma_src_in_page(c, h, mk, j, pi, b + 32, e);
                assert(foff(h, j) < b + 32);
            }
        }
    }
    lemma_w1_same(c, h, mk, mb, pi * pwi(c) + e, pi * pwi(c) + 32 * (li + 1));
}

/// The line word written for line `li` gives the destinations of the
/// objects that start in it.
pub proof fn lemma_line_dests(c: Ctx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, pi: int, li: int, dp: int, lp: int,
                              a: int, strd: int, lbv: int)
    requires
        pl_ok(c, h, mk), 0 <= pi < c.nf, 0 <= li < nl(c),
        a == lt(c, h, mk, pi * nl(c) + li),
        forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) == pi * nl(c) + li ==>
            pop_below(mb[(pi, li)].value(), foff(h, j) % 32) == strd + ppre(c, h, mk, j),
        dp == bpg(c, h, mk, pi * nl(c) + li), lp == boff(c, h, mk, pi * nl(c) + li),
        lbv + (W as int) * strd == fs(c, dp) + lp * (W as int),
    ensures
        forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) == pi * nl(c) + li ==>
            lbv + (W as int) * pop_below(mb[(pi, li)].value(), foff(h, j) % 32) == paddr(c, h, mk, j),
{
    assert forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) == pi * nl(c) + li implies
        lbv + (W as int) * pop_below(mb[(pi, li)].value(), foff(h, j) % 32) == paddr(c, h, mk, j) by {
        lemma_place_parts(c, h, mk, j);
        assert(pop_below(mb[(pi, li)].value(), foff(h, j) % 32) == strd + ppre(c, h, mk, j));
    }
}

/// The line words of the lines before line `li`, as the clause of `head_ok`.
pub open spec fn o3(c: Ctx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, lw: Map<(int, int), PointsTo<usize>>, n: int) -> bool {
    forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) < n ==>
        lw[(fpg(h, j), foff(h, j) / 32)].value()
            + (W as int) * pop_below(mb[(fpg(h, j), foff(h, j) / 32)].value(), foff(h, j) % 32) == paddr(c, h, mk, j)
}

/// An earlier line's bits are not changed by setting bits from `r` on in a
/// later line.
pub proof fn lemma_o3_keep(c: Ctx, m: MCtx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, mb2: Map<(int, int), PointsTo<u32>>,
                           lw: Map<(int, int), PointsTo<usize>>, pi: int, li: int, r: int, z: int)
    requires
        pl_ok(c, h, mk), mshape(c, m, mb), mshape(c, m, mb2), 0 <= pi < c.nf, 0 <= li < nl(c), 32 * li <= r,
        o3(c, h, mk, mb, lw, pi * nl(c) + li),
        forall|i: int, q: int| 0 <= i < c.nf && 0 <= q < c.pw ==>
            (#[trigger] mbit(mb2, i, q) <==> (mbit(mb, i, q) || (i == pi && r < q < r + z))),
    ensures o3(c, h, mk, mb2, lw, pi * nl(c) + li),
{
    assert forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) < pi * nl(c) + li implies
        lw[(fpg(h, j), foff(h, j) / 32)].value()
            + (W as int) * pop_below(mb2[(fpg(h, j), foff(h, j) / 32)].value(), foff(h, j) % 32) == paddr(c, h, mk, j) by {
        lemma_ssz_of(c, h, mk, j);
        lemma_lid_split(c, h, mk, j);
        lemma_line_bound(c, foff(h, j));
        lemma_lid_cmp(nl(c), fpg(h, j), foff(h, j) / 32, pi, li);
        let p2 = fpg(h, j);
        let w2 = foff(h, j) / 32;
        let x = mb[(p2, w2)].value();
        let x2 = mb2[(p2, w2)].value();
        assert forall|t: int| 0 <= t < foff(h, j) % 32 implies bit(x2, t) == bit(x, t) by {
            lemma_mbit_word(mb, p2, w2, t);
            lemma_mbit_word(mb2, p2, w2, t);
            assert(mbit(mb2, p2, 32 * w2 + t) <==> (mbit(mb, p2, 32 * w2 + t) || (p2 == pi && r < 32 * w2 + t < r + z)));
        }
        lemma_pop_agree(x2, x, foff(h, j) % 32);
    }
}

/// A line with objects has its block in a page of the heap.
pub proof fn lemma_bpg_lt_nf(c: Ctx, h: H, mk: Mk, pi: int, li: int)
    requires pl_ok(c, h, mk), 0 <= pi < c.nf, 0 <= li < nl(c), lt(c, h, mk, pi * nl(c) + li) > 0,
    ensures bpg(c, h, mk, pi * nl(c) + li) < c.nf,
{
    lemma_n_split(c, pi, li);
    lemma_lsum_pos(c, h, mk, pi, 32 * li, 32);
    let k = choose|k: int| 32 * li <= k < 32 * li + 32 && #[trigger] ssz(h, mk, pi, k) > 0;
    lemma_ssz(c, h, mk, pi, k);
    let j = choose|j: int| #[trigger] marked(mk, j) && from(h, j) && h.loc[j] == (pi, k)
        && size(h, j) == ssz(h, mk, pi, k) && 0 <= pi < c.nf && 0 <= k && k + ssz(h, mk, pi, k) <= cap(c);
    lemma_ssz_of(c, h, mk, j);
    lemma_line_bound(c, k);
    assert(k / 32 == li) by { assert(32 * (k / 32) <= k < 32 * (k / 32) + 32); }
    assert(lid(c, h, j) == pi * nl(c) + li);
    lemma_dest(c, h, mk, j);
}

/// The cursor after a line, from the placement state at its end.
pub proof fn lemma_pst_next(c: Ctx, h: H, mk: Mk, n: int, a: int, dp: int, lp: int, cur: int)
    requires
        pl_ok(c, h, mk), n >= 0, a == lt(c, h, mk, n),
        (dp, lp) == (if pst(c, h, mk, n).1 + a <= cap(c) { (pst(c, h, mk, n).0, pst(c, h, mk, n).1) }
                     else { (pst(c, h, mk, n).0 + 1, 0int) }),
        cur == lp + a,
    ensures
        pst(c, h, mk, n + 1) == (dp, cur),
        dp == bpg(c, h, mk, n), lp == boff(c, h, mk, n),
{
    lemma_pst_inv(c, h, mk, n);
    lemma_line_split(c, n);
    lemma_lsum_nonneg(c, h, mk, n / nl(c), 32 * (n % nl(c)), 32);
}

/// Before the first line nothing is set but the start bits.
pub proof fn lemma_head_init(c: Ctx, m: MCtx, h: H, mk: Mk, lw: Map<(int, int), PointsTo<usize>>)
    requires pl_ok(c, h, mk), bits_ok(c, m, h, mk), ctx_ok(c), c.pw % 32 == 0,
    ensures head_ok(c, h, mk, mk.mb, lw, 0, 0, 0, 0, 0),
{
    assert(pst(c, h, mk, 0) == (0int, 0int));
    assert(pwi(c) * 0 == 0int);
    assert forall|i: int, q: int| 0 <= i < c.nf && 0 <= q < c.pw implies
        (#[trigger] mbit(mk.mb, i, q) <==> (mstart(h, mk, i, q) || cov_below(c, h, mk, 0 * pwi(c) + 32 * 0, i, q))) by {
        if cov_below(c, h, mk, 0 * pwi(c) + 32 * 0, i, q) {
            let j = choose|j: int| #[trigger] marked(mk, j) && fpg(h, j) == i && foff(h, j) <= q && q < foff(h, j) + size(h, j)
                && src_u(c, h, j) < 0 * pwi(c) + 32 * 0;
            lemma_ssz_of(c, h, mk, j);
            assert(fpg(h, j) * pwi(c) >= 0) by (nonlinear_arith) requires fpg(h, j) >= 0, pwi(c) >= 0;
        }
        if mbit(mk.mb, i, q) {
            let j = choose|j: int| #[trigger] from(h, j) && h.loc[j] == (i, q);
            assert(mbit(mk.mb, fpg(h, j), foff(h, j)));
            assert(marked(mk, j));
            assert(marked(mk, j) && from(h, j) && h.loc[j] == (i, q));
        }
        if mstart(h, mk, i, q) {
            let j = choose|j: int| #[trigger] marked(mk, j) && from(h, j) && h.loc[j] == (i, q);
            lemma_marked_from(h, mk, j);
            assert(mbit(mk.mb, fpg(h, j), foff(h, j)) <==> marked(mk, j));
        }
    }
    assert forall|j: int| #[trigger] marked(mk, j) && lid(c, h, j) < 0 implies false by {
        lemma_lid_split(c, h, mk, j);
    }
}

/// From the end of a page to the start of the next.
pub proof fn lemma_head_page(c: Ctx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, lw: Map<(int, int), PointsTo<usize>>,
                             pi: int, dp: int, cur: int, kp: int)
    requires pl_ok(c, h, mk), 0 <= pi, head_ok(c, h, mk, mb, lw, pi, nl(c), dp, cur, kp),
    ensures head_ok(c, h, mk, mb, lw, pi + 1, 0, dp, cur, 0),
{
    vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, 32);
    assert(32 * nl(c) == pwi(c));
    assert(pi * nl(c) + nl(c) == (pi + 1) * nl(c)) by (nonlinear_arith);
    assert(pi * pwi(c) + 32 * nl(c) == (pi + 1) * pwi(c) + 32 * 0) by (nonlinear_arith) requires 32 * nl(c) == pwi(c);
    assert forall|j: int| #[trigger] marked(mk, j) && fpg(h, j) == pi + 1 && src_u(c, h, j) < (pi + 1) * pwi(c) + 32 * 0 implies
        foff(h, j) + size(h, j) <= 0 by {
        lemma_ssz_of(c, h, mk, j);
        assert(src_u(c, h, j) >= (pi + 1) * pwi(c)) by (nonlinear_arith)
            requires fpg(h, j) == pi + 1, foff(h, j) >= 0;
    }
}

/// A line's objects fit a page.
pub proof fn lemma_lt_cap(c: Ctx, h: H, mk: Mk, n: int)
    requires pl_ok(c, h, mk), n >= 0,
    ensures 0 <= lt(c, h, mk, n) <= cap(c),
{
    lemma_line_split(c, n);
    let p = n / nl(c);
    let l = n % nl(c);
    lemma_lsum_nonneg(c, h, mk, p, 32 * l, 32);
    assert forall|k: int| 32 * l <= k < 32 * l + 32 && #[trigger] ssz(h, mk, p, k) > 0 implies
        0 <= k && k + ssz(h, mk, p, k) <= cap(c) by {
        lemma_ssz(c, h, mk, p, k);
    }
    lemma_lt_le(c, h, mk, n, 0, cap(c));
}

/// The pages' addresses leave room below them for the line words' offsets
/// (the line word of a line is its first object's destination less the
/// words of the line before it, at most 31): checked by the caller.
pub open spec fn pages_high(c: Ctx) -> bool {
    forall|i: int| 0 <= i < c.nf ==> #[trigger] fs(c, i) >= 32 * (W as int)
}

/// Checks `pages_high`.
pub fn check_pages_high(c: &Ctx, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>) -> (r: bool)
    requires ctx_ok(*c), ftab_ok(*c, *ftp),
    ensures r ==> pages_high(*c),
{
    let mut i: usize = 0;
    while i < c.nf
        invariant
            ctx_ok(*c), ftab_ok(*c, *ftp), i <= c.nf,
            forall|j: int| 0 <= j < i ==> #[trigger] fs(*c, j) >= 32 * (W as int),
        decreases c.nf - i,
    {
        let s = ftab_at(c, i, Tracked(ftp));
        proof { lemma_w(); }
        if s < 32 * W {
            return false;
        }
        i += 1;
    }
    true
}

/// The marking with the bits `mb`.
pub open spec fn mk_with(mk0: Mk, mb: Map<(int, int), PointsTo<u32>>) -> Mk {
    Mk { order: mk0.order, pos: mk0.pos, parent: mk0.parent, black: mk0.black, sid: mk0.sid, mb: mb }
}

/// THE PLACEMENT MAP: each marked object to its destination.
pub open spec fn pmap(c: Ctx, h: H, mk: Mk) -> Map<int, (int, int)> {
    Map::new(mk.pos.dom(), |j: int| place_spec(c, h, mk, j))
}

/// The walk over all the pages establishes what the later phases need.
pub proof fn lemma_placed(c: Ctx, m: MCtx, l: LCtx, h: H, mk0: Mk, mb: Map<(int, int), PointsTo<u32>>,
                          lw: Map<(int, int), PointsTo<usize>>, rv: Seq<AVal>, dp: int, cur: int, kp: int)
    requires
        pl_ok(c, h, mk0), mark_base(c, m, h, mk0, rv), mshape(c, m, mb), lshape(c, l, lw),
        head_ok(c, h, mk0, mb, lw, c.nf as int, 0, dp, cur, kp),
    ensures
        placed(c, m, l, h, mk_with(mk0, mb), lw, pmap(c, h, mk0), rv),
{
    let mk1 = mk_with(mk0, mb);
    let pl = pmap(c, h, mk0);
    let pw = pwi(c);
    let nfi = c.nf as int;
    assert(pw * 0 == 0int);
    assert(nfi * pw + 32 * 0 == nfi * pw);
    assert(mk1.order == mk0.order && mk1.pos == mk0.pos && mk1.parent == mk0.parent && mk1.black == mk0.black && mk1.sid == mk0.sid);
    assert(forall|j: int| marked(mk1, j) <==> marked(mk0, j));
    assert(mbk_ok(h, mk1));
    assert forall|k: int| 0 <= k < mk1.order.len() implies #[trigger] mparent_ok(h, mk1, rv, k) by {
        assert(mparent_ok(h, mk0, rv, k));
    }
    assert(mpar_ok(h, mk1, rv));
    assert(black_ok(h, mk1));
    // Everything marked is below the end.
    assert forall|j: int| #[trigger] marked(mk0, j) implies src_u(c, h, j) < nfi * pw && lid(c, h, j) < nfi * nl(c) by {
        lemma_ssz_of(c, h, mk0, j);
        lemma_line_bound(c, foff(h, j));
        lemma_lin_lt(fpg(h, j), nfi, foff(h, j), pw);
        lemma_lin_lt(fpg(h, j), nfi, foff(h, j) / 32, nl(c));
    }
    // fbits_ok.
    assert forall|j: int, t: int| #[trigger] marked(mk1, j) && 0 <= t < size(h, j) implies #[trigger] mbit(mb, fpg(h, j), foff(h, j) + t) by {
        lemma_ssz_of(c, h, mk0, j);
        assert(w1(c, h, mk0, mb, nfi * pw));
        let q = foff(h, j) + t;
        assert(0 <= q < c.pw);
        assert(cov_below(c, h, mk0, nfi * pw, fpg(h, j), q));
    }
    assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw && #[trigger] mbit(mb, i, k) implies
        exists|j: int| #[trigger] marked(mk1, j) && fpg(h, j) == i && foff(h, j) <= k < foff(h, j) + size(h, j) by {
        assert(w1(c, h, mk0, mb, nfi * pw));
        if mstart(h, mk0, i, k) {
            let j = oat(h, mk0, i, k);
            lemma_ssz_of(c, h, mk0, j);
            assert(marked(mk1, j) && fpg(h, j) == i && foff(h, j) <= k < foff(h, j) + size(h, j));
        } else {
            let j = choose|j: int| #[trigger] marked(mk0, j) && fpg(h, j) == i && foff(h, j) <= k && k < foff(h, j) + size(h, j)
                && src_u(c, h, j) < nfi * pw;
            assert(marked(mk1, j));
        }
    }
    assert(fbits_ok(c, m, h, mk1));
    // place_ok.
    assert forall|j: int| #[trigger] marked(mk1, j) implies pl.contains_key(j)
        && 0 <= dpg(pl, j) < c.nf && 0 <= doff(pl, j) && doff(pl, j) + size(h, j) <= c.pw - 1 by {
        lemma_place_props(c, h, mk0, j);
        assert(pl[j] == place_spec(c, h, mk0, j));
    }
    assert forall|j: int| #[trigger] marked(mk1, j) implies le2(pl[j], h.loc[j]) by {
        lemma_place_props(c, h, mk0, j);
        assert(pl[j] == place_spec(c, h, mk0, j));
        assert(h.loc[j] == (fpg(h, j), foff(h, j)));
    }
    assert forall|j1: int, j2: int| marked(mk1, j1) && marked(mk1, j2) && j1 != j2 && #[trigger] dpg(pl, j1) == #[trigger] dpg(pl, j2) implies
        doff(pl, j1) + size(h, j1) <= doff(pl, j2) || doff(pl, j2) + size(h, j2) <= doff(pl, j1) by {
        lemma_place_disjoint(c, h, mk0, j1, j2);
        assert(pl[j1] == place_spec(c, h, mk0, j1) && pl[j2] == place_spec(c, h, mk0, j2));
    }
    assert forall|j1: int, j2: int| marked(mk1, j1) && marked(mk1, j2) && #[trigger] lt2(h.loc[j1], h.loc[j2]) implies
        #[trigger] lt2(pl[j1], pl[j2]) by {
        lemma_ssz_of(c, h, mk0, j1);
        lemma_ssz_of(c, h, mk0, j2);
        assert(h.loc[j1] == (fpg(h, j1), foff(h, j1)) && h.loc[j2] == (fpg(h, j2), foff(h, j2)));
        if fpg(h, j1) < fpg(h, j2) {
            lemma_lin_lt(fpg(h, j1), fpg(h, j2), foff(h, j1), pw);
        }
        assert(src_u(c, h, j1) < src_u(c, h, j2));
        lemma_place_order_lex(c, h, mk0, j1, j2);
        assert(pl[j1] == place_spec(c, h, mk0, j1) && pl[j2] == place_spec(c, h, mk0, j2));
    }
    assert(place_ok(c, h, mk1, pl));
    // lines_ok.
    assert forall|j: int| #[trigger] marked(mk1, j) implies
        lw[(fpg(h, j), foff(h, j) / 32)].value() + W * pop_below(mk1.mb[(fpg(h, j), foff(h, j) / 32)].value(), foff(h, j) % 32)
            == fs(c, dpg(pl, j)) + doff(pl, j) * W by {
        assert(pl[j] == place_spec(c, h, mk0, j));
        assert(lid(c, h, j) < nfi * nl(c));
    }
    assert(lines_ok(c, l, h, mk1, lw, pl));
}

/// Everything that holds while the objects of a line are placed, besides
/// the bits' own invariant: the scan position `e`, `first`, the set bits
/// `strd` of the line word below the first object, the cursor `(dp, cur)`
/// and the line's place `lp`.
pub open spec fn line_inv(c: Ctx, h: H, mk: Mk, mb: Map<(int, int), PointsTo<u32>>, lw0: Map<(int, int), PointsTo<usize>>,
                          pi: int, li: int, e: int, first: bool, strd: int, dp: int, cur: int, lp: int) -> bool {
    let n = pi * nl(c) + li;
    let s0 = pst(c, h, mk, n);
    let a = lsum(h, mk, pi, 32 * li, e - 32 * li);
    &&& 32 * li + 32 <= c.pw
    &&& e <= cap(c)
    &&& 0 <= s0.1 <= cap(c)
    &&& 0 <= s0.0
    &&& inner_inv(c, h, mk, mb, pi, li, e, a, first, strd)
    &&& 0 <= strd <= 31
    &&& o3(c, h, mk, mb, lw0, n)
    &&& 0 <= a <= lt(c, h, mk, n)
    &&& lt(c, h, mk, n) <= cap(c)
    &&& (dp, lp) == (if s0.1 + a <= cap(c) { (s0.0, s0.1) } else { (s0.0 + 1, 0int) })
    &&& cur == lp + a
    &&& 0 <= lp <= cap(c)
}

/// Places the object that starts at `r` in line `li` of page `pi` (found by
/// the scan): its bits, its place. In a prover of its own (its share of the
/// limit varied with the module around it: 59 % under one seed and crate
/// name, GENSWEEP.md 5.1).
#[verifier::spinoff_prover]
pub fn do_obj(c: &Ctx, m: &MCtx, pi: usize, li: usize, ms: usize, s: usize, r: usize,
              e: &mut usize, first: &mut bool, strd: &mut u32, dp: &mut usize, cur: &mut usize, lp: &mut usize,
              Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>, Ghost(lw0): Ghost<Map<(int, int), PointsTo<usize>>>,
              Tracked(ro): Tracked<&Ro>, Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>,
              Tracked(mb): Tracked<&mut Map<(int, int), PointsTo<u32>>>)
    requires
        pl_ok(*c, h, mk), fpages_ok(*c), ctab_ok(*c, ro.ctp), from_ok(*c, h, *fp), mctx_ok(*c, *m),
        mshape(*c, *m, *old(mb)), pi < c.nf, (li as int) < nl(*c), ms == m.mss@[pi as int], s == fs(*c, pi as int),
        line_inv(*c, h, mk, *old(mb), lw0, pi as int, li as int, *old(e) as int, *old(first), *old(strd) as int,
                 *old(dp) as int, *old(cur) as int, *old(lp) as int),
        *old(e) <= r, r < li * 32 + 32,
        forall|k: int| *old(e) <= k < r ==> !#[trigger] mbit(*old(mb), pi as int, k),
        mbit(*old(mb), pi as int, r as int),
    ensures
        mshape(*c, *m, *final(mb)),
        line_inv(*c, h, mk, *final(mb), lw0, pi as int, li as int, *final(e) as int, *final(first), *final(strd) as int,
                 *final(dp) as int, *final(cur) as int, *final(lp) as int),
        *final(e) > *old(e), !*final(first),
{
    hide(fpages_ok);
    let ghost n = pi as int * nl(*c) + li as int;
    let ghost e0 = *e as int;
    let ghost a = lsum(h, mk, pi as int, 32 * li as int, e0 - 32 * li as int);
    let ghost s0 = pst(*c, h, mk, n);
    let b: usize = li * 32;
    proof {
        lemma_w();
        assert(e0 <= r as int && r < c.pw);
        lemma_found(*c, h, mk, *mb, pi as int, e0, r as int);
    }
    let ghost o = oat(h, mk, pi as int, r as int);
    proof {
        lemma_ssz(*c, h, mk, pi as int, r as int);
        lemma_ssz_of(*c, h, mk, o);
        assert(marked(mk, o) && h.loc[o] == (pi as int, r as int));
        lemma_marked_from(h, mk, o);
        lemma_from_obj(*c, h, o);
        lemma_raw_at(*c, h, *fp, o);
        crate::tiling::lemma_fs_room(*c, pi as int);
        assert(fs(*c, pi as int) + pbytes(*c) < usize::MAX);
    }
    let page = c.base.with_addr(s);
    proof { assert(page == fptr(*c, pi as int)); }
    let (z, _lo, _hi) = obj_layout(c, page, r, Ghost(pi as int), Tracked(fp), Ghost(obj(h, o)), Ghost(c.pw as int), Tracked(&ro.ctp));
    proof {
        assert(z as int == size(h, o));
        assert(z as int == ssz(h, mk, pi as int, r as int));
        assert(mb.contains_key((pi as int, li as int)));
    }
    // The line's mark word before the bits are set.
    let mp = mword_ptr(c, m, ms, li, Ghost(pi as int));
    let x0: u32 = *ptr_ref(mp, Tracked(mb.tracked_borrow((pi as int, li as int))));
    let ghost mb1 = *mb;
    fill_bits(c, m, pi, ms, r, z, Tracked(mb));
    proof { lemma_pop_bounds(x0, (r - b) as int); }
    let strd2: u32 = if *first { popcount_below(x0, (r - b) as u32) } else { *strd };
    proof {
        assert(x0 == mb1[(pi as int, li as int)].value());
        lemma_inner_step(*c, *m, h, mk, mb1, *mb, pi as int, li as int, e0, a, *first, *strd as int, r as int, z as int, strd2 as int);
        lemma_o3_keep(*c, *m, h, mk, mb1, *mb, lw0, pi as int, li as int, r as int, z as int);
        lemma_dest(*c, h, mk, o);
        lemma_lt_cap(*c, h, mk, n);
        assert(lsum(h, mk, pi as int, 32 * li as int, (r + z) as int - 32 * li as int) == a + z as int);
        assert(*cur as int + z as int <= 2 * c.pw);
    }
    // The destination: the line's objects share a page; when the block no
    // longer fits, it moves to the next page.
    if *cur + z > c.pw - 1 {
        proof {
            assert(bpg(*c, h, mk, n) == s0.0 + 1);
            assert(s0.0 + 1 <= pi as int);
        }
        *dp = *dp + 1;
        *cur = *cur - *lp;
        *lp = 0;
    }
    *cur = *cur + z;
    *e = r + z;
    *first = false;
    *strd = strd2;
    proof {
        assert(pi as int * nl(*c) + li as int == n);
    }
}

/// Places the objects that start in line `li` of page `pi`: for each, in
/// address order, sets the bits of its words, and gives it the next place
/// (the cursor `(dp, cur)`; the line's objects go to one page); then writes
/// the line word. `kp` is the end of the last object placed in this page.
pub fn do_line(c: &Ctx, m: &MCtx, l: &LCtx, pi: usize, li: usize, ms: usize, ls: usize, s: usize,
               dp: &mut usize, cur: &mut usize, kp: &mut usize,
               Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
               Tracked(ro): Tracked<&Ro>, Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>,
               Tracked(mb): Tracked<&mut Map<(int, int), PointsTo<u32>>>, Tracked(lw): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires
        pl_ok(*c, h, mk), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), from_ok(*c, h, *fp),
        mctx_ok(*c, *m), lctx_ok(*c, *l), pages_high(*c),
        mshape(*c, *m, *old(mb)), lshape(*c, *l, *old(lw)),
        pi < c.nf, (li as int) < nl(*c), ms == m.mss@[pi as int], ls == l.lss@[pi as int], s == fs(*c, pi as int),
        head_ok(*c, h, mk, *old(mb), *old(lw), pi as int, li as int, *old(dp) as int, *old(cur) as int, *old(kp) as int),
    ensures
        mshape(*c, *m, *final(mb)), lshape(*c, *l, *final(lw)),
        head_ok(*c, h, mk, *final(mb), *final(lw), pi as int, li as int + 1, *final(dp) as int, *final(cur) as int, *final(kp) as int),
{
    let ghost n = pi as int * nl(*c) + li as int;
    let ghost lw0 = *lw;
    let ghost s0 = pst(*c, h, mk, n);
    proof {
        lemma_line_room(*c, li as int);
        lemma_pst_inv(*c, h, mk, n);
        lemma_lt_cap(*c, h, mk, n);
        lemma_n_split(*c, pi as int, li as int);
        lemma_w();
    }
    let b: usize = li * 32;
    let mut e: usize = if *kp > b { *kp } else { b };
    let mut first = true;
    let mut strd: u32 = 0;
    let mut lp: usize = *cur;
    proof {
        lemma_head_inner(*c, *m, h, mk, *mb, *lw, pi as int, li as int, *dp as int, *cur as int, *kp as int, e as int);
        assert(s0 == (*dp as int, *cur as int));
        assert(lsum(h, mk, pi as int, 32 * li as int, e as int - 32 * li as int) == 0);
    }
    loop
        invariant
            pl_ok(*c, h, mk), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), from_ok(*c, h, *fp),
            mctx_ok(*c, *m), lctx_ok(*c, *l), pages_high(*c),
            mshape(*c, *m, *mb), *lw == lw0, lshape(*c, *l, *lw),
            pi < c.nf, (li as int) < nl(*c), ms == m.mss@[pi as int], ls == l.lss@[pi as int], s == fs(*c, pi as int),
            n == pi as int * nl(*c) + li as int, s0 == pst(*c, h, mk, n), b == 32 * li,
            line_inv(*c, h, mk, *mb, lw0, pi as int, li as int, e as int, first, strd as int, *dp as int, *cur as int, lp as int),
        ensures forall|k: int| e <= k < 32 * li + 32 ==> !#[trigger] mbit(*mb, pi as int, k),
        decreases c.pw as int - e as int,
    {
        #[cfg(not(feature = "mark-scan"))]
        let r = next_marked(c, m, pi, ms, e, Tracked(&*mb));
        // Hosts (`mark-scan`): the search ends at the line's end (or at `e`,
        // when an object reaches past the line), GENSWEEP.md 6.3.
        #[cfg(feature = "mark-scan")]
        let r = crate::mscan::next_marked_lim(c, m, pi, ms, e, if e > b + 32 { e } else { b + 32 }, Tracked(&*mb));
        if r >= b + 32 {
            break;
        }
        do_obj(c, m, pi, li, ms, s, r, &mut e, &mut first, &mut strd, dp, cur, &mut lp,
               Ghost(h), Ghost(mk), Ghost(lw0), Tracked(ro), Tracked(fp), Tracked(&mut *mb));
    }
    let ghost a = lsum(h, mk, pi as int, 32 * li as int, e as int - 32 * li as int);
    proof {
        lemma_inner_head(*c, *m, h, mk, *mb, *lw, pi as int, li as int, *dp as int, *cur as int, e as int, a, first, strd as int);
        lemma_pst_next(*c, h, mk, n, a, *dp as int, lp as int, *cur as int);
    }
    if !first {
        proof {
            assert(a > 0);
            lemma_bpg_lt_nf(*c, h, mk, pi as int, li as int);
        }
        let sd = ftab_at(c, *dp, Tracked(&ro.ftp));
        proof {
            lemma_w();
            assert(lp * W <= pbytes(*c)) by (nonlinear_arith) requires lp <= cap(*c), cap(*c) < c.pw, W > 0;
            assert((strd as usize) * W <= 31 * W) by (nonlinear_arith) requires strd <= 31, W > 0;
            assert(sd >= 32 * W);
        }
        let addr = sd + lp * W;
        let lbv = addr - (strd as usize) * W;
        let wp = l.lbase.with_addr(ls + W * li);
        proof {
            assert(l.lss@[pi as int] + W * mwords(*c) <= usize::MAX);
            assert((li as int) < mwords(*c));
            assert(wp == lptr(*l, pi as int, li as int));
            assert(lw.contains_key((pi as int, li as int)));
        }
        let ghost lw1 = *lw;
        ptr_mut_write(wp, Tracked(lw.tracked_borrow_mut((pi as int, li as int))), lbv);
        proof {
            assert forall|i: int, w: int| 0 <= i < c.nf && 0 <= w < mwords(*c) implies
                #[trigger] lw.contains_key((i, w)) && lw[(i, w)].ptr() == lptr(*l, i, w) && lw[(i, w)].is_init() by {
                assert(lw1.contains_key((i, w)));
            }
            assert(lbv as int + W * strd as int == fs(*c, *dp as int) + lp as int * W);
            lemma_line_dests(*c, h, mk, *mb, pi as int, li as int, *dp as int, lp as int, a, strd as int, lbv as int);
            assert forall|j: int| #[trigger] marked(mk, j) && lid(*c, h, j) < n + 1 implies
                lw[(fpg(h, j), foff(h, j) / 32)].value()
                    + (W as int) * pop_below(mb[(fpg(h, j), foff(h, j) / 32)].value(), foff(h, j) % 32) == paddr(*c, h, mk, j) by {
                lemma_ssz_of(*c, h, mk, j);
                lemma_lid_split(*c, h, mk, j);
                if lid(*c, h, j) < n {
                    assert(lid(*c, h, j) != n);
                    assert((fpg(h, j), foff(h, j) / 32) != (pi as int, li as int));
                    assert(lw1[(fpg(h, j), foff(h, j) / 32)] == lw[(fpg(h, j), foff(h, j) / 32)]);
                } else {
                    assert(lid(*c, h, j) == n);
                    lemma_line_bound(*c, foff(h, j));
                    assert(fpg(h, j) == pi as int && foff(h, j) / 32 == li as int);
                }
            }
        }
    } else {
        proof {
            assert(lt(*c, h, mk, n) == 0);
            lemma_line_split(*c, n);
            lemma_lsum_zero_rev(*c, h, mk, n / nl(*c), 32 * (n % nl(*c)), 32);
            assert forall|j: int| #[trigger] marked(mk, j) && lid(*c, h, j) < n + 1 implies
                lw[(fpg(h, j), foff(h, j) / 32)].value()
                    + (W as int) * pop_below(mb[(fpg(h, j), foff(h, j) / 32)].value(), foff(h, j) % 32) == paddr(*c, h, mk, j) by {
                lemma_ssz_of(*c, h, mk, j);
                lemma_lid_split(*c, h, mk, j);
                if lid(*c, h, j) == n {
                    lemma_line_bound(*c, foff(h, j));
                    assert(fpg(h, j) == pi as int && foff(h, j) / 32 == li as int);
                    assert(32 * li <= foff(h, j) < 32 * li + 32);
                    assert(ssz(h, mk, pi as int, foff(h, j)) == 0);
                }
            }
        }
    }
    *kp = e;
}

/// THE PLACEMENT PHASE: one walk over the from-space pages, in table
/// order, over the marked objects in address order. Each gets the bits of
/// all its words, and the next place in the heap's own pages (next fit; the
/// objects that start in one 32-word line go to one page), and each line
/// gets its line word. The heap is only read. Afterwards `placed` holds
/// (`dest.rs`) for the ghost placement map `pl`.
pub fn places(c: &Ctx, m: &MCtx, l: &LCtx, Ghost(h): Ghost<H>, Ghost(rv): Ghost<Seq<AVal>>,
              Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>,
              Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>,
              Tracked(mk): Tracked<&mut Mk>, Tracked(lw): Tracked<&mut Map<(int, int), PointsTo<usize>>>) -> (pl: Ghost<Map<int, (int, int)>>)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), from_ok(*c, h, *fp),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *old(lw)),
        mark_base(*c, *m, h, *old(mk), rv), pages_high(*c),
    ensures
        placed(*c, *m, *l, h, *final(mk), *final(lw), pl@, rv),
        pl@ == pmap(*c, h, *old(mk)),
        dense(*c, h, *final(mk), pl@),
        final(mk).order == old(mk).order, final(mk).pos == old(mk).pos, final(mk).parent == old(mk).parent,
        final(mk).black == old(mk).black, final(mk).sid == old(mk).sid,
{
    let ghost mk0 = *mk;
    proof {
        assert(pl_ok(*c, h, mk0));
        lemma_head_init(*c, *m, h, mk0, *lw);
        assert(*mk == mk_with(mk0, mk.mb));
    }
    let mut dp: usize = 0;
    let mut cur: usize = 0;
    let mut pi: usize = 0;
    let nlines = c.pw / 32;
    while pi < c.nf
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), from_ok(*c, h, *fp),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), pages_high(*c),
            pl_ok(*c, h, mk0), mark_base(*c, *m, h, mk0, rv), nlines as int == nl(*c),
            mshape(*c, *m, mk.mb), lshape(*c, *l, *lw), *mk == mk_with(mk0, mk.mb),
            pi <= c.nf,
            head_ok(*c, h, mk0, mk.mb, *lw, pi as int, 0, dp as int, cur as int, 0),
        decreases c.nf - pi,
    {
        let s = ftab_at(c, pi, Tracked(&ro.ftp));
        let ms = mtab_at(c, m, pi, Tracked(mtp));
        let ls = ltab_at(c, l, pi, Tracked(ltp));
        let mut kp: usize = 0;
        let mut li: usize = 0;
        while li < nlines
            invariant
                ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), from_ok(*c, h, *fp),
                mctx_ok(*c, *m), lctx_ok(*c, *l), pages_high(*c),
                pl_ok(*c, h, mk0), nlines as int == nl(*c),
                mshape(*c, *m, mk.mb), lshape(*c, *l, *lw), *mk == mk_with(mk0, mk.mb),
                pi < c.nf, ms == m.mss@[pi as int], ls == l.lss@[pi as int], s == fs(*c, pi as int),
                li <= nlines,
                head_ok(*c, h, mk0, mk.mb, *lw, pi as int, li as int, dp as int, cur as int, kp as int),
            decreases nlines - li,
        {
            do_line(c, m, l, pi, li, ms, ls, s, &mut dp, &mut cur, &mut kp, Ghost(h), Ghost(mk0), Tracked(ro), Tracked(fp),
                    Tracked(&mut mk.mb), Tracked(&mut *lw));
            li += 1;
        }
        proof { lemma_head_page(*c, h, mk0, mk.mb, *lw, pi as int, dp as int, cur as int, kp as int); }
        pi += 1;
    }
    proof {
        lemma_placed(*c, *m, *l, h, mk0, mk.mb, *lw, rv, dp as int, cur as int, 0);
        crate::tiling::lemma_pmap_dense(*c, h, mk0, *mk);
    }
    Ghost(pmap(*c, h, mk0))
}

/// Zero terms sum to zero.
pub proof fn lemma_lsum_zero(h: H, mk: Mk, p: int, b: int, n: int)
    requires forall|k: int| b <= k < b + n ==> #[trigger] ssz(h, mk, p, k) == 0,
    ensures lsum(h, mk, p, b, n) == 0,
    decreases n,
{
    if n > 0 { lemma_lsum_zero(h, mk, p, b, n - 1); }
}

} // verus!
