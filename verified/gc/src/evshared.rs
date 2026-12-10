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

//! The interface between the evacuating collection's copy pass (stage E2,
//! `evcopy::evacuate`) and its update pass (stage E3b, `evupdate.rs`):
//! definitions only, no proofs (EVACUATE.md 8.2-8.3).
//!
//! - `sel_ok`: the selection. Every evacuated page had a non-zero top after
//!   the sweep; every target page had top 0 (so no marked object:
//!   `evcopy::lemma_top0_mfree`).
//! - `tdense`: a target page is dense from word 0 to its top: the copies on
//!   it tile `[0, e)` one after the other (the update pass walks it by size).
//! - `ev_copied`: what the copy pass leaves, i.e. `evacuate`'s
//!   postcondition and the update pass's precondition. With the forwarding
//!   invariant `evword::fwd_ok` (E3a, unchanged, used as it stands there).
//! - The page kinds after the copy, as the update pass reads them: an
//!   evacuated page has top 0 in `tused` (`fwd_ok`); a target page (`tg`)
//!   has `TG_MARK` in its first line word (`lw[(p, 0)]`, `dest::lshape`);
//!   every other page is a kept page, swept as the sweep left it.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::mark::*;
use crate::dest::*;
use crate::slide::*;
use crate::sweep::*;
use crate::evplace::*;
use crate::evword::*;

verus! {

/// The first line word of an evacuated page during the copy.
pub const EV_MARK: usize = usize::MAX;

/// The first line word of a target page after the copy (every other page's
/// is its live words, at most `pw - 1`).
pub const TG_MARK: usize = 0xffff_fffe;

/// The first line word of page `p`: the page's kind (or live words).
pub open spec fn kword(lw: Map<(int, int), PointsTo<usize>>, p: int) -> usize {
    lw[(p, 0)].value()
}

/// The marked objects of the evacuated pages.
pub open spec fn evobjs(h: H, mk: Mk, ev: Set<int>) -> ISet<int> {
    ISet::new(|j: int| marked(mk, j) && from(h, j) && ev.contains(fpg(h, j)))
}

/// Object `j` of the copied objects `ds` has its copy on page `p`.
pub open spec fn cop(ds: ISet<int>, pl: Map<int, (int, int)>, p: int, j: int) -> bool {
    ds.contains(j) && dpg(pl, j) == p
}

/// A copy starts at word `q` of page `p`.
pub open spec fn dstart(ds: ISet<int>, pl: Map<int, (int, int)>, p: int, q: int) -> bool {
    exists|j: int| #[trigger] cop(ds, pl, p, j) && doff(pl, j) == q
}

/// TARGET PAGE `p` IS DENSE UP TO `e`: the copies on it end at or below
/// `e`, one starts at word 0 unless `e` is 0, and after each copy comes
/// another or `e`.
pub open spec fn tdense(c: Ctx, h: H, ds: ISet<int>, pl: Map<int, (int, int)>, p: int, e: int) -> bool {
    &&& 0 <= e <= c.pw - 1
    &&& e > 0 ==> dstart(ds, pl, p, 0)
    &&& forall|j: int| #[trigger] cop(ds, pl, p, j) ==> 0 <= doff(pl, j) && doff(pl, j) + size(h, j) <= e
            && (doff(pl, j) + size(h, j) == e || dstart(ds, pl, p, doff(pl, j) + size(h, j)))
}

/// THE SELECTION: the evacuated pages had a non-zero top after the sweep
/// (`tup0`), the target pages top 0.
pub open spec fn sel_ok(c: Ctx, tup0: Map<int, PointsTo<usize>>, ev: Set<int>, tg: Set<int>) -> bool {
    &&& forall|p: int| #[trigger] ev.contains(p) ==> 0 <= p < c.nf && tup0[p].value() != 0
    &&& forall|p: int| #[trigger] tg.contains(p) ==> 0 <= p < c.nf && tup0[p].value() == 0
}

/// THE COPY PASS'S RESULT (`evcopy::evacuate`'s postcondition): the
/// evacuation placement `pl` of the pages `ev` into the target pages `tg`.
/// - `ev_ok` and the forwarding invariant `fwd_ok` (evacuated pages top 0,
///   each evacuated object's first word its destination address);
/// - the copies' words at their destinations: the old words (old map);
/// - the kept objects' words in place: the old words;
/// - every copy on a target page; each target page outside `ev`, free of
///   marked objects, dense up to its top (non-zero) in `tused`, the zero
///   sentinel there, `TG_MARK` in its first line word;
/// - every other page outside `ev` swept as the sweep left it (its words
///   and top unchanged), its first line word not `TG_MARK`.
pub open spec fn ev_copied(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, tg: Set<int>,
                           fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                           l: LCtx, lw: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& ev_ok(c, h, mk, ev, pl)
    &&& fwd_ok(c, h, mk, ev, pl, fp, tused, tup)
    &&& fshape(c, fp)
    &&& forall|j: int, k: int| #[trigger] marked(mk, j) && from(h, j) && ev.contains(fpg(h, j)) && 0 <= k < size(h, j) ==>
            (#[trigger] fp[dkey(pl, j, k)]).is_init() && fp[dkey(pl, j, k)].value() == wval(obj(h, j), h.addr, k)
    &&& forall|j: int, k: int| #[trigger] marked(mk, j) && from(h, j) && !ev.contains(fpg(h, j)) && 0 <= k < size(h, j) ==>
            (#[trigger] fp[fkey(h, j, k)]).is_init() && fp[fkey(h, j, k)].value() == wval(obj(h, j), h.addr, k)
    &&& forall|j: int| #[trigger] marked(mk, j) && from(h, j) && ev.contains(fpg(h, j)) ==> tg.contains(dpg(pl, j))
    &&& forall|p: int| #[trigger] tg.contains(p) ==> 0 <= p < c.nf && !ev.contains(p) && mfree(h, mk, p)
            && 1 <= tup[p].value() <= c.pw - 1
            && fp[(p, tup[p].value() as int)].is_init() && fp[(p, tup[p].value() as int)].value() == 0
            && tdense(c, h, evobjs(h, mk, ev), pl, p, tup[p].value() as int)
    &&& forall|p: int| 0 <= p < c.nf && !ev.contains(p) && !tg.contains(p) ==> #[trigger] swept(c, h, mk, fp, p, tup[p].value() as int)
    &&& lshape(c, l, lw)
    &&& forall|p: int| 0 <= p < c.nf ==> (#[trigger] kword(lw, p) == TG_MARK <==> tg.contains(p))
}

} // verus!
