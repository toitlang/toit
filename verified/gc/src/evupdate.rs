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

//! The evacuating collection's update pass (EVACUATE.md 8.3, stage E3b):
//! after the copy pass (`evshared::ev_copied`), every reference slot of
//! every marked object AT ITS DESTINATION (kept objects in place, copies on
//! the target pages), every root and every node's key and lambda word get
//! their values under the new address map (`update::naddr`), through
//! `evword::ev_word`.
//!
//! - `dwords`: `update::uwords` keyed on destinations (`slide::dkey`, the
//!   walk's order on `pl[j]`); it starts from the copies' and the kept
//!   objects' words and ends as `slide::slid` (`lemma_dwords_slid`).
//! - `uframe`: only words of marked objects' destinations change; so the
//!   forwarding words (`lemma_fwd_frame`), the kept pages' sweep
//!   (`lemma_uframe_swept`) and the evacuated pages (`lemma_uframe_ev`)
//!   survive. No forwarded header is ever decoded: the pass decodes only
//!   objects at their destinations (pages outside `ev`), and reads the
//!   forwarding words as words (`ev_word`).
//! - `ev_update_obj` (one object), `ev_update_kept` (a kept page by its
//!   start bits), `ev_update_target` (a target page by object size over its
//!   dense run), `ev_update_heap` (every page by its top and kind).
//! - `ev_update_roots` (`update::roots_upd`), `ev_node_word` and
//!   `ev_update_nodes` (`fin::node_out` through `icollect::lemma_fate_ip`).

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::plk::*;
use crate::layout::*;
use crate::space::*;
use crate::cheney::*;
use crate::copy::*;
use crate::collect::*;
use crate::statement::*;
use crate::mark::*;
use crate::dest::*;
use crate::update::*;
use crate::slide::*;
use crate::sweep::*;
use crate::shrink::*;
use crate::tiling::*;
use crate::evplace::*;
use crate::evword::*;
use crate::evshared::*;
use crate::fin::*;
use crate::itrace::*;

verus! {

// ---------------------------------------------------------------------------
// The invariant and the frame.

/// The map word `t` of marked object `j` (at its destination) is encoded
/// under when the walk is at `cur` (destination order), within object `js`
/// at slot `sk`.
pub open spec fn dmap(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, j: int, t: int, cur: (int, int), js: int, sk: int) -> Seq<usize> {
    if lt2(pl[j], cur) || (j == js && t < sk) { naddr(c, h, mk, pl) } else { h.addr }
}

/// The marked objects' words at their destinations during the walk.
pub open spec fn dwords(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                        cur: (int, int), js: int, sk: int) -> bool {
    &&& fshape(c, fp)
    &&& forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) ==>
            (#[trigger] fp[dkey(pl, j, t)]).is_init()
            && fp[dkey(pl, j, t)].value() == wval(obj(h, j), dmap(c, h, mk, pl, j, t, cur, js, sk), t)
}

/// Marked object `j`'s destination is on page `p`.
pub open spec fn dobj(mk: Mk, pl: Map<int, (int, int)>, p: int, j: int) -> bool {
    marked(mk, j) && dpg(pl, j) == p
}

/// Word `q` of page `p` is a word of a marked object's destination.
pub open spec fn dhit(h: H, mk: Mk, pl: Map<int, (int, int)>, p: int, q: int) -> bool {
    exists|j: int| #[trigger] dobj(mk, pl, p, j) && doff(pl, j) <= q < doff(pl, j) + size(h, j)
}

/// From `fp0` to `fp` only words of marked objects' destinations changed.
pub open spec fn uframe(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp0: Map<(int, int), PointsTo<usize>>,
                        fp: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& fshape(c, fp)
    &&& forall|p: int, q: int| !#[trigger] dhit(h, mk, pl, p, q) ==> fp[(p, q)] == fp0[(p, q)]
}

/// No marked object's destination lies on an evacuated page.
pub proof fn lemma_no_dest_ev(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, p: int, j: int)
    requires heap_ok(c, h), mbk_ok(h, mk), ev_ok(c, h, mk, ev, pl), ev.contains(p), dobj(mk, pl, p, j),
    ensures false,
{
    assert(marked(mk, j));
    assert(from(h, mk.order[mk.pos[j]]));
    if !ev.contains(fpg(h, j)) {
        assert(pl[j] == h.loc[j]);
    }
}

/// The forwarding words and flags survive the update.
pub proof fn lemma_fwd_frame(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, fp0: Map<(int, int), PointsTo<usize>>,
                             fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>)
    requires heap_ok(c, h), mbk_ok(h, mk), ev_ok(c, h, mk, ev, pl), fwd_ok(c, h, mk, ev, pl, fp0, tused, tup), uframe(c, h, mk, pl, fp0, fp),
    ensures fwd_ok(c, h, mk, ev, pl, fp, tused, tup),
{
    assert forall|x: int| #[trigger] marked(mk, x) && from(h, x) && ev.contains(fpg(h, x)) implies
        fp[fkey(h, x, 0)].is_init() && fp[fkey(h, x, 0)].value() == daddr(c, pl, x) by {
        let p = fpg(h, x);
        let q = foff(h, x);
        if dhit(h, mk, pl, p, q) {
            let j = choose|j: int| #[trigger] dobj(mk, pl, p, j) && doff(pl, j) <= q < doff(pl, j) + size(h, j);
            lemma_no_dest_ev(c, h, mk, ev, pl, p, j);
        }
        assert(fkey(h, x, 0) == (p, q));
    }
}

/// Every word of an evacuated page survives the update.
pub proof fn lemma_uframe_ev(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, fp0: Map<(int, int), PointsTo<usize>>,
                             fp: Map<(int, int), PointsTo<usize>>, p: int, q: int)
    requires heap_ok(c, h), mbk_ok(h, mk), ev_ok(c, h, mk, ev, pl), uframe(c, h, mk, pl, fp0, fp), ev.contains(p),
    ensures fp[(p, q)] == fp0[(p, q)],
{
    if dhit(h, mk, pl, p, q) {
        let j = choose|j: int| #[trigger] dobj(mk, pl, p, j) && doff(pl, j) <= q < doff(pl, j) + size(h, j);
        lemma_no_dest_ev(c, h, mk, ev, pl, p, j);
    }
}

/// A marked object whose destination is on a page outside `ev` and `tg`
/// (where the copies go) is kept, on that page.
pub proof fn lemma_kept_dest(c: Ctx, h: H, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>, p: int, j: int)
    requires
        heap_ok(c, h), mbk_ok(h, mk), ev_ok(c, h, mk, ev, pl),
        forall|x: int| #[trigger] marked(mk, x) && from(h, x) && ev.contains(fpg(h, x)) ==> tg.contains(dpg(pl, x)),
        !tg.contains(p), dobj(mk, pl, p, j),
    ensures from(h, j), !ev.contains(fpg(h, j)), pl[j] == h.loc[j], fpg(h, j) == p, doff(pl, j) == foff(h, j), pobj(h, mk, p, j),
{
    assert(marked(mk, j));
    assert(from(h, mk.order[mk.pos[j]]));
    if ev.contains(fpg(h, j)) {
        assert(tg.contains(dpg(pl, j)));
    }
    assert(pl[j] == h.loc[j]);
}

/// A kept page stays swept: the update writes only words of its marked
/// objects there.
pub proof fn lemma_uframe_swept(c: Ctx, h: H, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>,
                                fp0: Map<(int, int), PointsTo<usize>>, fp: Map<(int, int), PointsTo<usize>>, p: int, e: int)
    requires
        heap_ok(c, h), mbk_ok(h, mk), ev_ok(c, h, mk, ev, pl),
        forall|x: int| #[trigger] marked(mk, x) && from(h, x) && ev.contains(fpg(h, x)) ==> tg.contains(dpg(pl, x)),
        !tg.contains(p), swept(c, h, mk, fp0, p, e), uframe(c, h, mk, pl, fp0, fp),
    ensures swept(c, h, mk, fp, p, e),
{
    assert forall|q: int| !#[trigger] mcov(h, mk, p, q) implies fp[(p, q)] == fp0[(p, q)] by {
        if dhit(h, mk, pl, p, q) {
            let j = choose|j: int| #[trigger] dobj(mk, pl, p, j) && doff(pl, j) <= q < doff(pl, j) + size(h, j);
            lemma_kept_dest(c, h, mk, ev, tg, pl, p, j);
            assert(mcov(h, mk, p, q));
        }
    }
    assert(!mcov(h, mk, p, e));
    assert forall|q: int| 0 <= q < e implies #[trigger] swq(h, mk, fp, p, q) by {
        assert(swq(h, mk, fp0, p, q));
        if !mcov(h, mk, p, q) { assert(fp[(p, q)] == fp0[(p, q)]); }
    }
}

