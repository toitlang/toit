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

//! Aging (SMALLHEAPS.md, option (d), sections 5.2 and 5.3): a minor
//! collection whose kept pages stay YOUNG (the glue keeps exactly one, when
//! its survivors fill little of it) instead of becoming old pages. Nothing
//! here changes a proved statement or a trusted text; it states what the
//! amended T1/T2 would cite.
//!
//! Without aging, every survivor is promoted, no object is young after a
//! minor collection, and any card state is a remembered set
//! (`gen::lemma_rs_empty_young`). With aging the survivors stay young, so
//! the remembered set after the collection must be argued:
//!
//! - `theorem_old_tiled_aging`: the old space of the next minor collection
//!   is the OLD pages alone, with their used words, objects and places; it
//!   is tiled, in bounds and apart (E6's `otiled`) whenever no word between
//!   objects (a filler) and no object's size changed since
//!   (`tiling::lemma_old_tiled_scatter` and a transfer).
//! - `theorem_aging_remembered`: an old reference slot whose word, after the
//!   write-back, is a survivor's new address referred to that survivor
//!   before the collection, so its object was remembered and the slot was
//!   gathered; conversely every gathered slot holds a survivor's new
//!   address, a word of a kept page below its new top. So the old slots
//!   that refer to survivors are exactly the gathered slots.
//! - `theorem_aging_cards`: if the glue keeps the cards of every old page
//!   holding a gathered slot whose word lies on a kept page below its new
//!   top (`age_cards_ok`, the in-force glue clause), the remembered-set
//!   invariant holds for the old objects with the card bytes after the
//!   glue (`rs_ok(h, rem_bytes(ol, cp1))`).
//! - `theorem_aging_chain`: then a run of mutator steps that obey the write
//!   barrier (`mstep`: a mutation of one object marks its header's card
//!   unless it is the running stack, allocation appends young objects, a
//!   task switch marks the card of the stack that stops running, no card
//!   byte is cleared) ends in a state that satisfies the next minor
//!   collection's E7 (`rs_ok_but` for the running stack, as
//!   `entry::entry_minor_ok` states it) and, after `grun::mark_running`,
//!   `gmin::minor_collect`'s `rs_ok`; and its old space is tiled.
//!
//! The index space: as `tiling::theorem_next_old_tiled`, the next minor
//! collection's heap is described in the index space of this collection's
//! heap `h` (allocation appends). With aging no page is promoted, so the
//! located old objects `ol` are the same at the next collection.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::cheney::*;
use crate::statement::*;
use crate::fin::*;
use crate::weak::*;
use crate::inplace::*;
use crate::icollect::*;
use crate::gen::*;
use crate::gscan::*;
use crate::gmin::*;
use crate::grun::*;
use crate::tiling::*;

verus! {

// ---------------------------------------------------------------------------
// 1. The old space of the next minor collection: the old pages alone.

/// The old space `(oc2, h2, ol2, op2)` of the next minor collection after a
/// minor collection that kept its pages young: the old pages alone, as
/// before (the same number, used words, located objects and places, sizes),
/// and every word that is neither an object's start nor inside an object
/// (a filler) as after the write-back `op`. (Words inside objects and
/// headers may differ: the mutator writes fields, and a header's finalizer
/// bit changes; T1's E6 (i).)
pub open spec fn age_old(oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>,
                         oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& oc2.no == oc.no
    &&& forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc2, p) == oend(oc, p)
    &&& forall|j: int| #[trigger] ol2.contains_key(j) <==> ol.contains_key(j)
    &&& forall|j: int| #[trigger] ol.contains_key(j) ==> ol2[j] == ol[j] && size(h2, j) == size(h, j)
    &&& forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && !oobj_at(ol, p, o) && !oinside(h, ol, p, o)
            ==> #[trigger] op2[(p, o)] == op[(p, o)]
}

/// Every old space described by `age_old` is tiled, in bounds and apart.
pub open spec fn age_old_tiled(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>) -> bool {
    forall|oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] age_old(oc, h, ol, op, oc2, h2, ol2, op2) ==>
            otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2)
}

/// An offset that starts no object and lies inside none, below the used
/// words, holds the same word in both spaces; starts and insides agree.
proof fn lemma_age_at(oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>,
                      oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>, p: int, o: int)
    requires age_old(oc, h, ol, op, oc2, h2, ol2, op2), 0 <= p < oc.no,
    ensures
        oobj_at(ol2, p, o) <==> oobj_at(ol, p, o),
        oinside(h2, ol2, p, o) <==> oinside(h, ol, p, o),
        0 <= o < oend(oc, p) && !oinside(h, ol, p, o) ==> (ostart_ok(ol2, op2, p, o) <==> ostart_ok(ol, op, p, o)),
        0 <= o < oend(oc, p) && !oobj_at(ol, p, o) && !oinside(h, ol, p, o) ==> (ofiller(op2, p, o) <==> ofiller(op, p, o)),
{
    if oobj_at(ol, p, o) {
        let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o;
        assert(ol2.contains_key(j) && ol2[j] == ol[j]);
    }
    if oobj_at(ol2, p, o) {
        let j = choose|j: int| #[trigger] ol2.contains_key(j) && opg(ol2, j) == p && ooff(ol2, j) == o;
        assert(ol.contains_key(j) && ol2[j] == ol[j]);
    }
    if oinside(h, ol, p, o) {
        let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o < ooff(ol, j) + size(h, j);
        assert(ol2.contains_key(j) && ol2[j] == ol[j] && size(h2, j) == size(h, j));
    }
    if oinside(h2, ol2, p, o) {
        let j = choose|j: int| #[trigger] ol2.contains_key(j) && opg(ol2, j) == p && ooff(ol2, j) < o < ooff(ol2, j) + size(h2, j);
        assert(ol.contains_key(j) && ol2[j] == ol[j] && size(h2, j) == size(h, j));
    }
    if 0 <= o < oend(oc, p) && !oobj_at(ol, p, o) && !oinside(h, ol, p, o) {
        assert(op2[(p, o)] == op[(p, o)]);
    }
}

