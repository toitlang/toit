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

//! A sweep is a spec collection (SWEEP.md section 3.2): the bridge theorem
//! of the in-place collector, `bridge::lemma_spec_collection_core_ip_w`,
//! applied to the sweeping collections' statements, `sweepst::sw_done` of
//! `sweepst::collect_sw` and `sweepst::sw_fl_done` of the free-list sweep
//! `freelist::collect_sw_fl` (every page kept, `tn = nf`). Before this lemma
//! the composition was read, not checked (review finding F8).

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
use crate::sweepst::*;
use crate::bridge::*;
use toit_spec::types::{Value, HeapObj};
use toit_spec::v2::types::{State2, Program2};
use toit_spec::v2::gc::{zapped, collection, renamed};
use toit_spec::v2::spec::null2;
use toit_verified_core::abs::{heap_model_ok, enc_seq};
use toit_verified_core::gcbridge;

verus! {

/// The bridge theorem's conclusion for the heap `hf` the collection ends
/// with and the collector's state `st`.
pub open spec fn sw_spec(ap: Program2, cb: Seq<u16>, c: Ctx, s: State2, h: H, hf: H, st: St) -> bool {
    let s1 = fin_state_w(ap, c, saved(s), h, hf);
    let lv = live_seq(hf, st);
    let ren = gcbridge::ren_of(lv);
    let back = gcbridge::back_of(lv);
    let s2 = renamed(s1, ren, back);
    let a2 = Seq::new(back.len(), |k: int| st.addr2[back[k]]);
    &&& zapped(ap, saved(s), s1)
    &&& collection(ap, saved(s), s2)
    &&& heap_model_ok(s2.heap, a2, cb)
    &&& enc_seq(a2, s2.stack) == enc_seq(st.addr2, s.stack)
    &&& enc_seq(a2, s2.globals) == enc_seq(st.addr2, s.globals)
}

/// THE SWEEPING COLLECTIONS ARE SPEC COLLECTIONS: from the statement of
/// either sweep, `sw_done` (`collect_sw`, one-word fillers) or `sw_fl_done`
/// (`freelist::collect_sw_fl`, `FreeListRegion`s and recorded free runs
/// `runs`), and the spec-side hypotheses the in-place bridge takes (the
/// running state, the roots, the heap model), the bridge's conclusion
/// holds for the heap the sweep ends with. The two statements differ only
/// in what lies between the survivors below the new tops, which the bridge
/// does not read.
pub proof fn lemma_sw_spec(ap: Program2, cb: Seq<u16>, s: State2, n0: int, c: Ctx, h: H, st: St, rptr: *mut usize,
                           rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>, ncb: int, nn: int,
                           tused: *mut usize, mk: Mk, lw: int, runs: Seq<crate::freelist::FreeRun>)
    requires
        ctx_ok(c), heap_ok(c, h),
        sw_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw)
            || sw_fl_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw, runs),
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
    let (hs, nodes2, hw, nodesw, hf, main) = if sw_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw) {
        choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
            #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
            hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
            && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
            && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
            && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
            && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
                && nodesw[q].kind == nodes[q].kind)
            && (forall|p: int| 0 <= p < c.nf ==> #[trigger] crate::sweep::swept(c, hf, mk, st.tp, p, st.tus[p]))
            && lw == crate::swlive::tlive(hf, mk, c.pw as int, c.nf as int)
    } else {
        choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
            #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
            hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
            && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
            && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
            && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
            && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
                && nodesw[q].kind == nodes[q].kind)
            && (forall|p: int| 0 <= p < c.nf ==> #[trigger] crate::freelist::rswept(c, hf, mk, st.tp, p, st.tus[p]))
            && lw == crate::swlive::tlive(hf, mk, c.pw as int, c.nf as int)
            && mbk_ok(hf, mk)
            && crate::freelist::runs_swept(c, hf, mk, st.tp, st.tus, runs)
            && hf.loc == h.loc && hf.addr == h.addr
    };
    assert(hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
        && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
        && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main) && nodesw.len() == nn);
    assert forall|m: int| 0 <= m < nodes.len() implies (#[trigger] nodesw[m]).key == nodes[m].key && nodesw[m].kind == nodes[m].kind by {
        assert(nodesw[m].key == nodes[m].key);
    }
    lemma_spec_collection_core_ip_w(ap, cb, s, n0, c, h, hs, hw, hf, st, rptr, rv, nodes, nodes2, nodesw, nm, ncb, nn, main,
                                    tused, c.nf as int);
    assert(sw_spec(ap, cb, c, s, h, hf, st));
}

} // verus!