/// On a target page every word at or above the top survives the update.
pub proof fn lemma_uframe_top(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>,
                              fp0: Map<(int, int), PointsTo<usize>>, fp: Map<(int, int), PointsTo<usize>>, p: int, e: int, q: int)
    requires
        heap_ok(c, h), mbk_ok(h, mk), ev_ok(c, h, mk, ev, pl), mfree(h, mk, p), tdense(c, h, evobjs(h, mk, ev), pl, p, e),
        uframe(c, h, mk, pl, fp0, fp), e <= q,
    ensures fp[(p, q)] == fp0[(p, q)],
{
    if dhit(h, mk, pl, p, q) {
        let j = choose|j: int| #[trigger] dobj(mk, pl, p, j) && doff(pl, j) <= q < doff(pl, j) + size(h, j);
        lemma_target_dest(c, h, mk, ev, pl, p, j);
    }
}

/// The raw words of a marked object are intact at its destination.
pub proof fn lemma_draw_at(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                           cur: (int, int), js: int, sk: int, j: int)
    requires
        heap_ok(c, h), dwords(c, h, mk, pl, fp, cur, js, sk), marked(mk, j), from(h, j),
        0 <= dpg(pl, j) < c.nf, 0 <= doff(pl, j), doff(pl, j) + size(h, j) <= c.pw - 1,
    ensures raw_words_at(fp, fptr(c, dpg(pl, j)), dpg(pl, j), doff(pl, j), obj(h, j)),
{
    lemma_from_obj(c, h, j);
    let o = obj(h, j);
    assert forall|k: int| 0 <= k < lay(o).size && #[trigger] o.words[k] is Raw implies
        wperm_ok(fp, (dpg(pl, j), doff(pl, j) + k), fptr(c, dpg(pl, j)), doff(pl, j) + k) && fp[(dpg(pl, j), doff(pl, j) + k)].is_init()
        && fp[(dpg(pl, j), doff(pl, j) + k)].value() == raw(o.words[k]) by {
        assert(dkey(pl, j, k) == (dpg(pl, j), doff(pl, j) + k));
        assert(fp[dkey(pl, j, k)].is_init());
    }
}