/// THE TRANSFER: a tiled old space with its objects in bounds and apart
/// stays so under `age_old`.
proof fn lemma_age_transfer(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>,
                            oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>)
    requires
        otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol),
        age_old(oc, h, ol, op, oc2, h2, ol2, op2),
    ensures otiled(c, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
{
    // Offset 0 is inside no object.
    assert forall|p: int| 0 <= p < oc2.no && oend(oc2, p) > 0 implies #[trigger] ostart_ok(ol2, op2, p, 0) by {
        assert(ostart_ok(ol, op, p, 0));
        if oinside(h, ol, p, 0) {
            let k = choose|k: int| #[trigger] ol.contains_key(k) && opg(ol, k) == p && ooff(ol, k) < 0 < ooff(ol, k) + size(h, k);
        }
        lemma_age_at(oc, h, ol, op, oc2, h2, ol2, op2, p, 0);
    }
    // An object's end, below the used words, is inside no other object.
    assert forall|j: int| #[trigger] ol2.contains_key(j) implies
        ooff(ol2, j) + size(h2, j) == oend(oc2, opg(ol2, j)) || ostart_ok(ol2, op2, opg(ol2, j), ooff(ol2, j) + size(h2, j)) by {
        assert(ol.contains_key(j) && ol2[j] == ol[j] && size(h2, j) == size(h, j));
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
            lemma_age_at(oc, h, ol, op, oc2, h2, ol2, op2, p, e);
        }
    }
    // A filler is followed by the used words' end or a start.
    assert forall|p: int, o: int| 0 <= p < oc2.no && 0 <= o < oend(oc2, p) && #[trigger] ofiller(op2, p, o)
        && !oobj_at(ol2, p, o) && !oinside(h2, ol2, p, o) implies o + 1 == oend(oc2, p) || ostart_ok(ol2, op2, p, o + 1) by {
        lemma_age_at(oc, h, ol, op, oc2, h2, ol2, op2, p, o);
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
            lemma_age_at(oc, h, ol, op, oc2, h2, ol2, op2, p, o + 1);
        }
    }
    assert forall|j: int| #[trigger] ol2.contains_key(j) implies 0 <= opg(ol2, j) < oc2.no && 0 <= ooff(ol2, j) && 1 <= size(h2, j)
        && ooff(ol2, j) + size(h2, j) <= oend(oc2, opg(ol2, j)) by {
        assert(ol.contains_key(j) && ol2[j] == ol[j] && size(h2, j) == size(h, j));
    }
    assert forall|j1: int, j2: int| ol2.contains_key(j1) && ol2.contains_key(j2) && j1 != j2 implies #[trigger] odisjoint(h2, ol2, j1, j2) by {
        assert(ol.contains_key(j1) && ol2[j1] == ol[j1] && size(h2, j1) == size(h, j1));
        assert(ol.contains_key(j2) && ol2[j2] == ol[j2] && size(h2, j2) == size(h, j2));
        assert(odisjoint(h, ol, j1, j2));
    }
}

