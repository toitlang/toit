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

//! The generational (minor) collection: its abstract statement in the
//! crate's vocabulary (GENERATIONAL.md, stage A).
//!
//! The young objects are the from-space objects (`model::from`): the
//! objects on the young pages, the pages allocated since the last
//! collection. Every other object of the heap is old: on an old page of
//! the process heap, or in the program heap. Unlike the whole-heap
//! collection, old objects are mutable and may refer to young ones, so the
//! minor heap is `mheap_ok`: `heap_ok` without its `prog_ref_ok` conjunct.
//!
//! - **The remembered-set invariant** (`rs_ok`; card granularity
//!   `rs_cards`): every old object that holds a reference to a young
//!   object is remembered. The mutator maintains it (the write barrier,
//!   GENERATIONAL.md section 3); a minor collection may rely on it.
//! - **Soundness of the minor root set** (`lemma_rs_sound`): under the
//!   invariant, every young object reachable from the roots through ANY
//!   objects (old ones included) is reachable by a path of young objects
//!   only, starting at a root or at a reference slot of a remembered old
//!   object (`yreach`). So a trace that follows young objects only, from
//!   the roots and the remembered objects' slots, finds every young object
//!   a whole-heap trace would find.
//! - **The reduction to the proved collector** (`shadow`, `gathered`,
//!   `lemma_shadow_ok`, `lemma_minor_roots`): the minor heap with every
//!   old-to-young reference cut (`shadow`) is a whole-heap `heap_ok` heap
//!   with the young pages as from-space, and with the young referents of
//!   the remembered objects' slots appended to the roots (`gathered`),
//!   every young object reachable in the minor heap is reachable there. So
//!   `icollect::collect_ip`, unchanged, run on the young pages with the
//!   extended root array, performs the minor collection; writing the
//!   updated extra roots back into their slots updates the old objects.
//! - **The minor statement** (`minor_objs`) and the closure that makes it
//!   free of dangling references in the real heap (`lemma_minor_closed`).

use vstd::prelude::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::cheney::*;
use crate::statement::*;

