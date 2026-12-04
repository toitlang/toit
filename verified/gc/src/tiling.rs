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

//! The tiling of the pages an in-place collection keeps (GENERATIONAL.md
//! sections 8.4 and 11): after `icollect::collect_ip` every kept page is
//! walkable object by object, as the next minor collection's card scan
//! (`gscan::gather`, hypothesis `gscan::otiled`) walks the old pages.
//!
//! - `kept_dense` (opaque, part of `icollect::ip_done`): a non-empty kept
//!   page starts with a copy; each copy ends at its page's top or where
//!   another copy starts; every word below a page's top lies in a copy.
//!   It follows from the placement's density (`dest::dense`, proved for the
//!   placement map by `lemma_pmap_dense`, which `places::places` calls) and
//!   the slide's tops (`slide::tops_ends`: each non-zero top is a
//!   destination's end): `lemma_kept_dense`.
//! - `lemma_kept_otiled`, THE PAGE WALK: with the copies' words of
//!   `statement::collected_objs` (stacks shrunk, their fillers named by
//!   `shrink::lemma_cimg_fillers`), `kept_dense` gives `gscan::otiled` for
//!   the kept pages, the copies located at their places, each copy's size
//!   that of its shrunk image.
//! - The next minor collection's old space: the old pages stay tiled
//!   through the write-back (`lemma_old_tiled_scatter`; writes strictly
//!   inside objects: `lemma_otiled_frame`, `lemma_otiled_scatter`), and the
//!   kept pages appended after them are tiled with them
//!   (`lemma_otiled_append`).

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::cheney::*;
use crate::copy::*;
use crate::collect::*;
use crate::statement::*;
use crate::shrink::*;
use crate::mark::*;
use crate::dest::*;
use crate::update::*;
use crate::slide::*;
use crate::inplace::*;
use crate::fin::*;
use crate::weak::*;
use crate::icollect::*;
use crate::places::*;
use crate::gscan::*;
use crate::gen::*;
use crate::gmin::*;
#[cfg(verus_keep_ghost)]
use crate::tail::filler_word;