/// The body of `theorem_old_tiled_aging`.
proof fn lemma_age_tiled(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool,
                         g: Seq<AVal>, gk: Seq<(int, int)>,
                         op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        gathered(h, rem, g, gk), forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
    ensures age_old_tiled(c, oc, h, ol, op),
{
    lemma_old_tiled_scatter(c, oc, h, ol, rem, g, gk, op0, op);
    assert forall|oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, op2: Map<(int, int), PointsTo<usize>>|
        #[trigger] age_old(oc, h, ol, op, oc2, h2, ol2, op2) implies
            otiled(c, oc2, h2, ol2, op2) && obounds(oc2, h2, ol2) && oapart(h2, ol2) by {
        lemma_age_transfer(c, oc, h, ol, op, oc2, h2, ol2, op2);
    }
}

/// THE OLD SPACE AFTER AN AGING MINOR COLLECTION IS TILED: under
/// `tiling::theorem_next_old_tiled`'s hypotheses (the old pages tiled before
/// the collection, `minor_done`, the write-back's frame), every old space
/// made of the old pages alone, with their used words, objects, places and
/// sizes, and the words between objects as after the write-back
/// (`age_old`), is `otiled`, `obounds` and `oapart`: E6's tiling at the next
/// minor collection when the kept pages stayed young.
pub proof fn theorem_old_tiled_aging(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                                     rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                     nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                     op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
    ensures age_old_tiled(c, oc, h, ol, op),
{
    lemma_age_tiled(c, oc, h, ol, rem, g, gk, op0, op);
}

// ---------------------------------------------------------------------------
// 2. The remembered set after an aging minor collection.

/// `w` is the new address of a survivor (a young object the collection
/// kept).
pub open spec fn survivor_word(h: H, st: St, w: int) -> bool {
    exists|i: int| 0 <= i < h.objs.len() && #[trigger] copied(st, i) && w == st.addr2[i] as int
}

/// `w` lies on kept page `p` below its new top: `w - 1` (the tag removed)
/// is in `[start, start + top words)`.
pub open spec fn kept_on(c: Ctx, st: St, p: int, w: int) -> bool {
    fs(c, p) <= w - 1 && w - 1 < fs(c, p) + st.tus[p] * (W as int)
}

/// `w` is a tagged word (`w % 4 == 1`, the C++ `HEAP_TAG` under
/// `NON_SMI_TAG_MASK`) on one of the `tn` kept pages below its new top:
/// the test `rust_gen_age_cards` makes (with `tn == 1`).
pub open spec fn kept_word(c: Ctx, st: St, tn: int, w: int) -> bool {
    w % 4 == 1 && exists|p: int| 0 <= p < tn && #[trigger] kept_on(c, st, p, w)
}

/// THE GLUE'S CARD CLAUSE AFTER AN AGING MINOR COLLECTION (the in-force
/// clause for `rust_gen_age_cards`): for every gathered entry `q` whose
/// slot, after the write-back (`op`), holds a word of a kept page below its
/// new top (`kept_word`), no card byte of that slot's old page that was not
/// zero when the card scan read the cards (`cp0`) is zero afterwards
/// (`cp1`). Every other card byte may be cleared.
pub open spec fn age_cards_ok(c: Ctx, st: St, tn: int, ol: Map<int, (int, int)>, gk: Seq<(int, int)>,
                              op: Map<(int, int), PointsTo<usize>>, cp0: Map<(int, int), PointsTo<u8>>,
                              cp1: Map<(int, int), PointsTo<u8>>) -> bool {
    forall|q: int, b: int| #![trigger cp1[(gslot(ol, gk, q).0, b)]]
        0 <= q < gk.len() && 0 <= b < c.pw as int / (CARD_WORDS as int)
        && kept_word(c, st, tn, op[gslot(ol, gk, q)].value() as int)
        && cp0[(gslot(ol, gk, q).0, b)].value() != 0u8
        ==> cp1[(gslot(ol, gk, q).0, b)].value() != 0u8
}

/// What the aging argument takes from a minor collection's statement
/// (`minor_done`): the address map keeps the old addresses, the survivors'
/// new addresses are tagged words of the kept pages below their new tops
/// (inside the young pages), live objects have distinct addresses, and
/// every gathered value is live (a root of the collection).
pub open spec fn age_facts(c: Ctx, h: H, st: St, tn: int, g: Seq<AVal>) -> bool {
    let n = h.objs.len() as int;
    &&& st.addr2.len() == n
    &&& 1 <= tn <= c.nf && st.tus.len() == tn
    &&& forall|p: int| 0 <= p < tn ==> #[trigger] st.tus[p] <= c.pw - 1
    &&& forall|j: int| 0 <= j < n && !from(h, j) ==> #[trigger] st.addr2[j] == h.addr[j]
    &&& forall|i: int| 0 <= i < n && #[trigger] copied(st, i) ==> from(h, i)
            && 0 <= cpg(st, i) < tn && 0 <= coff(st, i) < st.tus[cpg(st, i)]
            && st.addr2[i] == fs(c, cpg(st, i)) + coff(st, i) * (W as int) + 1
            && st.addr2[i] % 4 == 1
    &&& forall|i1: int, i2: int| 0 <= i1 < n && 0 <= i2 < n && live(h, st, i1) && live(h, st, i2) && i1 != i2
            ==> #[trigger] st.addr2[i1] != #[trigger] st.addr2[i2]
    &&& forall|q: int| 0 <= q < g.len() ==> val_live(h, st, #[trigger] g[q])
}

/// `minor_done` gives `age_facts`.
proof fn lemma_age_facts(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                         rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                         nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                         op: Map<(int, int), PointsTo<usize>>)
    requires
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
    ensures age_facts(c, h, st, tn, g),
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
    assert(hf.loc == h.loc && hf.addr == h.addr && hf.objs.len() == h.objs.len());
    let n = h.objs.len() as int;
    assert forall|j: int| 0 <= j < n && !from(h, j) implies #[trigger] st.addr2[j] == h.addr[j] by {
        assert(!from(hf, j));
    }
    assert forall|i: int| 0 <= i < n && #[trigger] copied(st, i) implies from(h, i)
        && 0 <= cpg(st, i) < tn && 0 <= coff(st, i) < st.tus[cpg(st, i)]
        && st.addr2[i] == fs(c, cpg(st, i)) + coff(st, i) * (W as int) + 1
        && st.addr2[i] % 4 == 1 by {
        assert(from(hf, i) && live(hf, st, i));
        assert(obj_ok(obj(hf, i)));
        assert(st.tss[cpg(st, i)] == fs(c, cpg(st, i)));
    }
    assert forall|p: int| 0 <= p < tn implies #[trigger] st.tus[p] <= c.pw - 1 by {
        assert(wperm_ok(st.tup, p, tused, p));
    }
    assert forall|i1: int, i2: int| 0 <= i1 < n && 0 <= i2 < n && live(h, st, i1) && live(h, st, i2) && i1 != i2
        implies #[trigger] st.addr2[i1] != #[trigger] st.addr2[i2] by {
        assert(live(hf, st, i1) && live(hf, st, i2));
    }
    assert forall|q: int| 0 <= q < g.len() implies val_live(h, st, #[trigger] g[q]) by {
        assert(rv2[rv.len() + q] == g[q]);
        assert(wperm_ok(st.rp, rv.len() + q, rptr, rv.len() + q));
        assert(val_live(hf, st, rv2[rv.len() + q]));
    }
}

/// A survivor's new address is a word of a kept page below its new top,
/// and a word inside the young pages.
proof fn lemma_survivor_kept(c: Ctx, h: H, st: St, tn: int, g: Seq<AVal>, i: int)
    requires age_facts(c, h, st, tn, g), 0 <= i < h.objs.len(), copied(st, i),
    ensures kept_word(c, st, tn, st.addr2[i] as int), in_from(c, st.addr2[i]),
{
    let p = cpg(st, i);
    let o = coff(st, i);
    let w = st.addr2[i] as int;
    lemma_w();
    assert(0 <= p < tn && 0 <= o < st.tus[p] && st.tus[p] <= c.pw - 1);
    assert(w == fs(c, p) + o * (W as int) + 1);
    assert(o * (W as int) < st.tus[p] * (W as int)) by (nonlinear_arith)
        requires 0 <= o < st.tus[p], W > 0;
    assert(o * (W as int) + 1 < c.pw * (W as int)) by (nonlinear_arith)
        requires 0 <= o, o + 1 <= c.pw - 1, W >= 4;
    assert(kept_on(c, st, p, w));
    assert(in_fpage(c, p, st.addr2[i]));
    assert(st.addr2[i] % 2 == 1);
}