verus! {

// ---------------------------------------------------------------------------
// Young, old, the minor heap.

/// A reference to a young object.
pub open spec fn yref(h: H, v: AVal) -> bool {
    match v {
        AVal::Ref(i) => from(h, i),
        _ => false,
    }
}

/// Object `j` is old: in the heap, not young.
pub open spec fn old_obj(h: H, j: int) -> bool {
    0 <= j < h.objs.len() && !from(h, j)
}

/// The heap of a minor collection: `model::heap_ok` without
/// `prog_ref_ok`, i.e. the objects outside from-space (old objects and the
/// program heap) may refer to from-space objects.
pub open spec fn mheap_ok(c: Ctx, h: H) -> bool {
    let n = h.objs.len() as int;
    &&& h.addr.len() == n
    &&& n < 0x4000_0000
    &&& forall|j: int| 0 <= j < n ==> #[trigger] obj_ok(obj(h, j))
    &&& forall|j: int| 0 <= j < n ==> #[trigger] cls_ok(c, obj(h, j))
    &&& forall|j: int| 0 <= j < n ==> #[trigger] slots_ok(c, h, j)
    &&& forall|j: int| #[trigger] from(h, j) ==> 0 <= j < n && fobj_ok(c, h, j)
    &&& forall|j1: int, j2: int| from(h, j1) && from(h, j2) && j1 != j2 ==> #[trigger] fdisjoint(h, j1, j2)
    &&& forall|j: int| 0 <= j < n && !from(h, j) ==> !in_from(c, #[trigger] h.addr[j]) && h.addr[j] % 4 == 1
    &&& forall|j1: int, j2: int| 0 <= j1 < n && 0 <= j2 < n && !from(h, j1) && !from(h, j2) && j1 != j2
            ==> #[trigger] h.addr[j1] != #[trigger] h.addr[j2]
    &&& 0 <= c.nullid@ < n && !from(h, c.nullid@) && h.addr[c.nullid@] == c.null
}

/// A whole-heap heap is a minor heap.
pub proof fn lemma_heap_ok_mheap(c: Ctx, h: H)
    requires heap_ok(c, h),
    ensures mheap_ok(c, h),
{
}

// ---------------------------------------------------------------------------
// The remembered-set invariant.

/// THE REMEMBERED-SET INVARIANT (object granularity): every old object
/// with a reference to a young object in one of its reference slots is in
/// the remembered set `rem`.
pub open spec fn rs_ok(h: H, rem: spec_fn(int) -> bool) -> bool {
    forall|j: int, k: int| old_obj(h, j) && is_ref(obj(h, j), k) && #[trigger] yref(h, obj(h, j).words[k])
        ==> rem(j)
}

/// The card size: `2^CARD_SHIFT` bytes (the C++ `GcMetadata::
/// CARD_SIZE_LOG_2`, 32 words; the core's `layout::CARD_SIZE_LOG_2`).
#[cfg(target_pointer_width = "64")]
pub const CARD_SHIFT: usize = 8;
#[cfg(target_pointer_width = "32")]
pub const CARD_SHIFT: usize = 7;

/// The card of a tagged address (the core's `view::card_index`): the
/// card of the object's header word.
pub open spec fn card_of(a: usize) -> int {
    (((a - 1) as usize) >> CARD_SHIFT) as int
}

/// The remembered set of a card table whose dirty cards are `dirty`: the
/// old objects whose header lies on a dirty card (the barrier marks the
/// header's card, so the resolution is per object).
pub open spec fn rem_of(h: H, dirty: spec_fn(int) -> bool) -> spec_fn(int) -> bool {
    |j: int| old_obj(h, j) && dirty(card_of(h.addr[j]))
}

/// THE REMEMBERED-SET INVARIANT (card granularity, what the mutator
/// maintains): every old object holding a young reference has the card of
/// its header dirty.
pub open spec fn rs_cards(h: H, dirty: spec_fn(int) -> bool) -> bool {
    rs_ok(h, rem_of(h, dirty))
}

/// A larger remembered set is still one.
pub proof fn lemma_rs_mono(h: H, rem: spec_fn(int) -> bool, rem2: spec_fn(int) -> bool)
    requires rs_ok(h, rem), forall|j: int| rem(j) ==> #[trigger] rem2(j),
    ensures rs_ok(h, rem2),
{
}

/// After a collection that leaves no young object (every survivor
/// promoted), the invariant holds for every card table, the empty one
/// included: the cards may be cleared.
pub proof fn lemma_rs_empty_young(h: H, dirty: spec_fn(int) -> bool)
    requires forall|j: int| !#[trigger] from(h, j),
    ensures rs_cards(h, dirty),
{
}

// ---------------------------------------------------------------------------
// Young paths and the soundness of the minor root set.

/// The minor trace's roots refer to `b`: a root value, or a reference slot
/// of a remembered old object.
pub open spec fn mroot(h: H, rv: Seq<AVal>, rem: spec_fn(int) -> bool, b: int) -> bool {
    ||| exists|i: int| 0 <= i < rv.len() && #[trigger] rv[i] == AVal::Ref(b)
    ||| exists|j: int| #[trigger] rem(j) && old_obj(h, j) && refers(h, j, b)
}

/// `p` is a young path to `j`: it starts at an object the minor roots
/// refer to, every object on it is young, and each next one is referred to
/// by a reference slot of the one before.
pub open spec fn ypath(h: H, rv: Seq<AVal>, rem: spec_fn(int) -> bool, p: Seq<int>, j: int) -> bool {
    &&& p.len() >= 1
    &&& p[p.len() - 1] == j
    &&& mroot(h, rv, rem, p[0])
    &&& forall|m: int| 0 <= m < p.len() ==> from(h, #[trigger] p[m])
    &&& forall|m: int| 0 <= m < p.len() - 1 ==> #[trigger] plink(h, p, m)
}

/// Step `m` of `p`: object `p[m]` is in the heap and refers to `p[m + 1]`.
/// (A trigger of its own: `p[m]` as a trigger would produce `p[m + 1]`
/// and loop.)
pub open spec fn plink(h: H, p: Seq<int>, m: int) -> bool {
    0 <= p[m] < h.objs.len() && refers(h, p[m], p[m + 1])
}

/// What a minor trace reaches: young objects on a young path.
pub open spec fn yreach(h: H, rv: Seq<AVal>, rem: spec_fn(int) -> bool, j: int) -> bool {
    exists|p: Seq<int>| #[trigger] ypath(h, rv, rem, p, j)
}

/// The steps of a path.
proof fn lemma_path_links(h: H, rv: Seq<AVal>, p: Seq<int>, j: int)
    requires path(h, rv, p, j),
    ensures forall|m: int| 0 <= m < p.len() - 1 ==> #[trigger] plink(h, p, m),
{
    assert forall|m: int| 0 <= m < p.len() - 1 implies #[trigger] plink(h, p, m) by {}
}

/// A path given by its steps, its root and its end.
pub open spec fn lpath(h: H, rv: Seq<AVal>, p: Seq<int>, j: int) -> bool {
    &&& p.len() >= 1
    &&& p[p.len() - 1] == j
    &&& exists|i: int| 0 <= i < rv.len() && #[trigger] rv[i] == AVal::Ref(p[0])
    &&& forall|m: int| 0 <= m < p.len() - 1 ==> #[trigger] plink(h, p, m)
}

/// The suffix of a path from index `m` on is young: the object before it
/// is a root's referent or old (then remembered), so the suffix, or the
/// whole path, is a young path.
proof fn lemma_young_suffix(h: H, rv: Seq<AVal>, rem: spec_fn(int) -> bool, p: Seq<int>, j: int, m: int)
    requires
        rs_ok(h, rem),
        lpath(h, rv, p, j),
        0 <= m < p.len(),
        forall|m2: int| m <= m2 < p.len() ==> from(h, #[trigger] p[m2]),
    ensures yreach(h, rv, rem, j),
    decreases m,
{
    if m == 0 {
        assert(ypath(h, rv, rem, p, j));
    } else if from(h, p[m - 1]) {
        lemma_young_suffix(h, rv, rem, p, j, m - 1);
    } else {
        // p[m - 1] is old and refers to the young p[m]: remembered.
        assert(plink(h, p, m - 1));
        lemma_old_link(h, rem, p[m - 1], p[m]);
        lemma_young_tail(h, rv, rem, p, j, m);
    }
}

/// An old object referring to a young one is remembered.
proof fn lemma_old_link(h: H, rem: spec_fn(int) -> bool, a: int, b: int)
    requires rs_ok(h, rem), old_obj(h, a), refers(h, a, b), from(h, b),
    ensures rem(a),
{
    let s = choose|s: int| is_ref(obj(h, a), s) && #[trigger] obj(h, a).words[s] == AVal::Ref(b);
    assert(yref(h, obj(h, a).words[s]));
}

/// The young tail of a path after a remembered object is a young path.
proof fn lemma_young_tail(h: H, rv: Seq<AVal>, rem: spec_fn(int) -> bool, p: Seq<int>, j: int, m: int)
    requires
        lpath(h, rv, p, j), 0 < m < p.len(), rem(p[m - 1]), old_obj(h, p[m - 1]),
        forall|m2: int| m <= m2 < p.len() ==> from(h, #[trigger] p[m2]),
    ensures yreach(h, rv, rem, j),
{
    let q = Seq::new((p.len() - m) as nat, |i: int| p[m + i]);
    assert(plink(h, p, m - 1));
    assert(mroot(h, rv, rem, q[0]));
    assert forall|m2: int| 0 <= m2 < q.len() implies from(h, #[trigger] q[m2]) by {
        assert(q[m2] == p[m + m2]);
    }
    assert forall|m2: int| 0 <= m2 < q.len() - 1 implies #[trigger] plink(h, q, m2) by {
        assert(plink(h, p, m + m2));
        assert(q[m2] == p[m + m2] && q[m2 + 1] == p[m + m2 + 1]);
    }
    assert(ypath(h, rv, rem, q, j));
}

/// SOUNDNESS OF THE MINOR ROOT SET: under the remembered-set invariant,
/// every young object reachable from the roots (through old objects or
/// not) is reachable by a young path from the roots and the remembered
/// objects' slots.
pub proof fn lemma_rs_sound(h: H, rv: Seq<AVal>, rem: spec_fn(int) -> bool, j: int)
    requires rs_ok(h, rem), from(h, j), reachable(h, rv, j),
    ensures yreach(h, rv, rem, j),
{
    let p = choose|p: Seq<int>| #[trigger] path(h, rv, p, j);
    lemma_path_links(h, rv, p, j);
    assert(lpath(h, rv, p, j));
    lemma_young_suffix(h, rv, rem, p, j, p.len() - 1);
}

/// The empty remembered set.
pub open spec fn no_rem() -> spec_fn(int) -> bool { |j: int| false }

/// The invariant is necessary: an old object, remembered by nobody, that
/// refers to a young object no root reaches leaves it out of every young
/// path although the old object itself may be reachable. (Two objects:
/// old 0, reached from root 0, refers to young 1.)
pub proof fn lemma_rs_needed(h: H)
    requires
        h.objs.len() == 2, !from(h, 0), from(h, 1),
        is_ref(obj(h, 0), 1), obj(h, 0).words[1] == AVal::Ref(1),
    ensures
        reachable(h, seq![AVal::Ref(0)], 1),
        !yreach(h, seq![AVal::Ref(0)], no_rem(), 1),
        !rs_ok(h, no_rem()),
{
    let rv = seq![AVal::Ref(0)];
    let p = seq![0int, 1int];
    assert(rv[0] == AVal::Ref(p[0]));
    assert(refers(h, 0, 1));
    assert(path(h, rv, p, 1));
    if yreach(h, rv, no_rem(), 1) {
        let q = choose|q: Seq<int>| #[trigger] ypath(h, rv, no_rem(), q, 1);
        assert(from(h, q[0]));
        let i = choose|i: int| 0 <= i < rv.len() && #[trigger] rv[i] == AVal::Ref(q[0]);
        assert(q[0] == 0);
    }
    assert(old_obj(h, 0) && yref(h, obj(h, 0).words[1]));
}

// ---------------------------------------------------------------------------
// The reduction: the shadow heap and the gathered roots.

/// Object `o` with every young reference in a reference slot replaced by
/// the null object: an old object as the whole-heap collector sees it.
pub open spec fn shadow_obj(c: Ctx, h: H, o: AObj) -> AObj {
    AObj {
        words: Seq::new(o.words.len(), |k: int|
            if lay(o).lo <= k < lay(o).hi && yref(h, o.words[k]) { AVal::Ref(c.nullid@) } else { o.words[k] }),
        ..o
    }
}

/// The minor heap with every old-to-young reference cut: the young objects
/// as they are, the old ones shadowed.
pub open spec fn shadow(c: Ctx, h: H) -> H {
    H {
        objs: Seq::new(h.objs.len(), |j: int| if from(h, j) { h.objs[j] } else { shadow_obj(c, h, h.objs[j]) }),
        ..h
    }
}

/// Shadowing changes reference slots only, so the layout stays.
pub proof fn lemma_shadow_obj(c: Ctx, h: H, o: AObj)
    requires obj_ok(o),
    ensures
        lay(shadow_obj(c, h, o)) == lay(o),
        obj_ok(shadow_obj(c, h, o)),
        hdr(shadow_obj(c, h, o)) == hdr(o),
        shadow_obj(c, h, o).cbits == o.cbits, shadow_obj(c, h, o).sw == o.sw,
        forall|k: int| 0 <= k < o.words.len() && !(lay(o).lo <= k < lay(o).hi) ==>
            #[trigger] shadow_obj(c, h, o).words[k] == o.words[k],
{
    let s = shadow_obj(c, h, o);
    let l = lay(o);
    assert(s.words.len() == o.words.len());
    assert forall|k: int| 0 <= k < o.words.len() && !(l.lo <= k < l.hi) implies #[trigger] s.words[k] == o.words[k] by {}
    assert(s.words[0] == o.words[0]);
    let t = htag(hdr(o));
    if l.lo == l.hi {
        assert(s.words =~= o.words);
    } else if t == ARRAY_TAG {
        assert(s.words[1] == o.words[1]);
    } else if t == STACK_TAG {
        assert(s.words[STACK_LENGTH_WORD as int] == o.words[STACK_LENGTH_WORD as int]);
        assert(s.words[STACK_TOP_WORD as int] == o.words[STACK_TOP_WORD as int]);
    }
    assert(lay(s) == l);
    assert forall|k: int| 0 <= k < l.size && !(l.lo <= k < l.hi) implies #[trigger] s.words[k] is Raw by {
        assert(o.words[k] is Raw);
    }
}

/// The shadow of a minor heap is a whole-heap heap (`heap_ok`) with the
/// same from-space, addresses and young objects.
pub proof fn lemma_shadow_ok(c: Ctx, h: H)
    requires mheap_ok(c, h),
    ensures
        heap_ok(c, shadow(c, h)),
        shadow(c, h).loc == h.loc, shadow(c, h).addr == h.addr, shadow(c, h).objs.len() == h.objs.len(),
        forall|j: int| #[trigger] from(h, j) ==> obj(shadow(c, h), j) == obj(h, j),
{
    let hs = shadow(c, h);
    let n = h.objs.len() as int;
    assert forall|j: int| 0 <= j < n implies #[trigger] obj_ok(obj(hs, j)) && cls_ok(c, obj(hs, j))
        && lay(obj(hs, j)) == lay(obj(h, j)) by {
        assert(obj_ok(obj(h, j)) && cls_ok(c, obj(h, j)));
        if !from(h, j) {
            lemma_shadow_obj(c, h, obj(h, j));
        }
    }
    assert forall|j: int| 0 <= j < n implies #[trigger] slots_ok(c, hs, j) by {
        let o = obj(h, j);
        let s = obj(hs, j);
        assert(slots_ok(c, h, j));
        assert(obj_ok(obj(hs, j)));
        assert(lay(s) == lay(o));
        assert forall|k: int| lay(s).lo <= k < lay(s).hi implies #[trigger] slot_ok(c, hs.objs.len() as int, s.words[k]) by {
            assert(lay(o).lo <= k < lay(o).hi);
            assert(slot_ok(c, n, o.words[k]));
            if from(h, j) { assert(s == o); } else { assert(s.words[k] == shadow_obj(c, h, o).words[k]); }
        }
    }
    assert forall|j: int| #[trigger] from(hs, j) implies 0 <= j < n && fobj_ok(c, hs, j) by {
        assert(from(h, j));
        assert(obj(hs, j) == obj(h, j));
        assert(fobj_ok(c, h, j));
    }
    assert forall|j1: int, j2: int| from(hs, j1) && from(hs, j2) && j1 != j2 implies #[trigger] fdisjoint(hs, j1, j2) by {
        assert(obj(hs, j1) == obj(h, j1) && obj(hs, j2) == obj(h, j2));
        assert(fdisjoint(h, j1, j2));
    }
    assert forall|j: int, k: int| 0 <= j < n && !from(hs, j) && lay(obj(hs, j)).lo <= k < lay(obj(hs, j)).hi implies
        #[trigger] prog_ref_ok(hs, obj(hs, j).words[k]) by {
        let o = obj(h, j);
        assert(obj_ok(obj(hs, j)));
        assert(lay(obj(hs, j)) == lay(o));
        if yref(h, o.words[k]) {
            assert(obj(hs, j).words[k] == AVal::Ref(c.nullid@));
        } else {
            assert(obj(hs, j).words[k] == o.words[k]);
        }
    }
    assert forall|j: int| 0 <= j < n implies #[trigger] cls_ok(c, obj(hs, j)) by { assert(obj_ok(obj(hs, j))); }
    assert(hs.objs.len() == n);
    assert forall|j: int| 0 <= j < n && !from(hs, j) implies !in_from(c, #[trigger] hs.addr[j]) && hs.addr[j] % 4 == 1 by {}
}