verus! {

// ---------------------------------------------------------------------------
// The density of the placement map (`places.rs`; here to leave that
// module's Z3 context as it was).

/// The last marked object that starts in `b .. b + n`, when there is one:
/// the sum is the sum before it plus its size.
pub proof fn lemma_lsum_last(c: Ctx, h: H, mk: Mk, p: int, b: int, n: int)
    requires pl_ok(c, h, mk), n >= 0, lsum(h, mk, p, b, n) > 0,
    ensures
        exists|k: int| b <= k < b + n && #[trigger] ssz(h, mk, p, k) > 0
            && lsum(h, mk, p, b, n) == lsum(h, mk, p, b, k - b) + ssz(h, mk, p, k),
    decreases n,
{
    if n == 0 {
        assert(lsum(h, mk, p, b, n) == 0);
    } else {
        lemma_ssz(c, h, mk, p, b + n - 1);
        if ssz(h, mk, p, b + n - 1) > 0 {
            let k = b + n - 1;
            assert(k - b == n - 1);
            assert(b <= k < b + n && ssz(h, mk, p, k) > 0 && lsum(h, mk, p, b, n) == lsum(h, mk, p, b, k - b) + ssz(h, mk, p, k));
        } else {
            lemma_lsum_last(c, h, mk, p, b, n - 1);
        }
    }
}

/// A word offset in a line has the line's number.
proof fn lemma_in_line(c: Ctx, k: int, l: int)
    requires ctx_ok(c), c.pw % 32 == 0, 0 <= k <= cap(c), 32 * l <= k < 32 * l + 32,
    ensures k / 32 == l, k % 32 == k - 32 * l,
{
    lemma_line_bound(c, k);
    assert(k / 32 == l) by (nonlinear_arith)
        requires 32 * l <= k < 32 * l + 32, 32 * (k / 32) <= k < 32 * (k / 32) + 32;
}

/// The cursor is past the start of a page only after a non-empty line that
/// left it where it is.
proof fn lemma_pst_last(c: Ctx, h: H, mk: Mk, n: int)
    requires pl_ok(c, h, mk), n >= 0, pst(c, h, mk, n).1 > 0,
    ensures exists|n2: int| 0 <= n2 < n && #[trigger] lt(c, h, mk, n2) > 0 && pst(c, h, mk, n2 + 1) == pst(c, h, mk, n),
    decreases n,
{
    if n == 0 {
        assert(pst(c, h, mk, 0) == (0int, 0int));
    } else if lt(c, h, mk, n - 1) > 0 {
        assert(pst(c, h, mk, (n - 1) + 1) == pst(c, h, mk, n));
    } else {
        lemma_lsum_nonneg(c, h, mk, (n - 1) / nl(c), 32 * ((n - 1) % nl(c)), 32);
        assert(pst(c, h, mk, n) == pst(c, h, mk, n - 1));
        lemma_pst_last(c, h, mk, n - 1);
    }
}

/// The marked object that ends a non-empty line `n` ends where its block
/// ends (linear words).
proof fn lemma_line_end(c: Ctx, h: H, mk: Mk, n: int)
    requires pl_ok(c, h, mk), n >= 0, lt(c, h, mk, n) > 0,
    ensures exists|j2: int| #[trigger] marked(mk, j2) && dest_u(c, h, mk, j2) + size(h, j2) == bstart(c, h, mk, n) + lt(c, h, mk, n),
{
    let p = n / nl(c);
    let l = n % nl(c);
    lemma_line_split(c, n);
    lemma_lsum_last(c, h, mk, p, 32 * l, 32);
    let k = choose|k: int| 32 * l <= k < 32 * l + 32 && #[trigger] ssz(h, mk, p, k) > 0
        && lsum(h, mk, p, 32 * l, 32) == lsum(h, mk, p, 32 * l, k - 32 * l) + ssz(h, mk, p, k);
    lemma_ssz(c, h, mk, p, k);
    let j2 = choose|j: int| #[trigger] marked(mk, j) && from(h, j) && h.loc[j] == (p, k)
        && size(h, j) == ssz(h, mk, p, k) && 0 <= p < c.nf && 0 <= k && k + ssz(h, mk, p, k) <= cap(c);
    lemma_in_line(c, k, l);
    assert(fpg(h, j2) == p && foff(h, j2) == k);
    assert(lid(c, h, j2) == n);
    assert(dest_u(c, h, mk, j2) == bstart(c, h, mk, n) + lsum(h, mk, p, 32 * l, k - 32 * l));
}

/// Two linear positions in pages of `pw` words with offsets below `pw` are
/// equal only with equal pages and offsets.
proof fn lemma_lin_eq(a: int, x: int, b: int, y: int, pw: int)
    requires pw > 0, 0 <= x < pw, 0 <= y < pw, a * pw + x == b * pw + y,
    ensures a == b, x == y,
{
    lemma_lin(a, x, b, y, pw);
    lemma_lin(b, y, a, x, pw);
}

/// A destination that ends where another starts (linear words) ends there
/// on the same page.
proof fn lemma_end_pred(c: Ctx, h: H, mk: Mk, j: int, j2: int)
    requires pl_ok(c, h, mk), marked(mk, j), marked(mk, j2), dest_u(c, h, mk, j2) + size(h, j2) == dest_u(c, h, mk, j),
    ensures
        place_spec(c, h, mk, j2).0 == place_spec(c, h, mk, j).0,
        place_spec(c, h, mk, j2).1 + size(h, j2) == place_spec(c, h, mk, j).1,
{
    lemma_place_props(c, h, mk, j);
    lemma_place_props(c, h, mk, j2);
    let d = place_spec(c, h, mk, j);
    let d2 = place_spec(c, h, mk, j2);
    lemma_ssz_of(c, h, mk, j2);
    assert(0 <= d2.1 + size(h, j2) < pwi(c));
    lemma_lin_eq(d.0, d.1, d2.0, d2.1 + size(h, j2), pwi(c));
}

/// THE PLACEMENT IS DENSE, for one object: its destination starts its page
/// or another marked object's destination ends where it starts.
pub proof fn lemma_dest_pred(c: Ctx, h: H, mk: Mk, j: int)
    requires pl_ok(c, h, mk), marked(mk, j),
    ensures
        place_spec(c, h, mk, j).1 == 0 || exists|j2: int| #[trigger] marked(mk, j2)
            && place_spec(c, h, mk, j2).0 == place_spec(c, h, mk, j).0
            && place_spec(c, h, mk, j2).1 + size(h, j2) == place_spec(c, h, mk, j).1,
{
    lemma_dest(c, h, mk, j);
    lemma_ssz_of(c, h, mk, j);
    lemma_lid_split(c, h, mk, j);
    lemma_place_props(c, h, mk, j);
    let n = lid(c, h, j);
    let p = fpg(h, j);
    let k = foff(h, j);
    let l = k / 32;
    let b = 32 * l;
    let d = place_spec(c, h, mk, j);
    lemma_line_bound(c, k);
    let pre = lsum(h, mk, p, b, k % 32);
    lemma_bstart(c, h, mk, n);
    if pre > 0 {
        // The last object before `j` in its line.
        lemma_lsum_last(c, h, mk, p, b, k % 32);
        let k2 = choose|k2: int| b <= k2 < b + k % 32 && #[trigger] ssz(h, mk, p, k2) > 0
            && lsum(h, mk, p, b, k % 32) == lsum(h, mk, p, b, k2 - b) + ssz(h, mk, p, k2);
        lemma_ssz(c, h, mk, p, k2);
        let j2 = choose|j: int| #[trigger] marked(mk, j) && from(h, j) && h.loc[j] == (p, k2)
            && size(h, j) == ssz(h, mk, p, k2) && 0 <= p < c.nf && 0 <= k2 && k2 + ssz(h, mk, p, k2) <= cap(c);
        lemma_in_line(c, k2, l);
        assert(fpg(h, j2) == p && foff(h, j2) == k2);
        assert(lid(c, h, j2) == n);
        assert(dest_u(c, h, mk, j2) + size(h, j2) == dest_u(c, h, mk, j));
        lemma_end_pred(c, h, mk, j, j2);
    } else if boff(c, h, mk, n) == 0 {
        lemma_lin_eq(d.0, d.1, bpg(c, h, mk, n), boff(c, h, mk, n) + pre, pwi(c));
    } else {
        // The block is at the cursor, which is past its page's start: the
        // last object of the last non-empty line before ends there.
        let s = pst(c, h, mk, n);
        assert(s.1 + lt(c, h, mk, n) <= cap(c) && s.1 > 0);
        lemma_pst_last(c, h, mk, n);
        let n2 = choose|n2: int| 0 <= n2 < n && #[trigger] lt(c, h, mk, n2) > 0 && pst(c, h, mk, n2 + 1) == pst(c, h, mk, n);
        lemma_bstart(c, h, mk, n2);
        lemma_line_end(c, h, mk, n2);
        let j2 = choose|j2: int| #[trigger] marked(mk, j2) && dest_u(c, h, mk, j2) + size(h, j2) == bstart(c, h, mk, n2) + lt(c, h, mk, n2);
        assert(dest_u(c, h, mk, j2) + size(h, j2) == dest_u(c, h, mk, j));
        lemma_end_pred(c, h, mk, j, j2);
    }
}

/// THE PLACEMENT MAP IS DENSE (`places::places` ensures it).
pub proof fn lemma_pmap_dense(c: Ctx, h: H, mk0: Mk, mk1: Mk)
    requires pl_ok(c, h, mk0), mk1.pos == mk0.pos,
    ensures dense(c, h, mk1, pmap(c, h, mk0)),
{
    reveal(dense);
    let pl = pmap(c, h, mk0);
    assert forall|j: int| #[trigger] marked(mk1, j) implies doff(pl, j) == 0
        || exists|j2: int| #[trigger] marked(mk1, j2) && dpg(pl, j2) == dpg(pl, j) && doff(pl, j2) + size(h, j2) == doff(pl, j) by {
        assert(marked(mk0, j));
        lemma_dest_pred(c, h, mk0, j);
        assert(pl[j] == place_spec(c, h, mk0, j));
        if place_spec(c, h, mk0, j).1 != 0 {
            let j2 = choose|j2: int| #[trigger] marked(mk0, j2)
                && place_spec(c, h, mk0, j2).0 == place_spec(c, h, mk0, j).0
                && place_spec(c, h, mk0, j2).1 + size(h, j2) == place_spec(c, h, mk0, j).1;
            assert(pl[j2] == place_spec(c, h, mk0, j2));
            assert(marked(mk1, j2));
        }
    }
}

// ---------------------------------------------------------------------------
// The tops (`slide.rs`).

/// All tops zero.
pub proof fn lemma_tops_ends_zero(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, tup: Map<int, PointsTo<usize>>)
    requires forall|p: int| 0 <= p < c.nf ==> #[trigger] tup[p].value() == 0,
    ensures tops_ends(c, h, mk, pl, tup),
{
    reveal(tops_ends);
}

