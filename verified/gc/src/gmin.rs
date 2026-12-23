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

//! The minor collection, end to end (GENERATIONAL.md, stage B):
//! `minor_collect` checks the young page table, gathers the remembered
//! slots (`gscan::gather`), runs the unchanged `icollect::collect_ip` on
//! the young pages with the extended root array (the shadow heap,
//! `gen::shadow`), and writes the updated slots back (`gscan::scatter`).
//! Its statement `minor_done`:
//! - the whole-heap statement `icollect::ip_done` for the shadow with the
//!   extended roots (pages, finalizer fates, weak maps, copies' words);
//! - the minor statement `gen::minor_objs` for the minor heap after weak
//!   processing (`minor_post`): weak and finalizer processing change young
//!   objects only (`lemma_weak_young`), so the heap after them is the
//!   shadowed one with the old objects restored (`unshadow`), and its
//!   shadow is the heap `collect_ip` describes (`lemma_unshadow`);
//! - every word of every old object is its abstract word under the new
//!   address map (`gscan::old_words_ok`).
//! If the root buffer fills up, it returns `MINOR_FULL` having changed no
//! heap word, finalizer node or page table (only the buffer words): the
//! caller runs a full collection instead.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::cheney::*;
use crate::statement::*;
use crate::fin::*;
use crate::weak::*;
use crate::mark::*;
use crate::dest::*;
use crate::inplace::*;
use crate::icollect::*;
use crate::gen::*;
use crate::gscan::*;

verus! {

// ---------------------------------------------------------------------------
// Weak and finalizer processing commute with the shadow.

/// The minor heap after weak processing: the young objects of `hf` (the
/// processed shadow), the old objects of `h`.
pub open spec fn unshadow(h: H, hf: H) -> H {
    H { objs: Seq::new(h.objs.len(), |j: int| if from(h, j) { hf.objs[j] } else { h.objs[j] }), ..h }
}

/// Hiding, the weak pass and the finalizer pass change young objects
/// only (`weak::hide_ok`, `weak::wchanged`, `fin::changed_ok`).
pub proof fn lemma_weak_young(c: Ctx, h: H, hs: H, nodes: Seq<Node>, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H,
                              st: St, rv: Seq<AVal>, nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, main: Set<int>)
    requires
        hide_ok(c, h, hs, nodes, nodes2, ncb), weak_ok(c, hs, hw, nodes2, nodesw, ncb),
        fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main),
        0 <= ncb <= nodes.len(),
    ensures
        hf.loc == h.loc, hf.addr == h.addr, hf.objs.len() == h.objs.len(),
        forall|x: int| 0 <= x < h.objs.len() && !from(h, x) ==> #[trigger] obj(hf, x) == obj(h, x),
{
    assert forall|x: int| 0 <= x < h.objs.len() && !from(h, x) implies #[trigger] obj(hf, x) == obj(h, x) by {
        assert(obj(hs, x) == obj(h, x) || exists|m: int| 0 <= m < ncb && (#[trigger] nodes2[m]).hid && nodes[m].key == AVal::Ref(x));
        if exists|m: int| 0 <= m < ncb && (#[trigger] nodes2[m]).hid && nodes[m].key == AVal::Ref(x) {
            let m = choose|m: int| 0 <= m < ncb && (#[trigger] nodes2[m]).hid && nodes[m].key == AVal::Ref(x);
            assert(from(h, nodes[m].key->Ref_0));
            assert(false);
        }
        assert(wchanged(c, hs, hw, nodes2, ncb, x));
        if exists|m: int| 0 <= m < ncb && (#[trigger] nodes2[m]).hid && nodes2[m].key == AVal::Ref(x) {
            let m = choose|m: int| 0 <= m < ncb && (#[trigger] nodes2[m]).hid && nodes2[m].key == AVal::Ref(x);
            assert(nodes2[m].key == nodes[m].key);
            assert(from(h, nodes[m].key->Ref_0));
            assert(false);
        }
        assert(!from(hs, x));
        assert(obj(hw, x) == obj(hs, x));
        assert(changed_ok(c, hw, hf, nodesw, ncb, main, x));
        assert(!from(hw, x));
    }
}

/// The processed shadow with the old objects restored is a minor heap
/// whose shadow is the processed shadow.
pub proof fn lemma_unshadow(c: Ctx, h: H, hf: H)
    requires
        mheap_ok(c, h), heap_ok(c, hf),
        hf.loc == h.loc, hf.addr == h.addr, hf.objs.len() == h.objs.len(),
        forall|x: int| 0 <= x < h.objs.len() && !from(h, x) ==> #[trigger] obj(hf, x) == obj(shadow(c, h), x),
    ensures
        shadow(c, unshadow(h, hf)) == hf,
        mheap_ok(c, unshadow(h, hf)),
        unshadow(h, hf).loc == h.loc, unshadow(h, hf).addr == h.addr, unshadow(h, hf).objs.len() == h.objs.len(),
        forall|x: int| 0 <= x < h.objs.len() && !from(h, x) ==> #[trigger] obj(unshadow(h, hf), x) == obj(h, x),
        forall|x: int| #[trigger] from(h, x) ==> obj(unshadow(h, hf), x) == obj(hf, x),
{
    let hm = unshadow(h, hf);
    let n = h.objs.len() as int;
    assert forall|j: int| 0 <= j < n implies #[trigger] shadow(c, hm).objs[j] == hf.objs[j] by {
        if !from(h, j) {
            let o = h.objs[j];
            assert(shadow_obj(c, hm, o).words =~= shadow_obj(c, h, o).words);
            assert(obj(hf, j) == obj(shadow(c, h), j));
        }
    }
    assert(shadow(c, hm).objs =~= hf.objs);
    assert(shadow(c, hm) == hf);
    assert forall|j: int| 0 <= j < n implies #[trigger] obj_ok(obj(hm, j)) && cls_ok(c, obj(hm, j)) by {
        if from(h, j) { assert(obj_ok(obj(hf, j)) && cls_ok(c, obj(hf, j))); } else { assert(obj_ok(obj(h, j)) && cls_ok(c, obj(h, j))); }
    }
    assert forall|j: int| 0 <= j < n implies #[trigger] cls_ok(c, obj(hm, j)) by {
        assert(obj_ok(obj(hm, j)));
    }
    assert forall|j: int| 0 <= j < n implies #[trigger] slots_ok(c, hm, j) by {
        if from(h, j) { assert(slots_ok(c, hf, j)); } else { assert(slots_ok(c, h, j)); }
    }
    assert forall|j: int| #[trigger] from(hm, j) implies 0 <= j < n && fobj_ok(c, hm, j) by {
        assert(from(hf, j) && from(h, j));
        assert(obj(hm, j) == obj(hf, j));
        assert(fobj_ok(c, hf, j));
    }
    assert forall|j1: int, j2: int| from(hm, j1) && from(hm, j2) && j1 != j2 implies #[trigger] fdisjoint(hm, j1, j2) by {
        assert(from(hf, j1) && from(hf, j2) && from(h, j1) && from(h, j2));
        assert(obj(hm, j1) == obj(hf, j1) && obj(hm, j2) == obj(hf, j2));
        assert(fdisjoint(hf, j1, j2));
    }
    assert forall|j: int| 0 <= j < n && !from(hm, j) implies !in_from(c, #[trigger] hm.addr[j]) && hm.addr[j] % 4 == 1 by {
        assert(!from(h, j));
    }
}