/// The young referents of the remembered objects' reference slots,
/// gathered: `g[i]` is the value of slot `gk[i].1` of old object
/// `gk[i].0` (remembered, a reference slot, a young reference), and every
/// such slot of a remembered object is gathered.
pub open spec fn gathered(h: H, rem: spec_fn(int) -> bool, g: Seq<AVal>, gk: Seq<(int, int)>) -> bool {
    &&& g.len() == gk.len()
    &&& forall|i: int| 0 <= i < g.len() ==> old_obj(h, (#[trigger] gk[i]).0) && rem(gk[i].0)
            && is_ref(obj(h, gk[i].0), gk[i].1) && g[i] == obj(h, gk[i].0).words[gk[i].1] && yref(h, g[i])
    &&& forall|j: int, k: int| rem(j) && old_obj(h, j) && is_ref(obj(h, j), k)
            && #[trigger] yref(h, obj(h, j).words[k]) ==> exists|i: int| 0 <= i < gk.len() && #[trigger] gk[i] == (j, k)
}

/// THE MINOR ROOT SET IS SOUND FOR THE REDUCTION: every young object
/// reachable in the minor heap is reachable in its shadow from the roots
/// followed by the gathered values (the root array the minor collection
/// hands to the whole-heap collector).
pub proof fn lemma_minor_roots(c: Ctx, h: H, rv: Seq<AVal>, rem: spec_fn(int) -> bool, g: Seq<AVal>, gk: Seq<(int, int)>, j: int)
    requires
        mheap_ok(c, h), rs_ok(h, rem), gathered(h, rem, g, gk),
        from(h, j), reachable(h, rv, j),
    ensures reachable(shadow(c, h), rv + g, j),
{
    lemma_rs_sound(h, rv, rem, j);
    let p = choose|p: Seq<int>| #[trigger] ypath(h, rv, rem, p, j);
    lemma_ypath_shadow(c, h, rv, rem, g, gk, p, j);
}

/// A young path is a path of the shadow from the extended roots.
pub proof fn lemma_ypath_shadow(c: Ctx, h: H, rv: Seq<AVal>, rem: spec_fn(int) -> bool, g: Seq<AVal>, gk: Seq<(int, int)>, p: Seq<int>, j: int)
    requires mheap_ok(c, h), gathered(h, rem, g, gk), ypath(h, rv, rem, p, j),
    ensures reachable(shadow(c, h), rv + g, j),
{
    let hs = shadow(c, h);
    let rv2 = rv + g;
    // The first object is a root's referent in rv2.
    if exists|i: int| 0 <= i < rv.len() && #[trigger] rv[i] == AVal::Ref(p[0]) {
        let i = choose|i: int| 0 <= i < rv.len() && #[trigger] rv[i] == AVal::Ref(p[0]);
        assert(rv2[i] == AVal::Ref(p[0]));
    } else {
        let a = choose|a: int| #[trigger] rem(a) && old_obj(h, a) && refers(h, a, p[0]);
        let s = choose|s: int| is_ref(obj(h, a), s) && #[trigger] obj(h, a).words[s] == AVal::Ref(p[0]);
        assert(from(h, p[0]));
        assert(yref(h, obj(h, a).words[s]));
        let i = choose|i: int| 0 <= i < gk.len() && #[trigger] gk[i] == (a, s);
        assert(g[i] == AVal::Ref(p[0]));
        assert(rv2[rv.len() + i] == AVal::Ref(p[0]));
    }
    assert forall|m: int| 0 <= m < p.len() - 1 implies 0 <= #[trigger] p[m] < hs.objs.len() && refers(hs, p[m], p[m + 1]) by {
        assert(from(h, p[m]));
        assert(plink(h, p, m));
        assert(obj(hs, p[m]) == obj(h, p[m]));
        let s = choose|s: int| is_ref(obj(h, p[m]), s) && #[trigger] obj(h, p[m]).words[s] == AVal::Ref(p[m + 1]);
        assert(obj(hs, p[m]).words[s] == AVal::Ref(p[m + 1]));
    }
    assert(path(hs, rv2, p, j));
}