/// One top set to a destination's end.
pub proof fn lemma_tops_ends_write(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, tup0: Map<int, PointsTo<usize>>,
                                   tup: Map<int, PointsTo<usize>>, j: int)
    requires
        tops_ends(c, h, mk, pl, tup0), marked(mk, j),
        tup[dpg(pl, j)].value() == doff(pl, j) + size(h, j),
        forall|p: int| p != dpg(pl, j) ==> #[trigger] tup[p] == tup0[p],
    ensures tops_ends(c, h, mk, pl, tup),
{
    reveal(tops_ends);
    assert forall|p: int| 0 <= p < c.nf && #[trigger] tup[p].value() != 0 implies
        exists|j2: int| #[trigger] marked(mk, j2) && dpg(pl, j2) == p && doff(pl, j2) + size(h, j2) == tup[p].value() by {
        if p == dpg(pl, j) {
            assert(marked(mk, j) && dpg(pl, j) == p && doff(pl, j) + size(h, j) == tup[p].value());
        } else {
            assert(tup[p] == tup0[p]);
            assert(tup0[p].value() != 0);
        }
    }
}

/// A page's start and room (`fpages_ok` without its pairwise order).
pub proof fn lemma_fs_room(c: Ctx, i: int)
    requires fpages_ok(c), 0 <= i < c.nf,
    ensures fs(c, i) % (W as int) == 0, fs(c, i) + pbytes(c) < usize::MAX,
{
}

/// From the end of a page to the start of the next.
pub proof fn lemma_tops_next(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                             tn: int, pi: int)
    requires heap_ok(c, h), mbk_ok(h, mk), tops_ok(c, h, mk, pl, tused, tup, tn, (pi, c.pw as int)),
    ensures tops_ok(c, h, mk, pl, tused, tup, tn, (pi + 1, 0int)),
{
    assert forall|j: int| #[trigger] marked(mk, j) && lt2(h.loc[j], (pi + 1, 0int)) implies
        dpg(pl, j) < tn && doff(pl, j) + size(h, j) <= tup[dpg(pl, j)].value() by {
        lemma_msize(c, h, mk, j);
        assert(lt2(h.loc[j], (pi, c.pw as int)));
    }
}

// ---------------------------------------------------------------------------
// Walks along the destinations of one page.

/// What the walks need: the placement's properties and its density.
pub open spec fn walk_ok(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>) -> bool {
    &&& heap_ok(c, h)
    &&& mbk_ok(h, mk)
    &&& place_ok(c, h, mk, pl)
    &&& dense(c, h, mk, pl)
}

/// A marked object's size is positive.
proof fn lemma_msize(c: Ctx, h: H, mk: Mk, j: int)
    requires heap_ok(c, h), mbk_ok(h, mk), marked(mk, j),
    ensures from(h, j), 0 <= j < h.objs.len(), 1 <= size(h, j), 0 <= fpg(h, j) < c.nf,
{
    assert(from(h, mk.order[mk.pos[j]]));
    lemma_from_obj(c, h, j);
}

/// The predecessor of a destination that does not start its page.
proof fn lemma_pred(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, x: int) -> (x2: int)
    requires walk_ok(c, h, mk, pl), marked(mk, x), doff(pl, x) != 0,
    ensures
        marked(mk, x2), dpg(pl, x2) == dpg(pl, x), doff(pl, x2) + size(h, x2) == doff(pl, x),
        0 <= doff(pl, x2) < doff(pl, x),
{
    reveal(dense);
    let x2 = choose|x2: int| #[trigger] marked(mk, x2) && dpg(pl, x2) == dpg(pl, x) && doff(pl, x2) + size(h, x2) == doff(pl, x);
    lemma_msize(c, h, mk, x2);
    x2
}

/// Down the predecessors: a page with a destination has one at offset 0.
proof fn lemma_down_start(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, x: int)
    requires walk_ok(c, h, mk, pl), marked(mk, x),
    ensures exists|y: int| #[trigger] marked(mk, y) && dpg(pl, y) == dpg(pl, x) && doff(pl, y) == 0,
    decreases doff(pl, x),
{
    if doff(pl, x) != 0 {
        let x2 = lemma_pred(c, h, mk, pl, x);
        lemma_down_start(c, h, mk, pl, x2);
    } else {
        assert(marked(mk, x) && dpg(pl, x) == dpg(pl, x) && doff(pl, x) == 0);
    }
}

/// Down the predecessors from a destination `x` that starts at or after the
/// end `e` of destination `j` on its page: a destination starts at `e`.
proof fn lemma_up_to(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, j: int, x: int)
    requires
        walk_ok(c, h, mk, pl), marked(mk, j), marked(mk, x), dpg(pl, x) == dpg(pl, j),
        doff(pl, x) >= doff(pl, j) + size(h, j),
    ensures exists|y: int| #[trigger] marked(mk, y) && dpg(pl, y) == dpg(pl, j) && doff(pl, y) == doff(pl, j) + size(h, j),
    decreases doff(pl, x),
{
    lemma_msize(c, h, mk, j);
    if doff(pl, x) == doff(pl, j) + size(h, j) {
        assert(marked(mk, x) && dpg(pl, x) == dpg(pl, j) && doff(pl, x) == doff(pl, j) + size(h, j));
    } else {
        assert(doff(pl, j) >= 0);
        let x2 = lemma_pred(c, h, mk, pl, x);
        assert(x2 != j);
        // `x2` ends after `j` ends, so it starts at or after `j`'s end.
        assert(doff(pl, x2) + size(h, x2) <= doff(pl, j) || doff(pl, j) + size(h, j) <= doff(pl, x2));
        lemma_up_to(c, h, mk, pl, j, x2);
    }
}

/// Down the predecessors: every offset below a destination's end on its
/// page lies in a destination.
proof fn lemma_cover(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, x: int, o: int)
    requires walk_ok(c, h, mk, pl), marked(mk, x), 0 <= o < doff(pl, x) + size(h, x),
    ensures exists|y: int| #[trigger] marked(mk, y) && dpg(pl, y) == dpg(pl, x) && doff(pl, y) <= o < doff(pl, y) + size(h, y),
    decreases doff(pl, x),
{
    if doff(pl, x) <= o {
        assert(marked(mk, x) && dpg(pl, x) == dpg(pl, x) && doff(pl, x) <= o < doff(pl, x) + size(h, x));
    } else {
        let x2 = lemma_pred(c, h, mk, pl, x);
        lemma_cover(c, h, mk, pl, x2, o);
    }
}

// ---------------------------------------------------------------------------
// The kept pages.

/// A copy starts at offset `o` of kept page `p`.
pub open spec fn copy_at(h: H, st: St, p: int, o: int) -> bool {
    exists|j: int| 0 <= j < h.objs.len() && #[trigger] copied(st, j) && cpg(st, j) == p && coff(st, j) == o
}