/// The roots of the shadow's trace are the real roots' or gathered values.
pub proof fn lemma_fin_roots_among(rv: Seq<AVal>, g: Seq<AVal>, nodes: Seq<Node>)
    ensures roots_among(fin_roots(rv + g, nodes), fin_roots(rv, nodes), g),
{
    let s = Seq::new(4 * nodes.len(), |m: int|
        if m % 4 == 0 { nodes[m / 4].key } else if m % 4 == 1 { nodes[m / 4].lam } else if m % 4 == 2 { nodes[m / 4].ix } else { nodes[m / 4].bk });
    let a = fin_roots(rv + g, nodes);
    let b = fin_roots(rv, nodes);
    assert(a == (rv + g) + s);
    assert(b == rv + s);
    assert forall|i: int| 0 <= i < a.len() implies #[trigger] in_roots(b, g, a[i]) by {
        if i < rv.len() {
            assert(b[i] == a[i]);
            assert(0 <= i < b.len());
        } else if i < rv.len() + g.len() {
            assert(g[i - rv.len()] == a[i]);
            assert(0 <= i - rv.len() < g.len());
        } else {
            assert(a[i] == s[i - rv.len() - g.len()]);
            assert(b[i - g.len()] == s[i - g.len() - rv.len()]);
            assert(0 <= i - g.len() < b.len());
        }
    }
}

// ---------------------------------------------------------------------------
// The statement.

