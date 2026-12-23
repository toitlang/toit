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

//! The two ends of `gmut`'s chains (SMALLHEAPS.md section 5.11; the
//! independent review of the mutator model, findings R4 and R6). Proof
//! only; nothing here changes a proved statement or a trusted text.
//!
//! 1. THE NEXT DERIVATION (R4, the review's gap G2). The chain theorems
//!    conclude in their own index space: the objects of the collection's
//!    heap (dead ones included, a shrunk stack's image with its old length
//!    of words) and the objects allocated since, the collection's located
//!    objects, the run's last card bytes. The next minor collection's
//!    derivation (`entry::entry_minor_ok`) has its own heap `h2`, located
//!    objects `ol2`, card bytes `cp2`, running stack `x2`, old space `oc2`
//!    and old words `op2`. `embeds` states how the two are related: a
//!    renaming `r` of `h2`'s objects into the chain's last heap that keeps
//!    layouts, reference slots, generations, places, the old pages' used
//!    words and words, and each located object's card byte (dead objects of
//!    the chain's heap are no image; a shrunk stack's extra words are past
//!    its layout). `theorem_next_derivation` proves that the chain's
//!    conclusions then ARE the next derivation's E7 (`rs_ok_but` for `h2`,
//!    `rem_bytes(ol2, cp2)`, `x2`), its E6 tiling (`otiled`, with `obounds`
//!    and `oapart`) and, after `grun::mark_running`, `minor_collect`'s
//!    `rs_ok` in the next index space. `lemma_embeds_id`: the identity is an
//!    embedding (the hypothesis is satisfiable).
//!
//!    What it takes from T1's clauses at the next call: E1 (`mheap_ok(c2,
//!    h2)`: references and young objects are objects of `h2`), E6
//!    (`old_ok(c2, oc2, h2, ol2)`: located objects are old objects of `h2`)
//!    and E7's placement of the running stack (`old_obj(h2, x2) ==>
//!    ol2.contains_key(x2)`, `gen-glue-running`). `embeds` itself is NOT
//!    proved here: it is the statement that both views describe the same
//!    memory (the chain's last state is the memory at the next call: the
//!    review's G1, the mapping; `h2` is that memory by E1's word link, E6's
//!    tables (`otabs_ok`, `owords_ok`, `cshape`) and E8's young pages).
//!
//! 2. THE CHAIN AFTER A FULL COLLECTION (R6). `gmut::
//!    theorem_chain_nothing_young` starts from any heap in which nothing is
//!    young. Here one theorem per full collection kind starts it from that
//!    collection's proved result and the old space the glue hands over:
//!    `theorem_chain_after_compaction` (`icollect::ip_done`; the kept pages
//!    tiled by `tiling::lemma_kept_otiled`; the memory link of the start
//!    heap proved as for `gmut::promoted_heap`),
//!    `theorem_chain_after_sweep` (`sweepst::sw_done`, through
//!    `gsweep::theorem_sw_next_minor`) and
//!    `theorem_chain_after_evacuation` (`evst::ev_done`, through
//!    `gsweep::theorem_ev_next_minor`). The start heap: every object of the
//!    heap after the collection's weak and finalizer passes (the survivors
//!    as the collection left them, shrunk stacks as `shrink::cimg` for the
//!    compaction), the collection's address map, nothing young.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::cheney::*;
use crate::statement::*;
use crate::shrink::*;
use crate::fin::*;
use crate::weak::*;
use crate::mark::*;
use crate::inplace::*;
use crate::icollect::*;
use crate::sweep::*;
use crate::swlive::*;
use crate::sweepst::*;
use crate::evst::*;
use crate::gen::*;
use crate::gscan::*;
use crate::gmin::*;
use crate::grun::*;
use crate::tiling::*;
use crate::gage::*;
use crate::gsweep::*;
use crate::gmut::*;

verus! {

// ---------------------------------------------------------------------------
// 1. The next derivation.

/// Value `v2` of the next derivation, renamed by `r`, is the chain's `v`.
pub open spec fn rn(r: spec_fn(int) -> int, v2: AVal, v: AVal) -> bool {
    match v2 {
        AVal::Ref(i) => v == AVal::Ref(r(i)),
        AVal::Raw(w) => v == AVal::Raw(w),
    }
}

/// The card key of located object `j` (its header's card).
pub open spec fn ckey(ol: Map<int, (int, int)>, j: int) -> (int, int) {
    (opg(ol, j), ooff(ol, j) / (CARD_WORDS as int))
}

/// THE EMBEDDING of the next derivation's view (`h2`, `ol2`, `cp2`, `x2`,
/// `oc2`, `op2`: `entry::entry_minor_ok`'s `d.h`, `dm.ol`, `dm.cp`, `dm.x`,
/// `dm.oc`, `dm.op`) into the chain's last state (`h`, `ol`, `cp`, `x`,
/// `oc`, `op`: `hs.last()`, the chain's located objects, `cps.last()`,
/// `xs.last()`, the chain's old space, `oms.last()`), by `r`.
pub open spec fn embeds(r: spec_fn(int) -> int,
                        h2: H, ol2: Map<int, (int, int)>, cp2: Map<(int, int), PointsTo<u8>>, x2: int, oc2: OCtx,
                        op2: Map<(int, int), PointsTo<usize>>,
                        h: H, ol: Map<int, (int, int)>, cp: Map<(int, int), PointsTo<u8>>, x: int, oc: OCtx,
                        op: Map<(int, int), PointsTo<usize>>) -> bool {
    let n2 = h2.objs.len() as int;
    // (m1) Every object of the next derivation is a distinct object of the
    // chain's state (the chain's dead objects are no image).
    &&& forall|j2: int| 0 <= j2 < n2 ==> 0 <= #[trigger] r(j2) < h.objs.len()
    &&& forall|j2a: int, j2b: int| 0 <= j2a < n2 && 0 <= j2b < n2 && #[trigger] r(j2a) == #[trigger] r(j2b) ==> j2a == j2b
    // (m2) The same layout and, renamed, the same reference slots (a shrunk
    // stack's image keeps extra words past its layout).
    &&& forall|j2: int| 0 <= j2 < n2 ==> #[trigger] lay(obj(h2, j2)) == lay(obj(h, r(j2)))
    &&& forall|j2: int, k: int| 0 <= j2 < n2 && is_ref(obj(h2, j2), k) ==>
            #[trigger] rn(r, obj(h2, j2).words[k], obj(h, r(j2)).words[k])
    // (m3) The same generation.
    &&& forall|j2: int| 0 <= j2 < n2 ==> (#[trigger] from(h2, j2) <==> from(h, r(j2)))
    // (m4) The same running stack (or the chain's is no old object).
    &&& (0 <= x2 < n2 && x == r(x2)) || !old_obj(h, x)
    // (m5) The same located objects at the same places.
    &&& forall|j2: int| 0 <= j2 < n2 ==> (#[trigger] ol2.contains_key(j2) <==> ol.contains_key(r(j2)))
    &&& forall|j2: int| 0 <= j2 < n2 && #[trigger] ol2.contains_key(j2) ==> ol2[j2] == ol[r(j2)]
    &&& forall|j: int| #[trigger] ol.contains_key(j) ==> exists|j2: int| 0 <= j2 < n2 && #[trigger] r(j2) == j
    // (m6) The same old pages, used words and words below them.
    &&& oc2.no == oc.no
    &&& forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc2, p) == oend(oc, p)
    &&& forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) ==> #[trigger] op2[(p, o)] == op[(p, o)]
    // (m7) The same byte at each located object's header card.
    &&& forall|j2: int| 0 <= j2 < n2 && #[trigger] ol2.contains_key(j2) ==>
            cp2[ckey(ol2, j2)].value() == cp[ckey(ol, r(j2))].value()
}

/// Located objects of the next derivation are its objects (E6).
proof fn lemma_ol2_range(c2: Ctx, oc2: OCtx, h2: H, ol2: Map<int, (int, int)>)
    requires old_ok(c2, oc2, h2, ol2),
    ensures forall|j2: int| #[trigger] ol2.contains_key(j2) ==> 0 <= j2 < h2.objs.len() && !from(h2, j2),
{
    assert forall|j2: int| #[trigger] ol2.contains_key(j2) implies 0 <= j2 < h2.objs.len() && !from(h2, j2) by {
        assert(old_obj(h2, j2));
    }
}

