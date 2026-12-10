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

//! The live words of a sweep (SWEEP.md, stage S1): what `sweep::sweep_page`
//! and `sweep::sweep_pages` count while they walk the mark bits, and what
//! the count means. The live words of page `p` are `places::lsum(h, mk, p,
//! 0, pw)`, the sum of the sizes of the marked objects that start on the
//! page; the sweep's total is their sum over the pages (`tlive`), at most
//! the sum of the new tops (`stops`): the difference is the waste the
//! sweep leaves (the one-word fillers below the tops), which the glue's
//! compaction trigger reads.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::copy::*;
use crate::mark::*;
use crate::places::*;
use crate::sweep::*;

verus! {

/// The live words of the pages `0 .. n` (each page's marked objects' sizes).
pub open spec fn tlive(h: H, mk: Mk, pw: int, n: int) -> int
    decreases n,
{
    if n <= 0 { 0 } else { tlive(h, mk, pw, n - 1) + lsum(h, mk, n - 1, 0, pw) }
}

/// The sum of the new tops of the pages `0 .. n` in the `tused` table.
pub open spec fn stops(tup: Map<int, PointsTo<usize>>, n: int) -> int
    decreases n,
{
    if n <= 0 { 0 } else { stops(tup, n - 1) + tup[n - 1].value() as int }
}

/// The sum of the tops reads only the pages below `n`.
pub proof fn lemma_stops_frame(t1: Map<int, PointsTo<usize>>, t2: Map<int, PointsTo<usize>>, n: int)
    requires forall|p: int| 0 <= p < n ==> #[trigger] t1[p].value() == t2[p].value(),
    ensures stops(t1, n) == stops(t2, n),
    decreases n,
{
    if n > 0 {
        lemma_stops_frame(t1, t2, n - 1);
    }
}

/// No marked object starts in `b .. b + n` of page `p`: no live words there.
pub proof fn lemma_lsum_none(h: H, mk: Mk, p: int, b: int, n: int)
    requires n >= 0, forall|q: int| b <= q < b + n ==> !#[trigger] mstart(h, mk, p, q),
    ensures lsum(h, mk, p, b, n) == 0,
    decreases n,
{
    if n > 0 {
        lemma_lsum_none(h, mk, p, b, n - 1);
        assert(!mstart(h, mk, p, b + n - 1));
    }
}

/// A clear mark bit: no marked object starts there.
pub proof fn lemma_nobit_nostart(c: Ctx, m: MCtx, h: H, mk: Mk, p: int, q: int)
    requires bits_ok(c, m, h, mk), !mbit(mk.mb, p, q),
    ensures !mstart(h, mk, p, q),
{
    if mstart(h, mk, p, q) {
        let j = choose|j: int| #[trigger] marked(mk, j) && from(h, j) && h.loc[j] == (p, q);
        assert(mbit(mk.mb, fpg(h, j), foff(h, j)));
    }
}

/// Inside a from-space object no other object starts.
pub proof fn lemma_inside_nostart(c: Ctx, h: H, mk: Mk, j: int, q: int)
    requires heap_ok(c, h), from(h, j), foff(h, j) < q < foff(h, j) + size(h, j),
    ensures !mstart(h, mk, fpg(h, j), q),
{
    if mstart(h, mk, fpg(h, j), q) {
        let j2 = choose|j2: int| #[trigger] marked(mk, j2) && from(h, j2) && h.loc[j2] == (fpg(h, j), q);
        assert(j2 != j);
        assert(fdisjoint(h, j, j2));
        lemma_from_obj(c, h, j2);
    }
}

/// THE COUNT'S STEP: after the clear bits `e0 .. k` and the marked object
/// `j` at `k`, the live words of the page up to the object's end are those
/// up to `e0` plus the object's size.
pub proof fn lemma_lsum_step(c: Ctx, m: MCtx, h: H, mk: Mk, p: int, e0: int, k: int, j: int)
    requires
        heap_ok(c, h), bits_ok(c, m, h, mk), 0 <= e0 <= k, pobj(h, mk, p, j), foff(h, j) == k,
        forall|q: int| e0 <= q < k ==> !#[trigger] mbit(mk.mb, p, q),
    ensures
        size(h, j) >= 1,
        lsum(h, mk, p, 0, k + size(h, j)) == lsum(h, mk, p, 0, e0) + size(h, j),
{
    lemma_from_obj(c, h, j);
    let sz = size(h, j);
    assert forall|q: int| e0 <= q < e0 + (k - e0) implies !#[trigger] mstart(h, mk, p, q) by {
        lemma_nobit_nostart(c, m, h, mk, p, q);
    }
    lemma_lsum_none(h, mk, p, e0, k - e0);
    assert forall|q: int| k + 1 <= q < k + 1 + (sz - 1) implies !#[trigger] mstart(h, mk, p, q) by {
        lemma_inside_nostart(c, h, mk, j, q);
    }
    lemma_lsum_none(h, mk, p, k + 1, sz - 1);
    // The object at `k` is `j`.
    assert(marked(mk, j) && from(h, j) && h.loc[j] == (p, k));
    assert(mstart(h, mk, p, k));
    let j2 = oat(h, mk, p, k);
    lemma_one_obj(c, h, j, j2);
    assert(ssz(h, mk, p, k) == sz);
    assert(lsum(h, mk, p, k, 1) == lsum(h, mk, p, k, 0) + ssz(h, mk, p, k));
    lemma_lsum_split(h, mk, p, 0, e0, k - e0);
    lemma_lsum_split(h, mk, p, 0, k, sz);
    lemma_lsum_split(h, mk, p, k, 1, sz - 1);
}