/// At the start of the walk: the kept objects' and the copies' old words.
pub proof fn lemma_dwords_init(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>)
    requires
        heap_ok(c, h), mbk_ok(h, mk), ev_ok(c, h, mk, ev, pl), fshape(c, fp),
        forall|j: int, k: int| #[trigger] marked(mk, j) && from(h, j) && ev.contains(fpg(h, j)) && 0 <= k < size(h, j) ==>
            (#[trigger] fp[dkey(pl, j, k)]).is_init() && fp[dkey(pl, j, k)].value() == wval(obj(h, j), h.addr, k),
        forall|j: int, k: int| #[trigger] marked(mk, j) && from(h, j) && !ev.contains(fpg(h, j)) && 0 <= k < size(h, j) ==>
            (#[trigger] fp[fkey(h, j, k)]).is_init() && fp[fkey(h, j, k)].value() == wval(obj(h, j), h.addr, k),
    ensures dwords(c, h, mk, pl, fp, (0int, 0int), -1, 0),
{
    assert forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) implies
        (#[trigger] fp[dkey(pl, j, t)]).is_init()
        && fp[dkey(pl, j, t)].value() == wval(obj(h, j), dmap(c, h, mk, pl, j, t, (0int, 0int), -1, 0), t) by {
        assert(!lt2(pl[j], (0int, 0int)));
        assert(from(h, mk.order[mk.pos[j]]));
        if !ev.contains(fpg(h, j)) {
            assert(pl[j] == h.loc[j]);
            assert(dkey(pl, j, t) == fkey(h, j, t));
        }
    }
}

/// At the end of the walk: every marked object at its destination under
/// the new map (no stack shrinks).
pub proof fn lemma_dwords_slid(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>)
    requires
        ev_ok(c, h, mk, ev, pl), c.smin == usize::MAX,
        dwords(c, h, mk, pl, fp, (c.nf as int, 0int), -1, 0),
    ensures slid(c, h, mk, pl, fp),
{
    assert forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) implies
        (#[trigger] fp[dkey(pl, j, t)]).is_init() && fp[dkey(pl, j, t)].value() == wval(cimg(c, obj(h, j)), naddr(c, h, mk, pl), t) by {
        crate::sweepst::lemma_no_shrink(c, obj(h, j));
        assert(lt2(pl[j], (c.nf as int, 0int)));
    }
}

// ---------------------------------------------------------------------------
// One object.

/// Moving the walk's exception from the object's start to its first
/// reference slot: the words below it are raw.
proof fn lemma_dwords_lo(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>, j: int, lo: int)
    requires heap_ok(c, h), dwords(c, h, mk, pl, fp, pl[j], -1, 0), marked(mk, j), from(h, j), lo == lay(obj(h, j)).lo,
    ensures dwords(c, h, mk, pl, fp, pl[j], j, lo),
{
    let o = obj(h, j);
    let cur = pl[j];
    lemma_from_obj(c, h, j);
    assert forall|j2: int, k: int| #[trigger] marked(mk, j2) && 0 <= k < size(h, j2) implies
        (#[trigger] fp[dkey(pl, j2, k)]).is_init()
        && fp[dkey(pl, j2, k)].value() == wval(obj(h, j2), dmap(c, h, mk, pl, j2, k, cur, j, lo), k) by {
        if j2 == j && k < lo {
            assert(!(lay(o).lo <= k < lay(o).hi));
            assert(o.words[k] is Raw);
            lemma_raw_any(o, naddr(c, h, mk, pl), h.addr, k);
        } else {
            assert(dmap(c, h, mk, pl, j2, k, cur, j, lo) == dmap(c, h, mk, pl, j2, k, cur, -1, 0));
        }
    }
}

/// Moving the walk past the object: its words above the reference slots
/// are raw, and no other destination starts inside it.
proof fn lemma_dwords_past(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>, j: int, hi: int)
    requires
        ctx_ok(c), heap_ok(c, h), mbk_ok(h, mk), place_in(c, h, mk, pl),
        dwords(c, h, mk, pl, fp, pl[j], j, hi), marked(mk, j), from(h, j), hi == lay(obj(h, j)).hi,
    ensures dwords(c, h, mk, pl, fp, (dpg(pl, j), doff(pl, j) + size(h, j)), -1, 0),
{
    let o = obj(h, j);
    let cur = pl[j];
    let ncur = (dpg(pl, j), doff(pl, j) + size(h, j));
    lemma_from_obj(c, h, j);
    assert forall|j2: int, k: int| #[trigger] marked(mk, j2) && 0 <= k < size(h, j2) implies
        (#[trigger] fp[dkey(pl, j2, k)]).is_init()
        && fp[dkey(pl, j2, k)].value() == wval(obj(h, j2), dmap(c, h, mk, pl, j2, k, ncur, -1, 0), k) by {
        assert(from(h, mk.order[mk.pos[j2]]));
        lemma_from_obj(c, h, j2);
        if j2 == j {
            assert(lt2(pl[j], ncur));
            if k >= hi {
                assert(o.words[k] is Raw);
                lemma_raw_any(o, naddr(c, h, mk, pl), h.addr, k);
            }
        } else {
            assert(lt2(pl[j2], ncur) == lt2(pl[j2], cur));
        }
    }
}

/// Updates the reference slots of marked object `j` at its destination
/// (word `off` of page `pi`, which starts at `s`). Returns its size.
pub fn ev_update_obj(c: &Ctx, lk: Lk, tused: *mut usize, pi: usize, s: usize, off: usize, Ghost(h): Ghost<H>, Ghost(j): Ghost<int>,
                     Ghost(mk): Ghost<Mk>, Ghost(ev): Ghost<Set<int>>, Ghost(pl): Ghost<Map<int, (int, int)>>,
                     Ghost(fp0): Ghost<Map<(int, int), PointsTo<usize>>>,
                     Tracked(ro): Tracked<&Ro>, Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>,
                     Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>) -> (sz: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mbk_ok(h, mk), black_ok(h, mk),
        forall|x: int| #[trigger] marked(mk, x) ==> mk.black.contains(x),
        ev_ok(*c, h, mk, ev, pl), fwd_ok(*c, h, mk, ev, pl, fp0, tused, *tup),
        dwords(*c, h, mk, pl, *old(fp), pl[j], -1, 0), uframe(*c, h, mk, pl, fp0, *old(fp)),
        marked(mk, j), pi == dpg(pl, j), off == doff(pl, j), s == fs(*c, pi as int),
    ensures
        dwords(*c, h, mk, pl, *final(fp), (pi as int, off + size(h, j)), -1, 0), uframe(*c, h, mk, pl, fp0, *final(fp)),
        sz == size(h, j),
{
    let ghost o = obj(h, j);
    let ghost cur = pl[j];
    let ghost a2 = naddr(*c, h, mk, pl);
    proof {
        assert(from(h, mk.order[mk.pos[j]]));
        lemma_from_obj(*c, h, j);
        lemma_ev_in(*c, h, mk, ev, pl);
        lemma_draw_at(*c, h, mk, pl, *fp, cur, -1, 0, j);
        lemma_fs_room(*c, pi as int);
    }
    let page = c.base.with_addr(s);
    proof { assert(page == fptr(*c, pi as int)); }
    let (sz, lo_s, hi_s) = obj_layout(c, page, off, Ghost(pi as int), Tracked(&*fp), Ghost(o), Ghost(c.pw as int), Tracked(&ro.ctp));
    proof { lemma_dwords_lo(*c, h, mk, pl, *fp, j, lo_s as int); }
    let mut si = lo_s;
    while si < hi_s
        invariant
            ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mbk_ok(h, mk), black_ok(h, mk),
            forall|x: int| #[trigger] marked(mk, x) ==> mk.black.contains(x),
            ev_ok(*c, h, mk, ev, pl), place_in(*c, h, mk, pl), fwd_ok(*c, h, mk, ev, pl, fp0, tused, *tup),
            dwords(*c, h, mk, pl, *fp, cur, j, si as int), uframe(*c, h, mk, pl, fp0, *fp),
            marked(mk, j), from(h, j), pi == dpg(pl, j), off == doff(pl, j), cur == pl[j], page == fptr(*c, pi as int),
            o == obj(h, j), sz == lay(o).size, lo_s == lay(o).lo, hi_s == lay(o).hi, a2 == naddr(*c, h, mk, pl),
            lo_s <= si <= hi_s, hi_s <= sz, off + sz <= c.pw - 1, pi < c.nf,
        decreases hi_s - si,
    {
        proof {
            lemma_w();
            assert(dkey(pl, j, si as int) == (pi as int, off + si));
            assert(wperm_ok(*fp, (pi as int, off + si), fptr(*c, pi as int), off + si));
            assert(fp[dkey(pl, j, si as int)].is_init());
            assert((off + si) * W <= c.pw * W) by (nonlinear_arith) requires off + si <= c.pw, W > 0;
            assert(slots_ok(*c, h, j));
            assert(slot_ok(*c, h.objs.len() as int, o.words[si as int]));
            assert(dmap(*c, h, mk, pl, j, si as int, cur, j, si as int) == h.addr);
            assert(mk.black.contains(j));
            assert(is_ref(o, si as int));
            if o.words[si as int] is Ref && from(h, o.words[si as int]->Ref_0) {
                assert(marked(mk, o.words[si as int]->Ref_0));
            }
            lemma_fwd_frame(*c, h, mk, ev, pl, fp0, *fp, tused, *tup);
        }
        let w = rd(page, off + si, Ghost((pi as int, off + si)), Tracked(&*fp));
        let (changed, nw) = ev_word(c, lk, tused, w, Ghost(h), Ghost(o.words[si as int]), Ghost(mk), Ghost(ev), Ghost(pl),
                                    Tracked(ro), Tracked(&*fp), Tracked(tup));
        let ghost fp1 = *fp;
        if changed {
            wr(page, off + si, nw, Ghost((pi as int, off + si)), Tracked(fp));
        }
        proof {
            let fp2 = *fp;
            let key = (pi as int, off + si);
            assert forall|i: int, k: int| 0 <= i < c.nf && 0 <= k < c.pw implies #[trigger] wperm_ok(fp2, (i, k), fptr(*c, i), k) by {
                assert(wperm_ok(fp1, (i, k), fptr(*c, i), k));
            }
            assert forall|p: int, q: int| !#[trigger] dhit(h, mk, pl, p, q) implies fp2[(p, q)] == fp0[(p, q)] by {
                if (p, q) == key {
                    assert(dobj(mk, pl, pi as int, j));
                }
            }
            assert forall|j2: int, k: int| #[trigger] marked(mk, j2) && 0 <= k < size(h, j2) implies
                (#[trigger] fp2[dkey(pl, j2, k)]).is_init()
                && fp2[dkey(pl, j2, k)].value() == wval(obj(h, j2), dmap(*c, h, mk, pl, j2, k, cur, j, si + 1), k) by {
                if j2 == j && k == si {
                    if !changed { assert(fp2[dkey(pl, j, k)] == fp1[dkey(pl, j, k)]); }
                } else {
                    if j2 != j {
                        assert(from(h, mk.order[mk.pos[j2]]));
                        lemma_from_obj(*c, h, j2);
                    }
                    assert(dkey(pl, j2, k) != key);
                    assert(fp2[dkey(pl, j2, k)] == fp1[dkey(pl, j2, k)]);
                    assert(dmap(*c, h, mk, pl, j2, k, cur, j, si + 1) == dmap(*c, h, mk, pl, j2, k, cur, j, si as int));
                }
            }
        }
        si += 1;
    }
    proof { lemma_dwords_past(*c, h, mk, pl, *fp, j, hi_s as int); }
    sz
}

// ---------------------------------------------------------------------------
// The pages.

/// No destination on page `p` straddles word `k`.
pub open spec fn nostr(h: H, mk: Mk, pl: Map<int, (int, int)>, p: int, k: int) -> bool {
    forall|x: int| #[trigger] dobj(mk, pl, p, x) ==> doff(pl, x) >= k || doff(pl, x) + size(h, x) <= k
}

/// The walk moves from `cur1` to `cur2` past no destination.
proof fn lemma_dwords_move(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                           cur1: (int, int), cur2: (int, int))
    requires dwords(c, h, mk, pl, fp, cur1, -1, 0), forall|x: int| #[trigger] marked(mk, x) ==> lt2(pl[x], cur1) == lt2(pl[x], cur2),
    ensures dwords(c, h, mk, pl, fp, cur2, -1, 0),
{
    assert forall|j: int, t: int| #[trigger] marked(mk, j) && 0 <= t < size(h, j) implies
        (#[trigger] fp[dkey(pl, j, t)]).is_init()
        && fp[dkey(pl, j, t)].value() == wval(obj(h, j), dmap(c, h, mk, pl, j, t, cur2, -1, 0), t) by {
        assert(dmap(c, h, mk, pl, j, t, cur2, -1, 0) == dmap(c, h, mk, pl, j, t, cur1, -1, 0));
    }
}

/// From the end of page `p` (any `e` at or above every destination's end
/// there) to the next page.
proof fn lemma_dwords_next(c: Ctx, h: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>, p: int, e: int)
    requires
        heap_ok(c, h), mbk_ok(h, mk), place_in(c, h, mk, pl), dwords(c, h, mk, pl, fp, (p, e), -1, 0),
        forall|x: int| #[trigger] dobj(mk, pl, p, x) ==> doff(pl, x) + size(h, x) <= e,
    ensures dwords(c, h, mk, pl, fp, (p + 1, 0int), -1, 0),
{
    assert forall|x: int| #[trigger] marked(mk, x) implies lt2(pl[x], (p, e)) == lt2(pl[x], (p + 1, 0int)) by {
        if dpg(pl, x) == p {
            assert(dobj(mk, pl, p, x));
            assert(from(h, mk.order[mk.pos[x]]));
            lemma_from_obj(c, h, x);
        }
    }
    lemma_dwords_move(c, h, mk, pl, fp, (p, e), (p + 1, 0int));
}

/// On a kept page, no start bit in `[k1, k2)`: the walk moves past no
/// destination.
proof fn lemma_kept_skip(c: Ctx, m: MCtx, h: H, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>, p: int, k1: int, k2: int)
    requires
        heap_ok(c, h), mbk_ok(h, mk), bits_ok(c, m, h, mk), ev_ok(c, h, mk, ev, pl),
        forall|x: int| #[trigger] marked(mk, x) && from(h, x) && ev.contains(fpg(h, x)) ==> tg.contains(dpg(pl, x)),
        !tg.contains(p), k1 <= k2, nostr(h, mk, pl, p, k1),
        forall|q: int| k1 <= q < k2 ==> !#[trigger] mbit(mk.mb, p, q),
    ensures
        nostr(h, mk, pl, p, k2),
        forall|x: int| #[trigger] marked(mk, x) ==> lt2(pl[x], (p, k1)) == lt2(pl[x], (p, k2)),
{
    assert forall|x: int| #[trigger] dobj(mk, pl, p, x) implies doff(pl, x) >= k2 || doff(pl, x) + size(h, x) <= k1 by {
        lemma_kept_dest(c, h, mk, ev, tg, pl, p, x);
        if k1 <= doff(pl, x) < k2 {
            assert(mbit(mk.mb, fpg(h, x), foff(h, x)));
        }
    }
    assert forall|x: int| #[trigger] marked(mk, x) implies lt2(pl[x], (p, k1)) == lt2(pl[x], (p, k2)) by {
        if dpg(pl, x) == p { assert(dobj(mk, pl, p, x)); }
    }
}

/// A start bit at word `k` of a kept page: a kept marked object there.
proof fn lemma_kept_bit(c: Ctx, m: MCtx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, p: int, k: int) -> (j: int)
    requires
        ctx_ok(c), heap_ok(c, h), mbk_ok(h, mk), bits_ok(c, m, h, mk), ev_ok(c, h, mk, ev, pl),
        0 <= p < c.nf, !ev.contains(p), 0 <= k < c.pw, mbit(mk.mb, p, k),
    ensures marked(mk, j), from(h, j), h.loc[j] == (p, k), pl[j] == (p, k), dobj(mk, pl, p, j),
        1 <= size(h, j), k + size(h, j) <= c.pw - 1,
{
    let j = choose|j: int| #[trigger] from(h, j) && h.loc[j] == (p, k);
    assert(from(h, j) && h.loc[j] == (p, k));
    assert(mbit(mk.mb, fpg(h, j), foff(h, j)));
    lemma_from_obj(c, h, j);
    j
}

/// Updates the marked objects of kept page `pi` (outside `ev` and `tg`),
/// walked by their start bits.
fn ev_update_kept(c: &Ctx, lk: Lk, m: &MCtx, tused: *mut usize, pi: usize, Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
                  Ghost(ev): Ghost<Set<int>>, Ghost(tg): Ghost<Set<int>>, Ghost(pl): Ghost<Map<int, (int, int)>>,
                  Ghost(fp0): Ghost<Map<(int, int), PointsTo<usize>>>,
                  Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                  Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>,
                  Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mbk_ok(h, mk), black_ok(h, mk),
        forall|x: int| #[trigger] marked(mk, x) ==> mk.black.contains(x),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
        ev_ok(*c, h, mk, ev, pl), fwd_ok(*c, h, mk, ev, pl, fp0, tused, *tup),
        forall|x: int| #[trigger] marked(mk, x) && from(h, x) && ev.contains(fpg(h, x)) ==> tg.contains(dpg(pl, x)),
        pi < c.nf, !ev.contains(pi as int), !tg.contains(pi as int),
        dwords(*c, h, mk, pl, *old(fp), (pi as int, 0int), -1, 0), uframe(*c, h, mk, pl, fp0, *old(fp)),
    ensures
        dwords(*c, h, mk, pl, *final(fp), (pi + 1, 0int), -1, 0), uframe(*c, h, mk, pl, fp0, *final(fp)),
{
    let ghost p = pi as int;
    let s = ftab_at(c, pi, Tracked(&ro.ftp));
    let ms = mtab_at(c, m, pi, Tracked(mtp));
    let mut k = next_marked(c, m, pi, ms, 0, Tracked(mb));
    proof {
        assert(nostr(h, mk, pl, p, 0));
        lemma_kept_skip(*c, *m, h, mk, ev, tg, pl, p, 0, k as int);
        lemma_dwords_move(*c, h, mk, pl, *fp, (p, 0int), (p, k as int));
    }
    while k < c.pw
        invariant
            ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mbk_ok(h, mk), black_ok(h, mk),
            forall|x: int| #[trigger] marked(mk, x) ==> mk.black.contains(x),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
            ev_ok(*c, h, mk, ev, pl), fwd_ok(*c, h, mk, ev, pl, fp0, tused, *tup),
            forall|x: int| #[trigger] marked(mk, x) && from(h, x) && ev.contains(fpg(h, x)) ==> tg.contains(dpg(pl, x)),
            pi < c.nf, p == pi as int, !ev.contains(p), !tg.contains(p), s == fs(*c, p), ms == m.mss@[p],
            k <= c.pw, k < c.pw ==> mbit(mk.mb, p, k as int), nostr(h, mk, pl, p, k as int),
            dwords(*c, h, mk, pl, *fp, (p, k as int), -1, 0), uframe(*c, h, mk, pl, fp0, *fp),
        decreases c.pw - k,
    {
        let ghost j = lemma_kept_bit(*c, *m, h, mk, ev, pl, p, k as int);
        let sz = ev_update_obj(c, lk, tused, pi, s, k, Ghost(h), Ghost(j), Ghost(mk), Ghost(ev), Ghost(pl), Ghost(fp0),
                               Tracked(ro), Tracked(tup), Tracked(fp));
        let ghost k1 = k + sz;
        proof {
            assert forall|x: int| #[trigger] dobj(mk, pl, p, x) implies doff(pl, x) >= k1 || doff(pl, x) + size(h, x) <= k1 by {
                if x != j {
                    lemma_ev_in(*c, h, mk, ev, pl);
                    assert(marked(mk, x) && marked(mk, j) && dpg(pl, x) == dpg(pl, j));
                }
            }
        }
        k = next_marked(c, m, pi, ms, k + sz, Tracked(mb));
        proof {
            lemma_kept_skip(*c, *m, h, mk, ev, tg, pl, p, k1, k as int);
            lemma_dwords_move(*c, h, mk, pl, *fp, (p, k1), (p, k as int));
        }
    }
    proof {
        assert forall|x: int| #[trigger] dobj(mk, pl, p, x) implies doff(pl, x) + size(h, x) <= c.pw by {
            assert(marked(mk, x));
        }
        lemma_ev_in(*c, h, mk, ev, pl);
        lemma_dwords_next(*c, h, mk, pl, *fp, p, c.pw as int);
    }
}