/// E7 TRANSFERS: the chain's remembered-set invariant but for its running
/// stack is the next derivation's.
proof fn lemma_embed_rs(c2: Ctx, oc2: OCtx, r: spec_fn(int) -> int,
                        h2: H, ol2: Map<int, (int, int)>, cp2: Map<(int, int), PointsTo<u8>>, x2: int,
                        op2: Map<(int, int), PointsTo<usize>>,
                        h: H, ol: Map<int, (int, int)>, cp: Map<(int, int), PointsTo<u8>>, x: int, oc: OCtx,
                        op: Map<(int, int), PointsTo<usize>>)
    requires
        mheap_ok(c2, h2), old_ok(c2, oc2, h2, ol2),
        embeds(r, h2, ol2, cp2, x2, oc2, op2, h, ol, cp, x, oc, op),
        rs_ok_but(h, rem_bytes(ol, cp), x),
    ensures rs_ok_but(h2, rem_bytes(ol2, cp2), x2),
{
    let n2 = h2.objs.len() as int;
    assert forall|j2: int, k: int| old_obj(h2, j2) && j2 != x2 && is_ref(obj(h2, j2), k) && #[trigger] yref(h2, obj(h2, j2).words[k])
        implies rem_bytes(ol2, cp2)(j2) by {
        let j = r(j2);
        assert(0 <= j < h.objs.len());
        assert(from(h2, j2) == from(h, j));
        assert(old_obj(h, j));
        assert(lay(obj(h2, j2)) == lay(obj(h, j)));
        assert(is_ref(obj(h, j), k));
        let i2 = obj(h2, j2).words[k]->Ref_0;
        assert(from(h2, i2));
        assert(0 <= i2 < n2);
        assert(rn(r, obj(h2, j2).words[k], obj(h, j).words[k]));
        assert(obj(h, j).words[k] == AVal::Ref(r(i2)));
        assert(from(h2, i2) == from(h, r(i2)));
        assert(yref(h, obj(h, j).words[k]));
        if 0 <= x2 < n2 && x == r(x2) {
            assert(j != x);
        } else {
            assert(j != x);
        }
        assert(rem_bytes(ol, cp)(j));
        assert(ol2.contains_key(j2));
        assert(ol2[j2] == ol[j]);
        assert(cp2[ckey(ol2, j2)].value() == cp[ckey(ol, j)].value());
    }
}

/// Starts and insides of located objects are the same in both views.
proof fn lemma_embed_places(c2: Ctx, oc2: OCtx, r: spec_fn(int) -> int,
                            h2: H, ol2: Map<int, (int, int)>, cp2: Map<(int, int), PointsTo<u8>>, x2: int,
                            op2: Map<(int, int), PointsTo<usize>>,
                            h: H, ol: Map<int, (int, int)>, cp: Map<(int, int), PointsTo<u8>>, x: int, oc: OCtx,
                            op: Map<(int, int), PointsTo<usize>>)
    requires
        old_ok(c2, oc2, h2, ol2),
        embeds(r, h2, ol2, cp2, x2, oc2, op2, h, ol, cp, x, oc, op),
    ensures
        forall|p: int, o: int| #[trigger] oobj_at(ol2, p, o) <==> oobj_at(ol, p, o),
        forall|p: int, o: int| #[trigger] oinside(h2, ol2, p, o) <==> oinside(h, ol, p, o),
        forall|j2: int| #[trigger] ol2.contains_key(j2) ==> ol.contains_key(r(j2)) && ol2[j2] == ol[r(j2)]
            && size(h2, j2) == size(h, r(j2)),
        forall|j: int| #[trigger] ol.contains_key(j) ==> exists|j2: int| #[trigger] ol2.contains_key(j2) && r(j2) == j,
{
    let n2 = h2.objs.len() as int;
    lemma_ol2_range(c2, oc2, h2, ol2);
    assert forall|j2: int| #[trigger] ol2.contains_key(j2) implies ol.contains_key(r(j2)) && ol2[j2] == ol[r(j2)]
        && size(h2, j2) == size(h, r(j2)) by {
        assert(lay(obj(h2, j2)) == lay(obj(h, r(j2))));
    }
    assert forall|j: int| #[trigger] ol.contains_key(j) implies exists|j2: int| #[trigger] ol2.contains_key(j2) && r(j2) == j by {
        let j2 = choose|j2: int| 0 <= j2 < n2 && #[trigger] r(j2) == j;
        assert(ol2.contains_key(j2));
    }
    assert forall|p: int, o: int| #[trigger] oobj_at(ol2, p, o) <==> oobj_at(ol, p, o) by {
        if oobj_at(ol2, p, o) {
            let j2 = choose|j2: int| #[trigger] ol2.contains_key(j2) && opg(ol2, j2) == p && ooff(ol2, j2) == o;
            assert(ol.contains_key(r(j2)) && opg(ol, r(j2)) == p && ooff(ol, r(j2)) == o);
        }
        if oobj_at(ol, p, o) {
            let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o;
            let j2 = choose|j2: int| #[trigger] ol2.contains_key(j2) && r(j2) == j;
            assert(ol2.contains_key(j2) && opg(ol2, j2) == p && ooff(ol2, j2) == o);
        }
    }
    assert forall|p: int, o: int| #[trigger] oinside(h2, ol2, p, o) <==> oinside(h, ol, p, o) by {
        if oinside(h2, ol2, p, o) {
            let j2 = choose|j2: int| #[trigger] ol2.contains_key(j2) && opg(ol2, j2) == p && ooff(ol2, j2) < o < ooff(ol2, j2) + size(h2, j2);
            assert(ol.contains_key(r(j2)) && opg(ol, r(j2)) == p && ooff(ol, r(j2)) < o < ooff(ol, r(j2)) + size(h, r(j2)));
        }
        if oinside(h, ol, p, o) {
            let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o < ooff(ol, j) + size(h, j);
            let j2 = choose|j2: int| #[trigger] ol2.contains_key(j2) && r(j2) == j;
            assert(ol2.contains_key(j2) && opg(ol2, j2) == p && ooff(ol2, j2) < o < ooff(ol2, j2) + size(h2, j2));
        }
    }
}