/// Offset `o` of kept page `p` lies in a copy's extent.
pub open spec fn in_copy(h: H, st: St, p: int, o: int) -> bool {
    exists|j: int| 0 <= j < h.objs.len() && #[trigger] copied(st, j) && cpg(st, j) == p && coff(st, j) <= o < coff(st, j) + size(h, j)
}

/// THE KEPT PAGES ARE DENSE: a non-empty kept page starts with a copy, each
/// copy ends at its page's top (`St::tus`) or where another copy starts,
/// and every word below a kept page's top lies in a copy (extents as in
/// `h`, before stack shrinking).
#[verifier::opaque]
pub open spec fn kept_dense(h: H, st: St, tn: int) -> bool {
    &&& forall|p: int| 0 <= p < tn && #[trigger] st.tus[p] > 0 ==> copy_at(h, st, p, 0)
    &&& forall|j: int| 0 <= j < h.objs.len() && #[trigger] copied(st, j) ==>
            coff(st, j) + size(h, j) == st.tus[cpg(st, j)] || copy_at(h, st, cpg(st, j), coff(st, j) + size(h, j))
    &&& forall|p: int, o: int| 0 <= p < tn && 0 <= o < st.tus[p] ==> #[trigger] in_copy(h, st, p, o)
}

/// The kept pages are dense after the slide: from the placement's density
/// and the slide's tops.
pub proof fn lemma_kept_dense(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                              rp: Map<int, PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>, tn: int)
    requires
        heap_ok(c, h), mbk_ok(h, mk), place_ok(c, h, mk, pl), dense(c, h, mk, pl),
        tops_ok(c, h, mk, pl, tused, tup, tn, (c.nf as int, 0int)),
    ensures kept_dense(h, ip_st(c, h, mk, pl, fp, rp, tup, tn), tn),
{
    reveal(kept_dense);
    reveal(tops_ends);
    let st = ip_st(c, h, mk, pl, fp, rp, tup, tn);
    let n = h.objs.len() as int;
    assert(walk_ok(c, h, mk, pl));
    // The copies are the marked objects at their destinations, below the tops.
    assert forall|j: int| #[trigger] marked(mk, j) implies copied(st, j) && cpg(st, j) == dpg(pl, j) && coff(st, j) == doff(pl, j)
        && 0 <= j < n && dpg(pl, j) < tn && doff(pl, j) + size(h, j) <= tup[dpg(pl, j)].value() by {
        assert(0 <= mk.pos[j] < mk.order.len() && mk.order[mk.pos[j]] == j);
        lemma_msize(c, h, mk, j);
        assert(lt2(h.loc[j], (c.nf as int, 0int)));
    }
    assert forall|p: int| 0 <= p < tn implies #[trigger] st.tus[p] == tup[p].value() by {}
    // A non-empty page starts with a copy.
    assert forall|p: int| 0 <= p < tn && #[trigger] st.tus[p] > 0 implies copy_at(h, st, p, 0) by {
        assert(tup[p].value() != 0);
        let jt = choose|jt: int| #[trigger] marked(mk, jt) && dpg(pl, jt) == p && doff(pl, jt) + size(h, jt) == tup[p].value();
        lemma_down_start(c, h, mk, pl, jt);
        let y = choose|y: int| #[trigger] marked(mk, y) && dpg(pl, y) == dpg(pl, jt) && doff(pl, y) == 0;
        assert(copied(st, y) && cpg(st, y) == p && coff(st, y) == 0);
    }
    // Each copy ends at the top or where another starts.
    assert forall|j: int| 0 <= j < n && #[trigger] copied(st, j) implies
        coff(st, j) + size(h, j) == st.tus[cpg(st, j)] || copy_at(h, st, cpg(st, j), coff(st, j) + size(h, j)) by {
        assert(marked(mk, j));
        let p = dpg(pl, j);
        let e = doff(pl, j) + size(h, j);
        lemma_msize(c, h, mk, j);
        assert(0 <= p < tn && 0 <= doff(pl, j) && e <= tup[p].value() && st.tus[p] == tup[p].value());
        if e != st.tus[p] {
            assert(tup[p].value() != 0);
            let jt = choose|jt: int| #[trigger] marked(mk, jt) && dpg(pl, jt) == p && doff(pl, jt) + size(h, jt) == tup[p].value();
            assert(jt != j);
            assert(doff(pl, jt) + size(h, jt) <= doff(pl, j) || e <= doff(pl, jt));
            lemma_up_to(c, h, mk, pl, j, jt);
            let y = choose|y: int| #[trigger] marked(mk, y) && dpg(pl, y) == dpg(pl, j) && doff(pl, y) == e;
            assert(copied(st, y) && cpg(st, y) == p && coff(st, y) == e);
        }
    }
    // Every word below a top lies in a copy.
    assert forall|p: int, o: int| 0 <= p < tn && 0 <= o < st.tus[p] implies #[trigger] in_copy(h, st, p, o) by {
        assert(tup[p].value() != 0);
        let jt = choose|jt: int| #[trigger] marked(mk, jt) && dpg(pl, jt) == p && doff(pl, jt) + size(h, jt) == tup[p].value();
        lemma_cover(c, h, mk, pl, jt, o);
        let y = choose|y: int| #[trigger] marked(mk, y) && dpg(pl, y) == dpg(pl, jt) && doff(pl, y) <= o < doff(pl, y) + size(h, y);
        assert(copied(st, y) && cpg(st, y) == p && coff(st, y) <= o < coff(st, y) + size(h, y));
    }
}