/// (1) An old reference slot that holds, after the write-back, the new
/// address of a survivor `i` held a reference to `i` before the
/// collection: the address map is injective on live objects, old addresses
/// are not in the young pages, and neither is a raw word of a reference
/// slot. So its object was remembered and the slot gathered.
proof fn lemma_age_slot(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St, tn: int,
                        g: Seq<AVal>, gk: Seq<(int, int)>, op: Map<(int, int), PointsTo<usize>>, j: int, k: int, i: int)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), rs_ok(h, rem), gathered(h, rem, g, gk),
        age_facts(c, h, st, tn, g), old_words_ok(oc, h, ol, op, st.addr2),
        ol.contains_key(j), is_ref(obj(h, j), k), 0 <= i < h.objs.len(), copied(st, i),
        op[(opg(ol, j), ooff(ol, j) + k)].value() == st.addr2[i],
    ensures obj(h, j).words[k] == AVal::Ref(i), from(h, i), rem(j), has_slot(gk, j, k),
{
    let n = h.objs.len() as int;
    let o = obj(h, j);
    assert(old_obj(h, j) && obj_ok(o) && slots_ok(c, h, j));
    assert(0 <= k < size(h, j));
    assert(op[(opg(ol, j), ooff(ol, j) + k)].value() == wval(o, st.addr2, k));
    lemma_survivor_kept(c, h, st, tn, g, i);
    assert(slot_ok(c, n, o.words[k]));
    match o.words[k] {
        AVal::Raw(r) => {
            assert(r == st.addr2[i]);
            assert(false);
        }
        AVal::Ref(i2) => {
            assert(0 <= i2 < n);
            if !from(h, i2) {
                assert(st.addr2[i2] == h.addr[i2]);
                assert(!in_from(c, h.addr[i2]));
                assert(false);
            }
            assert(yref(h, o.words[k]));
            assert(rem(j));
            let q = choose|q: int| 0 <= q < gk.len() && #[trigger] gk[q] == (j, k);
            assert(g[q] == o.words[k]);
            assert(val_live(h, st, g[q]));
            assert(live(h, st, i2) && live(h, st, i));
            if i2 != i {
                assert(st.addr2[i2] != st.addr2[i]);
            }
        }
    }
}

/// (2) Every gathered slot holds, after the write-back, the new address of
/// the survivor its value referred to: a word of a kept page below its new
/// top.
proof fn lemma_age_gathered(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St, tn: int,
                            g: Seq<AVal>, gk: Seq<(int, int)>, op: Map<(int, int), PointsTo<usize>>, q: int)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), gathered(h, rem, g, gk), forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        age_facts(c, h, st, tn, g), old_words_ok(oc, h, ol, op, st.addr2), 0 <= q < gk.len(),
    ensures
        survivor_word(h, st, op[gslot(ol, gk, q)].value() as int),
        kept_word(c, st, tn, op[gslot(ol, gk, q)].value() as int),
        g[q] matches AVal::Ref(i) && 0 <= i < h.objs.len() && copied(st, i) && op[gslot(ol, gk, q)].value() == st.addr2[i],
{
    let j = gk[q].0;
    let k = gk[q].1;
    assert(old_obj(h, j) && rem(j) && is_ref(obj(h, j), k) && g[q] == obj(h, j).words[k] && yref(h, g[q]));
    assert(ol.contains_key(j));
    assert(obj_ok(obj(h, j)));
    assert(0 <= k < size(h, j));
    assert(gslot(ol, gk, q) == (opg(ol, j), ooff(ol, j) + k));
    assert(op[(opg(ol, j), ooff(ol, j) + k)].value() == wval(obj(h, j), st.addr2, k));
    assert(val_live(h, st, g[q]));
    let i = g[q]->Ref_0;
    assert(0 <= i < h.objs.len() && from(h, i) && copied(st, i));
    lemma_survivor_kept(c, h, st, tn, g, i);
}