/// E6'S TILING TRANSFERS: the chain's tiled, bounded, apart old space is
/// the next derivation's.
proof fn lemma_embed_tiled(c: Ctx, c2: Ctx, oc2: OCtx, r: spec_fn(int) -> int,
                           h2: H, ol2: Map<int, (int, int)>, cp2: Map<(int, int), PointsTo<u8>>, x2: int,
                           op2: Map<(int, int), PointsTo<usize>>,
                           h: H, ol: Map<int, (int, int)>, cp: Map<(int, int), PointsTo<u8>>, x: int, oc: OCtx,
                           op: Map<(int, int), PointsTo<usize>>)
    requires
        old_ok(c2, oc2, h2, ol2),
        embeds(r, h2, ol2, cp2, x2, oc2, op2, h, ol, cp, x, oc, op),
        otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol),
    ensures otiled(c2, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
{
    lemma_embed_places(c2, oc2, r, h2, ol2, cp2, x2, op2, h, ol, cp, x, oc, op);
    // Offset 0 of a non-empty page.
    assert forall|p: int| 0 <= p < oc2.no && oend(oc2, p) > 0 implies #[trigger] ostart_ok(ol2, op2, p, 0) by {
        assert(ostart_ok(ol, op, p, 0));
        assert(op2[(p, 0int)] == op[(p, 0int)]);
        assert(oobj_at(ol2, p, 0) == oobj_at(ol, p, 0));
    }
    // An object's end, below the used words.
    assert forall|j2: int| #[trigger] ol2.contains_key(j2) implies
        ooff(ol2, j2) + size(h2, j2) == oend(oc2, opg(ol2, j2)) || ostart_ok(ol2, op2, opg(ol2, j2), ooff(ol2, j2) + size(h2, j2)) by {
        let j = r(j2);
        assert(ol.contains_key(j) && ol2[j2] == ol[j] && size(h2, j2) == size(h, j));
        let p = opg(ol, j);
        let e = ooff(ol, j) + size(h, j);
        assert(0 <= p < oc.no && e <= oend(oc, p));
        if e != oend(oc, p) {
            assert(ostart_ok(ol, op, p, e));
            assert(oobj_at(ol2, p, e) == oobj_at(ol, p, e));
            assert(op2[(p, e)] == op[(p, e)]);
        }
    }
    // A filler is followed by the used words' end or a start.
    assert forall|p: int, o: int| 0 <= p < oc2.no && 0 <= o < oend(oc2, p) && #[trigger] ofiller(op2, p, o)
        && !oobj_at(ol2, p, o) && !oinside(h2, ol2, p, o) implies o + 1 == oend(oc2, p) || ostart_ok(ol2, op2, p, o + 1) by {
        assert(op2[(p, o)] == op[(p, o)]);
        assert(ofiller(op, p, o));
        assert(!oobj_at(ol, p, o) && !oinside(h, ol, p, o));
        if o + 1 != oend(oc, p) {
            assert(ostart_ok(ol, op, p, o + 1));
            assert(oobj_at(ol2, p, o + 1) == oobj_at(ol, p, o + 1));
            assert(op2[(p, o + 1)] == op[(p, o + 1)]);
        }
    }
    assert forall|j2: int| #[trigger] ol2.contains_key(j2) implies 0 <= opg(ol2, j2) < oc2.no && 0 <= ooff(ol2, j2)
        && 1 <= size(h2, j2) && ooff(ol2, j2) + size(h2, j2) <= oend(oc2, opg(ol2, j2)) by {
        assert(ol.contains_key(r(j2)));
    }
    assert forall|j1: int, j2: int| ol2.contains_key(j1) && ol2.contains_key(j2) && j1 != j2 implies #[trigger] odisjoint(h2, ol2, j1, j2) by {
        lemma_ol2_range(c2, oc2, h2, ol2);
        assert(r(j1) != r(j2));
        assert(ol.contains_key(r(j1)) && ol.contains_key(r(j2)));
        assert(odisjoint(h, ol, r(j1), r(j2)));
    }
}

/// THE NEXT DERIVATION: if the chain's last state embeds the next minor
/// collection's derivation (`embeds`), the chain's conclusions are, in the
/// next index space, that derivation's E7 (`entry::entry_minor_ok`'s
/// `rs_ok_but(h, rem_bytes(ol, dm.cp@), x)`), its E6 tiling (`otiled`, and
/// `obounds`, `oapart`), and, for the card bytes `cp3` after
/// `grun::mark_running` (its ensures), `gmin::minor_collect`'s
/// `rs_ok(h, rem_bytes(ol, *cp))`. Taken from T1 at the next call: E1
/// (`mheap_ok`), E6 (`old_ok`), E7's placement of the running stack.
pub proof fn theorem_next_derivation(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, cp: Map<(int, int), PointsTo<u8>>, x: int,
                                     op: Map<(int, int), PointsTo<usize>>, r: spec_fn(int) -> int,
                                     c2: Ctx, oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, cp2: Map<(int, int), PointsTo<u8>>, x2: int,
                                     op2: Map<(int, int), PointsTo<usize>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        // The chain's conclusions (gmut::theorem_minor_chain,
        // theorem_minor_chain_aging, theorem_chain_nothing_young and the
        // theorems of section 2 below).
        rs_ok_but(h, rem_bytes(ol, cp), x),
        otiled(c, oc, h, ol, op), obounds(oc, h, ol), oapart(h, ol),
        // The next derivation: T1's E1, E6, E7's placement of the running
        // stack.
        mheap_ok(c2, h2), old_ok(c2, oc2, h2, ol2),
        old_obj(h2, x2) ==> ol2.contains_key(x2),
        // Both describe the same memory.
        embeds(r, h2, ol2, cp2, x2, oc2, op2, h, ol, cp, x, oc, op),
        // grun::mark_running's ensures at the next call.
        marks_kept(cp2, cp3), ol2.contains_key(x2) ==> rem_bytes(ol2, cp3)(x2),
    ensures
        rs_ok_but(h2, rem_bytes(ol2, cp2), x2),
        otiled(c2, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
        rs_ok(h2, rem_bytes(ol2, cp3)),
{
    lemma_embed_rs(c2, oc2, r, h2, ol2, cp2, x2, op2, h, ol, cp, x, oc, op);
    lemma_embed_tiled(c, c2, oc2, r, h2, ol2, cp2, x2, op2, h, ol, cp, x, oc, op);
    assert forall|j: int| #[trigger] rem_bytes(ol2, cp2)(j) implies rem_bytes(ol2, cp3)(j) by {
        assert(cp2[ckey(ol2, j)].value() != 0u8);
    }
    lemma_rs_running(h2, rem_bytes(ol2, cp2), rem_bytes(ol2, cp3), x2);
}

/// The embedding hypothesis is satisfiable: every state embeds itself.
pub proof fn lemma_embeds_id(h: H, ol: Map<int, (int, int)>, cp: Map<(int, int), PointsTo<u8>>, x: int, oc: OCtx,
                             op: Map<(int, int), PointsTo<usize>>)
    requires forall|j: int| #[trigger] ol.contains_key(j) ==> 0 <= j < h.objs.len(),
    ensures embeds(|j: int| j, h, ol, cp, x, oc, op, h, ol, cp, x, oc, op),
{
    let r = |j: int| j;
    let n = h.objs.len() as int;
    assert forall|j2: int, k: int| 0 <= j2 < n && is_ref(obj(h, j2), k) implies
        #[trigger] rn(r, obj(h, j2).words[k], obj(h, r(j2)).words[k]) by {
        match obj(h, j2).words[k] {
            AVal::Ref(i) => {}
            AVal::Raw(w) => {}
        }
    }
    assert forall|j: int| #[trigger] ol.contains_key(j) implies exists|j2: int| 0 <= j2 < n && #[trigger] r(j2) == j by {
        assert(r(j) == j);
    }
}