/// THE PAGE WALK: the kept pages, with the copies located at their places
/// (`ol`, old page `p` = kept page `p`, used words the tops), each copy's
/// size that of its shrunk image (`h2`), and the kept pages' words (`op`),
/// are tiled by objects and one-word fillers (`gscan::otiled`).
pub proof fn lemma_kept_otiled(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>, tn: int,
                               oc: OCtx, h2: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>)
    requires
        heap_ok(c, h), collected_objs(c, h, st, rptr, rv, rvp, tn), kept_dense(h, st, tn),
        oc.no == tn,
        forall|p: int| 0 <= p < tn ==> #[trigger] oend(oc, p) == st.tus[p],
        forall|j: int| #[trigger] ol.contains_key(j) <==> 0 <= j < h.objs.len() && copied(st, j),
        forall|j: int| #[trigger] ol.contains_key(j) ==> ol[j] == (cpg(st, j), coff(st, j))
            && size(h2, j) == lay(cimg(c, obj(h, j))).size,
        forall|p: int, o: int| 0 <= p < tn && 0 <= o < st.tus[p] ==> #[trigger] op[(p, o)] == st.tp[(p, o)],
    ensures otiled(c, oc, h2, ol, op), obounds(oc, h2, ol), oapart(h2, ol),
{
    reveal(kept_dense);
    let n = h.objs.len() as int;
    // A copy's place, its shrunk size, and the fillers after it.
    assert forall|j: int| #[trigger] ol.contains_key(j) implies
        opg(ol, j) == cpg(st, j) && ooff(ol, j) == coff(st, j) && 0 <= cpg(st, j) < tn && 0 <= coff(st, j)
        && coff(st, j) + size(h, j) <= st.tus[cpg(st, j)]
        && 1 <= size(h2, j) == size(h, j) - red(c, obj(h, j)) && red(c, obj(h, j)) >= 0
        && (forall|k: int| size(h, j) - red(c, obj(h, j)) <= k < size(h, j) ==>
            #[trigger] ofiller(op, cpg(st, j), coff(st, j) + k)) by {
        assert(obj_ok(obj(h, j)));
        lemma_cimg_fillers(c, obj(h, j));
        assert forall|k: int| size(h, j) - red(c, obj(h, j)) <= k < size(h, j) implies
            #[trigger] ofiller(op, cpg(st, j), coff(st, j) + k) by {
            assert(st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(cimg(c, obj(h, j)), st.addr2, k));
            assert(op[(cpg(st, j), coff(st, j) + k)] == st.tp[(cpg(st, j), coff(st, j) + k)]);
        }
    }
    // The shrunk copies are apart (the copies are).
    assert forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 implies #[trigger] odisjoint(h2, ol, j1, j2) by {
        assert(copied(st, j1) && copied(st, j2));
        if cpg(st, j1) == cpg(st, j2) {
            assert(coff(st, j1) + size(h, j1) <= coff(st, j2) || coff(st, j2) + size(h, j2) <= coff(st, j1));
        }
    }
    // A copy that starts at `o` of page `p` is an old object there.
    assert forall|p: int, o: int| copy_at(h, st, p, o) implies #[trigger] oobj_at(ol, p, o) by {
        let j = choose|j: int| 0 <= j < n && #[trigger] copied(st, j) && cpg(st, j) == p && coff(st, j) == o;
        assert(ol.contains_key(j));
    }
    // A non-empty page starts with an object.
    assert forall|p: int| 0 <= p < oc.no && oend(oc, p) > 0 implies #[trigger] ostart_ok(ol, op, p, 0) by {
        assert(st.tus[p] > 0);
        assert(copy_at(h, st, p, 0));
    }
    // After each object: the used words, a filler, or an object.
    assert forall|j: int| #[trigger] ol.contains_key(j) implies
        ooff(ol, j) + size(h2, j) == oend(oc, opg(ol, j)) || ostart_ok(ol, op, opg(ol, j), ooff(ol, j) + size(h2, j)) by {
        assert(copied(st, j) && 0 <= j < n);
        let d = red(c, obj(h, j));
        if d > 0 {
            assert(ofiller(op, cpg(st, j), coff(st, j) + (size(h, j) - d)));
        } else {
            assert(coff(st, j) + size(h, j) == st.tus[cpg(st, j)] || copy_at(h, st, cpg(st, j), coff(st, j) + size(h, j)));
        }
    }
    // After each filler outside the objects: the used words, a filler, or an
    // object (the filler is one a shrunk stack left).
    assert forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && #[trigger] ofiller(op, p, o)
        && !oobj_at(ol, p, o) && !oinside(h2, ol, p, o) implies o + 1 == oend(oc, p) || ostart_ok(ol, op, p, o + 1) by {
        assert(in_copy(h, st, p, o));
        let j = choose|j: int| 0 <= j < n && #[trigger] copied(st, j) && cpg(st, j) == p && coff(st, j) <= o < coff(st, j) + size(h, j);
        assert(ol.contains_key(j));
        if o == coff(st, j) {
            assert(oobj_at(ol, p, o));
        }
        if o < coff(st, j) + size(h2, j) {
            assert(oinside(h2, ol, p, o));
        }
        let d = red(c, obj(h, j));
        if o + 1 < coff(st, j) + size(h, j) {
            assert(ofiller(op, cpg(st, j), coff(st, j) + (o + 1 - coff(st, j))));
        } else {
            assert(coff(st, j) + size(h, j) == st.tus[cpg(st, j)] || copy_at(h, st, cpg(st, j), coff(st, j) + size(h, j)));
        }
    }
}

/// From the in-place statement: some heap `hf` (the heap after weak and
/// finalizer processing) has the copies of `ip_collected` and dense kept
/// pages, ready for `lemma_kept_otiled`.
pub proof fn lemma_ip_done_dense(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                                 ncb: int, nn: int, tused: *mut usize, tn: int)
    requires ip_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, tn),
    ensures exists|hf: H, rvp: Seq<AVal>| kept_dense(hf, st, tn) && heap_ok(c, hf) && #[trigger] ip_collected(c, hf, st, rptr, rv, rvp, tused, tn),
{
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf) && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, tn)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && kept_dense(hf, st, tn);
    assert(kept_dense(hf, st, tn) && heap_ok(c, hf) && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, tn));
}


// ---------------------------------------------------------------------------
// The old space of the next minor collection: the old pages with the kept
// pages appended, after the write-back.

/// The located objects lie in their pages, below the used words, at least
/// one word each.
pub open spec fn obounds(oc: OCtx, h: H, ol: Map<int, (int, int)>) -> bool {
    forall|j: int| #[trigger] ol.contains_key(j) ==> 0 <= opg(ol, j) < oc.no && 0 <= ooff(ol, j) && 1 <= size(h, j)
        && ooff(ol, j) + size(h, j) <= oend(oc, opg(ol, j))
}

/// The located objects do not overlap.
pub open spec fn oapart(h: H, ol: Map<int, (int, int)>) -> bool {
    forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 ==> #[trigger] odisjoint(h, ol, j1, j2)
}

