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

} // verus!