/// THE CHAIN WITHOUT AGING, TO THE NEXT DERIVATION: `gmut::
/// theorem_minor_chain`'s conclusions, carried by an embedding into the
/// next derivation's index space (`theorem_next_derivation`).
pub proof fn theorem_minor_chain_next(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                                      rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                      nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                      op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>, hf: H,
                                      oc1: OCtx, ol1: Map<int, (int, int)>,
                                      hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                      oms: Seq<Map<(int, int), PointsTo<usize>>>, cp3c: Map<(int, int), PointsTo<u8>>,
                                      r: spec_fn(int) -> int,
                                      c2: Ctx, oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, cp2: Map<(int, int), PointsTo<u8>>, x2: int,
                                      op2: Map<(int, int), PointsTo<usize>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        // gmut::theorem_minor_chain's requires (`oc1`, `ol1` the relinked
        // old space; `cp3c` its `cp3`: grun::mark_running's card bytes at
        // the next call, in the chain's index space).
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        forall|j: int| rem(j) ==> #[trigger] ol.contains_key(j),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
        minor_after(c, oc, h, ol, st, tn, op, hf),
        relinked(oc, h, ol, st, tn, op, oc1, ol1, oms[0]),
        vrun(ol1, hs, cps, xs), vframe(oc1, ol1, hs, oms),
        hs[0] == promoted_heap(c, h, hf, st),
        old_obj(hs[0], xs[0]) ==> ol1.contains_key(xs[0]),
        marks_kept(cps.last(), cp3c), ol1.contains_key(xs.last()) ==> rem_bytes(ol1, cp3c)(xs.last()),
        // The next derivation and the embedding.
        mheap_ok(c2, h2), old_ok(c2, oc2, h2, ol2),
        old_obj(h2, x2) ==> ol2.contains_key(x2),
        embeds(r, h2, ol2, cp2, x2, oc2, op2, hs.last(), ol1, cps.last(), xs.last(), oc1, oms.last()),
        marks_kept(cp2, cp3), ol2.contains_key(x2) ==> rem_bytes(ol2, cp3)(x2),
    ensures
        rs_ok_but(h2, rem_bytes(ol2, cp2), x2),
        otiled(c2, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
        rs_ok(h2, rem_bytes(ol2, cp3)),
{
    let cpl = cps.last();
    theorem_minor_chain(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op0, op, hf,
        oc1, ol1, hs, cps, xs, oms, cp3c);
    theorem_next_derivation(c, oc1, hs.last(), ol1, cpl, xs.last(), oms.last(), r, c2, oc2, h2, ol2, cp2, x2, op2, cp3);
}

/// THE CHAIN WITH AGING, TO THE NEXT DERIVATION: `gmut::
/// theorem_minor_chain_aging`'s conclusions, carried by an embedding into
/// the next derivation's index space.
pub proof fn theorem_minor_chain_aging_next(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St,
                                            rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                            nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                            op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>,
                                            cp0: Map<(int, int), PointsTo<u8>>, hf: H, oc1: OCtx,
                                            hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                            oms: Seq<Map<(int, int), PointsTo<usize>>>, cp3c: Map<(int, int), PointsTo<u8>>,
                                            r: spec_fn(int) -> int,
                                            c2: Ctx, oc2: OCtx, h2: H, ol2: Map<int, (int, int)>, cp2: Map<(int, int), PointsTo<u8>>,
                                            x2: int, op2: Map<(int, int), PointsTo<usize>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        // gmut::theorem_minor_chain_aging's requires (`oc1` the old space,
        // unchanged; `cp3c` as in theorem_minor_chain_next).
        mheap_ok(c, h), old_ok(c, oc, h, ol), otiled(c, oc, h, ol, op0),
        rs_ok(h, rem_bytes(ol, cp0)),
        0 <= ncb <= nn, nodes.len() == nn,
        minor_done(c, oc, h, ol, rem_bytes(ol, cp0), st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op[key] == op0[key],
        minor_after(c, oc, h, ol, st, tn, op, hf),
        marks_kept(cp0, cps[0]),
        oc1.no == oc.no, forall|p: int| 0 <= p < oc.no ==> #[trigger] oend(oc1, p) == oend(oc, p),
        vrun(ol, hs, cps, xs), vframe(oc1, ol, hs, oms),
        hs[0] == aged_heap(c, h, hf, st), oms[0] == op,
        old_obj(h, xs[0]) ==> ol.contains_key(xs[0]),
        marks_kept(cps.last(), cp3c), ol.contains_key(xs.last()) ==> rem_bytes(ol, cp3c)(xs.last()),
        // The next derivation and the embedding.
        mheap_ok(c2, h2), old_ok(c2, oc2, h2, ol2),
        old_obj(h2, x2) ==> ol2.contains_key(x2),
        embeds(r, h2, ol2, cp2, x2, oc2, op2, hs.last(), ol, cps.last(), xs.last(), oc1, oms.last()),
        marks_kept(cp2, cp3), ol2.contains_key(x2) ==> rem_bytes(ol2, cp3)(x2),
    ensures
        rs_ok_but(h2, rem_bytes(ol2, cp2), x2),
        otiled(c2, oc2, h2, ol2, op2), obounds(oc2, h2, ol2), oapart(h2, ol2),
        rs_ok(h2, rem_bytes(ol2, cp3)),
{
    let cpl = cps.last();
    theorem_minor_chain_aging(c, oc, h, ol, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op0, op, cp0, hf, oc1,
        hs, cps, xs, oms, cp3c);
    theorem_next_derivation(c, oc1, hs.last(), ol, cpl, xs.last(), oms.last(), r, c2, oc2, h2, ol2, cp2, x2, op2, cp3);
}

// ---------------------------------------------------------------------------
// 2. The chain after a full collection.

/// The heap after a full collection that moved its survivors (a
/// compaction): the survivors as copied (shrunk stacks: `shrink::cimg`),
/// the dead objects as they were, the collection's address map, nothing
/// young (`gmut::promoted_heap` of the heap after the weak passes).
pub open spec fn compacted_heap(c: Ctx, hf: H, st: St) -> H {
    promoted_heap(c, hf, hf, st)
}

/// The heap after a sweep or an evacuation: every object as after the
/// weak and finalizer passes (no object changes its size), the
/// collection's address map, nothing young.
pub open spec fn swept_heap(hf: H, st: St) -> H {
    H { objs: hf.objs, addr: st.addr2, loc: Map::empty() }
}

/// What a full compaction leaves (`icollect::ip_done`), with `hf` the heap
/// after its weak and finalizer passes and `rvp` the roots with the
/// finalizer nodes'.
pub open spec fn ip_after(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>, tused: *mut usize,
                          tn: int, hf: H) -> bool {
    &&& heap_ok(c, hf) && hf.loc == h.loc && hf.objs.len() == h.objs.len()
    &&& ip_collected(c, hf, st, rptr, rv, rvp, tused, tn) && kept_dense(hf, st, tn)
}

/// The heap after a full compaction's weak passes exists.
pub proof fn lemma_ip_after(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>,
                            nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int)
    requires ip_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, tn),
    ensures exists|rvp: Seq<AVal>, hf: H| #[trigger] ip_after(c, h, st, rptr, rv, rvp, tused, tn, hf),
{
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf) && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, tn)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && kept_dense(hf, st, tn);
    assert(hs.loc == h.loc && hs.objs.len() == h.objs.len());
    assert(hw.loc == h.loc && hw.objs.len() == h.objs.len());
    assert(hf.loc == h.loc && hf.objs.len() == h.objs.len());
    assert(ip_after(c, h, st, rptr, rv, fin_roots(rv, nodesw), tused, tn, hf));
}

/// The old space a full compaction hands over (T2: the kept pages in table
/// order with their new tops as used words; the survivors at their copies'
/// places; the kept pages' words as the collection left them).
pub open spec fn kept_handover(hf: H, st: St, tn: int, oc1: OCtx, ol1: Map<int, (int, int)>,
                               om: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& oc1.no == tn
    &&& forall|p: int| 0 <= p < tn ==> #[trigger] oend(oc1, p) == st.tus[p]
    &&& forall|j: int| #[trigger] ol1.contains_key(j) <==> 0 <= j < hf.objs.len() && copied(st, j)
    &&& forall|j: int| #[trigger] ol1.contains_key(j) ==> ol1[j] == (cpg(st, j), coff(st, j))
    &&& forall|p: int, o: int| 0 <= p < tn && 0 <= o < st.tus[p] ==> #[trigger] om[(p, o)] == st.tp[(p, o)]
}

/// Every object of a well-formed heap refers to objects of the heap.
proof fn lemma_heap_refs(c: Ctx, hf: H)
    requires heap_ok(c, hf),
    ensures forall|j: int| 0 <= j < hf.objs.len() ==> refs_below(#[trigger] obj(hf, j), hf.objs.len() as int),
{
    let n = hf.objs.len() as int;
    assert forall|j: int| 0 <= j < n implies refs_below(#[trigger] obj(hf, j), n) by {
        assert(slots_ok(c, hf, j));
        assert forall|k: int| is_ref(obj(hf, j), k) implies (#[trigger] obj(hf, j).words[k] matches AVal::Ref(i) ==> 0 <= i < n) by {
            assert(slot_ok(c, n, obj(hf, j).words[k]));
        }
    }
}

/// THE CHAIN AFTER A FULL COMPACTION: from the collection's result (`hf`,
/// `lemma_ip_after`: one exists) and the old space the glue hands over
/// (`kept_handover`), a run of the VM's mutator from the compacted heap
/// (nothing young; the kept pages hold its survivors under its address
/// map: the ensures' first part) ends in the next minor collection's E7,
/// `minor_collect`'s `rs_ok` after `grun::mark_running` (`cp3`), and E6's
/// tiling.
pub proof fn theorem_chain_after_compaction(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>,
                                            tused: *mut usize, tn: int, hf: H, oc1: OCtx, ol1: Map<int, (int, int)>,
                                            hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                            oms: Seq<Map<(int, int), PointsTo<usize>>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        ip_after(c, h, st, rptr, rv, rvp, tused, tn, hf),
        kept_handover(hf, st, tn, oc1, ol1, oms[0]),
        vrun(ol1, hs, cps, xs), vframe(oc1, ol1, hs, oms),
        hs[0] == compacted_heap(c, hf, st),
        old_obj(hs[0], xs[0]) ==> ol1.contains_key(xs[0]),
        marks_kept(cps.last(), cp3), ol1.contains_key(xs.last()) ==> rem_bytes(ol1, cp3)(xs.last()),
    ensures
        forall|j: int| !(#[trigger] from(hs[0], j)),
        forall|j: int, k: int| 0 <= j < hf.objs.len() && copied(st, j) && 0 <= k < size(hf, j) ==>
            (#[trigger] st.tp[(cpg(st, j), coff(st, j) + k)]).is_init()
            && st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(obj(hs[0], j), hs[0].addr, k),
        rs_ok_but(hs.last(), rem_bytes(ol1, cps.last()), xs.last()),
        rs_ok(hs.last(), rem_bytes(ol1, cp3)),
        otiled(c, oc1, hs.last(), ol1, oms.last()), obounds(oc1, hs.last(), ol1), oapart(hs.last(), ol1),
{
    let n = hf.objs.len() as int;
    let h0 = hs[0];
    assert(collected_objs(c, hf, st, rptr, rv, rvp, tn));
    // The start heap's objects.
    assert forall|j: int| 0 <= j < n && #[trigger] copied(st, j) implies obj(h0, j) == cimg(c, obj(hf, j)) by {}
    assert forall|j: int| 0 <= j < n && !copied(st, j) implies #[trigger] obj(h0, j) == obj(hf, j) by {}
    // The old objects refer to objects of the heap.
    lemma_heap_refs(c, hf);
    assert forall|j: int| #[trigger] old_obj(h0, j) implies refs_below(obj(h0, j), h0.objs.len() as int) by {
        if copied(st, j) {
            assert(obj_ok(obj(hf, j)) && slots_ok(c, hf, j));
            assert forall|k: int| lay(obj(hf, j)).lo <= k < lay(obj(hf, j)).hi implies #[trigger] slot_ok(c, n, obj(hf, j).words[k]) by {}
            lemma_cimg_refs(c, obj(hf, j), n);
        } else {
            assert(obj(h0, j) == obj(hf, j));
        }
    }
    // The located objects: the copies, objects of the heap.
    assert forall|j: int| #[trigger] ol1.contains_key(j) implies 0 <= j < h0.objs.len() by {}
    // The kept pages are tiled at the start (tiling::lemma_kept_otiled).
    assert forall|j: int| #[trigger] ol1.contains_key(j) implies ol1[j] == (cpg(st, j), coff(st, j))
        && size(h0, j) == lay(cimg(c, obj(hf, j))).size by {
        assert(obj(h0, j) == cimg(c, obj(hf, j)));
    }
    lemma_kept_otiled(c, hf, st, rptr, rv, rvp, tn, oc1, h0, ol1, oms[0]);
    theorem_chain_nothing_young(c, oc1, ol1, hs, cps, xs, oms, cp3);
}

/// What a sweep leaves (`sweepst::sw_done`, through `gsweep::
/// theorem_sw_next_minor`), with `hf` the heap after its weak and
/// finalizer passes.
pub open spec fn sw_after(c: Ctx, h: H, mk: Mk, st: St, hf: H) -> bool {
    &&& heap_ok(c, hf) && hf.loc == h.loc && hf.objs.len() == h.objs.len()
    &&& sw_next_tiled(c, hf, mk, st)
}

/// What an evacuation leaves (`evst::ev_done`, through `gsweep::
/// theorem_ev_next_minor`).
pub open spec fn ev_after(c: Ctx, h: H, mk: Mk, st: St, pl: Map<int, (int, int)>, hf: H) -> bool {
    &&& heap_ok(c, hf) && hf.loc == h.loc && hf.objs.len() == h.objs.len()
    &&& ev_next_tiled(c, hf, mk, st, pl)
}

/// The heap after a sweep's weak passes exists.
pub proof fn lemma_sw_after(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>,
                            nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, mk: Mk, lw: int)
    requires sw_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw),
    ensures exists|hf: H| #[trigger] sw_after(c, h, mk, st, hf),
{
    theorem_sw_next_minor(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw);
    let hf = choose|hf: H| hf.loc == h.loc && hf.objs.len() == h.objs.len() && heap_ok(c, hf) && #[trigger] sw_next_tiled(c, hf, mk, st);
    assert(sw_after(c, h, mk, st, hf));
}

/// The heap after an evacuation's weak passes exists.
pub proof fn lemma_ev_after(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>,
                            nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, mk: Mk,
                            ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>, lw: int)
    requires ctx_ok(c), ev_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw),
    ensures exists|hf: H| #[trigger] ev_after(c, h, mk, st, pl, hf),
{
    theorem_ev_next_minor(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw);
    let hf = choose|hf: H| hf.loc == h.loc && hf.objs.len() == h.objs.len() && heap_ok(c, hf) && #[trigger] ev_next_tiled(c, hf, mk, st, pl);
    assert(ev_after(c, h, mk, st, pl, hf));
}

/// THE MEMORY LINK AFTER A SWEEP OR AN EVACUATION (as the compaction's,
/// `theorem_chain_after_compaction`'s first ensures): every copy's words in
/// the pages after the collection (`st.tp`) are the words of its object in
/// the swept heap, encoded under the swept heap's address map.
pub open spec fn swept_linked(hf: H, st: St) -> bool {
    forall|j: int, k: int| 0 <= j < hf.objs.len() && copied(st, j) && 0 <= k < size(hf, j) ==>
        (#[trigger] st.tp[(cpg(st, j), coff(st, j) + k)]).is_init()
        && st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(obj(swept_heap(hf, st), j), swept_heap(hf, st).addr, k)
}

/// The copies are the marked objects of the heap, each at its place under
/// the placement `pl` (after a sweep `sweepst::ploc`, the objects' own
/// places; after an evacuation the evacuation's placement): the
/// coordinates `gsweep::sw_next_old` and `ev_next_old` hand over.
pub open spec fn placed_at(h: H, mk: Mk, st: St, pl: Map<int, (int, int)>) -> bool {
    &&& forall|j: int| 0 <= j < h.objs.len() ==> (#[trigger] copied(st, j) <==> marked(mk, j) && from(h, j))
    &&& forall|j: int| 0 <= j < h.objs.len() && #[trigger] copied(st, j) ==> cpg(st, j) == pl[j].0 && coff(st, j) == pl[j].1
}

/// The memory link after a sweep: the heap after its weak passes of
/// `lemma_sw_after` with its copies' words (no stack is shrunk: `c.smin`
/// the largest word, as `sweepst::collect_sw` requires).
pub proof fn lemma_sw_after_linked(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>,
                                   nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, mk: Mk, lw: int)
    requires c.smin == usize::MAX, sw_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw),
    ensures exists|hf: H| #[trigger] sw_after(c, h, mk, st, hf) && swept_linked(hf, st),
{
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && (forall|p: int| 0 <= p < c.nf ==> #[trigger] swept(c, hf, mk, st.tp, p, st.tus[p]))
        && lw == tlive(hf, mk, c.pw as int, c.nf as int);
    assert(hs.loc == h.loc && hs.objs.len() == h.objs.len());
    assert(hw.loc == h.loc && hw.objs.len() == h.objs.len());
    assert(hf.loc == h.loc && hf.objs.len() == h.objs.len());
    lemma_sw_next_tiled_of(c, hf, mk, st);
    assert(sw_after(c, h, mk, st, hf));
    lemma_swept_linked(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused);
}

/// The memory link after an evacuation: the heap after its weak passes of
/// `lemma_ev_after` with its copies' words, and its marks well formed (for
/// `lemma_placed_at`).
pub proof fn lemma_ev_after_linked(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>,
                                   nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, mk: Mk,
                                   ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>, lw: int)
    requires ctx_ok(c), c.smin == usize::MAX, ev_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw),
    ensures exists|hf: H| #[trigger] ev_after(c, h, mk, st, pl, hf) && swept_linked(hf, st) && mbk_ok(hf, mk),
{
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && ev_pages(c, hf, mk, ev, tg, pl, st.tp, st.tus) && mbk_ok(hf, mk)
        && lw == tlive(hf, mk, c.pw as int, c.nf as int);
    assert(hs.loc == h.loc && hs.objs.len() == h.objs.len());
    assert(hw.loc == h.loc && hw.objs.len() == h.objs.len());
    assert(hf.loc == h.loc && hf.objs.len() == h.objs.len());
    lemma_ev_next_tiled_of(c, hf, mk, ev, tg, pl, st);
    assert(ev_after(c, h, mk, st, pl, hf));
    lemma_swept_linked(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused);
}

/// The copies' words without shrinking are the swept heap's.
proof fn lemma_swept_linked(c: Ctx, hf: H, st: St, rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>, tused: *mut usize)
    requires c.smin == usize::MAX, ip_collected(c, hf, st, rptr, rv, rvp, tused, c.nf as int),
    ensures swept_linked(hf, st),
{
    assert(collected_objs(c, hf, st, rptr, rv, rvp, c.nf as int));
    assert forall|j: int, k: int| 0 <= j < hf.objs.len() && copied(st, j) && 0 <= k < size(hf, j) implies
        (#[trigger] st.tp[(cpg(st, j), coff(st, j) + k)]).is_init()
        && st.tp[(cpg(st, j), coff(st, j) + k)].value() == wval(obj(swept_heap(hf, st), j), swept_heap(hf, st).addr, k) by {
        lemma_no_shrink(c, obj(hf, j));
        assert(obj(swept_heap(hf, st), j) == obj(hf, j));
    }
}

/// THE COPIES' PLACES: the state an in-place collection leaves for the
/// placement `pl` (`inplace::ip_st`: a sweep's `sweepst::sw_st` with
/// `sweepst::ploc`, an evacuation's as `evst::collect_ev` ensures) has the
/// marked objects as its copies, each at its place under `pl`, when the
/// marks are well formed for a heap `hf` with `h`'s places
/// (`lemma_ev_after_linked` gives them for an evacuation's heap after its
/// weak passes).
pub proof fn lemma_placed_at(c: Ctx, h: H, hf: H, mk: Mk, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                             rp: Map<int, PointsTo<usize>>, tup: Map<int, PointsTo<usize>>, tn: int)
    requires mbk_ok(hf, mk), hf.loc == h.loc,
    ensures placed_at(h, mk, ip_st(c, h, mk, pl, fp, rp, tup, tn), pl),
{
    let st = ip_st(c, h, mk, pl, fp, rp, tup, tn);
    assert forall|j: int| 0 <= j < h.objs.len() implies (#[trigger] copied(st, j) <==> marked(mk, j) && from(h, j)) by {
        if marked(mk, j) {
            assert(mk.order[mk.pos[j]] == j);
            assert(from(hf, mk.order[mk.pos[j]]));
        }
    }
    assert forall|j: int| 0 <= j < h.objs.len() && #[trigger] copied(st, j) implies cpg(st, j) == pl[j].0 && coff(st, j) == pl[j].1 by {
        assert(marked(mk, j));
        assert(0 <= mk.pos[j] < mk.order.len() && mk.order[mk.pos[j]] == j);
        assert(st.tloc[st.pos[j]] == pl[j]);
    }
}

/// THE MEMORY LINK AFTER A SWEEP WITH THE COPIES' COORDINATES (on a par with
/// `lemma_ev_after_linked` and `lemma_placed_at` after an evacuation): if
/// the sweeping collection returned (`sweepst::sw_done_mbk`, which
/// `sweepst::collect_sw` ensures beside `sw_done`, for its state
/// `sweepst::sw_st`), the heap `hf` after its weak passes of `lemma_sw_after`
/// has its copies' words (`swept_linked`), its marks well formed, and its
/// copies are its marked objects, each on its own page and offset
/// (`placed_at` under `hf.loc`: `cpg == fpg`, `coff == foff`, the
/// coordinates `gsweep::sw_next_old` hands over).
pub proof fn lemma_sw_after_placed(c: Ctx, h: H, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>,
                                   nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, mk: Mk,
                                   fp: Map<(int, int), PointsTo<usize>>, rp: Map<int, PointsTo<usize>>,
                                   tup: Map<int, PointsTo<usize>>, lw: int)
    requires
        c.smin == usize::MAX,
        sw_done_mbk(c, h, sw_st(c, h, mk, fp, rp, tup), rptr, rv, nodes, nm, ncb, nn, tused, mk, lw),
    ensures
        exists|hf: H| #[trigger] sw_after(c, h, mk, sw_st(c, h, mk, fp, rp, tup), hf)
            && swept_linked(hf, sw_st(c, h, mk, fp, rp, tup)) && mbk_ok(hf, mk)
            && placed_at(hf, mk, sw_st(c, h, mk, fp, rp, tup), hf.loc),
{
    let st = sw_st(c, h, mk, fp, rp, tup);
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
        && (forall|p: int| 0 <= p < c.nf ==> #[trigger] swept(c, hf, mk, st.tp, p, st.tus[p]))
        && lw == tlive(hf, mk, c.pw as int, c.nf as int)
        && mbk_ok(hf, mk);
    assert(hs.loc == h.loc && hs.objs.len() == h.objs.len());
    assert(hw.loc == h.loc && hw.objs.len() == h.objs.len());
    assert(hf.loc == h.loc && hf.objs.len() == h.objs.len());
    lemma_sw_next_tiled_of(c, hf, mk, st);
    assert(sw_after(c, h, mk, st, hf));
    lemma_swept_linked(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused);
    // The identity placement's coordinates (`sweepst::ploc`: `h.loc`, which
    // is `hf.loc`).
    lemma_placed_at(c, h, hf, mk, ploc(h, mk), fp, rp, tup, c.nf as int);
    assert(placed_at(h, mk, st, h.loc));
    assert(placed_at(hf, mk, st, hf.loc)) by {
        assert forall|j: int| 0 <= j < hf.objs.len() implies (#[trigger] copied(st, j) <==> marked(mk, j) && from(hf, j)) by {
            assert(from(hf, j) == from(h, j));
        }
    }
}

/// The swept heap's start: nothing young, the old objects' references in
/// the heap, the located objects objects of the heap.
proof fn lemma_swept_start(c: Ctx, hf: H, st: St, ol1: Map<int, (int, int)>, mk: Mk)
    requires
        heap_ok(c, hf),
        forall|j: int| #[trigger] ol1.contains_key(j) <==> marked(mk, j) && from(hf, j),
    ensures
        forall|j: int| !(#[trigger] from(swept_heap(hf, st), j)),
        forall|j: int| #[trigger] old_obj(swept_heap(hf, st), j) ==>
            refs_below(obj(swept_heap(hf, st), j), swept_heap(hf, st).objs.len() as int),
        forall|j: int| #[trigger] ol1.contains_key(j) ==> 0 <= j < swept_heap(hf, st).objs.len(),
{
    let h0 = swept_heap(hf, st);
    lemma_heap_refs(c, hf);
    assert forall|j: int| #[trigger] old_obj(h0, j) implies refs_below(obj(h0, j), h0.objs.len() as int) by {
        assert(obj(h0, j) == obj(hf, j));
    }
    assert forall|j: int| #[trigger] ol1.contains_key(j) implies 0 <= j < h0.objs.len() by {
        assert(from(hf, j));
    }
}

/// THE CHAIN AFTER A SWEEP: from the collection's result (`hf`,
/// `lemma_sw_after`) and the old space the glue hands over (`gsweep::
/// sw_next_old`: the pages with a non-zero new top, in table order, with
/// their new tops as used words; the marked objects at their places), a
/// run of the VM's mutator from the swept heap (nothing young) ends in the
/// next minor collection's E7, `minor_collect`'s `rs_ok` after
/// `grun::mark_running` (`cp3`), and E6's tiling.
pub proof fn theorem_chain_after_sweep(c: Ctx, h: H, mk: Mk, st: St, hf: H, pm: Seq<int>, oc1: OCtx, ol1: Map<int, (int, int)>,
                                       hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                       oms: Seq<Map<(int, int), PointsTo<usize>>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        sw_after(c, h, mk, st, hf),
        hs.len() >= 1, hs[0] == swept_heap(hf, st),
        sw_next_old(c, hf, mk, st, pm, oc1, hs[0], ol1, oms[0]),
        vrun(ol1, hs, cps, xs), vframe(oc1, ol1, hs, oms),
        old_obj(hs[0], xs[0]) ==> ol1.contains_key(xs[0]),
        marks_kept(cps.last(), cp3), ol1.contains_key(xs.last()) ==> rem_bytes(ol1, cp3)(xs.last()),
    ensures
        forall|j: int| !(#[trigger] from(hs[0], j)),
        rs_ok_but(hs.last(), rem_bytes(ol1, cps.last()), xs.last()),
        rs_ok(hs.last(), rem_bytes(ol1, cp3)),
        otiled(c, oc1, hs.last(), ol1, oms.last()), obounds(oc1, hs.last(), ol1), oapart(hs.last(), ol1),
{
    lemma_swept_start(c, hf, st, ol1, mk);
    assert(otiled(c, oc1, hs[0], ol1, oms[0]) && obounds(oc1, hs[0], ol1) && oapart(hs[0], ol1));
    theorem_chain_nothing_young(c, oc1, ol1, hs, cps, xs, oms, cp3);
}

/// THE CHAIN AFTER AN EVACUATION: as after a sweep, with the evacuation's
/// placement (`gsweep::ev_next_old`).
pub proof fn theorem_chain_after_evacuation(c: Ctx, h: H, mk: Mk, st: St, pl: Map<int, (int, int)>, hf: H, pm: Seq<int>,
                                            oc1: OCtx, ol1: Map<int, (int, int)>,
                                            hs: Seq<H>, cps: Seq<Map<(int, int), PointsTo<u8>>>, xs: Seq<int>,
                                            oms: Seq<Map<(int, int), PointsTo<usize>>>, cp3: Map<(int, int), PointsTo<u8>>)
    requires
        ev_after(c, h, mk, st, pl, hf),
        hs.len() >= 1, hs[0] == swept_heap(hf, st),
        ev_next_old(c, hf, mk, st, pl, pm, oc1, hs[0], ol1, oms[0]),
        vrun(ol1, hs, cps, xs), vframe(oc1, ol1, hs, oms),
        old_obj(hs[0], xs[0]) ==> ol1.contains_key(xs[0]),
        marks_kept(cps.last(), cp3), ol1.contains_key(xs.last()) ==> rem_bytes(ol1, cp3)(xs.last()),
    ensures
        forall|j: int| !(#[trigger] from(hs[0], j)),
        rs_ok_but(hs.last(), rem_bytes(ol1, cps.last()), xs.last()),
        rs_ok(hs.last(), rem_bytes(ol1, cp3)),
        otiled(c, oc1, hs.last(), ol1, oms.last()), obounds(oc1, hs.last(), ol1), oapart(hs.last(), ol1),
{
    lemma_swept_start(c, hf, st, ol1, mk);
    assert(otiled(c, oc1, hs[0], ol1, oms[0]) && obounds(oc1, hs[0], ol1) && oapart(hs[0], ol1));
    theorem_chain_nothing_young(c, oc1, ol1, hs, cps, xs, oms, cp3);
}

// ---------------------------------------------------------------------------
// 3. The card bytes' two readings (the review's R3).

/// Every card byte is 0 or 1: `GcMetadata::NO_NEW_SPACE_POINTERS` or
/// `NEW_SPACE_POINTERS`, the only values written (the core's barrier and
/// `Heap::set_word` write `layout::NEW_SPACE_POINTERS` = 1, which the
/// layout check ties to the C++ constant; `insert_into_remembered_set`
/// writes `NEW_SPACE_POINTERS`; `grun::mark_running` writes 1; the
/// clearing (`GcMetadata::initialize_remembered_set_for_chunk`,
/// `rust_gen_clear_cards`) writes `NO_NEW_SPACE_POINTERS` = 0; a fresh card
/// table is zero pages). Over every key of the card map (the abstraction
/// takes 0 for keys that are no card byte).
pub open spec fn cards01(cp: Map<(int, int), PointsTo<u8>>) -> bool {
    forall|key: (int, int)| #[trigger] cp[key].value() == 0u8 || cp[key].value() == 1u8
}

/// The core's reading of a mark (`view::Heap::card_marked`: the byte is
/// `NEW_SPACE_POINTERS`, 1) for the located objects.
pub open spec fn rem_ones(ol: Map<int, (int, int)>, cp: Map<(int, int), PointsTo<u8>>) -> spec_fn(int) -> bool {
    |j: int| ol.contains_key(j) && cp[ckey(ol, j)].value() == 1u8
}

/// The core's reading of "no mark is lost": every byte that is 1 stays 1
/// (the core's contracts: `forall other: final.card_marked(other) ==
/// (old.card_marked(other) || ...)`).
pub open spec fn ones_kept(cp0: Map<(int, int), PointsTo<u8>>, cp1: Map<(int, int), PointsTo<u8>>) -> bool {
    forall|key: (int, int)| #[trigger] cp0[key].value() == 1u8 ==> cp1[key].value() == 1u8
}

/// THE TWO READINGS AGREE on card bytes that are 0 or 1: a located object
/// is remembered (`gscan::rem_bytes`, byte non-zero) exactly when its card
/// is marked in the core's sense (byte 1), and "no non-zero byte becomes
/// zero" (`gage::marks_kept`) is "no byte 1 changes" (`ones_kept`).
pub proof fn lemma_cards01(ol: Map<int, (int, int)>, cp0: Map<(int, int), PointsTo<u8>>, cp1: Map<(int, int), PointsTo<u8>>)
    requires cards01(cp0), cards01(cp1),
    ensures
        forall|j: int| #[trigger] rem_bytes(ol, cp0)(j) <==> rem_ones(ol, cp0)(j),
        marks_kept(cp0, cp1) <==> ones_kept(cp0, cp1),
{
    assert forall|j: int| #[trigger] rem_bytes(ol, cp0)(j) <==> rem_ones(ol, cp0)(j) by {
        assert(cp0[ckey(ol, j)].value() == 0u8 || cp0[ckey(ol, j)].value() == 1u8);
    }
    if marks_kept(cp0, cp1) {
        assert forall|key: (int, int)| #[trigger] cp0[key].value() == 1u8 implies cp1[key].value() == 1u8 by {
            assert(cp1[key].value() == 0u8 || cp1[key].value() == 1u8);
        }
    }
    if ones_kept(cp0, cp1) {
        assert forall|key: (int, int)| #[trigger] cp0[key].value() != 0u8 implies cp1[key].value() != 0u8 by {
            assert(cp0[key].value() == 0u8 || cp0[key].value() == 1u8);
        }
    }
}

/// A step in the core's reading (`vstep` with the marks as bytes 1:
/// `rem_ones`, `ones_kept`) from card bytes that are 0 or 1 is a `vstep`:
/// so the core's store contracts, stated with `card_marked`, give
/// `gmut`'s steps. (A byte 1 is non-zero without any hypothesis; only "no
/// mark is lost" needs the bytes before the step to be 0 or 1.)
pub open spec fn vstep_ones(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                            h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int) -> bool {
    let n0 = h0.objs.len() as int;
    &&& n0 <= h1.objs.len()
    &&& forall|j: int| 0 <= j < n0 ==> (#[trigger] from(h1, j) <==> from(h0, j))
    &&& forall|j: int| n0 <= j < h1.objs.len() ==> #[trigger] from(h1, j)
    &&& ones_kept(cp0, cp1)
    &&& forall|j: int| #[trigger] ol.contains_key(j) && 0 <= j < n0 ==> size(h1, j) == size(h0, j)
    &&& forall|j: int| 0 <= j < n0 && !from(h0, j) && #[trigger] obj(h1, j) != obj(h0, j)
            ==> refs_below(obj(h1, j), h1.objs.len() as int)
    &&& forall|j: int| 0 <= j < n0 && !from(h0, j) && j != x0 && #[trigger] obj(h1, j) != obj(h0, j)
            && holds_young(h1, obj(h1, j)) ==> rem_ones(ol, cp1)(j) || holds_young(h1, obj(h0, j))
    &&& x1 != x0 && ol.contains_key(x0) ==> rem_ones(ol, cp1)(x0)
    &&& old_obj(h1, x1) ==> ol.contains_key(x1)
}

pub proof fn lemma_vstep_ones(ol: Map<int, (int, int)>, h0: H, cp0: Map<(int, int), PointsTo<u8>>, x0: int,
                              h1: H, cp1: Map<(int, int), PointsTo<u8>>, x1: int)
    requires cards01(cp0), vstep_ones(ol, h0, cp0, x0, h1, cp1, x1),
    ensures vstep(ol, h0, cp0, x0, h1, cp1, x1),
{
    assert forall|key: (int, int)| #[trigger] cp0[key].value() != 0u8 implies cp1[key].value() != 0u8 by {
        assert(cp0[key].value() == 0u8 || cp0[key].value() == 1u8);
    }
    assert forall|j: int| #[trigger] rem_ones(ol, cp1)(j) implies rem_bytes(ol, cp1)(j) by {}
}

} // verus!