/// TILING SURVIVES WRITES INSIDE OBJECTS: words strictly inside located
/// objects (no header, no filler) may change.
pub proof fn lemma_otiled_frame(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>,
                                op: Map<(int, int), PointsTo<usize>>, op2: Map<(int, int), PointsTo<usize>>)
    requires
        otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol),
        forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && !oinside(h, ol, p, o) ==> #[trigger] op2[(p, o)] == op[(p, o)],
    ensures otiled(c, oc, h, ol, op2),
{
    // A word that starts an object, or follows one's end, is inside none.
    assert forall|p: int| 0 <= p < oc.no && oend(oc, p) > 0 implies #[trigger] ostart_ok(ol, op2, p, 0) by {
        assert(ostart_ok(ol, op, p, 0));
        if oinside(h, ol, p, 0) {
            let k = choose|k: int| #[trigger] ol.contains_key(k) && opg(ol, k) == p && ooff(ol, k) < 0 < ooff(ol, k) + size(h, k);
        }
        assert(op2[(p, 0int)] == op[(p, 0int)]);
    }
    assert forall|j: int| #[trigger] ol.contains_key(j) implies
        ooff(ol, j) + size(h, j) == oend(oc, opg(ol, j)) || ostart_ok(ol, op2, opg(ol, j), ooff(ol, j) + size(h, j)) by {
        let p = opg(ol, j);
        let e = ooff(ol, j) + size(h, j);
        if e != oend(oc, p) {
            assert(0 <= p < oc.no && 0 <= ooff(ol, j) && e <= oend(oc, p));
            assert(ostart_ok(ol, op, p, e));
            if oinside(h, ol, p, e) {
                let k = choose|k: int| #[trigger] ol.contains_key(k) && opg(ol, k) == p && ooff(ol, k) < e < ooff(ol, k) + size(h, k);
                assert(k != j);
                assert(odisjoint(h, ol, j, k));
            }
            assert(!oinside(h, ol, p, e) && 0 <= e < oend(oc, p));
            assert(op2[(p, e)] == op[(p, e)]);
        }
    }
    assert forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && #[trigger] ofiller(op2, p, o)
        && !oobj_at(ol, p, o) && !oinside(h, ol, p, o) implies o + 1 == oend(oc, p) || ostart_ok(ol, op2, p, o + 1) by {
        assert(op2[(p, o)] == op[(p, o)]);
        assert(ofiller(op, p, o));
        if o + 1 != oend(oc, p) {
            assert(ostart_ok(ol, op, p, o + 1));
            if oinside(h, ol, p, o + 1) {
                let k = choose|k: int| #[trigger] ol.contains_key(k) && opg(ol, k) == p && ooff(ol, k) < o + 1 < ooff(ol, k) + size(h, k);
                if ooff(ol, k) == o {
                    assert(oobj_at(ol, p, o));
                } else {
                    assert(oinside(h, ol, p, o));
                }
            }
            assert(op2[(p, o + 1)] == op[(p, o + 1)]);
        }
    }
}