/// A destination on a page without marked objects is a copy's.
proof fn lemma_target_dest(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, p: int, x: int)
    requires heap_ok(c, h), mbk_ok(h, mk), ev_ok(c, h, mk, ev, pl), mfree(h, mk, p), dobj(mk, pl, p, x),
    ensures cop(evobjs(h, mk, ev), pl, p, x),
{
    assert(from(h, mk.order[mk.pos[x]]));
    if !ev.contains(fpg(h, x)) {
        assert(pl[x] == h.loc[x]);
        assert(pobj(h, mk, p, x));
    }
}

/// Updates the copies on target page `pi` (no marked object, dense up to
/// `e`), walked by object size.
fn ev_update_target(c: &Ctx, lk: Lk, tused: *mut usize, pi: usize, e: usize, Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
                    Ghost(ev): Ghost<Set<int>>, Ghost(pl): Ghost<Map<int, (int, int)>>,
                    Ghost(fp0): Ghost<Map<(int, int), PointsTo<usize>>>,
                    Tracked(ro): Tracked<&Ro>, Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>,
                    Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mbk_ok(h, mk), black_ok(h, mk),
        forall|x: int| #[trigger] marked(mk, x) ==> mk.black.contains(x),
        ev_ok(*c, h, mk, ev, pl), fwd_ok(*c, h, mk, ev, pl, fp0, tused, *tup),
        pi < c.nf, mfree(h, mk, pi as int), tdense(*c, h, evobjs(h, mk, ev), pl, pi as int, e as int),
        dwords(*c, h, mk, pl, *old(fp), (pi as int, 0int), -1, 0), uframe(*c, h, mk, pl, fp0, *old(fp)),
    ensures
        dwords(*c, h, mk, pl, *final(fp), (pi + 1, 0int), -1, 0), uframe(*c, h, mk, pl, fp0, *final(fp)),
{
    let ghost p = pi as int;
    let ghost ds = evobjs(h, mk, ev);
    let s = ftab_at(c, pi, Tracked(&ro.ftp));
    proof { lemma_ev_in(*c, h, mk, ev, pl); }
    let mut k: usize = 0;
    while k < e
        invariant
            ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), mbk_ok(h, mk), black_ok(h, mk),
            forall|x: int| #[trigger] marked(mk, x) ==> mk.black.contains(x),
            ev_ok(*c, h, mk, ev, pl), place_in(*c, h, mk, pl), fwd_ok(*c, h, mk, ev, pl, fp0, tused, *tup),
            pi < c.nf, p == pi as int, ds == evobjs(h, mk, ev), tdense(*c, h, ds, pl, p, e as int), s == fs(*c, p),
            k <= e, k < e ==> dstart(ds, pl, p, k as int),
            dwords(*c, h, mk, pl, *fp, (p, k as int), -1, 0), uframe(*c, h, mk, pl, fp0, *fp),
        decreases e - k,
    {
        let ghost j = choose|j: int| #[trigger] cop(ds, pl, p, j) && doff(pl, j) == k;
        proof {
            assert(cop(ds, pl, p, j) && doff(pl, j) == k);
            assert(pl[j] == (p, k as int));
            lemma_from_obj(*c, h, j);
        }
        let sz = ev_update_obj(c, lk, tused, pi, s, k, Ghost(h), Ghost(j), Ghost(mk), Ghost(ev), Ghost(pl), Ghost(fp0),
                               Tracked(ro), Tracked(tup), Tracked(fp));
        k = k + sz;
    }
    proof {
        assert forall|x: int| #[trigger] dobj(mk, pl, p, x) implies doff(pl, x) + size(h, x) <= k by {
            lemma_target_dest(*c, h, mk, ev, pl, p, x);
        }
        lemma_dwords_next(*c, h, mk, pl, *fp, p, k as int);
    }
}

