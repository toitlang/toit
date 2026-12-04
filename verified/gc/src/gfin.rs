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

//! The finalizer nodes of old keys in a minor collection (stage C,
//! GENERATIONAL.md section 15.3: a contract mismatch found by the VM
//! integration).
//!
//! The design (section 4, "Finalizers") said that a node whose key is an old
//! object gets KEEP in a minor collection, because old objects are alive.
//! `minor_done` does not say so: the fate of a node (`fin::fate`) asks for
//! an active key, which `fin::key_active` defines as a from-space object, so
//! a node whose key is old can only get DELETE (`theorem_old_key_delete`);
//! its key and lambda words are then unconstrained. The C++ acts on DELETE
//! by unlinking and deleting the node: run as designed, the first minor
//! collection after a key became old dropped its finalizer for good (a
//! Toit finalizer never ran, an old weak map stopped being weak, a VM
//! finalizer's external memory was never freed). In the whole-heap
//! collection a key outside from-space is a program-heap object, for which
//! DELETE is right, so the fate itself is not wrong; the minor collection
//! needs another way to keep these nodes.
//!
//! The fix uses what the fate already states: a queued Toit node
//! (`KIND_TOIT_QUEUED`) gets KEEP whatever its key, with its key and lambda
//! words updated (`theorem_queued_keep`: for an old key the key word is the
//! key's unchanged address, for a young lambda the lambda word its new
//! address). The minor glue (src/sandbox_gc.cc) therefore hands a callback
//! node whose key is on an old page to the collector with that kind (for
//! the collector only: the C++ keeps the node in its own list and acts on
//! KEEP), and leaves out a VM node whose key is on an old page (no lambda;
//! the key does not move: there is nothing to update). T1's E4 says so
//! (GENERATIONAL.md section 15.3).

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::cheney::*;
use crate::statement::*;
use crate::fin::*;
use crate::weak::*;
use crate::inplace::*;
use crate::icollect::*;
use crate::gen::*;
use crate::gscan::*;
use crate::gmin::*;

verus! {

/// The node words a minor collection leaves for node `q` satisfy its fate
/// for some heaps of the weak-processing chain: the heap before the
/// finalizer pass has the minor heap's from-space (`loc`), and the node's
/// key, lambda and kind are the ones handed over.
proof fn lemma_node_fate(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                         rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                         nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                         op: Map<(int, int), PointsTo<usize>>, q: int)
    requires
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        0 <= q < nn, nodes.len() == nn,
    ensures
        exists|hw: H, hf: H, main: Set<int>, nd: Node| hw.loc == h.loc && hf.loc == h.loc && nd.key == nodes[q].key && nd.lam == nodes[q].lam
            && nd.kind == nodes[q].kind && #[trigger] node_out(c, hw, hf, st, main, nm, nd, q),
{
    let h1 = shadow(c, h);
    let rv2 = rv + g;
    assert(ip_done(c, h1, st, rptr, rv2, nodes, nm, ncb, nn, tused, tn));
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv2, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h1, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv2, fin_roots(rv2, nodesw), tused, tn)
        && fin_done(c, hw, hf, st, rv2, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|m: int| 0 <= m < nn ==> (#[trigger] nodesw[m]).key == nodes[m].key
            && nodesw[m].lam == nodes[m].lam && nodesw[m].kind == nodes[m].kind)
        && crate::tiling::kept_dense(hf, st, tn);
    assert(h1.loc == h.loc);
    assert(node_out(c, hw, hf, st, main, nm, nodesw[q], q));
    assert(hf.loc == hw.loc);
    assert(nodesw[q].key == nodes[q].key && nodesw[q].lam == nodes[q].lam && nodesw[q].kind == nodes[q].kind);
}

/// THE MISMATCH: in a minor collection a node whose key is an old object
/// (outside the young pages) gets DELETE, unless it is a queued Toit node.
pub proof fn theorem_old_key_delete(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                                    rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                    nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                    op: Map<(int, int), PointsTo<usize>>, q: int, j: int)
    requires
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        0 <= q < nn, nodes.len() == nn,
        nodes[q].key == AVal::Ref(j), !from(h, j), nodes[q].kind != KIND_TOIT_QUEUED,
    ensures
        nm[6 * q + 3].is_init() && nm[6 * q + 3].value() == DELETE,
{
    lemma_node_fate(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op, q);
    let (hw, hf, main, nd) = choose|hw: H, hf: H, main: Set<int>, nd: Node| hw.loc == h.loc && hf.loc == h.loc && nd.key == nodes[q].key
        && nd.lam == nodes[q].lam && nd.kind == nodes[q].kind && #[trigger] node_out(c, hw, hf, st, main, nm, nd, q);
    assert(!from(hw, j));
    assert(!key_active(hw, nd.key));
    assert(!key_active(hf, nd.key));
    assert(fate(c, hw, hf, st, main, nd, nm[6 * q + 3].value(), nm[6 * q + 1].value(), nm[6 * q + 2].value()));
}

/// THE FIX'S GUARANTEE: a queued Toit node gets KEEP in a minor collection,
/// its key word the key's new address (for an old key: its address, which
/// does not change) and its lambda word the lambda's new address.
pub proof fn theorem_queued_keep(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                                 rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                                 nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                                 op: Map<(int, int), PointsTo<usize>>, q: int)
    requires
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        0 <= q < nn, nodes.len() == nn, nodes[q].kind == KIND_TOIT_QUEUED,
    ensures
        nm[6 * q + 3].is_init() && nm[6 * q + 3].value() == KEEP,
        nm[6 * q + 1].is_init() && nm[6 * q + 1].value() == enc(st.addr2, nodes[q].key),
        nm[6 * q + 2].is_init() && nm[6 * q + 2].value() == enc(st.addr2, nodes[q].lam),
        forall|j: int| nodes[q].key == AVal::Ref(j) && 0 <= j < h.objs.len() && !from(h, j)
            ==> #[trigger] st.addr2[j] == h.addr[j],
{
    lemma_node_fate(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op, q);
    let (hw, hf, main, nd) = choose|hw: H, hf: H, main: Set<int>, nd: Node| hw.loc == h.loc && hf.loc == h.loc && nd.key == nodes[q].key
        && nd.lam == nodes[q].lam && nd.kind == nodes[q].kind && #[trigger] node_out(c, hw, hf, st, main, nm, nd, q);
    assert(fate(c, hw, hf, st, main, nd, nm[6 * q + 3].value(), nm[6 * q + 1].value(), nm[6 * q + 2].value()));
    assert forall|j: int| nodes[q].key == AVal::Ref(j) && 0 <= j < h.objs.len() && !from(h, j)
        implies #[trigger] st.addr2[j] == h.addr[j] by {
        let (hm, nodesw) = choose|hm: H, nodesw: Seq<Node>| #[trigger] minor_objs(hm, rem, st, rptr, rv, fin_roots(rv, nodesw))
            && after_ok(c, h, hm)
            && collected_objs(c, shadow(c, hm), st, rptr, rv + g, fin_roots(rv + g, nodesw), tn)
            && nodesw.len() == nodes.len()
            && (forall|m: int| 0 <= m < nodes.len() ==> (#[trigger] nodesw[m]).key == nodes[m].key
                && nodesw[m].lam == nodes[m].lam && nodesw[m].kind == nodes[m].kind);
        assert(!from(hm, j));
        assert(hm.addr == h.addr);
    }
}

} // verus!
