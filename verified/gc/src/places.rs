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
proof fn lemma_lin(dp: int, cur: int, p: int, k: int, pw: int)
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
proof fn lemma_line_split(c: Ctx, n: int)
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
proof fn lemma_lid_split(c: Ctx, h: H, mk: Mk, j: int)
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
proof fn lemma_bstart(c: Ctx, h: H, mk: Mk, n: int)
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
// The line words: the VM's per-line word of the GC metadata ("cumulative
// mark bits"), one machine word per 32 heap words. The caller gives a table
// of each from-space page's line words (the C++ passes
// `GcMetadata::cumulative_mark_bits_for(page start)`), `pw / 32` words per
// page, and the permission of each such word; the values are not trusted
// (the placement writes the line words it uses and says which they are).

pub struct LCtx {
    pub ltab: *mut usize,
    pub lbase: *mut usize,
    pub lss: Ghost<Seq<usize>>,
}

/// The pointer to the first line word of page `i`.
pub open spec fn lpage(l: LCtx, i: int) -> *mut usize {
    ptr_mut_from_data::<usize>(PtrData::<usize> { addr: l.lss@[i], provenance: l.lbase@.provenance, metadata: () })
}

pub open spec fn lctx_ok(c: Ctx, l: LCtx) -> bool {
    &&& l.lss@.len() == c.nf
    &&& c.pw % 32 == 0
    &&& l.ltab@.addr + c.nf * W <= usize::MAX
    &&& forall|i: int| 0 <= i < c.nf ==> #[trigger] l.lss@[i] + nl(c) * W <= usize::MAX
}

/// The line table's permissions: its `nf` words hold the page line-word
/// addresses.
pub open spec fn ltab_ok(c: Ctx, l: LCtx, ltp: Map<int, PointsTo<usize>>) -> bool {
    forall|i: int| 0 <= i < c.nf ==> #[trigger] wperm_ok(ltp, i, l.ltab, i) && ltp[i].is_init() && ltp[i].value() == l.lss@[i]
}

/// The permissions of every line word (their values may be anything, or
/// uninitialized).
pub open spec fn lperm(c: Ctx, l: LCtx, lw: Map<(int, int), PointsTo<usize>>) -> bool {
    forall|i: int, w: int| 0 <= i < c.nf && 0 <= w < nl(c) ==> #[trigger] wperm_ok(lw, (i, w), lpage(l, i), w)
}

/// Reads entry `i` of the line table.
#[inline(always)]
pub fn ltab_at(c: &Ctx, l: &LCtx, i: usize, Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>) -> (s: usize)
    requires ctx_ok(*c), lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), i < c.nf,
    ensures s == l.lss@[i as int],
{
    proof {
        lemma_w();
        assert(wperm_ok(*ltp, i as int, l.ltab, i as int));
        assert(i * W <= c.nf * W) by (nonlinear_arith) requires i <= c.nf, W > 0;
    }
    rd(l.ltab, i, Ghost(i as int), Tracked(ltp))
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

/// Zero terms sum to zero.
pub proof fn lemma_lsum_zero(h: H, mk: Mk, p: int, b: int, n: int)
    requires forall|k: int| b <= k < b + n ==> #[trigger] ssz(h, mk, p, k) == 0,
    ensures lsum(h, mk, p, b, n) == 0,
    decreases n,
{
    if n > 0 { lemma_lsum_zero(h, mk, p, b, n - 1); }
}

} // verus!