/// The write-back's slots are strictly inside their objects: `scatter`
/// changes only such words, so the tiling survives it.
pub proof fn lemma_otiled_scatter(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, gk: Seq<(int, int)>,
                                  op: Map<(int, int), PointsTo<usize>>, op2: Map<(int, int), PointsTo<usize>>)
    requires
        otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol),
        forall|i: int| 0 <= i < gk.len() ==> ol.contains_key((#[trigger] gk[i]).0) && obj_ok(obj(h, gk[i].0))
            && is_ref(obj(h, gk[i].0), gk[i].1),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op2[key] == op[key],
    ensures otiled(c, oc, h, ol, op2),
{
    assert forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && !oinside(h, ol, p, o) implies #[trigger] op2[(p, o)] == op[(p, o)] by {
        if gslot_in(ol, gk, (p, o)) {
            let i = choose|i: int| 0 <= i < gk.len() && #[trigger] gslot(ol, gk, i) == (p, o);
            let j = gk[i].0;
            assert(ol.contains_key(j) && obj_ok(obj(h, j)) && is_ref(obj(h, j), gk[i].1));
            assert(opg(ol, j) == p && ooff(ol, j) < o < ooff(ol, j) + size(h, j));
            assert(oinside(h, ol, p, o));
        }
    }
    lemma_otiled_frame(c, oc, h, ol, op, op2);
}

/// The old pages of a minor collection stay tiled through the write-back:
/// `gscan::scatter` changes only the gathered slots (`gen::gathered`:
/// reference slots of located old objects), which `old_ok` and `mheap_ok`
/// place strictly inside their objects.
pub proof fn lemma_old_tiled_scatter(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool,
                                     g: Seq<AVal>, gk: Seq<(int, int)>,
                                     op: Map<(int, int), PointsTo<usize>>, op2: Map<(int, int), PointsTo<usize>>)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op),
        gathered(h, rem, g, gk), forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op2[key] == op[key],
    ensures otiled(c, oc, h, ol, op2), obounds(oc, h, ol), oapart(h, ol),
{
    assert forall|j: int| #[trigger] ol.contains_key(j) implies 0 <= opg(ol, j) < oc.no && 0 <= ooff(ol, j) && 1 <= size(h, j)
        && ooff(ol, j) + size(h, j) <= oend(oc, opg(ol, j)) by {
        assert(oobj_ok(c, oc, h, ol, j));
        assert(obj_ok(obj(h, j)));
    }
    assert forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 implies #[trigger] odisjoint(h, ol, j1, j2) by {}
    assert forall|i: int| 0 <= i < gk.len() implies ol.contains_key((#[trigger] gk[i]).0) && obj_ok(obj(h, gk[i].0))
        && is_ref(obj(h, gk[i].0), gk[i].1) by {
        assert(rem(gk[i].0));
        assert(old_obj(h, gk[i].0));
    }
    lemma_otiled_scatter(c, oc, h, ol, gk, op, op2);
}

/// TILING SURVIVES APPENDING: two tiled page sets, the second's pages
/// numbered after the first's, are tiled together.
pub proof fn lemma_otiled_append(c: Ctx, oc1: OCtx, h1: H, ol1: Map<int, (int, int)>, op1: Map<(int, int), PointsTo<usize>>,
                                 oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>,
                                 oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>)
    requires
        otiled(c, oc1, h1, ol1, op1), obounds(oc1, h1, ol1),
        otiled(c, oc2, h2, ol2, op2), obounds(oc2, h2, ol2),
        oc.no == oc1.no + oc2.no,
        forall|p: int| 0 <= p < oc1.no ==> #[trigger] oend(oc, p) == oend(oc1, p),
        forall|p: int| 0 <= p < oc2.no ==> #[trigger] oend(oc, oc1.no + p) == oend(oc2, p),
        forall|j: int| #[trigger] ol.contains_key(j) <==> ol1.contains_key(j) || ol2.contains_key(j),
        forall|j: int| #[trigger] ol1.contains_key(j) ==> !ol2.contains_key(j) && ol[j] == ol1[j] && size(h, j) == size(h1, j),
        forall|j: int| #[trigger] ol2.contains_key(j) ==> ol[j] == (oc1.no + ol2[j].0, ol2[j].1) && size(h, j) == size(h2, j),
        forall|p: int, o: int| 0 <= p < oc1.no && 0 <= o < oend(oc1, p) ==> #[trigger] op[(p, o)] == op1[(p, o)],
        forall|p: int, o: int| 0 <= p < oc2.no && 0 <= o < oend(oc2, p) ==> #[trigger] op[(oc1.no + p, o)] == op2[(p, o)],
    ensures otiled(c, oc, h, ol, op), obounds(oc, h, ol),
{
    let n1 = oc1.no as int;
    // Starts in a part are starts in the whole (below the part's used words).
    assert forall|p: int, o: int| 0 <= p < oc1.no && 0 <= o < oend(oc1, p) && #[trigger] ostart_ok(ol1, op1, p, o)
        implies ostart_ok(ol, op, p, o) by {
        if oobj_at(ol1, p, o) {
            let j = choose|j: int| #[trigger] ol1.contains_key(j) && opg(ol1, j) == p && ooff(ol1, j) == o;
            assert(ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o);
        } else {
            assert(op[(p, o)] == op1[(p, o)]);
        }
    }
    assert forall|p: int, o: int| 0 <= p < oc2.no && 0 <= o < oend(oc2, p) && #[trigger] ostart_ok(ol2, op2, p, o)
        implies ostart_ok(ol, op, n1 + p, o) by {
        if oobj_at(ol2, p, o) {
            let j = choose|j: int| #[trigger] ol2.contains_key(j) && opg(ol2, j) == p && ooff(ol2, j) == o;
            assert(ol.contains_key(j) && opg(ol, j) == n1 + p && ooff(ol, j) == o);
        } else {
            assert(op[(n1 + p, o)] == op2[(p, o)]);
        }
    }
    // Bounds.
    assert forall|j: int| #[trigger] ol.contains_key(j) implies 0 <= opg(ol, j) < oc.no && 0 <= ooff(ol, j) && 1 <= size(h, j)
        && ooff(ol, j) + size(h, j) <= oend(oc, opg(ol, j)) by {
        if ol1.contains_key(j) {
            assert(oend(oc, opg(ol1, j)) == oend(oc1, opg(ol1, j)));
        } else {
            assert(oend(oc, n1 + opg(ol2, j)) == oend(oc2, opg(ol2, j)));
        }
    }
    // Clause 1.
    assert forall|p: int| 0 <= p < oc.no && oend(oc, p) > 0 implies #[trigger] ostart_ok(ol, op, p, 0) by {
        if p < n1 {
            assert(ostart_ok(ol1, op1, p, 0));
        } else {
            assert(oend(oc, n1 + (p - n1)) == oend(oc2, p - n1));
            assert(ostart_ok(ol2, op2, p - n1, 0));
        }
    }
    // Clause 2.
    assert forall|j: int| #[trigger] ol.contains_key(j) implies
        ooff(ol, j) + size(h, j) == oend(oc, opg(ol, j)) || ostart_ok(ol, op, opg(ol, j), ooff(ol, j) + size(h, j)) by {
        if ol1.contains_key(j) {
            let p = opg(ol1, j);
            let e = ooff(ol1, j) + size(h1, j);
            assert(0 <= p < oc1.no && 0 <= ooff(ol1, j) && e <= oend(oc1, p));
            assert(oend(oc, p) == oend(oc1, p));
            assert(opg(ol, j) == p && ooff(ol, j) + size(h, j) == e);
            if e != oend(oc1, p) {
                assert(ostart_ok(ol1, op1, p, e));
                assert(ostart_ok(ol, op, p, e));
            }
        } else {
            let p = opg(ol2, j);
            let e = ooff(ol2, j) + size(h2, j);
            assert(0 <= p < oc2.no && 0 <= ooff(ol2, j) && e <= oend(oc2, p));
            assert(oend(oc, n1 + p) == oend(oc2, p));
            assert(opg(ol, j) == n1 + p && ooff(ol, j) + size(h, j) == e);
            if e != oend(oc2, p) {
                assert(ostart_ok(ol2, op2, p, e));
                assert(ostart_ok(ol, op, n1 + p, e));
            }
        }
    }
    // Clause 3.
    assert forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && #[trigger] ofiller(op, p, o)
        && !oobj_at(ol, p, o) && !oinside(h, ol, p, o) implies o + 1 == oend(oc, p) || ostart_ok(ol, op, p, o + 1) by {
        if p < n1 {
            assert(ofiller(op1, p, o));
            if oobj_at(ol1, p, o) {
                let j = choose|j: int| #[trigger] ol1.contains_key(j) && opg(ol1, j) == p && ooff(ol1, j) == o;
                assert(ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o);
                assert(oobj_at(ol, p, o));
            }
            if oinside(h1, ol1, p, o) {
                let j = choose|j: int| #[trigger] ol1.contains_key(j) && opg(ol1, j) == p && ooff(ol1, j) < o < ooff(ol1, j) + size(h1, j);
                assert(ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o < ooff(ol, j) + size(h, j));
                assert(oinside(h, ol, p, o));
            }
            if o + 1 != oend(oc1, p) {
                assert(ostart_ok(ol1, op1, p, o + 1));
            }
        } else {
            let q = p - n1;
            assert(oend(oc, n1 + q) == oend(oc2, q));
            assert(op[(n1 + q, o)] == op2[(q, o)]);
            assert(ofiller(op2, q, o));
            if oobj_at(ol2, q, o) {
                let j = choose|j: int| #[trigger] ol2.contains_key(j) && opg(ol2, j) == q && ooff(ol2, j) == o;
                assert(ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o);
                assert(oobj_at(ol, p, o));
            }
            if oinside(h2, ol2, q, o) {
                let j = choose|j: int| #[trigger] ol2.contains_key(j) && opg(ol2, j) == q && ooff(ol2, j) < o < ooff(ol2, j) + size(h2, j);
                assert(ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o < ooff(ol, j) + size(h, j));
                assert(oinside(h, ol, p, o));
            }
            if o + 1 != oend(oc2, q) {
                assert(ostart_ok(ol2, op2, q, o + 1));
            }
        }
    }
}

// ---------------------------------------------------------------------------
// The theorem: the next minor collection's old space is tiled.

/// The old space of the next minor collection (`oc2`, `h2`, `ol2`, `op2`)
/// after a minor collection that kept `tn` young pages (`st`, the heap
/// `hf` after weak processing): the old pages first, as before (same used
/// words, same objects and places, their words after the write-back
/// `op`), then the kept pages in table order (used words the tops, the
/// copies at their places, each copy's size its shrunk image's, the kept
/// pages' words).
pub open spec fn next_old(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, hf: H, st: St, tn: int,
                          op: Map<(int, int), PointsTo<usize>>,
                          oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& oc2.no == oc.no + tn
    &&& forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc2, p) == oend(oc, p)
    &&& forall|p: int| 0 <= p < tn ==> #[trigger] oend(oc2, oc.no + p) == st.tus[p]
    &&& forall|j: int| #[trigger] ol2.contains_key(j) <==> ol.contains_key(j) || (0 <= j < hf.objs.len() && copied(st, j))
    &&& forall|j: int| #[trigger] ol.contains_key(j) ==> ol2[j] == ol[j] && size(h2, j) == size(h, j)
    &&& forall|j: int| 0 <= j < hf.objs.len() && #[trigger] copied(st, j) ==> ol2[j] == (oc.no + cpg(st, j), coff(st, j))
            && size(h2, j) == lay(cimg(c, obj(hf, j))).size
    &&& forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) ==> #[trigger] op2[(p, o)] == op[(p, o)]
    &&& forall|p: int, o: int| 0 <= p < tn && 0 <= o < st.tus[p] ==> #[trigger] op2[(oc.no + p, o)] == st.tp[(p, o)]
}