/// The minor heap after weak processing, `hm`, against the minor heap `h`:
/// same objects outside from-space, same addresses and pages.
pub open spec fn after_ok(c: Ctx, h: H, hm: H) -> bool {
    &&& hm.loc == h.loc && hm.addr == h.addr && hm.objs.len() == h.objs.len()
    &&& mheap_ok(c, hm)
    &&& forall|x: int| 0 <= x < h.objs.len() && !from(h, x) ==> #[trigger] obj(hm, x) == obj(h, x)
}

/// THE MINOR STATEMENT AFTER WEAK PROCESSING: there is a minor heap `hm`
/// (the minor heap `h` after weak and finalizer processing, old objects
/// unchanged) and node words `nodesw` (the nodes with their weak-map words)
/// for which the minor statement holds and the copies' words are the
/// whole-heap collector's (`collected_objs` of `hm`'s shadow).
pub open spec fn minor_post(c: Ctx, h: H, rem: spec_fn(int) -> bool, g: Seq<AVal>, st: St, rptr: *mut usize, rv: Seq<AVal>,
                            nodes: Seq<Node>, tn: int) -> bool {
    exists|hm: H, nodesw: Seq<Node>| #[trigger] minor_objs(hm, rem, st, rptr, rv, fin_roots(rv, nodesw))
        && after_ok(c, h, hm)
        && collected_objs(c, shadow(c, hm), st, rptr, rv + g, fin_roots(rv + g, nodesw), tn)
        && nodesw.len() == nodes.len()
        && (forall|q: int| 0 <= q < nodes.len() ==> (#[trigger] nodesw[q]).key == nodes[q].key
                && nodesw[q].lam == nodes[q].lam && nodesw[q].kind == nodes[q].kind)
}

/// From the whole-heap statement on the shadow to the minor statement, and
/// what the write-back needs: the gathered roots' new words, old addresses
/// kept.
pub proof fn lemma_minor_post(c: Ctx, h: H, rem: spec_fn(int) -> bool, g: Seq<AVal>, gk: Seq<(int, int)>, st: St,
                              rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                              ncb: int, nn: int, tused: *mut usize, tn: int)
    requires
        mheap_ok(c, h), rs_ok(h, rem), gathered(h, rem, g, gk),
        ip_done(c, shadow(c, h), st, rptr, rv + g, nodes, nm, ncb, nn, tused, tn),
        0 <= ncb <= nn, nodes.len() == nn,
    ensures
        minor_post(c, h, rem, g, st, rptr, rv, nodes, tn),
        st.addr2.len() == h.objs.len(),
        forall|j: int| 0 <= j < h.objs.len() && !from(h, j) ==> #[trigger] st.addr2[j] == h.addr[j],
        forall|i: int| 0 <= i < g.len() ==> #[trigger] wperm_ok(st.rp, rv.len() + i, rptr, rv.len() + i)
            && st.rp[rv.len() + i].is_init() && st.rp[rv.len() + i].value() == enc(st.addr2, g[i]),
{
    let h1 = shadow(c, h);
    let rv2 = rv + g;
    lemma_shadow_ok(c, h);
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv2, nodesw, nm, ncb, nn, main)]
        hide_ok(c, h1, hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf) && ip_collected(c, hf, st, rptr, rv2, fin_roots(rv2, nodesw), tused, tn)
        && fin_done(c, hw, hf, st, rv2, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind);
    lemma_weak_young(c, h1, hs, nodes, nodes2, hw, nodesw, hf, st, rv2, nm, ncb, nn, main);
    assert forall|x: int| 0 <= x < h.objs.len() && !from(h, x) implies #[trigger] obj(hf, x) == obj(shadow(c, h), x) by {
        assert(!from(h1, x));
    }
    lemma_unshadow(c, h, hf);
    let hm = unshadow(h, hf);
    // The invariant and the gathered values are about old objects: the same in hm.
    assert(rs_ok(hm, rem)) by {
        assert forall|j: int, k: int| old_obj(hm, j) && is_ref(obj(hm, j), k) && #[trigger] yref(hm, obj(hm, j).words[k])
            implies rem(j) by {
            assert(obj(hm, j) == obj(h, j));
            assert(yref(h, obj(h, j).words[k]));
        }
    }
    assert(gathered(hm, rem, g, gk)) by {
        assert forall|i: int| 0 <= i < g.len() implies old_obj(hm, (#[trigger] gk[i]).0) && rem(gk[i].0)
            && is_ref(obj(hm, gk[i].0), gk[i].1) && g[i] == obj(hm, gk[i].0).words[gk[i].1] && yref(hm, g[i]) by {
            assert(old_obj(h, gk[i].0));
            assert(obj(hm, gk[i].0) == obj(h, gk[i].0));
        }
        assert forall|j: int, k: int| rem(j) && old_obj(hm, j) && is_ref(obj(hm, j), k)
            && #[trigger] yref(hm, obj(hm, j).words[k]) implies exists|i: int| 0 <= i < gk.len() && #[trigger] gk[i] == (j, k) by {
            assert(obj(hm, j) == obj(h, j));
            assert(yref(h, obj(h, j).words[k]));
        }
    }
    lemma_fin_roots_among(rv, g, nodesw);
    assert(objs_core(c, shadow(c, hm), st, rptr, rv2, fin_roots(rv2, nodesw), tn));
    lemma_minor_objs(c, hm, rem, g, gk, st, rptr, rv, fin_roots(rv2, nodesw), fin_roots(rv, nodesw), tn);
    assert(after_ok(c, h, hm));
    assert(minor_post(c, h, rem, g, st, rptr, rv, nodes, tn));
    assert forall|i: int| 0 <= i < g.len() implies #[trigger] wperm_ok(st.rp, rv.len() + i, rptr, rv.len() + i)
        && st.rp[rv.len() + i].is_init() && st.rp[rv.len() + i].value() == enc(st.addr2, g[i]) by {
        assert(rv2[rv.len() + i] == g[i]);
        assert(wperm_ok(st.rp, rv.len() + i, rptr, rv.len() + i));
    }
    assert forall|j: int| 0 <= j < h.objs.len() && !from(h, j) implies #[trigger] st.addr2[j] == h.addr[j] by {
        assert(!from(hf, j));
    }
}