// ---------------------------------------------------------------------------
// The minor statement.

/// THE MINOR STATEMENT (objects and roots). After a minor collection of the
/// minor heap `h` (young = from-space) with remembered set `rem` and roots
/// `rv` (`rvp`: the roots the trace started from, `rv` followed by the
/// finalizer nodes' words), with the result `st` (the copies are the young
/// survivors at their new places; `st.addr2` the new address map):
/// - every young object reachable from the roots, through any objects, is
///   kept (promoted); only young objects move, and only objects a young
///   trace from the roots and the remembered objects reaches;
/// - old objects keep their addresses and are all kept (`live` holds for
///   every object outside from-space: unreachable old objects stay until a
///   full collection; unreachable young objects are reclaimed);
/// - every kept object has a tagged address distinct from every other kept
///   object's, and every reference slot of a kept object refers to a kept
///   object (no dangling reference in the real heap, old objects
///   included);
/// - every root holds its value under the new address map.
/// The words of the copies are `statement::collected_objs`'s for the shadow
/// (whose young objects are these), and the old objects' words are the old
/// words under the new map (`gscan::old_words_ok`, `gscan::lemma_old_words`).
pub open spec fn minor_objs(h: H, rem: spec_fn(int) -> bool, st: St, rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>) -> bool {
    let n = h.objs.len() as int;
    &&& st.addr2.len() == n
    &&& forall|j: int| 0 <= j < n ==> (from(h, j) && reachable(h, rv, j) ==> #[trigger] copied(st, j))
            && (copied(st, j) ==> from(h, j) && yreach(h, rvp, rem, j))
    &&& forall|j: int| 0 <= j < n && !from(h, j) ==> #[trigger] st.addr2[j] == h.addr[j]
    &&& forall|j: int| 0 <= j < n && live(h, st, j) ==> #[trigger] st.addr2[j] % 4 == 1
    &&& forall|j1: int, j2: int| 0 <= j1 < n && 0 <= j2 < n && live(h, st, j1) && live(h, st, j2) && j1 != j2
            ==> #[trigger] st.addr2[j1] != #[trigger] st.addr2[j2]
    &&& forall|j: int, k: int| 0 <= j < n && live(h, st, j) && is_ref(obj(h, j), k)
            ==> val_live(h, st, #[trigger] obj(h, j).words[k])
    &&& forall|i: int| 0 <= i < rv.len() ==> #[trigger] wperm_ok(st.rp, i, rptr, i) && st.rp[i].is_init()
            && st.rp[i].value() == enc(st.addr2, rv[i]) && val_live(h, st, rv[i])
}

/// NO DANGLING REFERENCE AFTER A MINOR COLLECTION: if every gathered value
/// survives (it is a root of the whole-heap collection on the shadow) and
/// every kept young object's references survive (the shadow statement:
/// young objects are the same in both heaps), then under the invariant
/// every reference of every kept object of the REAL heap survives, the old
/// objects' references to young objects included.
pub proof fn lemma_minor_closed(h: H, rem: spec_fn(int) -> bool, g: Seq<AVal>, gk: Seq<(int, int)>, st: St)
    requires
        rs_ok(h, rem), gathered(h, rem, g, gk),
        forall|j: int, k: int| 0 <= j < h.objs.len() && is_ref(obj(h, j), k) ==>
            (#[trigger] obj(h, j).words[k] matches AVal::Ref(i) ==> 0 <= i < h.objs.len()),
        forall|i: int| 0 <= i < g.len() ==> val_live(h, st, #[trigger] g[i]),
        forall|j: int, k: int| 0 <= j < h.objs.len() && from(h, j) && copied(st, j) && is_ref(obj(h, j), k)
            ==> val_live(h, st, #[trigger] obj(h, j).words[k]),
    ensures
        forall|j: int, k: int| 0 <= j < h.objs.len() && live(h, st, j) && is_ref(obj(h, j), k)
            ==> val_live(h, st, #[trigger] obj(h, j).words[k]),
{
    assert forall|j: int, k: int| 0 <= j < h.objs.len() && live(h, st, j) && is_ref(obj(h, j), k)
        implies val_live(h, st, #[trigger] obj(h, j).words[k]) by {
        let v = obj(h, j).words[k];
        if !from(h, j) && yref(h, v) {
            assert(old_obj(h, j));
            assert(rem(j));
            let i = choose|i: int| 0 <= i < gk.len() && #[trigger] gk[i] == (j, k);
            assert(g[i] == v);
        }
    }
}


// ---------------------------------------------------------------------------
// The reduction theorem (objects): the whole-heap statement on the shadow
// gives the minor statement on the minor heap.

/// Every root of `rvp` is a root of `rvx` or a gathered value.
pub open spec fn roots_among(rvp: Seq<AVal>, rvx: Seq<AVal>, g: Seq<AVal>) -> bool {
    forall|i: int| 0 <= i < rvp.len() ==> #[trigger] in_roots(rvx, g, rvp[i])
}

/// `v` is a root of `rvx` or a gathered value.
pub open spec fn in_roots(rvx: Seq<AVal>, g: Seq<AVal>, v: AVal) -> bool {
    (exists|i2: int| 0 <= i2 < rvx.len() && #[trigger] rvx[i2] == v)
    || (exists|i2: int| 0 <= i2 < g.len() && #[trigger] g[i2] == v)
}

/// In the shadow no old object refers to a young one, so every object of a
/// path that ends at a young object is young (from index `m` on).
proof fn lemma_all_young(c: Ctx, h: H, rvp: Seq<AVal>, p: Seq<int>, j: int, m: int)
    requires
        mheap_ok(c, h), path(shadow(c, h), rvp, p, j), from(h, j), 0 <= m < p.len(),
        forall|m2: int| 0 <= m2 < p.len() - 1 ==> #[trigger] plink(shadow(c, h), p, m2),
    ensures from(h, p[m]),
    decreases p.len() - m,
{
    let hs = shadow(c, h);
    if m < p.len() - 1 {
        lemma_all_young(c, h, rvp, p, j, m + 1);
        assert(plink(hs, p, m));
        let a = p[m];
        if !from(h, a) {
            let s = choose|s: int| is_ref(obj(hs, a), s) && #[trigger] obj(hs, a).words[s] == AVal::Ref(p[m + 1]);
            assert(obj_ok(obj(h, a)));
            lemma_shadow_obj(c, h, obj(h, a));
            assert(obj(hs, a) == shadow_obj(c, h, obj(h, a)));
            assert(lay(obj(h, a)).lo <= s < lay(obj(h, a)).hi);
            if yref(h, obj(h, a).words[s]) {
                assert(obj(hs, a).words[s] == AVal::Ref(c.nullid@));
            } else {
                assert(obj(hs, a).words[s] == obj(h, a).words[s]);
            }
            assert(false);
        }
    }
}

/// WHAT THE REDUCTION COPIES IS WHAT A MINOR TRACE REACHES: a young object
/// reachable in the shadow from roots that are real roots (`rvx`) or
/// gathered values is on a young path of the minor heap from the real
/// roots and the remembered objects.
pub proof fn lemma_shadow_yreach(c: Ctx, h: H, rvp: Seq<AVal>, rvx: Seq<AVal>, rem: spec_fn(int) -> bool,
                                 g: Seq<AVal>, gk: Seq<(int, int)>, j: int)
    requires
        mheap_ok(c, h), gathered(h, rem, g, gk), roots_among(rvp, rvx, g),
        from(h, j), reachable(shadow(c, h), rvp, j),
    ensures yreach(h, rvx, rem, j),
{
    let hs = shadow(c, h);
    lemma_shadow_ok(c, h);
    let p = choose|p: Seq<int>| #[trigger] path(hs, rvp, p, j);
    lemma_path_links(hs, rvp, p, j);
    assert forall|m: int| 0 <= m < p.len() implies from(h, #[trigger] p[m]) by {
        lemma_all_young(c, h, rvp, p, j, m);
    }
    // The first object: a real root's referent or a gathered value's.
    let i = choose|i: int| 0 <= i < rvp.len() && #[trigger] rvp[i] == AVal::Ref(p[0]);
    assert(in_roots(rvx, g, rvp[i]));
    if exists|i2: int| 0 <= i2 < rvx.len() && #[trigger] rvx[i2] == rvp[i] {
        let i2 = choose|i2: int| 0 <= i2 < rvx.len() && #[trigger] rvx[i2] == rvp[i];
        assert(rvx[i2] == AVal::Ref(p[0]));
    } else {
        let i2 = choose|i2: int| 0 <= i2 < g.len() && #[trigger] g[i2] == rvp[i];
        let a = gk[i2].0;
        let s = gk[i2].1;
        assert(old_obj(h, a) && rem(a) && is_ref(obj(h, a), s) && obj(h, a).words[s] == g[i2]);
        assert(refers(h, a, p[0]));
    }
    assert(mroot(h, rvx, rem, p[0]));
    assert forall|m: int| 0 <= m < p.len() - 1 implies #[trigger] plink(h, p, m) by {
        assert(plink(hs, p, m));
        assert(from(h, p[m]));
        assert(obj(hs, p[m]) == obj(h, p[m]));
        let s = choose|s: int| is_ref(obj(hs, p[m]), s) && #[trigger] obj(hs, p[m]).words[s] == AVal::Ref(p[m + 1]);
        assert(obj(h, p[m]).words[s] == AVal::Ref(p[m + 1]));
    }
    assert(ypath(h, rvx, rem, p, j));
}

/// THE REDUCTION THEOREM (objects and roots): if the whole-heap
/// collector's object statement (`statement::objs_core`, which
/// `icollect::collect_ip` proves through `collected_objs`) holds for the
/// shadow with the roots followed by the gathered values, then the minor
/// statement holds for the minor heap. `rvp` (the roots the trace started
/// from: the root array and the finalizer nodes' words) consists of real
/// roots `rvx` and gathered values.
pub proof fn lemma_minor_objs(c: Ctx, h: H, rem: spec_fn(int) -> bool, g: Seq<AVal>, gk: Seq<(int, int)>, st: St,
                              rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>, rvx: Seq<AVal>, tn: int)
    requires
        mheap_ok(c, h), rs_ok(h, rem), gathered(h, rem, g, gk), roots_among(rvp, rvx, g),
        objs_core(c, shadow(c, h), st, rptr, rv + g, rvp, tn),
    ensures minor_objs(h, rem, st, rptr, rv, rvx),
{
    let hs = shadow(c, h);
    let n = h.objs.len() as int;
    let rv2 = rv + g;
    lemma_shadow_ok(c, h);
    assert forall|v: AVal| #[trigger] val_live(hs, st, v) == val_live(h, st, v) by {}
    assert forall|j: int| #[trigger] live(hs, st, j) == live(h, st, j) by {}
    assert forall|j: int| 0 <= j < n implies (from(h, j) && reachable(h, rv, j) ==> #[trigger] copied(st, j))
        && (copied(st, j) ==> from(h, j) && yreach(h, rvx, rem, j)) by {
        if from(h, j) && reachable(h, rv, j) {
            lemma_minor_roots(c, h, rv, rem, g, gk, j);
        }
        if copied(st, j) {
            assert(from(hs, j) && reachable(hs, rvp, j));
            lemma_shadow_yreach(c, h, rvp, rvx, rem, g, gk, j);
        }
    }
    assert forall|j: int| 0 <= j < n && !from(h, j) implies #[trigger] st.addr2[j] == h.addr[j] by {
        assert(!from(hs, j));
    }
    assert forall|j: int| 0 <= j < n && live(h, st, j) implies #[trigger] st.addr2[j] % 4 == 1 by {
        assert(live(hs, st, j));
    }
    assert forall|j1: int, j2: int| 0 <= j1 < n && 0 <= j2 < n && live(h, st, j1) && live(h, st, j2) && j1 != j2
        implies #[trigger] st.addr2[j1] != #[trigger] st.addr2[j2] by {
        assert(live(hs, st, j1) && live(hs, st, j2));
    }
    // No dangling reference: the gathered values are roots, young objects
    // are the same in both heaps, old ones by the closure.
    assert forall|i: int| 0 <= i < g.len() implies val_live(h, st, #[trigger] g[i]) by {
        assert(rv2[rv.len() + i] == g[i]);
        assert(wperm_ok(st.rp, rv.len() + i, rptr, rv.len() + i));
    }
    assert forall|j: int, k: int| 0 <= j < h.objs.len() && from(h, j) && copied(st, j) && is_ref(obj(h, j), k)
        implies val_live(h, st, #[trigger] obj(h, j).words[k]) by {
        assert(obj(hs, j) == obj(h, j));
        assert(live(hs, st, j));
        assert(val_live(hs, st, obj(hs, j).words[k]));
    }
    assert forall|j: int, k: int| 0 <= j < h.objs.len() && is_ref(obj(h, j), k) implies
        (#[trigger] obj(h, j).words[k] matches AVal::Ref(i) ==> 0 <= i < h.objs.len()) by {
        assert(slots_ok(c, h, j));
        assert(slot_ok(c, n, obj(h, j).words[k]));
    }
    lemma_minor_closed(h, rem, g, gk, st);
    assert forall|i: int| 0 <= i < rv.len() implies #[trigger] wperm_ok(st.rp, i, rptr, i) && st.rp[i].is_init()
        && st.rp[i].value() == enc(st.addr2, rv[i]) && val_live(h, st, rv[i]) by {
        assert(rv2[i] == rv[i]);
        assert(wperm_ok(st.rp, i, rptr, i));
    }
}

} // verus!
