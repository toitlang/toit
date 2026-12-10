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

//! A collection that keeps every page and ends with the in-place statement
//! for ANY state is a spec collection (EVACUATE.md section 2.2, stage E1):
//! `ipc_done` is the part of `sweepst::sw_done` (and of the evacuating
//! collection's statement, stage E4) that the bridge theorem
//! `bridge::lemma_spec_collection_core_ip_w` takes; `lemma_ipc_spec` applies
//! the theorem to it. The state `st` is arbitrary: for the evacuation it is
//! `inplace::ip_st` with the evacuation's placement (`evplace::ev_ok`), so
//! no bridge or spec change is needed for it.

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
use toit_spec::types::{Value, HeapObj};
use toit_spec::v2::types::{State2, Program2};
use toit_spec::v2::spec::null2;
use toit_verified_core::abs::heap_model_ok;
use toit_verified_core::gcbridge;

verus! {

/// What the bridge theorem takes of a collection that keeps every page:
/// the hidden and weak heaps, the final heap, the in-place statement for
/// the state `st`, the finalizer nodes' fates and the nodes as given.
pub open spec fn ipc_done(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                          ncb: int, nn: int, tused: *mut usize) -> bool {
    exists|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind)
}

/// The sweep's statement is one.
pub proof fn lemma_sw_ipc(c: Ctx, h: H, st: St, rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                          ncb: int, nn: int, tused: *mut usize, mk: Mk, lw: int)
    requires crate::sweepst::sw_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw),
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
        && (forall|p: int| 0 <= p < c.nf ==> #[trigger] crate::sweep::swept(c, hf, mk, st.tp, p, st.tus[p]))
        && lw == crate::swlive::tlive(hf, mk, c.pw as int, c.nf as int);
    assert(weak_ok(c, hs, hw, nodes2, nodesw, ncb) && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main));
}

/// A COLLECTION THAT KEEPS EVERY PAGE AND ENDS WITH THE IN-PLACE STATEMENT
/// IS A SPEC COLLECTION: from `ipc_done` and the spec-side hypotheses the
/// in-place bridge takes, the bridge's conclusion holds for the heap the
/// collection ends with.
pub proof fn lemma_ipc_spec(ap: Program2, cb: Seq<u16>, s: State2, n0: int, c: Ctx, h: H, st: St, rptr: *mut usize,
                            rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>, ncb: int, nn: int,
                            tused: *mut usize)
    requires
        ctx_ok(c), heap_ok(c, h),
        ipc_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused),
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
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind);
    assert forall|m: int| 0 <= m < nodes.len() implies (#[trigger] nodesw[m]).key == nodes[m].key && nodesw[m].kind == nodes[m].kind by {
        assert(nodesw[m].key == nodes[m].key);
    }
    lemma_spec_collection_core_ip_w(ap, cb, s, n0, c, h, hs, hw, hf, st, rptr, rv, nodes, nodes2, nodesw, nm, ncb, nn, main,
                                    tused, c.nf as int);
    assert(sw_spec(ap, cb, c, s, h, hf, st));
}

} // verus!