/// THE MINOR STATEMENT, END TO END.
pub open spec fn minor_done(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, st: St,
                            rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>, nodes: Seq<Node>,
                            nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int,
                            op: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& gathered(h, rem, g, gk)
    &&& ip_done(c, shadow(c, h), st, rptr, rv + g, nodes, nm, ncb, nn, tused, tn)
    &&& minor_post(c, h, rem, g, st, rptr, rv, nodes, tn)
    &&& old_words_ok(oc, h, ol, op, st.addr2)
}

/// The results of `minor_collect`.
pub const MINOR_DONE: usize = 0;
pub const MINOR_FULL: usize = 1;
pub const MINOR_BAD: usize = 2;

/// The header permissions the C++ gives for the objects outside from-space
/// that are not on an old page (the program heap); the located old
/// objects' headers are in the old page permissions.
pub open spec fn others_rest(h: H, ol: Map<int, (int, int)>, others: Map<int, PointsTo<usize>>) -> bool {
    &&& forall|j: int| 0 <= j < h.objs.len() && !from(h, j) && !ol.contains_key(j) ==>
            #[trigger] others.contains_key(j) && others[j].ptr()@.addr == h.addr[j] - 1
    &&& forall|j: int| #[trigger] others.contains_key(j) ==> !ol.contains_key(j)
}

/// Located old objects are at distinct places, inside their pages.
proof fn lemma_ol_inj(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>)
    requires mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol),
    ensures
        forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 ==> #[trigger] ol[j1] != #[trigger] ol[j2],
        forall|j: int| #[trigger] ol.contains_key(j) ==> 0 <= ol[j].0 < oc.no && 0 <= ol[j].1 < c.pw,
{
    assert forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 implies #[trigger] ol[j1] != #[trigger] ol[j2] by {
        assert(odisjoint(h, ol, j1, j2));
        assert(old_obj(h, j1) && old_obj(h, j2));
        assert(obj_ok(obj(h, j1)) && obj_ok(obj(h, j2)));
    }
    assert forall|j: int| #[trigger] ol.contains_key(j) implies 0 <= ol[j].0 < oc.no && 0 <= ol[j].1 < c.pw by {
        assert(oobj_ok(c, oc, h, ol, j));
        assert(old_obj(h, j) && obj_ok(obj(h, j)));
    }
}