/// Every old space described by `next_old` for `hf` is tiled.
pub open spec fn next_old_tiled(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, hf: H, st: St, tn: int,
                                op: Map<(int, int), PointsTo<usize>>) -> bool {
    forall|oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] next_old(c, oc, h, ol, hf, st, tn, op, oc2, h2, ol2, op2) ==> otiled(c, oc2, h2, ol2, op2)
}

/// The kept pages as an old space of their own.
pub open spec fn kept_oc(oc: OCtx, st: St, tn: int) -> OCtx {
    OCtx { no: tn as usize, ous: Ghost(Seq::new(tn as nat, |p: int| st.tus[p] as usize)), ..oc }
}

pub open spec fn kept_ol(hf: H, st: St) -> Map<int, (int, int)> {
    Map::new(st.pos.dom().filter(|j: int| 0 <= j < hf.objs.len()), |j: int| (cpg(st, j), coff(st, j)))
}

/// One described old space is tiled.
proof fn lemma_next_old_one(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, hf: H, st: St, rptr: *mut usize, rv: Seq<AVal>,
                            rvp: Seq<AVal>, tused: *mut usize, tn: int, op: Map<(int, int), PointsTo<usize>>,
                            oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op),
        heap_ok(c, hf), ip_collected(c, hf, st, rptr, rv, rvp, tused, tn), kept_dense(hf, st, tn), hf.loc == h.loc,
        next_old(c, oc, h, ol, hf, st, tn, op, oc2, h2, ol2, op2),
    ensures otiled(c, oc2, h2, ol2, op2),
{
    let ock = kept_oc(oc, st, tn);
    let olk = kept_ol(hf, st);
    assert(1 <= tn <= c.nf);
    assert(ock.no == tn);
    assert forall|p: int| 0 <= p < tn implies #[trigger] oend(ock, p) == st.tus[p] by {
        assert(wperm_ok(st.tup, p, tused, p));
        assert(0 <= st.tus[p] <= c.pw - 1);
    }
    assert forall|j: int| #[trigger] olk.contains_key(j) implies olk[j] == (cpg(st, j), coff(st, j))
        && size(h2, j) == lay(cimg(c, obj(hf, j))).size by {
        assert(0 <= j < hf.objs.len() && copied(st, j));
    }
    assert forall|j: int| #[trigger] olk.contains_key(j) <==> 0 <= j < hf.objs.len() && copied(st, j) by {}
    assert forall|p: int, o: int| 0 <= p < tn && 0 <= o < st.tus[p] implies #[trigger] st.tp[(p, o)] == st.tp[(p, o)] by {}
    lemma_kept_otiled(c, hf, st, rptr, rv, rvp, tn, ock, h2, olk, st.tp);
    // The old part (bounds from old_ok).
    assert forall|j: int| #[trigger] ol.contains_key(j) implies 0 <= opg(ol, j) < oc.no && 0 <= ooff(ol, j) && 1 <= size(h, j)
        && ooff(ol, j) + size(h, j) <= oend(oc, opg(ol, j)) by {
        assert(oobj_ok(c, oc, h, ol, j));
        assert(obj_ok(obj(h, j)));
    }
    // Old objects are not copies (copies are young).
    assert forall|j: int| #[trigger] ol.contains_key(j) implies !olk.contains_key(j) by {
        assert(old_obj(h, j));
        if 0 <= j < hf.objs.len() && copied(st, j) {
            assert(from(hf, j));
        }
    }
    assert forall|j: int| #[trigger] ol2.contains_key(j) <==> ol.contains_key(j) || olk.contains_key(j) by {}
    assert forall|j: int| #[trigger] olk.contains_key(j) implies ol2[j] == (oc.no + olk[j].0, olk[j].1) && size(h2, j) == size(h2, j) by {}
    assert forall|p: int| 0 <= p < ock.no implies #[trigger] oend(oc2, oc.no + p) == oend(ock, p) by {}
    assert forall|p: int, o: int| 0 <= p < ock.no && 0 <= o < oend(ock, p) implies #[trigger] op2[(oc.no + p, o)] == st.tp[(p, o)] by {}
    lemma_otiled_append(c, oc, h, ol, op, ock, h2, olk, st.tp, oc2, h2, ol2, op2);
}

/// THE OLD SPACE OF THE NEXT MINOR COLLECTION IS TILED: if the old pages
/// were tiled before a minor collection (`otiled`, with `old_ok` and
/// `mheap_ok`), and it returned `MINOR_DONE` (`gmin::minor_done` and the
/// write-back's frame of `gmin::minor_collect`'s postcondition), then for
/// the heap `hf` after weak processing every old space made of the old
/// pages after the write-back and the kept young pages appended in table
/// order (`next_old`) is tiled. What remains for E6 is that nothing
/// changes a header or a filler word of an old page, or an object's size,
/// between collections, and that the pages are handed over in this order.
pub proof fn theorem_next_old_tiled(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                                    rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                    nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                    op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
    ensures exists|hf: H| hf.loc == h.loc && #[trigger] next_old_tiled(c, oc, h, ol, hf, st, tn, op),
{
    let h1 = shadow(c, h);
    let rv2 = rv + g;
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv2, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h1, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf) && ip_collected(c, hf, st, rptr, rv2, fin_roots(rv2, nodesw), tused, tn)
        && fin_done(c, hw, hf, st, rv2, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && kept_dense(hf, st, tn);
    lemma_weak_young(c, h1, hs, nodes, nodes2, hw, nodesw, hf, st, rv2, nm, ncb, nn, main);
    assert(hf.loc == h.loc);
    lemma_old_tiled_scatter(c, oc, h, ol, rem, g, gk, op0, op);
    assert forall|oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] next_old(c, oc, h, ol, hf, st, tn, op, oc2, h2, ol2, op2) implies otiled(c, oc2, h2, ol2, op2) by {
        lemma_next_old_one(c, oc, h, ol, hf, st, rptr, rv2, fin_roots(rv2, nodesw), tused, tn, op, oc2, h2, ol2, op2);
    }
    assert(next_old_tiled(c, oc, h, ol, hf, st, tn, op));
}

} // verus!