/// A page with top 0 holds no destination.
proof fn lemma_top0(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, tg: Set<int>,
                    fp: Map<(int, int), PointsTo<usize>>, tused: *mut usize, tup: Map<int, PointsTo<usize>>,
                    l: LCtx, lw: Map<(int, int), PointsTo<usize>>, p: int)
    requires
        heap_ok(c, h), mbk_ok(h, mk), ev_copied(c, h, mk, ev, pl, tg, fp, tused, tup, l, lw),
        0 <= p < c.nf, tup[p].value() == 0,
    ensures forall|x: int| #[trigger] dobj(mk, pl, p, x) ==> doff(pl, x) + size(h, x) <= 0,
{
    assert forall|x: int| #[trigger] dobj(mk, pl, p, x) implies doff(pl, x) + size(h, x) <= 0 by {
        if ev.contains(p) {
            lemma_no_dest_ev(c, h, mk, ev, pl, p, x);
        } else if !tg.contains(p) {
            lemma_kept_dest(c, h, mk, ev, tg, pl, p, x);
            assert(swept(c, h, mk, fp, p, tup[p].value() as int));
        }
    }
}

/// THE UPDATE OF THE HEAP: every page in table order; a page with top 0
/// (evacuated, or without marked objects) is skipped, a used target (first
/// line word `TG_MARK`) is walked by object size up to its top, every other
/// page by its start bits. Afterwards every marked object is at its
/// destination under the new map (`slide::slid`), and only the
/// destinations' words changed.
pub fn ev_update_heap(c: &Ctx, lk: Lk, m: &MCtx, l: &LCtx, tused: *mut usize, Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
                      Ghost(ev): Ghost<Set<int>>, Ghost(pl): Ghost<Map<int, (int, int)>>, Ghost(tg): Ghost<Set<int>>,
                      Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                      Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>,
                      Tracked(lw): Tracked<&Map<(int, int), PointsTo<usize>>>, Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>,
                      Tracked(fp): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h), c.smin == usize::MAX,
        mbk_ok(h, mk), black_ok(h, mk), forall|x: int| #[trigger] marked(mk, x) ==> mk.black.contains(x),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
        ev_copied(*c, h, mk, ev, pl, tg, *old(fp), tused, *tup, *l, *lw),
    ensures
        slid(*c, h, mk, pl, *final(fp)), uframe(*c, h, mk, pl, *old(fp), *final(fp)),
{
    let ghost fp0 = *fp;
    proof {
        lemma_dwords_init(*c, h, mk, ev, pl, *fp);
        lemma_ev_in(*c, h, mk, ev, pl);
    }
    let mut pi: usize = 0;
    while pi < c.nf
        invariant
            ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), heap_ok(*c, h),
            mbk_ok(h, mk), black_ok(h, mk), forall|x: int| #[trigger] marked(mk, x) ==> mk.black.contains(x),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
            lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp),
            ev_copied(*c, h, mk, ev, pl, tg, fp0, tused, *tup, *l, *lw), place_in(*c, h, mk, pl),
            pi <= c.nf, dwords(*c, h, mk, pl, *fp, (pi as int, 0int), -1, 0), uframe(*c, h, mk, pl, fp0, *fp),
        decreases c.nf - pi,
    {
        let ghost p = pi as int;
        proof {
            lemma_w();
            assert(wperm_ok(*tup, p, tused, p));
            assert(pi * W <= c.nf * W) by (nonlinear_arith) requires pi <= c.nf, W > 0;
        }
        let t = rd(tused, pi, Ghost(p), Tracked(tup));
        if t == 0 {
            proof {
                lemma_top0(*c, h, mk, ev, pl, tg, fp0, tused, *tup, *l, *lw, p);
                lemma_dwords_next(*c, h, mk, pl, *fp, p, 0);
            }
        } else {
            let ls = ltab_at(c, l, pi, Tracked(ltp));
            let lp = l.lbase.with_addr(ls);
            proof {
                assert(0 < mwords(*c));
                assert(lw.contains_key((p, 0int)));
                assert(lp == lptr(*l, p, 0));
            }
            let f: usize = *ptr_ref(lp, Tracked(lw.tracked_borrow((p, 0int))));
            if f == TG_MARK {
                proof { assert(kword(*lw, p) == TG_MARK); }
                ev_update_target(c, lk, tused, pi, t, Ghost(h), Ghost(mk), Ghost(ev), Ghost(pl), Ghost(fp0),
                                 Tracked(ro), Tracked(tup), Tracked(fp));
            } else {
                proof {
                    assert(kword(*lw, p) != TG_MARK);
                    if ev.contains(p) { assert(tup[p].value() == 0); }
                }
                ev_update_kept(c, lk, m, tused, pi, Ghost(h), Ghost(mk), Ghost(ev), Ghost(tg), Ghost(pl), Ghost(fp0),
                               Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(tup), Tracked(fp));
            }
        }
        pi += 1;
    }
    proof { lemma_dwords_slid(*c, h, mk, ev, pl, *fp); }
}