/// The slot buffer as `scatter` wants it.
proof fn lemma_sbuf(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, rp: Map<int, PointsTo<usize>>,
                    rptr: *mut usize, rlen: int, sp: Map<int, PointsTo<usize>>, sptr: *mut usize, g: Seq<AVal>, gk: Seq<(int, int)>)
    requires mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), bufs_ok(c, oc, h, ol, rem, rp, rptr, rlen, sp, sptr, g, gk),
    ensures
        sbuf_ok(c, oc, ol, gk, sp, sptr, g.len() as int),
        // No slot's address is 0: a reference slot is not an object's
        // first word (the header).
        forall|i: int| 0 <= i < g.len() ==> #[trigger] sp[i].value() != 0usize,
{
    lemma_w();
    assert forall|i: int| 0 <= i < g.len() implies #[trigger] sp[i].value() != 0usize by {
        assert(wperm_ok(sp, i, sptr, i));
        assert(gk[i] == gk[i]);
        let j = gk[i].0;
        let k = gk[i].1;
        assert(ol.contains_key(j) && is_ref(obj(h, j), k));
        assert(oobj_ok(c, oc, h, ol, j));
        assert(obj_ok(obj(h, j)));
        let o = ooff(ol, j) + k;
        assert(o >= 1);
        assert(o * W >= W) by (nonlinear_arith) requires o >= 1, W > 0;
    }
    assert forall|i: int| 0 <= i < g.len() implies #[trigger] wperm_ok(sp, i, sptr, i) && sp[i].is_init()
        && 0 <= gslot(ol, gk, i).0 < oc.no && 0 <= gslot(ol, gk, i).1 < c.pw
        && sp[i].value() == oaddr(oc, gslot(ol, gk, i).0, gslot(ol, gk, i).1) by {
        assert(wperm_ok(sp, i, sptr, i));
        assert(gk[i] == gk[i]);
        let j = gk[i].0;
        assert(ol.contains_key(j) && is_ref(obj(h, j), gk[i].1));
        assert(os(oc, opg(ol, j)) == os(oc, opg(ol, j)));
        assert(oobj_ok(c, oc, h, ol, j));
        assert(obj_ok(obj(h, j)));
    }
}

/// The shadow satisfies `collect_ip`'s heap preconditions wherever the
/// minor heap does (from-space words, finalizer keys and node words).
proof fn lemma_shadow_pre(c: Ctx, h: H, fp: Map<(int, int), PointsTo<usize>>, nodes: Seq<Node>, ncb: int,
                          nm: Map<int, PointsTo<usize>>, nn: int)
    requires mheap_ok(c, h), from_ok(c, h, fp), keys_ok(h, nodes, ncb), nodes.len() == nn,
        forall|q: int| 0 <= q < nn ==> #[trigger] node_in(nm, h, nodes[q], q),
    ensures
        from_ok(c, shadow(c, h), fp), keys_ok(shadow(c, h), nodes, ncb),
        forall|q: int| 0 <= q < nn ==> #[trigger] node_in(nm, shadow(c, h), nodes[q], q),
{
    let h1 = shadow(c, h);
    lemma_shadow_ok(c, h);
    assert forall|j: int, k: int| from(h1, j) && 0 <= k < size(h1, j) implies
        (#[trigger] fp[fkey(h1, j, k)]).is_init() && fp[fkey(h1, j, k)].value() == wval(obj(h1, j), h1.addr, k) by {
        assert(from(h, j) && obj(h1, j) == obj(h, j));
        assert(fkey(h1, j, k) == fkey(h, j, k));
    }
    assert forall|m: int| 0 <= m < ncb && (#[trigger] nodes[m]).key is Ref && from(h1, nodes[m].key->Ref_0)
        implies htag(hdr(obj(h1, nodes[m].key->Ref_0))) == INSTANCE_TAG by {
        assert(obj(h1, nodes[m].key->Ref_0) == obj(h, nodes[m].key->Ref_0));
    }
    assert forall|q: int| 0 <= q < nn implies #[trigger] node_in(nm, h1, nodes[q], q) by {
        assert(node_in(nm, h, nodes[q], q));
    }
}