/// THE COUNT'S END: no bit from `e` on, so the page's live words are those
/// below `e`.
pub proof fn lemma_lsum_end(c: Ctx, m: MCtx, h: H, mk: Mk, p: int, e: int)
    requires
        bits_ok(c, m, h, mk), 0 <= e <= c.pw,
        forall|q: int| e <= q < c.pw ==> !#[trigger] mbit(mk.mb, p, q),
    ensures
        lsum(h, mk, p, 0, c.pw as int) == lsum(h, mk, p, 0, e),
{
    assert forall|q: int| e <= q < e + (c.pw - e) implies !#[trigger] mstart(h, mk, p, q) by {
        lemma_nobit_nostart(c, m, h, mk, p, q);
    }
    lemma_lsum_none(h, mk, p, e, c.pw - e);
    lemma_lsum_split(h, mk, p, 0, e, c.pw - e);
}

/// The pages lie in the address space one after the other: page `i`
/// starts at least `i` pages above address 0.
pub proof fn lemma_fs_lower(c: Ctx, i: int)
    requires fpages_ok(c), 0 <= i < c.nf,
    ensures fs(c, i) >= i * pbytes(c),
    decreases i,
{
    if i > 0 {
        lemma_fs_lower(c, i - 1);
        assert(fs(c, i - 1) + pbytes(c) <= fs(c, i));
        assert(i * pbytes(c) == (i - 1) * pbytes(c) + pbytes(c)) by (nonlinear_arith);
    } else {
        assert(c.fss@[0] as int >= 0);
    }
}

/// So the words of the first `i + 1` pages can be counted in a word.
pub proof fn lemma_pages_words(c: Ctx, i: int)
    requires ctx_ok(c), fpages_ok(c), 0 <= i < c.nf,
    ensures (i + 1) * (c.pw as int) < usize::MAX,
{
    lemma_fs_lower(c, i);
    lemma_w();
    assert(fs(c, i) + pbytes(c) < usize::MAX);
    assert((i + 1) * pbytes(c) == i * pbytes(c) + pbytes(c)) by (nonlinear_arith);
    assert((i + 1) * (c.pw as int) <= (i + 1) * pbytes(c)) by (nonlinear_arith)
        requires pbytes(c) == c.pw * W, W >= 1, i >= 0;
}

} // verus!