// ---------------------------------------------------------------------------
// The roots and the nodes.

/// Updates the root words `[0, rlen)` of `rptr` (`rv`: their values; every
/// from-space object they refer to is marked).
pub fn ev_update_roots(c: &Ctx, lk: Lk, tused: *mut usize, rptr: *mut usize, rlen: usize, Ghost(h): Ghost<H>, Ghost(mk): Ghost<Mk>,
                       Ghost(ev): Ghost<Set<int>>, Ghost(pl): Ghost<Map<int, (int, int)>>, Ghost(rv): Ghost<Seq<AVal>>,
                       Tracked(ro): Tracked<&Ro>, Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>,
                       Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>, Tracked(rp): Tracked<&mut Map<int, PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mbk_ok(h, mk),
        ev_ok(*c, h, mk, ev, pl), fshape(*c, *fp), fwd_ok(*c, h, mk, ev, pl, *fp, tused, *tup),
        roots_in(*c, h, *old(rp), rptr, rv), rv.len() == rlen,
        forall|i: int| 0 <= i < rv.len() && #[trigger] rv[i] is Ref && from(h, rv[i]->Ref_0) ==> marked(mk, rv[i]->Ref_0),
    ensures
        roots_upd(*c, h, mk, pl, *final(rp), rptr, rv, rlen as int),
{
    let mut i: usize = 0;
    while i < rlen
        invariant
            ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mbk_ok(h, mk),
            ev_ok(*c, h, mk, ev, pl), fshape(*c, *fp), fwd_ok(*c, h, mk, ev, pl, *fp, tused, *tup),
            roots_upd(*c, h, mk, pl, *rp, rptr, rv, i as int), rv.len() == rlen, i <= rlen,
            forall|i2: int| 0 <= i2 < rv.len() && #[trigger] rv[i2] is Ref && from(h, rv[i2]->Ref_0) ==> marked(mk, rv[i2]->Ref_0),
        decreases rlen - i,
    {
        proof {
            lemma_w();
            assert(wperm_ok(*rp, i as int, rptr, i as int));
            assert(i * W <= rlen * W) by (nonlinear_arith) requires i <= rlen, W >= 1;
            assert(slot_ok(*c, h.objs.len() as int, rv[i as int]));
        }
        let w = rd(rptr, i, Ghost(i as int), Tracked(&*rp));
        let (changed, nw) = ev_word(c, lk, tused, w, Ghost(h), Ghost(rv[i as int]), Ghost(mk), Ghost(ev), Ghost(pl),
                                    Tracked(ro), Tracked(fp), Tracked(tup));
        let ghost rp0 = *rp;
        if changed {
            wr(rptr, i, nw, Ghost(i as int), Tracked(rp));
        }
        proof {
            assert forall|i2: int| 0 <= i2 < rv.len() implies #[trigger] wperm_ok(*rp, i2, rptr, i2) && rp[i2].is_init()
                && rp[i2].value() == enc(if i2 < i + 1 { naddr(*c, h, mk, pl) } else { h.addr }, rv[i2]) by {
                assert(wperm_ok(rp0, i2, rptr, i2));
                if i2 != i { assert(rp[i2] == rp0[i2]); }
            }
        }
        i += 1;
    }
}

/// The new word of a node slot holding `w` (the encoding of `v` under the
/// old map): the forwarding word of a MARKED referent on a page with top 0,
/// else `w`. The mark bit is tested before the forwarding word is read: a
/// dead key's page may be evacuated, and its word there is no forwarding
/// word.
pub fn ev_node_word(c: &Ctx, m: &MCtx, tused: *mut usize, w: usize, Ghost(h): Ghost<H>, Ghost(v): Ghost<AVal>, Ghost(mk): Ghost<Mk>,
                    Ghost(ev): Ghost<Set<int>>, Ghost(pl): Ghost<Map<int, (int, int)>>,
                    Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                    Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>,
                    Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>) -> (r: usize)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mbk_ok(h, mk),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
        ev_ok(*c, h, mk, ev, pl), fshape(*c, *fp), fwd_ok(*c, h, mk, ev, pl, *fp, tused, *tup),
        w == enc(h.addr, v), slot_ok(*c, h.objs.len() as int, v),
    ensures
        r == (if v is Ref && from(h, v->Ref_0) && marked(mk, v->Ref_0) { enc(naddr(*c, h, mk, pl), v) } else { w }),
{
    let (isf, pi, s, off) = crate::itrace::locate(c, w, Ghost(h), Ghost(v), Tracked(ro));
    if !isf {
        return w;
    }
    let ghost x = v->Ref_0;
    proof {
        lemma_from_obj(*c, h, x);
        lemma_w();
        assert(wperm_ok(*tup, pi as int, tused, pi as int));
        assert(pi * W <= c.nf * W) by (nonlinear_arith) requires pi <= c.nf, W > 0;
    }
    let t = rd(tused, pi, Ghost(pi as int), Tracked(tup));
    if t != 0 {
        proof {
            if marked(mk, x) {
                assert(!ev.contains(fpg(h, x)));
                lemma_kept_addr(*c, h, mk, ev, pl, x);
            }
        }
        return w;
    }
    let b = crate::itrace::mbit_at(c, m, pi, off, Tracked(mtp), Tracked(mb));
    proof { assert(b == marked(mk, x)); }
    if !b {
        return w;
    }
    let page = c.base.with_addr(s);
    proof {
        assert(ev.contains(fpg(h, x)));
        assert(page == fptr(*c, pi as int));
        assert(fkey(h, x, 0) == (pi as int, off as int));
        assert(wperm_ok(*fp, (pi as int, off as int), fptr(*c, pi as int), off as int));
        assert((off as int) * W <= c.pw * W) by (nonlinear_arith) requires off <= c.pw, W > 0;
        lemma_ev_in(*c, h, mk, ev, pl);
        lemma_daddr_in(*c, h, mk, pl, x);
        assert(naddr(*c, h, mk, pl)[x] == daddr(*c, pl, x) as usize);
    }
    rd(page, off, Ghost((pi as int, off as int)), Tracked(fp))
}

/// The key and lambda words of every node get their new values; then every
/// node has the copying collector's fate for the evacuation's state `st`
/// (`icollect::lemma_fate_ip`).
pub fn ev_update_nodes(c: &Ctx, m: &MCtx, tused: *mut usize, nptr: *mut usize, nn: usize,
                       Ghost(h0): Ghost<H>, Ghost(h): Ghost<H>, Ghost(nodes): Ghost<Seq<Node>>, Ghost(mk): Ghost<Mk>, Ghost(main): Ghost<Set<int>>,
                       Ghost(ev): Ghost<Set<int>>, Ghost(pl): Ghost<Map<int, (int, int)>>, Ghost(st): Ghost<St>,
                       Tracked(ro): Tracked<&Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                       Tracked(mb): Tracked<&Map<(int, int), PointsTo<u32>>>, Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>,
                       Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>, Tracked(np): Tracked<&mut Map<int, PointsTo<usize>>>)
    requires
        ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mbk_ok(h, mk),
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
        ev_ok(*c, h, mk, ev, pl), fshape(*c, *fp), fwd_ok(*c, h, mk, ev, pl, *fp, tused, *tup),
        st.pos == mk.pos, st.addr2 == naddr(*c, h, mk, pl),
        nodes.len() == nn, nodes_mem(*old(np), nptr, nn as int),
        forall|q: int| 0 <= q < nn ==> (#[trigger] nodes[q]).kind <= KIND_VM && slot_ok(*c, h.objs.len() as int, nodes[q].key)
            && slot_ok(*c, h.objs.len() as int, nodes[q].lam),
        forall|q: int| 0 <= q < nn ==> #[trigger] inode_out(*c, h0, h, mk, main, *old(np), nodes[q], q),
    ensures
        nodes_mem(*final(np), nptr, nn as int),
        forall|q: int| 0 <= q < nn ==> #[trigger] node_out(*c, h0, h, st, main, *final(np), nodes[q], q),
{
    let ghost np0 = *np;
    let mut q: usize = 0;
    while q < nn
        invariant
            ctx_ok(*c), fpages_ok(*c), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mbk_ok(h, mk),
            mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), bits_ok(*c, *m, h, mk), *mb == mk.mb,
            ev_ok(*c, h, mk, ev, pl), fshape(*c, *fp), fwd_ok(*c, h, mk, ev, pl, *fp, tused, *tup),
            st.pos == mk.pos, st.addr2 == naddr(*c, h, mk, pl),
            nodes.len() == nn, nodes_mem(*np, nptr, nn as int), q <= nn,
            forall|q2: int| 0 <= q2 < nn ==> (#[trigger] nodes[q2]).kind <= KIND_VM && slot_ok(*c, h.objs.len() as int, nodes[q2].key)
                && slot_ok(*c, h.objs.len() as int, nodes[q2].lam),
            forall|q2: int| 0 <= q2 < nn ==> #[trigger] inode_out(*c, h0, h, mk, main, np0, nodes[q2], q2),
            forall|q2: int| q <= q2 < nn ==> #[trigger] np[6 * q2] == np0[6 * q2] && np[6 * q2 + 1] == np0[6 * q2 + 1]
                && np[6 * q2 + 2] == np0[6 * q2 + 2] && np[6 * q2 + 3] == np0[6 * q2 + 3],
            forall|q2: int| 0 <= q2 < q ==> #[trigger] node_out(*c, h0, h, st, main, *np, nodes[q2], q2),
        decreases nn - q,
    {
        let ghost nd = nodes[q as int];
        let ghost qq = q as int;
        proof {
            assert(inode_out(*c, h0, h, mk, main, np0, nd, qq));
            assert(np[6 * qq] == np0[6 * qq] && np[6 * qq + 1] == np0[6 * qq + 1] && np[6 * qq + 2] == np0[6 * qq + 2] && np[6 * qq + 3] == np0[6 * qq + 3]);
            assert(0 <= c.nullid@ < h.objs.len());
        }
        let d = nword(nptr, 6 * q + 3, Ghost(nn as int), Tracked(&*np));
        let kw = nword(nptr, 6 * q + 1, Ghost(nn as int), Tracked(&*np));
        let lw_ = nword(nptr, 6 * q + 2, Ghost(nn as int), Tracked(&*np));
        let ghost kv = kval(*c, nd, d);
        proof { assert(slot_ok(*c, h.objs.len() as int, kv)); }
        let kw2 = ev_node_word(c, m, tused, kw, Ghost(h), Ghost(kv), Ghost(mk), Ghost(ev), Ghost(pl),
                               Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(fp), Tracked(tup));
        let lw2 = ev_node_word(c, m, tused, lw_, Ghost(h), Ghost(nd.lam), Ghost(mk), Ghost(ev), Ghost(pl),
                               Tracked(ro), Tracked(mtp), Tracked(mb), Tracked(fp), Tracked(tup));
        let ghost np1 = *np;
        set_nword(nptr, 6 * q + 1, kw2, Ghost(nn as int), Tracked(np));
        set_nword(nptr, 6 * q + 2, lw2, Ghost(nn as int), Tracked(np));
        proof {
            crate::icollect::lemma_fate_ip(*c, h0, h, mk, st, main, nd, d, kw, lw_, kw2, lw2, pl);
            assert(node_out(*c, h0, h, st, main, *np, nd, qq));
            assert forall|q2: int| 0 <= q2 < q + 1 implies #[trigger] node_out(*c, h0, h, st, main, *np, nodes[q2], q2) by {
                if q2 < q {
                    assert(node_out(*c, h0, h, st, main, np1, nodes[q2], q2));
                    assert(np[6 * q2] == np1[6 * q2] && np[6 * q2 + 1] == np1[6 * q2 + 1]);
                    assert(np[6 * q2 + 2] == np1[6 * q2 + 2] && np[6 * q2 + 3] == np1[6 * q2 + 3]);
                }
            }
            assert forall|q2: int| q + 1 <= q2 < nn implies #[trigger] np[6 * q2] == np0[6 * q2] && np[6 * q2 + 1] == np0[6 * q2 + 1]
                && np[6 * q2 + 2] == np0[6 * q2 + 2] && np[6 * q2 + 3] == np0[6 * q2 + 3] by {
                assert(np[6 * q2] == np1[6 * q2]);
                assert(np[6 * q2 + 1] == np1[6 * q2 + 1]);
                assert(np[6 * q2 + 2] == np1[6 * q2 + 2]);
                assert(np[6 * q2 + 3] == np1[6 * q2 + 3]);
            }
        }
        q += 1;
    }
}

} // verus!