/// THE OLD SLOTS THAT REFER TO SURVIVORS ARE THE GATHERED ONES (aging, T1's
/// E7 as amended): after a minor collection (`minor_done` under the
/// remembered-set invariant `rs_ok(h, rem)`, the precondition of
/// `gmin::minor_collect`),
/// - a reference slot `k` of a located old object `j` holds, after the
///   write-back, the new address of a survivor exactly when it was gathered
///   (`has_slot`);
/// - when it does, it referred to that survivor before the collection
///   (the old objects' words are their words under the new address map,
///   `gscan::old_words_ok`; the map is injective on live objects; old
///   addresses and the raw words of reference slots are not in the young
///   pages), so `j` was remembered;
/// - every gathered slot holds the new address of a survivor, a tagged word
///   of a kept page below its new top (`kept_word`: what the glue tests),
///   and every survivor's new address is such a word.
pub proof fn theorem_aging_remembered(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                                      rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                      nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                      op: Map<(int, int), PointsTo<usize>>)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), rs_ok(h, rem), forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
    ensures
        forall|j: int, k: int| ol.contains_key(j) && is_ref(obj(h, j), k) ==>
            (survivor_word(h, st, (#[trigger] op[(opg(ol, j), ooff(ol, j) + k)]).value() as int) <==> has_slot(gk, j, k)),
        forall|j: int, k: int, i: int| ol.contains_key(j) && is_ref(obj(h, j), k) && 0 <= i < h.objs.len() && copied(st, i)
            && (#[trigger] op[(opg(ol, j), ooff(ol, j) + k)]).value() == #[trigger] st.addr2[i]
            ==> obj(h, j).words[k] == AVal::Ref(i) && from(h, i) && rem(j) && has_slot(gk, j, k),
        forall|q: int| 0 <= q < gk.len() ==> survivor_word(h, st, (#[trigger] op[gslot(ol, gk, q)]).value() as int)
            && kept_word(c, st, tn, op[gslot(ol, gk, q)].value() as int),
        forall|i: int| 0 <= i < h.objs.len() && #[trigger] copied(st, i) ==> kept_word(c, st, tn, st.addr2[i] as int),
{
    lemma_age_facts(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op);
    assert(gathered(h, rem, g, gk) && old_words_ok(oc, h, ol, op, st.addr2));
    assert forall|j: int, k: int, i: int| ol.contains_key(j) && is_ref(obj(h, j), k) && 0 <= i < h.objs.len() && copied(st, i)
        && (#[trigger] op[(opg(ol, j), ooff(ol, j) + k)]).value() == #[trigger] st.addr2[i]
        implies obj(h, j).words[k] == AVal::Ref(i) && from(h, i) && rem(j) && has_slot(gk, j, k) by {
        lemma_age_slot(c, oc, h, ol, rem, st, tn, g, gk, op, j, k, i);
    }
    assert forall|j: int, k: int| ol.contains_key(j) && is_ref(obj(h, j), k) implies
        (survivor_word(h, st, (#[trigger] op[(opg(ol, j), ooff(ol, j) + k)]).value() as int) <==> has_slot(gk, j, k)) by {
        let w = op[(opg(ol, j), ooff(ol, j) + k)].value();
        if survivor_word(h, st, w as int) {
            let i = choose|i: int| 0 <= i < h.objs.len() && #[trigger] copied(st, i) && w as int == st.addr2[i] as int;
            lemma_age_slot(c, oc, h, ol, rem, st, tn, g, gk, op, j, k, i);
        }
        if has_slot(gk, j, k) {
            let q = choose|q: int| 0 <= q < gk.len() && #[trigger] gk[q] == (j, k);
            lemma_age_gathered(c, oc, h, ol, rem, st, tn, g, gk, op, q);
            assert(gslot(ol, gk, q) == (opg(ol, j), ooff(ol, j) + k));
        }
    }
    assert forall|q: int| 0 <= q < gk.len() implies survivor_word(h, st, (#[trigger] op[gslot(ol, gk, q)]).value() as int)
        && kept_word(c, st, tn, op[gslot(ol, gk, q)].value() as int) by {
        lemma_age_gathered(c, oc, h, ol, rem, st, tn, g, gk, op, q);
    }
    assert forall|i: int| 0 <= i < h.objs.len() && #[trigger] copied(st, i) implies kept_word(c, st, tn, st.addr2[i] as int) by {
        lemma_survivor_kept(c, h, st, tn, g, i);
    }
}

/// The card of an old object's header is one of its page's cards.
proof fn lemma_header_card(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, j: int)
    requires mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), ol.contains_key(j),
    ensures 0 <= ooff(ol, j) / (CARD_WORDS as int) < c.pw as int / (CARD_WORDS as int),
{
    assert(oobj_ok(c, oc, h, ol, j));
    let o = ooff(ol, j);
    let pw = c.pw as int;
    assert(0 <= opg(ol, j) < oc.no);
    assert(oend(oc, opg(ol, j)) <= pw - 1);
    assert(obj_ok(obj(h, j)));
    assert(0 <= o < pw);
    assert(c.pw % CARD_WORDS == 0);
    assert(0 <= o / 32 < pw / 32) by (nonlinear_arith)
        requires 0 <= o < pw, pw % 32 == 0;
}

/// The body of `theorem_aging_cards`.
proof fn lemma_age_cards(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St, tn: int,
                         g: Seq<AVal>, gk: Seq<(int, int)>, op: Map<(int, int), PointsTo<usize>>,
                         cp0: Map<(int, int), PointsTo<u8>>, cp1: Map<(int, int), PointsTo<u8>>)
    requires
        mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), rs_ok(h, rem_bytes(ol, cp0)),
        gathered(h, rem_bytes(ol, cp0), g, gk), age_facts(c, h, st, tn, g), old_words_ok(oc, h, ol, op, st.addr2),
        age_cards_ok(c, st, tn, ol, gk, op, cp0, cp1),
    ensures rs_ok(h, rem_bytes(ol, cp1)),
{
    let rem = rem_bytes(ol, cp0);
    assert forall|j: int, k: int| old_obj(h, j) && is_ref(obj(h, j), k) && #[trigger] yref(h, obj(h, j).words[k])
        implies rem_bytes(ol, cp1)(j) by {
        assert(rem(j));
        assert(ol.contains_key(j));
        let q = choose|q: int| 0 <= q < gk.len() && #[trigger] gk[q] == (j, k);
        lemma_age_gathered(c, oc, h, ol, rem, st, tn, g, gk, op, q);
        lemma_header_card(c, oc, h, ol, j);
        let b = ooff(ol, j) / (CARD_WORDS as int);
        assert(gslot(ol, gk, q).0 == opg(ol, j));
        assert(cp0[(opg(ol, j), b)].value() != 0u8);
        assert(cp1[(gslot(ol, gk, q).0, b)].value() != 0u8);
    }
}

/// THE REMEMBERED SET AFTER AN AGING MINOR COLLECTION: when the glue's card
/// clause holds (`age_cards_ok`: the card bytes of every old page holding a
/// gathered slot whose word lies on a kept page below its new top are not
/// cleared), every old object that refers to a young object (in the heap
/// before the collection, whose old objects' words after the write-back are
/// their words under the new address map, and whose young referents of old
/// objects are all survivors) has its header's card dirty in the card bytes
/// after the glue (`cp1`). Before the collection the invariant held for the
/// card bytes the card scan read (`cp0`).
pub proof fn theorem_aging_cards(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St,
                                 rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                 nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                 op: Map<(int, int), PointsTo<usize>>,
                                 cp0: Map<(int, int), PointsTo<u8>>, cp1: Map<(int, int), PointsTo<u8>>)
    requires
        mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), rs_ok(h, rem_bytes(ol, cp0)),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        age_cards_ok(c, st, tn, ol, gk, op, cp0, cp1),
    ensures rs_ok(h, rem_bytes(ol, cp1)),
{
    lemma_age_facts(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op);
    lemma_age_cards(c, oc, h, ol, st, tn, g, gk, op, cp0, cp1);
}

// ---------------------------------------------------------------------------
// 3. The mutator between the collection and the next one, and the chain.

/// No card byte that is not zero becomes zero (the barrier only marks; no
/// card byte of a heap object is cleared between collections: H-CARDS-U's
/// second half, the core's "marks only accumulate").
pub open spec fn marks_kept(cp0: Map<(int, int), PointsTo<u8>>, cp1: Map<(int, int), PointsTo<u8>>) -> bool {
    forall|key: (int, int)| #[trigger] cp0[key].value() != 0u8 ==> cp1[key].value() != 0u8
}

/// A mutation of object `j` (a field or element store, an array copy into
/// it, or anything else that writes its words): only `j`'s words change,
/// its layout does not, its references stay inside the heap; no object
/// becomes young or old; the program heap (old objects on no old page) is
/// not written; THE WRITE BARRIER: if `j` is located on an old page and is
/// not the running stack, the card of its header is marked; no card byte is
/// cleared.
pub open spec fn mstore(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                        h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int, j: int) -> bool {
    &&& h1.loc == h0.loc && h1.objs.len() == h0.objs.len()
    &&& 0 <= j < h0.objs.len()
    &&& forall|j2: int| 0 <= j2 < h0.objs.len() && j2 != j ==> #[trigger] obj(h1, j2) == obj(h0, j2)
    &&& lay(obj(h1, j)) == lay(obj(h0, j))
    &&& !from(h0, j) ==> ol.contains_key(j)
    &&& forall|k: int| is_ref(obj(h1, j), k) ==> (#[trigger] obj(h1, j).words[k] matches AVal::Ref(i) ==> 0 <= i < h1.objs.len())
    &&& ol.contains_key(j) && j != x0 ==> rem_bytes(ol, cp1)(j)
    &&& marks_kept(cp0, cp1)
    &&& x1 == x0
}

/// Allocation: objects appended, each young; the existing objects and
/// whether they are young unchanged; no card byte cleared.
pub open spec fn malloc(h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                        h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int) -> bool {
    &&& h0.objs.len() <= h1.objs.len()
    &&& forall|j: int| 0 <= j < h0.objs.len() ==> #[trigger] obj(h1, j) == obj(h0, j) && (from(h1, j) <==> from(h0, j))
    &&& forall|j: int| h0.objs.len() <= j < h1.objs.len() ==> #[trigger] from(h1, j)
    &&& marks_kept(cp0, cp1)
    &&& x1 == x0
}

/// A task switch: the stack that stops running gets the card of its header
/// marked when it is on an old page (the format-2 glue at every task
/// switch, stack growth and exit from the core); the new running stack is
/// young or on an old page; no card byte cleared.
pub open spec fn mswitch(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                         h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int) -> bool {
    &&& h1 == h0
    &&& marks_kept(cp0, cp1)
    &&& ol.contains_key(x0) ==> rem_bytes(ol, cp1)(x0)
    &&& old_obj(h0, x1) ==> ol.contains_key(x1)
}

/// ONE MUTATOR STEP THAT OBEYS THE WRITE BARRIER.
pub open spec fn mstep(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                       h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int) -> bool {
    ||| exists|j: int| #[trigger] mstore(ol, h0, cp0, x0, h1, cp1, x1, j)
    ||| malloc(h0, cp0, x0, h1, cp1, x1)
    ||| mswitch(ol, h0, cp0, x0, h1, cp1, x1)
}

/// The mutator's invariant: the remembered-set invariant but for the
/// running stack (T1's E7 as `entry::entry_minor_ok` states it), the
/// running stack young or on an old page, the old objects' references
/// inside the heap.
pub open spec fn mut_inv(ol: Map<int, (int, int)>, h: H, cp: Map<(int, int), PointsTo<u8>>, x: int) -> bool {
    &&& rs_ok_but(h, rem_bytes(ol, cp), x)
    &&& old_obj(h, x) ==> ol.contains_key(x)
    &&& forall|j: int, k: int| old_obj(h, j) && is_ref(obj(h, j), k) ==>
            (#[trigger] obj(h, j).words[k] matches AVal::Ref(i) ==> 0 <= i < h.objs.len())
}

/// A remembered object stays remembered when no card byte is cleared.
proof fn lemma_rem_kept(ol: Map<int, (int, int)>, cp0: Map<(int, int), PointsTo<u8>>, cp1: Map<(int, int), PointsTo<u8>>, j: int)
    requires marks_kept(cp0, cp1), rem_bytes(ol, cp0)(j),
    ensures rem_bytes(ol, cp1)(j),
{
    let key = (opg(ol, j), ooff(ol, j) / (CARD_WORDS as int));
    assert(cp0[key].value() != 0u8);
}

proof fn lemma_mstore_inv(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                          h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int, j: int)
    requires mut_inv(ol, h0, cp0, x0), mstore(ol, h0, cp0, x0, h1, cp1, x1, j),
    ensures mut_inv(ol, h1, cp1, x1),
{
    assert forall|j2: int, k: int| old_obj(h1, j2) && j2 != x1 && is_ref(obj(h1, j2), k) && #[trigger] yref(h1, obj(h1, j2).words[k])
        implies rem_bytes(ol, cp1)(j2) by {
        if j2 != j {
            assert(obj(h1, j2) == obj(h0, j2));
            assert(yref(h0, obj(h0, j2).words[k]));
            lemma_rem_kept(ol, cp0, cp1, j2);
        }
    }
    assert forall|j2: int, k: int| old_obj(h1, j2) && is_ref(obj(h1, j2), k) implies
        (#[trigger] obj(h1, j2).words[k] matches AVal::Ref(i) ==> 0 <= i < h1.objs.len()) by {
        if j2 != j {
            assert(obj(h1, j2) == obj(h0, j2));
        }
    }
}

proof fn lemma_malloc_inv(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                          h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int)
    requires mut_inv(ol, h0, cp0, x0), malloc(h0, cp0, x0, h1, cp1, x1),
    ensures mut_inv(ol, h1, cp1, x1),
{
    assert forall|j2: int, k: int| old_obj(h1, j2) && j2 != x1 && is_ref(obj(h1, j2), k) && #[trigger] yref(h1, obj(h1, j2).words[k])
        implies rem_bytes(ol, cp1)(j2) by {
        if j2 >= h0.objs.len() {
            assert(from(h1, j2));
        }
        assert(obj(h1, j2) == obj(h0, j2) && !from(h0, j2));
        let i = obj(h0, j2).words[k]->Ref_0;
        assert(0 <= i < h0.objs.len());
        assert(obj(h1, i) == obj(h0, i));
        assert(from(h1, i) == from(h0, i));
        assert(yref(h0, obj(h0, j2).words[k]));
        lemma_rem_kept(ol, cp0, cp1, j2);
    }
    assert forall|j2: int, k: int| old_obj(h1, j2) && is_ref(obj(h1, j2), k) implies
        (#[trigger] obj(h1, j2).words[k] matches AVal::Ref(i) ==> 0 <= i < h1.objs.len()) by {
        if j2 >= h0.objs.len() {
            assert(from(h1, j2));
        }
        assert(obj(h1, j2) == obj(h0, j2) && !from(h0, j2));
    }
    if old_obj(h1, x1) {
        if x1 >= h0.objs.len() {
            assert(from(h1, x1));
        }
        assert(obj(h1, x1) == obj(h0, x1));
        assert(old_obj(h0, x0));
    }
}

proof fn lemma_mswitch_inv(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                           h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int)
    requires mut_inv(ol, h0, cp0, x0), mswitch(ol, h0, cp0, x0, h1, cp1, x1),
    ensures mut_inv(ol, h1, cp1, x1),
{
    assert forall|j2: int, k: int| old_obj(h1, j2) && j2 != x1 && is_ref(obj(h1, j2), k) && #[trigger] yref(h1, obj(h1, j2).words[k])
        implies rem_bytes(ol, cp1)(j2) by {
        if j2 != x0 {
            lemma_rem_kept(ol, cp0, cp1, j2);
        } else {
            assert(ol.contains_key(x0));
        }
    }
}

/// A MUTATOR STEP KEEPS THE INVARIANT.
pub proof fn lemma_mstep_inv(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                             h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int)
    requires mut_inv(ol, h0, cp0, x0), mstep(ol, h0, cp0, x0, h1, cp1, x1),
    ensures mut_inv(ol, h1, cp1, x1),
{
    if exists|j: int| #[trigger] mstore(ol, h0, cp0, x0, h1, cp1, x1, j) {
        let j = choose|j: int| #[trigger] mstore(ol, h0, cp0, x0, h1, cp1, x1, j);
        lemma_mstore_inv(ol, h0, cp0, x0, h1, cp1, x1, j);
    } else if malloc(h0, cp0, x0, h1, cp1, x1) {
        lemma_malloc_inv(ol, h0, cp0, x0, h1, cp1, x1);
    } else {
        lemma_mswitch_inv(ol, h0, cp0, x0, h1, cp1, x1);
    }
}

/// A run of the mutator: states `0 .. hs.len()`, each step `mstep`.
pub open spec fn mrun(ol: Map<int, (int, int)>, hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>) -> bool {
    &&& hs.len() >= 1 && cps.len() == hs.len() && xs.len() == hs.len()
    &&& forall|i: int| 0 <= i < hs.len() - 1 ==> #[trigger] mstep(ol, hs[i], cps[i], xs[i], hs[i + 1], cps[i + 1], xs[i + 1])
}

/// The invariant holds after every prefix of a run.
proof fn lemma_mrun_inv(ol: Map<int, (int, int)>, hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>, n: int)
    requires mrun(ol, hs, cps, xs), mut_inv(ol, hs[0], cps[0], xs[0]), 0 <= n < hs.len(),
    ensures mut_inv(ol, hs[n], cps[n], xs[n]),
    decreases n,
{
    if n > 0 {
        lemma_mrun_inv(ol, hs, cps, xs, n - 1);
        let i = n - 1;
        assert(mstep(ol, hs[i], cps[i], xs[i], hs[i + 1], cps[i + 1], xs[i + 1]));
        lemma_mstep_inv(ol, hs[i], cps[i], xs[i], hs[i + 1], cps[i + 1], xs[i + 1]);
    }
}

/// The layout of every object of the collection's heap stays as it was
/// along a run (mutations keep the layout, allocation appends).
proof fn lemma_mrun_lay(ol: Map<int, (int, int)>, hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>, n: int)
    requires mrun(ol, hs, cps, xs), 0 <= n < hs.len(),
    ensures
        hs[0].objs.len() <= hs[n].objs.len(),
        forall|j: int| 0 <= j < hs[0].objs.len() ==> #[trigger] lay(obj(hs[n], j)) == lay(obj(hs[0], j)),
    decreases n,
{
    if n > 0 {
        lemma_mrun_lay(ol, hs, cps, xs, n - 1);
        let i = n - 1;
        let (h0, h1) = (hs[i], hs[i + 1]);
        assert(mstep(ol, hs[i], cps[i], xs[i], hs[i + 1], cps[i + 1], xs[i + 1]));
        assert(h1 == hs[n]);
        assert forall|j: int| 0 <= j < hs[0].objs.len() implies #[trigger] lay(obj(hs[n], j)) == lay(obj(hs[0], j)) by {
            assert(lay(obj(h0, j)) == lay(obj(hs[0], j)));
            if exists|j1: int| #[trigger] mstore(ol, h0, cps[n - 1], xs[n - 1], h1, cps[n], xs[n], j1) {
                let j1 = choose|j1: int| #[trigger] mstore(ol, h0, cps[n - 1], xs[n - 1], h1, cps[n], xs[n], j1);
                if j != j1 {
                    assert(obj(h1, j) == obj(h0, j));
                }
            } else if malloc(h0, cps[n - 1], xs[n - 1], h1, cps[n], xs[n]) {
                assert(obj(h1, j) == obj(h0, j));
            }
        }
        if exists|j1: int| #[trigger] mstore(ol, h0, cps[n - 1], xs[n - 1], h1, cps[n], xs[n], j1) {
        } else if malloc(h0, cps[n - 1], xs[n - 1], h1, cps[n], xs[n]) {
        }
    }
}

/// The state right after the collection is one where the invariant holds:
/// the old objects as in `h` (their words after the write-back are their
/// words under the new address map), the young objects (survivors) as in
/// `h`'s index space, the card bytes after the glue, any running stack that
/// is young or on an old page.
proof fn lemma_age_start(c: Ctx, h: H, ol: Map<int, (int, int)>, cp1: Map<(int, int), PointsTo<u8>>, h0: H, x0: int)
    requires
        mheap_ok(c, h), rs_ok(h, rem_bytes(ol, cp1)),
        h0.objs.len() == h.objs.len(), h0.loc == h.loc,
        forall|j: int| 0 <= j < h.objs.len() && !from(h, j) ==> #[trigger] obj(h0, j) == obj(h, j),
        old_obj(h, x0) ==> ol.contains_key(x0),
    ensures mut_inv(ol, h0, cp1, x0),
{
    assert forall|j: int, k: int| old_obj(h0, j) && j != x0 && is_ref(obj(h0, j), k) && #[trigger] yref(h0, obj(h0, j).words[k])
        implies rem_bytes(ol, cp1)(j) by {
        assert(obj(h0, j) == obj(h, j));
        assert(yref(h, obj(h, j).words[k]));
    }
    assert forall|j: int, k: int| old_obj(h0, j) && is_ref(obj(h0, j), k) implies
        (#[trigger] obj(h0, j).words[k] matches AVal::Ref(i) ==> 0 <= i < h0.objs.len()) by {
        assert(obj(h0, j) == obj(h, j));
        assert(slots_ok(c, h, j));
        assert(slot_ok(c, h.objs.len() as int, obj(h, j).words[k]));
    }
}

/// THE CHAIN WITH AGING: minor collection (its kept pages stay young) ->
/// mutator steps obeying the write barrier -> the next minor collection.
/// From `gmin::minor_collect`'s precondition and its postcondition on
/// `MINOR_DONE` (`minor_done` and the write-back's frame) for the card bytes
/// `cp0` (after `grun::mark_running`), the glue's card clause
/// (`age_cards_ok`, giving `cp1`), and a run of the mutator (`mrun`) that
/// starts from the heap after the collection (the old objects as in `h`,
/// the card bytes `cp1`), the last state satisfies:
/// - E7 of the next minor collection: `rs_ok_but` for its running stack
///   (`entry::entry_minor_ok`'s clause), and, for the card bytes `cp3`
///   after `grun::mark_running` (its ensures: marks kept, the running
///   stack's header card dirty when it is on an old page),
///   `minor_collect`'s `rs_ok`;
/// - E6's tiling: the old pages alone (`oc2` with the same used words), the
///   objects at the same places with their sizes, are `otiled`, `obounds`,
///   `oapart` for old-page words `op2` that hold the same filler words as
///   after the write-back (E6 (i): the mutator writes no filler word).
pub proof fn theorem_aging_chain(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St,
                                 rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                 nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                 op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>,
                                 cp0: Map<(int, int), PointsTo<u8>>, cp1: Map<(int, int), PointsTo<u8>>,
                                 hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                 cp3: Map<(int, int), PointsTo<u8>>,
                                 oc2: OCtx, op2: Map<(int, int), PointsTo<usize>>)
    requires
        // The minor collection: minor_collect's precondition (old space,
        // invariant) and its postcondition on MINOR_DONE.
        mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        rs_ok(h, rem_bytes(ol, cp0)),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
        // Aging: the glue's card clause.
        age_cards_ok(c, st, tn, ol, gk, op, cp0, cp1),
        // The mutator: a run from the heap after the collection.
        mrun(ol, hs, cps, xs),
        hs[0].objs.len() == h.objs.len(), hs[0].loc == h.loc,
        forall|j: int| 0 <= j < h.objs.len() && !from(h, j) ==> #[trigger] obj(hs[0], j) == obj(h, j),
        cps[0] == cp1, old_obj(h, xs[0]) ==> ol.contains_key(xs[0]),
        // The next minor collection: mark_running's ensures for cp3.
        marks_kept(cps.last(), cp3), ol.contains_key(xs.last()) ==> rem_bytes(ol, cp3)(xs.last()),
        // Its old pages: the same, with the same used words and filler words.
        oc2.no == oc.no, forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc2, p) == oend(oc, p),
        forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && !oobj_at(ol, p, o) && !oinside(h, ol, p, o)
            ==> #[trigger] op2[(p, o)] == op[(p, o)],
    ensures
        rs_ok_but(hs.last(), rem_bytes(ol, cps.last()), xs.last()),
        rs_ok(hs.last(), rem_bytes(ol, cp3)),
        otiled(c, oc2, hs.last(), ol, op2), obounds(oc2, hs.last(), ol), oapart(hs.last(), ol),
{
    let rem = rem_bytes(ol, cp0);
    lemma_age_facts(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op);
    lemma_age_cards(c, oc, h, ol, st, tn, g, gk, op, cp0, cp1);
    lemma_age_start(c, h, ol, cp1, hs[0], xs[0]);
    let last = hs.len() - 1;
    lemma_mrun_inv(ol, hs, cps, xs, last);
    let hl = hs.last();
    let xl = xs.last();
    assert(hl == hs[last] && xl == xs[last] && cps.last() == cps[last]);
    // mark_running, then grun::lemma_rs_running.
    assert forall|j: int| #[trigger] rem_bytes(ol, cps.last())(j) implies rem_bytes(ol, cp3)(j) by {
        lemma_rem_kept(ol, cps.last(), cp3, j);
    }
    lemma_rs_running(hl, rem_bytes(ol, cps.last()), rem_bytes(ol, cp3), xl);
    // The tiling: the old pages alone.
    lemma_mrun_lay(ol, hs, cps, xs, last);
    assert forall|j: int| #[trigger] ol.contains_key(j) implies ol[j] == ol[j] && size(hl, j) == size(h, j) by {
        assert(old_obj(h, j));
        assert(lay(obj(hl, j)) == lay(obj(hs[0], j)));
        assert(obj(hs[0], j) == obj(h, j));
    }
    assert(age_old(oc, h, ol, op, oc2, hl, ol, op2));
    lemma_age_tiled(c, oc, h, ol, rem, g, gk, op0, op);
    assert(age_old_tiled(c, oc, h, ol, op));
}

} // verus!
