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
//! `lemma_ip_spec` states the same for the compacting collection's
//! `icollect::ip_done`. Both conclusions keep the heap `hf` the statement
//! fixes (its word clauses travel with the bridge's conclusion).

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
/// with and the collector's state `st` (`bridge::lemma_spec_collection_core_ip_w`):
/// the weak step `s1` is the spec's `zapped`, each object of `s1` is
/// represented by the same object of `hf` (`rep`), and `s1` renumbered to the
/// survivors is a spec `collection` with the survivors' addresses.
pub open spec fn sw_spec(ap: Program2, cb: Seq<u16>, c: Ctx, s: State2, h: H, hf: H, st: St) -> bool {
    let s1 = fin_state_w(ap, c, saved(s), h, hf);
    let lv = live_seq(hf, st);
    let ren = gcbridge::ren_of(lv);
    let back = gcbridge::back_of(lv);
    let s2 = renamed(s1, ren, back);
    let a2 = Seq::new(back.len(), |k: int| st.addr2[back[k]]);
    &&& zapped(ap, saved(s), s1)
    &&& rep(s1.heap, hf, cb)
    &&& collection(ap, saved(s), s2)
    &&& heap_model_ok(s2.heap, a2, cb)
    &&& enc_seq(a2, s2.stack) == enc_seq(st.addr2, s.stack)
    &&& enc_seq(a2, s2.globals) == enc_seq(st.addr2, s.globals)
}

/// What the free-list sweep's statement says of its final heap `hf` beyond
/// the bridge's premises: the model's addresses are the old ones, every page
/// is region-swept up to its new top, and the recorded runs are dead gaps.
pub open spec fn sw_fl_words(c: Ctx, h: H, hf: H, st: St, mk: Mk, runs: Seq<crate::freelist::FreeRun>) -> bool {
    &&& hf.loc == h.loc && hf.addr == h.addr
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] crate::freelist::rswept(c, hf, mk, st.tp, p, st.tus[p])
    &&& crate::freelist::runs_swept(c, hf, mk, st.tp, st.tus, runs)
}

/// THE SWEEPING COLLECTIONS ARE SPEC COLLECTIONS: from the statement of
/// either sweep, `sw_done` (`collect_sw`, one-word fillers) or `sw_fl_done`
/// (`freelist::collect_sw_fl`, `FreeListRegion`s and recorded free runs
/// `runs`), and the spec-side hypotheses the in-place bridge takes (the
/// running state, the roots, the heap model), the bridge's conclusion
/// holds for the heap the sweep ends with. The two statements differ only
/// in what lies between the survivors below the new tops, which the bridge
/// does not read.
///
/// The conclusion is about ONE heap `hf`, the one the statement fixes: it
/// also carries the statement's word clauses for it (`ip_collected`: the
/// survivors' and the roots' words; `fin_done`: the node words; for the
/// free-list sweep `sw_fl_words`: the old addresses, the region-swept
/// pages, the dead runs), and `bridge::words_encode`: every word of the
/// core's word view (`view::is_word`) of every object of the spec state the
/// conclusion names is the encoding of that spec word, in the page memory for the copies; and
/// `bridge::blobs_kept` / `blobs_same`: every string and byte array of
/// `s2` is the saved state's, and, for one in the collector's pages, its
/// page words (lengths, hash, bytes, an external byte array's address and
/// tag words, an external string's length and address words) are its
/// words from before the collection.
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
        exists|hf: H, nodesw: Seq<Node>, hw: H, main: Set<int>|
            #![trigger fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
            heap_ok(c, hf) && sw_spec(ap, cb, c, s, h, hf, st) && words_encode(ap, cb, c, s, h, hf, st)
            && blobs_kept(c, h, hf, st) && blobs_same(ap, c, s, h, hf, st)
            && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, c.nf as int)
            && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
            && (sw_fl_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw, runs) ==> sw_fl_words(c, h, hf, st, mk, runs)),
{
    let (hs, nodes2, hw, nodesw, hf, main) = if sw_fl_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw, runs) {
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
    } else {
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
    if sw_fl_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, mk, lw, runs) {
        assert(sw_fl_words(c, h, hf, st, mk, runs));
    }
    assert(fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main));
}

/// THE COMPACTING COLLECTION IS A SPEC COLLECTION, with the heap of the
/// conclusion tied to the memory: from the compacting collection's statement
/// `icollect::ip_done` (`icollect::collect_ip`, `tn` pages kept) and the
/// spec-side hypotheses of `bridge::lemma_spec_collection_core_ip_w`, there
/// is ONE heap `hf` of which both the bridge's conclusion (`sw_spec`) and
/// the statement's word clauses (`ip_collected`: the pages' and roots'
/// words; `fin_done`: the node words; `tiling::kept_dense`) hold, with
/// `bridge::words_encode` (the copies' words are `cimg`'s: a shrunk stack
/// differs in its length and top words and from its new top on, where the
/// object stack moved down and fillers fill the words given up; the core
/// models none of these: a stack object's only modelled word is its header).
pub proof fn lemma_ip_spec(ap: Program2, cb: Seq<u16>, s: State2, n0: int, c: Ctx, h: H, st: St, rptr: *mut usize,
                           rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>, ncb: int, nn: int,
                           tused: *mut usize, tn: int)
    requires
        ctx_ok(c), heap_ok(c, h),
        crate::icollect::ip_done(c, h, st, rptr, rv, nodes, nm, ncb, nn, tused, tn),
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
        exists|hf: H, nodesw: Seq<Node>, hw: H, main: Set<int>|
            #![trigger fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
            heap_ok(c, hf) && sw_spec(ap, cb, c, s, h, hf, st) && words_encode(ap, cb, c, s, h, hf, st)
            && blobs_kept(c, h, hf, st) && blobs_same(ap, c, s, h, hf, st)
            && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, tn)
            && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
            && crate::tiling::kept_dense(hf, st, tn),
{
    let (hs, nodes2, hw, nodesw, hf, main) =
        choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
            #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)]
            hide_ok(c, h, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
            && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf) && ip_collected(c, hf, st, rptr, rv, fin_roots(rv, nodesw), tused, tn)
            && fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main)
            && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
                && nodesw[q].kind == nodes[q].kind)
            && crate::tiling::kept_dense(hf, st, tn);
    assert forall|m: int| 0 <= m < nodes.len() implies (#[trigger] nodesw[m]).key == nodes[m].key && nodesw[m].kind == nodes[m].kind by {
        assert(nodesw[m].key == nodes[m].key);
    }
    lemma_spec_collection_core_ip_w(ap, cb, s, n0, c, h, hs, hw, hf, st, rptr, rv, nodes, nodes2, nodesw, nm, ncb, nn, main,
                                    tused, tn);
    assert(sw_spec(ap, cb, c, s, h, hf, st));
    assert(fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main));
}

} // verus!