/// THE MINOR COLLECTION. `c` describes the young pages (from-space), `oc`
/// the old pages; the root array holds the `rlen` real roots and has room
/// up to `rcap`; the slot buffer has `rcap - rlen` words. Returns
/// `(code, tn, st, g, gk)`:
/// - `MINOR_DONE`: `minor_done` for the state `st` (`tn` young pages kept,
///   their new tops in `tused`; the C++ relinks them as old pages);
/// - `MINOR_FULL`: the root buffer filled up; no heap word, root, node,
///   table or mark/line word changed (only the buffer words past the real
///   roots and the slot buffer): run a full collection;
/// - `MINOR_BAD`: the young page table failed `collect_ip`'s checks;
///   nothing changed but the buffers.
pub fn minor_collect(c: &Ctx, m: &MCtx, l: &LCtx, oc: &OCtx, rptr: *mut usize, rlen: usize, rcap: usize, sptr: *mut usize,
                     nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize,
                     Ghost(h): Ghost<H>, Ghost(ol): Ghost<Map<int, (int, int)>>, Ghost(rv): Ghost<Seq<AVal>>, Ghost(nodes): Ghost<Seq<Node>>,
                     Tracked(st): Tracked<&mut St>, Tracked(ro): Tracked<Ro>, Tracked(mtp): Tracked<&Map<int, PointsTo<usize>>>,
                     Tracked(ltp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(mb): Tracked<Map<(int, int), PointsTo<u32>>>,
                     Tracked(lw): Tracked<&mut Map<(int, int), PointsTo<usize>>>, Tracked(nm): Tracked<&mut Map<int, PointsTo<usize>>>,
                     Tracked(tup): Tracked<&mut Map<int, PointsTo<usize>>>,
                     Tracked(otp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(oup): Tracked<&Map<int, PointsTo<usize>>>,
                     Tracked(cdp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>,
                     Tracked(cp): Tracked<&Map<(int, int), PointsTo<u8>>>, Tracked(sp): Tracked<&mut Map<int, PointsTo<usize>>>)
                     -> (r: (usize, usize, Ghost<St>, Ghost<Seq<AVal>>, Ghost<Seq<(int, int)>>))
    requires
        // The young pages and the minor heap (collect_ip's E1 with mheap_ok).
        ctx_ok(*c), ftab_ok(*c, ro.ftp), ctab_ok(*c, ro.ctp), mheap_ok(*c, h), others_rest(h, ol, ro.others),
        from_ok(*c, h, old(st).fp), roots_in(*c, h, old(st).rp, rptr, rv), rv.len() == rlen,
        // The side tables (E3).
        mctx_ok(*c, *m), mtab_ok(*c, *m, *mtp), mperm(*c, *m, mb),
        lctx_ok(*c, *l), ltab_ok(*c, *l, *ltp), lshape(*c, *l, *old(lw)),
        // The finalizer nodes (E4).
        c.map_cid != c.list_cid, keys_ok(h, nodes, ncb as int),
        ncb <= nn, nodes.len() == nn,
        forall|q: int| 0 <= q < ncb ==> (#[trigger] nodes[q]).kind <= KIND_WEAK_QUEUED,
        forall|q: int| ncb <= q < nn ==> (#[trigger] nodes[q]).kind == KIND_VM,
        forall|q: int| 0 <= q < nn ==> slot_ok(*c, h.objs.len() as int, (#[trigger] nodes[q]).key)
            && slot_ok(*c, h.objs.len() as int, nodes[q].lam) && !nodes[q].hid && !nodes[q].zap,
        nodes_mem(*old(nm), nptr, nn as int),
        forall|q: int| 0 <= q < nn ==> #[trigger] node_in(*old(nm), h, nodes[q], q),
        // The new tops (E5).
        c.nf >= 1, tused@.addr + c.nf * W <= usize::MAX,
        forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(*old(tup), p, tused, p),
        // The old pages, the cards, the invariant (E6, E7).
        octx_ok(*c, *oc), otabs_ok(*oc, *otp, *oup, *cdp), old_ok(*c, *oc, h, ol), owords_ok(*c, *oc, h, ol, *old(op)),
        otiled(*c, *oc, h, ol, *old(op)), cshape(*c, *oc, *cp),
        rs_ok(h, rem_bytes(ol, *cp)),
        // The buffers.
        bufcap_ok(old(st).rp, rptr, rlen as int, rcap as int, *old(sp), sptr),
    ensures
        r.0 == MINOR_DONE ==> minor_done(*c, *oc, h, ol, rem_bytes(ol, *cp), r.2@, rptr, rv, r.3@, r.4@, nodes, *final(nm),
                                          ncb as int, nn as int, tused, r.1 as int, *final(op)),
        // The write-back's frame: only the gathered slots changed.
        r.0 == MINOR_DONE ==> forall|key: (int, int)| !gslot_in(ol, r.4@, key) ==> #[trigger] final(op)[key] == old(op)[key],
        // The slot buffer (the glue's keep test with the split rule reads
        // it): the gathered slots' addresses, none 0, then the words as
        // they were before the call.
        r.0 == MINOR_DONE ==> sbuf_post(*c, *oc, ol, r.4@, *old(sp), *final(sp), sptr, rcap - rlen),
        r.0 != MINOR_DONE ==> final(st).fp == old(st).fp && *final(nm) == *old(nm) && *final(op) == *old(op)
            && (forall|i: int| 0 <= i < rlen ==> #[trigger] final(st).rp[i] == old(st).rp[i]),
        r.0 == MINOR_FULL ==> *final(tup) == *old(tup) && *final(lw) == *old(lw),
{
    let ghost rem = rem_bytes(ol, *cp);
    let ghost op0 = *op;
    let ghost sp0 = *sp;
    if !check_ftab(c, Tracked(&ro.ftp)) {
        return (MINOR_BAD, 0, Ghost(*st), Ghost(Seq::empty()), Ghost(Seq::empty()));
    }
    let ghost st0 = *st;
    let (ok, ng, g, gk) = gather(c, oc, rptr, rlen, rcap, sptr, Ghost(h), Ghost(ol), Tracked(&ro.ftp), Tracked(&ro.ctp),
                                 Tracked(otp), Tracked(oup), Tracked(cdp), Tracked(&*op), Tracked(cp), Tracked(&mut st.rp), Tracked(sp));
    if !ok {
        return (MINOR_FULL, 0, Ghost(*st), g, gk);
    }
    let ghost rpg = st.rp;
    let ghost h1 = shadow(*c, h);
    let ghost rv2 = rv + g@;
    proof {
        lemma_shadow_ok(*c, h);
        lemma_shadow_pre(*c, h, st.fp, nodes, ncb as int, *nm, nn as int);
        lemma_ol_inj(*c, *oc, h, ol);
        // The root array: the real roots, then the gathered values.
        lemma_w();
        assert((rlen + ng) * W <= rcap * W) by (nonlinear_arith) requires rlen + ng <= rcap, W > 0;
        assert(roots_in(*c, h1, st.rp, rptr, rv2)) by {
            assert forall|i: int| 0 <= i < rv2.len() implies #[trigger] wperm_ok(st.rp, i, rptr, i) && slot_ok(*c, h1.objs.len() as int, rv2[i]) && st.rp[i].is_init() && st.rp[i].value() == enc(h1.addr, rv2[i]) by {
                if i < rlen {
                    assert(rv2[i] == rv[i]);
                    assert(st.rp[i] == st0.rp[i]);
                    assert(wperm_ok(st0.rp, i, rptr, i));
                } else {
                    let i2 = i - rlen;
                    assert(rv2[i] == g@[i2]);
                    assert(wperm_ok(st.rp, rlen + i2, rptr, rlen + i2));
                    assert(gk@[i2] == gk@[i2]);
                    assert(from(h, g@[i2]->Ref_0));
                }
            }
            assert forall|i: int| 0 <= i < rv2.len() implies #[trigger] slot_ok(*c, h1.objs.len() as int, rv2[i]) by {
                assert(wperm_ok(st.rp, i, rptr, i));
            }
        }
    }
    // The old objects' header permissions join the others for the call.
    let tracked mut ro = ro;
    proof {
        assert(ol.values().subset_of(op.dom())) by {
            assert forall|k: (int, int)| #[trigger] ol.values().contains(k) implies op.dom().contains(k) by {
                let j = choose|j: int| ol.contains_key(j) && ol[j] == k;
                assert(wperm_ok(*op, (ol[j].0, ol[j].1), optr(*c, *oc, ol[j].0), ol[j].1));
            }
        }
        let tracked hdrs = op.tracked_remove_keys(ol.values());
        let tracked oth = Map::<(int, int), PointsTo<usize>>::tracked_map_keys(hdrs, ol);
        ro.others.tracked_union_prefer_right(oth);
    }
    proof {
        assert(others_ok(h1, ro.others)) by {
            assert forall|j: int| 0 <= j < h1.objs.len() && !from(h1, j) implies
                #[trigger] ro.others.contains_key(j) && ro.others[j].ptr()@.addr == h1.addr[j] - 1 by {
                if ol.contains_key(j) {
                    assert(oobj_ok(*c, *oc, h, ol, j));
                    assert(wperm_ok(op0, (ol[j].0, ol[j].1), optr(*c, *oc, ol[j].0), ol[j].1));
                    assert(ro.others[j] == op0[ol[j]]);
                } else {
                    assert(!from(h, j));
                }
            }
        }
    }
    let res = collect_ip(c, m, l, rptr, rlen + ng, nptr, ncb, nn, tused, Ghost(h1), Ghost(rv2), Ghost(nodes),
                         Tracked(&mut *st), Tracked(&ro), Tracked(mtp), Tracked(ltp), Tracked(mb), Tracked(lw), Tracked(nm), Tracked(tup));
    // The headers go back to the old page permissions.
    proof {
        lemma_invert(ol);
        let tracked back = ro.others.tracked_remove_keys(ol.dom());
        let tracked back2 = Map::<int, PointsTo<usize>>::tracked_map_keys(back, ol.invert());
        op.tracked_union_prefer_right(back2);
        assert forall|k: (int, int)| #[trigger] op.dom().contains(k) == op0.dom().contains(k) by {}
        assert forall|k: (int, int)| op.dom().contains(k) implies #[trigger] op[k] == op0[k] by {
            if ol.values().contains(k) {
                let j = ol.invert()[k];
                assert(ol.contains_key(j) && ol[j] == k);
            }
        }
        assert(*op =~= op0);
    }
    match res {
        None => {
            return (MINOR_BAD, 0, Ghost(*st), g, gk);
        },
        Some((tn, mk, pl)) => {
            let ghost sti = ip_st(*c, h1, mk@, pl@, st.fp, st.rp, *tup, tn as int);
            proof {
                lemma_minor_post(*c, h, rem, g@, gk@, sti, rptr, rv, nodes, *nm, ncb as int, nn as int, tused, tn as int);
                lemma_sbuf(*c, *oc, h, ol, rem, rpg, rptr, rlen as int, *sp, sptr, g@, gk@);
                assert(ng * W <= (rcap - rlen) * W) by (nonlinear_arith) requires ng <= rcap - rlen, W > 0;
                assert(sti.rp == st.rp);
                assert forall|i: int| 0 <= i < ng implies #[trigger] wperm_ok(st.rp, rlen + i, rptr, rlen + i) && st.rp[rlen + i].is_init()
                    && st.rp[rlen + i].value() == enc(sti.addr2, g@[i]) by {
                    assert(wperm_ok(sti.rp, rv.len() + i, rptr, rv.len() + i));
                }
            }
            let ghost op1 = *op;
            scatter(c, oc, rptr, rlen, sptr, ng, Ghost(ol), Ghost(gk@), Tracked(&st.rp), Tracked(&*sp), Tracked(op));
            proof {
                assert(op1 == op0);
                assert forall|i: int| 0 <= i < gk@.len() implies #[trigger] st.rp[rlen + i].value() == enc(sti.addr2, g@[i]) by {
                    assert(wperm_ok(st.rp, rlen + i, rptr, rlen + i));
                }
                lemma_old_words(*c, *oc, h, ol, op0, *op, rem, g@, gk@, st.rp, rlen as int, sti.addr2);
                assert(minor_done(*c, *oc, h, ol, rem, sti, rptr, rv, g@, gk@, nodes, *nm, ncb as int, nn as int, tused, tn as int, *op));
                assert(sbuf_post(*c, *oc, ol, gk@, sp0, *sp, sptr, rcap - rlen));
            }
            (MINOR_DONE, tn, Ghost(sti), g, gk)
        },
    }
}

} // verus!
verus! {

/// The inverse of an injective map.
pub proof fn lemma_invert(m: Map<int, (int, int)>)
    requires forall|a: int, b: int| m.contains_key(a) && m.contains_key(b) && a != b ==> #[trigger] m[a] != #[trigger] m[b],
    ensures
        forall|j: int| #[trigger] m.contains_key(j) ==> m.invert().contains_key(m[j]) && m.invert()[m[j]] == j,
        forall|k: (int, int)| #[trigger] m.invert().contains_key(k) ==> m.contains_key(m.invert()[k]) && m[m.invert()[k]] == k,
        forall|k: (int, int)| #[trigger] m.invert().contains_key(k) == m.values().contains(k),
{
    assert forall|j: int| #[trigger] m.contains_key(j) implies m.invert().contains_key(m[j]) && m.invert()[m[j]] == j by {
        assert(m.contains_pair(j, m[j]));
        let k = m.invert()[m[j]];
        assert(m.contains_pair(k, m[j]));
    }
    assert forall|k: (int, int)| #[trigger] m.invert().contains_key(k) implies m.contains_key(m.invert()[k]) && m[m.invert()[k]] == k by {
        let j = m.invert()[k];
        assert(m.contains_value(k));
        let j0 = choose|j0: int| m.contains_pair(j0, k);
        assert(m.contains_pair(j, k));
    }
    assert forall|k: (int, int)| #[trigger] m.invert().contains_key(k) == m.values().contains(k) by {
        if m.values().contains(k) {
            let j0 = choose|j0: int| m.contains_key(j0) && m[j0] == k;
            assert(m.contains_pair(j0, k));
        }
    }
}

} // verus!
