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

//! The evacuating collection is a spec collection (EVACUATE.md, stage E4):
//! its statement `evst::ev_done` contains `evbridge::ipc_done` (drop the
//! page facts), and `evbridge::lemma_ipc_spec` takes that to the bridge
//! theorem's conclusion. No bridge or spec change.

use vstd::prelude::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::statement::*;
use crate::cheney::*;
use crate::fin::*;
use crate::weak::*;
use crate::mark::*;
use crate::inplace::ip_collected;
use crate::swbridge::sw_spec;
use crate::bridge::*;
use crate::evbridge::*;
use crate::evst::*;
use toit_spec::v2::types::{State2, Program2};
use toit_spec::v2::spec::null2;
use toit_spec::types::Value;
use toit_verified_core::abs::heap_model_ok;
use toit_verified_core::gcbridge;

verus! {

/// The evacuating collection's statement is a collection that keeps every
/// page and ends with the in-place statement.
pub proof fn lemma_ev_ipc(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                          ncb: int, nn: int, tused: *mut usize, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>, lw: int)
    requires ev_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw),
    ensures ipc_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused),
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
        && lw == crate::swlive::tlive(hf, mk, c.pw as int, c.nf as int);
    assert(weak_ok(c, hs, hw, nodes2, nodesw, ncb) && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main));
}

/// THE EVACUATING COLLECTION IS A SPEC COLLECTION: from `ev_done` and the
/// spec-side hypotheses the in-place bridge takes, the bridge's conclusion
/// (`swbridge::sw_spec`: `zapped`, the spec's `collection`, the renamed
/// heap's model, the stack and globals re-encoded) holds for the heap the
/// collection ends with.
pub proof fn lemma_ev_spec(ap: Program2, cb: Seq<u16>, s: State2, n0: int, c: Ctx, h: H, st: St, rptr: *mut usize,
                           rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>, ncb: int, nn: int,
                           tused: *mut usize, mk: Mk, ev: Set<int>, tg: Set<int>, pl: Map<int, (int, int)>, lw: int)
    requires
        ctx_ok(c), heap_ok(c, h),
        ev_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw),
        nodes.len() == nn,
        keys_ok(h, nodes, ncb), c.map_cid != c.list_cid, 0 <= ncb <= nodes.len(),
        toit_spec::v2::sound::running_ok(ap, s),
        roots_core(s, rv),
        h.objs.len() == s.heap.len(),
        forall|i: int| 0 <= i < s.heap.len() ==> #[trigger] obj_struct(saved(s).heap[i], h.objs[i], cb),
        heap_model_ok(s.heap, h.addr, cb),
        0 <= n0 <= s.heap.len(),
        forall|i: int| 0 <= i < s.heap.len() ==> (#[trigger] s.heap[i].ro <==> i < n0),
        forall|i: int| 0 <= i < s.heap.len() ==> (#[trigger] from(h, i) <==> i >= n0),
        forall|i: int| 0 <= i < ap.roots.len() ==> gcbridge::ro_const(s.heap, #[trigger] ap.roots[i]),
        forall|i: int| 0 <= i < ap.literals.len() ==> gcbridge::ro_const(s.heap, #[trigger] ap.literals[i]),
        null2(ap) == Value::Obj(c.nullid@ as usize),
        weak_keys_maps(ap, saved(s), h, nodes, ncb), cids_ok(ap, c),
    ensures
        exists|hf: H| heap_ok(c, hf) && #[trigger] sw_spec(ap, cb, c, s, h, hf, st),
{
    lemma_ev_ipc(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, ev, tg, pl, lw);
    lemma_ipc_spec(ap, cb, s, n0, c, h, st, rptr, rv, nodes, nm, ncb, nn, tused);
}

} // verus!
