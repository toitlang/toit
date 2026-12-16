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

//! Aging with every card byte kept (SMALLHEAPS.md sections 5.2 and 5.8):
//! the glue of a minor collection that keeps its page young writes no card
//! byte (`TwoSpaceHeap::rust_gen_age`). Then the glue clause of `gage`
//! (`age_cards_ok`) holds for the card bytes as the card scan read them
//! (`lemma_age_cards_unchanged`), and the chain of `gage::
//! theorem_aging_chain` needs no hypothesis about the glue's cards:
//! `theorem_aging_chain_kept` is that theorem with the mutator's run
//! starting from the card bytes `cp0` themselves. Nothing here changes a
//! proved statement; proof only.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::cheney::*;
use crate::fin::*;
use crate::gen::*;
use crate::gscan::*;
use crate::gmin::*;
use crate::grun::*;
use crate::tiling::*;
use crate::gage::*;

verus! {

/// The glue clause holds when the glue writes no card byte (`cp1 == cp0`),
/// whatever the gathered slots and their words.
pub proof fn lemma_age_cards_unchanged(c: Ctx, st: St, tn: int, ol: Map<int, (int, int)>, gk: Seq<(int, int)>,
                                       op: Map<(int, int), PointsTo<usize>>, cp: Map<(int, int), PointsTo<u8>>)
    ensures age_cards_ok(c, st, tn, ol, gk, op, cp, cp),
{
}

/// THE CHAIN WITH AGING, the card bytes kept: `gage::theorem_aging_chain`
/// for a glue that writes no card byte, so the mutator's run starts from
/// the card bytes `cp0` the card scan read (after `grun::mark_running`).
/// Its requires are that theorem's without the glue clause `age_cards_ok`
/// and with `cps[0] == cp0`; its ensures are that theorem's.
pub proof fn theorem_aging_chain_kept(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, st: St,
                                      rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                      nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                      op0: Map<(int, int), PointsTo<usize>>, op: Map<(int, int), PointsTo<usize>>,
                                      cp0: Map<(int, int), PointsTo<u8>>,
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
        // The mutator: a run from the heap after the collection, from the
        // card bytes the card scan read (the glue wrote none).
        mrun(ol, hs, cps, xs),
        hs[0].objs.len() == h.objs.len(), hs[0].loc == h.loc,
        forall|j: int| 0 <= j < h.objs.len() && !from(h, j) ==> #[trigger] obj(hs[0], j) == obj(h, j),
        cps[0] == cp0, old_obj(h, xs[0]) ==> ol.contains_key(xs[0]),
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
    lemma_age_cards_unchanged(c, st, tn, ol, gk, op, cp0);
    theorem_aging_chain(c, oc, h, ol, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op0, op, cp0, cp0,
                        hs, cps, xs, cp3, oc2, op2);
}

} // verus!
