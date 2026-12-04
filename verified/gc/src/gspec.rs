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

//! A minor collection is a collection of the spec, from the core's state
//! before it (GENERATIONAL.md, stage B''; verified with the spec and core
//! crates, `toit_gc_bridge`).
//!
//! `minor_collect`'s statement describes weak processing on the shadow
//! heap (`gen::shadow`: old-to-young references cut). Its spec
//! counterpart is the shadow state `sstate`: every young reference in an
//! old object's values replaced by null. The shadow state is in the VM's
//! layout for the shadow heap (`lemma_struct_shadow`), so the existing
//! `bridge::lemma_fin_rep_w` takes the shadow's weak processing to the
//! spec (`zapped` from the shadow state). Restoring the old objects
//! (`fin_state_w` of the real state: weak processing changes young objects
//! only) gives the real state after weak processing; its `zapped` from the
//! real state follows because a backing chain that ends in a young array
//! in the shadow state consists of young objects (`lemma_backing_unshadow`).
//! `theorem_minor_collection` composes this with the minor bridge
//! (`gbridge::lemma_bridge_minor`) and the core's `gcbridge::lemma_collected`.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::cheney::*;
use crate::statement::*;
use crate::fin::*;
use crate::weak::*;
use crate::inplace::ip_collected;
use crate::icollect::ip_done;
use crate::bridge::*;
use crate::gen::*;
use crate::gscan::*;
use crate::gmin::*;
use crate::gbridge::*;
use toit_spec::types::{Value, HeapObj, Body};
use toit_spec::v2::types::{State2, Program2};
use toit_spec::v2::gc::{obj_vals, zapped, collection, renamed, gc_steps, gc_chain, is_map, weak_change, backing_array,
                        zapped_elems, inst_field, reset_map};
use toit_spec::v2::spec::null2;
use toit_verified_core::abs::{obj_model_ok, heap_model_ok, encodable, enc_seq};
use toit_verified_core::view::is_word;
use toit_verified_core::gcbridge;

verus! {

// ---------------------------------------------------------------------------
// The shadow state.

/// A young value: a reference to a from-space object of `h`.
pub open spec fn yval(h: H, v: Value) -> bool {
    v is Obj && from(h, v->Obj_0 as int)
}

/// A value as an old object of the shadow holds it: young references are
/// null.
pub open spec fn sval(ap: Program2, h: H, v: Value) -> Value {
    if yval(h, v) { null2(ap) } else { v }
}

pub open spec fn svals(ap: Program2, h: H, vs: Seq<Value>) -> Seq<Value> {
    Seq::new(vs.len(), |j: int| sval(ap, h, vs[j]))
}

/// An object's values shadowed (`gen::shadow_obj` in the spec).
pub open spec fn sobj(ap: Program2, h: H, o: HeapObj) -> HeapObj {
    HeapObj {
        body: match o.body {
            Body::Instance(f) => Body::Instance(svals(ap, h, f)),
            Body::Array(e) => Body::Array(svals(ap, h, e)),
            Body::Stack(w, t) => Body::Stack(svals(ap, h, w), t),
            Body::Stack2(w, fr, b) => Body::Stack2(svals(ap, h, w), fr, b),
            _ => o.body,
        },
        ..o
    }
}

/// The spec heap of the shadow (`gen::shadow`): young objects as they are,
/// old ones shadowed.
pub open spec fn sheap(ap: Program2, h: H, sh: Seq<HeapObj>) -> Seq<HeapObj> {
    Seq::new(sh.len(), |i: int| if from(h, i) { sh[i] } else { sobj(ap, h, sh[i]) })
}

pub open spec fn sstate(ap: Program2, h: H, s: State2) -> State2 {
    State2 { heap: sheap(ap, h, s.heap), ..s }
}

/// The shadowed word of a word: young references are the null object.
pub open spec fn sword(c: Ctx, h: H, w: AVal) -> AVal {
    if yref(h, w) { AVal::Ref(c.nullid@) } else { w }
}

/// A shadowed object's words: every word in range is its shadowed word
/// (words outside the reference slots are raw).
proof fn lemma_shadow_words(c: Ctx, h: H, a: AObj)
    requires obj_ok(a),
    ensures
        shadow_obj(c, h, a).words.len() == a.words.len(),
        forall|k: int| 0 <= k < a.words.len() ==> #[trigger] shadow_obj(c, h, a).words[k] == sword(c, h, a.words[k]),
{
    let a2 = shadow_obj(c, h, a);
    assert forall|k: int| 0 <= k < a.words.len() implies #[trigger] a2.words[k] == sword(c, h, a.words[k]) by {
        if !(lay(a).lo <= k < lay(a).hi) {
            assert(a.words[k] is Raw);
        }
    }
}

/// A shadowed object in the VM's layout is the shadowed spec object.
pub proof fn lemma_struct_shadow(ap: Program2, cb: Seq<u16>, c: Ctx, h: H, o: HeapObj, a: AObj, addr: Seq<usize>)
    requires
        obj_struct(o, a, cb), obj_ok(a), obj_model_ok(o, cb, addr),
        null2(ap) == Value::Obj(c.nullid@ as usize), 0 <= c.nullid@ < addr.len(), addr.len() < 0x4000_0000,
    ensures
        obj_struct(sobj(ap, h, o), shadow_obj(c, h, a), cb),
        obj_model_ok(sobj(ap, h, o), cb, addr),
{
    let a2 = shadow_obj(c, h, a);
    let o2 = sobj(ap, h, o);
    lemma_shadow_obj(c, h, a);
    lemma_shadow_words(c, h, a);
    lemma_struct_words(o, a, cb, addr.len() as int, addr);
    assert(aval(null2(ap)) == AVal::Ref(c.nullid@));
    assert forall|v: Value| #[trigger] aval(sval(ap, h, v)) == sword(c, h, aval(v)) by {}
    assert(a2.words[0] == a.words[0]) by { assert(is_word(o, 0)); }
    match o.body {
        Body::Instance(f) => {
            assert forall|i: int| 0 <= i < f.len() implies #[trigger] a2.words[1 + i] == aval(svals(ap, h, f)[i]) by {
                assert(is_word(o, 1 + i));
                assert(a.words[1 + i] == aval(f[i]));
            }
            assert forall|i: int| 0 <= i < f.len() implies #[trigger] encodable(addr, svals(ap, h, f)[i]) by {
                assert(encodable(addr, f[i]));
            }
        },
        Body::Array(e) => {
            assert(is_word(o, 1));
            assert(a2.words[1] == a.words[1]);
            assert forall|i: int| 0 <= i < e.len() implies #[trigger] a2.words[2 + i] == aval(svals(ap, h, e)[i]) by {
                assert(is_word(o, 2 + i));
                assert(a.words[2 + i] == aval(e[i]));
            }
            assert forall|i: int| 0 <= i < e.len() implies #[trigger] encodable(addr, svals(ap, h, e)[i]) by {
                assert(encodable(addr, e[i]));
            }
        },
        Body::Double(_) | Body::LargeInt(_) => {
            assert forall|j: int| 0 <= j < VALUE_WORDS implies
                #[trigger] a2.words[1 + j] == AVal::Raw(toit_verified_core::view::value_word(toit_verified_core::view::value64(o2), j)) by {
                assert(is_word(o, 1 + j));
            }
        },
        Body::Stack(w, _) => {
            let w2 = svals(ap, h, w);
            assert forall|j: int| 0 <= j < w2.len() && (#[trigger] w2[j]) is Obj implies
                exists|k: int| is_ref(a2, k) && #[trigger] a2.words[k] == AVal::Ref(w2[j]->Obj_0 as int) by {
                assert(aval(w2[j]) == sword(c, h, aval(w[j])));
                if w[j] is Obj {
                    let k = choose|k: int| is_ref(a, k) && #[trigger] a.words[k] == AVal::Ref(w[j]->Obj_0 as int);
                    assert(a2.words[k] == sword(c, h, a.words[k]));
                } else {
                    assert(yval(h, w[j]) == false);
                }
            }
        },
        Body::Stack2(w, _, _) => {
            let w2 = svals(ap, h, w);
            assert forall|j: int| 0 <= j < w2.len() && (#[trigger] w2[j]) is Obj implies
                exists|k: int| is_ref(a2, k) && #[trigger] a2.words[k] == AVal::Ref(w2[j]->Obj_0 as int) by {
                assert(aval(w2[j]) == sword(c, h, aval(w[j])));
                if w[j] is Obj {
                    let k = choose|k: int| is_ref(a, k) && #[trigger] a.words[k] == AVal::Ref(w[j]->Obj_0 as int);
                    assert(a2.words[k] == sword(c, h, a.words[k]));
                } else {
                    assert(yval(h, w[j]) == false);
                }
            }
        },
        _ => {},
    }
}

/// The shadow state is in the VM's layout for the shadow heap, and the
/// core's heap model.
pub proof fn lemma_sstate(ap: Program2, cb: Seq<u16>, c: Ctx, h: H, s: State2)
    requires
        mheap_ok(c, h), h.objs.len() == s.heap.len(),
        forall|i: int| 0 <= i < s.heap.len() ==> #[trigger] obj_struct(s.heap[i], h.objs[i], cb),
        heap_model_ok(s.heap, h.addr, cb),
        null2(ap) == Value::Obj(c.nullid@ as usize),
    ensures ({
        let ss = sstate(ap, h, s);
        &&& ss.heap.len() == s.heap.len()
        &&& forall|i: int| 0 <= i < s.heap.len() ==> #[trigger] obj_struct(ss.heap[i], shadow(c, h).objs[i], cb)
        &&& heap_model_ok(ss.heap, h.addr, cb)
        &&& forall|i: int| 0 <= i < s.heap.len() ==> (#[trigger] ss.heap[i]).ro == s.heap[i].ro
        &&& forall|i: int| 0 <= i < s.heap.len() && #[trigger] from(h, i) ==> ss.heap[i] == s.heap[i]
    }),
{
    let ss = sstate(ap, h, s);
    let n = s.heap.len() as int;
    assert forall|i: int| 0 <= i < n implies #[trigger] obj_struct(ss.heap[i], shadow(c, h).objs[i], cb)
        && obj_model_ok(ss.heap[i], cb, h.addr) by {
        assert(obj_ok(obj(h, i)));
        assert(obj_model_ok(s.heap[i], cb, h.addr));
        if !from(h, i) {
            lemma_struct_shadow(ap, cb, c, h, s.heap[i], h.objs[i], h.addr);
        } else {
            assert(ss.heap[i] == s.heap[i] && shadow(c, h).objs[i] == h.objs[i]);
        }
    }
    assert forall|i: int| 0 <= i < n implies (#[trigger] ss.heap[i]).ro == s.heap[i].ro
        && (from(h, i) ==> ss.heap[i] == s.heap[i]) by {}
    assert forall|i: int| 0 <= i < n implies #[trigger] obj_model_ok(ss.heap[i], cb, h.addr) by {
        assert(obj_struct(ss.heap[i], shadow(c, h).objs[i], cb));
    }
    assert(toit_verified_core::abs::addrs_ok(s.heap, h.addr));
    assert(toit_verified_core::abs::addrs_ok(ss.heap, h.addr));
    assert(ss.heap.len() == s.heap.len());
    assert(heap_model_ok(ss.heap, h.addr, cb));
    assert(forall|i: int| 0 <= i < s.heap.len() ==> #[trigger] obj_struct(ss.heap[i], shadow(c, h).objs[i], cb));
}

// ---------------------------------------------------------------------------
// Weak processing of the shadow state and of the real state.

/// An old object of the shadow state holds no young value.
proof fn lemma_sobj_old(ap: Program2, h: H, sh: Seq<HeapObj>, x: int)
    requires 0 <= x < sh.len(), !from(h, x), !yval(h, null2(ap)),
    ensures
        forall|j: int| 0 <= j < obj_vals(sheap(ap, h, sh)[x]).len() ==> !yval(h, #[trigger] obj_vals(sheap(ap, h, sh)[x])[j]),
        sheap(ap, h, sh)[x].body is Instance ==> obj_vals(sheap(ap, h, sh)[x]) == sheap(ap, h, sh)[x].body->Instance_0,
        sheap(ap, h, sh)[x].body is Array ==> obj_vals(sheap(ap, h, sh)[x]) == sheap(ap, h, sh)[x].body->Array_0,
{
}

/// A backing chain of the shadow state that ends in a young array is one
/// of the real state: each object on it holds a young reference (the next
/// object is young), so it is young, hence the same object in both.
pub proof fn lemma_backing_unshadow(ap: Program2, h: H, sh: Seq<HeapObj>, m: int, a: int)
    requires
        from(h, a), !yval(h, null2(ap)), sh.len() < 0x4000_0000,
        backing_array(ap, sheap(ap, h, sh), m, a),
    ensures backing_array(ap, sh, m, a),
{
    let ss = sheap(ap, h, sh);
    let lc = toit_spec::spec_common::builtin(toit_spec::v2::types::p1(ap), toit_spec::spec_common::LIST_CLASS);
    let lac = toit_spec::spec_common::builtin(toit_spec::v2::types::p1(ap), toit_spec::spec_common::LARGE_ARRAY_CLASS);
    let v3 = ss[m].body->Instance_0[toit_spec::v2::gc::MAP_BACKING_INDEX];
    let arr = inst_field(ss, v3, lc, toit_spec::v2::gc::LIST_ARRAY_INDEX)->Some_0;
    let l = v3->Obj_0 as int;
    let ya = Value::Obj(a as usize);
    assert(yval(h, ya));
    if arr == ya {
        if !from(h, l) { lemma_sobj_old(ap, h, sh, l); assert(obj_vals(ss[l])[0] == arr); }
        if !from(h, m) { lemma_sobj_old(ap, h, sh, m); assert(obj_vals(ss[m])[3] == v3); }
        assert(ss[m] == sh[m] && ss[l] == sh[l]);
    } else {
        let la = arr->Obj_0 as int;
        let vid = inst_field(ss, arr, lac, toit_spec::v2::gc::LARGE_ARRAY_VECTOR_INDEX)->Some_0->Obj_0 as int;
        let e = ss[vid].body->Array_0;
        assert(e.contains(ya));
        let q = choose|q: int| 0 <= q < e.len() && e[q] == ya;
        if !from(h, vid) { lemma_sobj_old(ap, h, sh, vid); assert(obj_vals(ss[vid])[q] == ya); }
        if !from(h, la) { lemma_sobj_old(ap, h, sh, la); assert(obj_vals(ss[la])[1] == Value::Obj(vid as usize)); }
        if !from(h, l) { lemma_sobj_old(ap, h, sh, l); assert(obj_vals(ss[l])[0] == arr); }
        if !from(h, m) { lemma_sobj_old(ap, h, sh, m); assert(obj_vals(ss[m])[3] == v3); }
        assert(ss[m] == sh[m] && ss[l] == sh[l] && ss[la] == sh[la] && ss[vid] == sh[vid]);
    }
}

/// Weak processing transfers from the shadow state to the real state:
/// with the old objects restored (the real state's `fin_state_w`: the
/// shadow's weak processing changed young objects only), `zapped` holds
/// from the real state.
pub proof fn lemma_zapped_restore(ap: Program2, c: Ctx, h: H, h1: H, hf: H, s: State2)
    requires
        zapped(ap, sstate(ap, h, s), fin_state_w(ap, c, sstate(ap, h, s), h1, hf)),
        forall|x: int| 0 <= x < s.heap.len() && !from(h, x) ==> #[trigger] obj(hf, x) == obj(h1, x),
        !yval(h, null2(ap)), s.heap.len() < 0x4000_0000,
    ensures ({
        let s1 = fin_state_w(ap, c, s, h1, hf);
        &&& zapped(ap, s, s1)
        &&& forall|i: int| 0 <= i < s.heap.len() && !from(h, i) ==> #[trigger] s1.heap[i] == s.heap[i]
        &&& forall|i: int| 0 <= i < s.heap.len() && from(h, i) ==>
                #[trigger] s1.heap[i] == fin_state_w(ap, c, sstate(ap, h, s), h1, hf).heap[i]
    }),
{
    let ss = sstate(ap, h, s);
    let s1p = fin_state_w(ap, c, ss, h1, hf);
    let s1 = fin_state_w(ap, c, s, h1, hf);
    let n = s.heap.len() as int;
    assert forall|i: int| 0 <= i < n implies #[trigger] weak_change(ap, s.heap, i, s1.heap[i])
        && (!from(h, i) ==> s1.heap[i] == s.heap[i]) && (from(h, i) ==> s1.heap[i] == s1p.heap[i]) by {
        if from(h, i) {
            assert(ss.heap[i] == s.heap[i]);
            assert(s1.heap[i] == s1p.heap[i]);
            assert(weak_change(ap, ss.heap, i, s1p.heap[i]));
            let o = s.heap[i];
            let o2 = s1.heap[i];
            if !(o2 == o) && !(is_map(ap, o) && o2 == reset_map(ap, o)) {
                let m = choose|m: int| #[trigger] backing_array(ap, ss.heap, m, i);
                lemma_backing_unshadow(ap, h, s.heap, m, i);
                let e = o.body->Array_0;
                let e2 = o2.body->Array_0;
                assert(zapped_elems(ap, ss.heap, e, e2));
                assert forall|j: int| 0 <= j < e.len() implies {
                    ||| #[trigger] e2[j] == e[j]
                    ||| j % 2 == 1 && e2[j] == null2(ap) && match e[j] {
                            Value::Obj(id) => (id as int) < s.heap.len()
                                && s.heap[id as int].class_id as int != toit_spec::spec_common::builtin(toit_spec::v2::types::p1(ap), toit_spec::spec_common::TOMBSTONE_CLASS),
                            _ => false,
                        }
                } by {
                    if e[j] is Obj && (e[j]->Obj_0 as int) < s.heap.len() {
                        assert(ss.heap[e[j]->Obj_0 as int].class_id == s.heap[e[j]->Obj_0 as int].class_id);
                    }
                }
                assert(zapped_elems(ap, s.heap, e, e2));
            }
        } else {
            assert(obj(hf, i) == obj(h1, i));
        }
    }
    assert(s1 == (State2 { heap: s1.heap, ..s }));
}

/// The shadow's weak processing, taken to the real state: the real state
/// after weak processing (`fin_state_w` of the real state against the
/// shadow) is `zapped` from it and represented by the minor heap after
/// weak processing (`gmin::unshadow`).
pub proof fn lemma_minor_weak(ap: Program2, cb: Seq<u16>, s: State2, c: Ctx, h: H, hs: H, hw: H, hf: H, st: St, rv: Seq<AVal>,
                              nodes: Seq<Node>, nodes2: Seq<Node>, nodesw: Seq<Node>, nm: Map<int, PointsTo<usize>>,
                              ncb: int, nn: int, main: Set<int>)
    requires
        mheap_ok(c, h), heap_ok(c, hs), heap_ok(c, hw), heap_ok(c, hf),
        hide_ok(c, shadow(c, h), hs, nodes, nodes2, ncb), weak_ok(c, hs, hw, nodes2, nodesw, ncb),
        fin_done(c, hw, hf, st, rv, nodesw, nm, ncb, nn, main),
        nodesw.len() == nodes.len(),
        forall|m: int| 0 <= m < nodes.len() ==> (#[trigger] nodesw[m]).key == nodes[m].key && nodesw[m].kind == nodes[m].kind,
        keys_ok(h, nodes, ncb), c.map_cid != c.list_cid, 0 <= ncb <= nodes.len(),
        h.objs.len() == s.heap.len(),
        forall|i: int| 0 <= i < s.heap.len() ==> #[trigger] obj_struct(s.heap[i], h.objs[i], cb),
        heap_model_ok(s.heap, h.addr, cb),
        null2(ap) == Value::Obj(c.nullid@ as usize),
        forall|i: int| 0 <= i < s.heap.len() && #[trigger] from(h, i) ==> !s.heap[i].ro,
        weak_keys_maps(ap, s, h, nodes, ncb), cids_ok(ap, c),
    ensures ({
        let s1 = fin_state_w(ap, c, s, shadow(c, h), hf);
        let hm = unshadow(h, hf);
        &&& zapped(ap, s, s1)
        &&& rep(s1.heap, hm, cb)
        &&& heap_model_ok(s1.heap, hm.addr, cb)
        &&& after_ok(c, h, hm)
        &&& forall|i: int| 0 <= i < s.heap.len() ==> (#[trigger] s1.heap[i]).ro == s.heap[i].ro
        &&& forall|i: int| 0 <= i < s.heap.len() && !from(h, i) ==> #[trigger] s1.heap[i] == s.heap[i]
    }),
{
    let h1 = shadow(c, h);
    let ss = sstate(ap, h, s);
    let n = s.heap.len() as int;
    lemma_shadow_ok(c, h);
    lemma_sstate(ap, cb, c, h, s);
    assert(keys_ok(h1, nodes, ncb)) by {
        assert forall|m: int| 0 <= m < ncb && (#[trigger] nodes[m]).key is Ref && from(h1, nodes[m].key->Ref_0)
            implies htag(hdr(obj(h1, nodes[m].key->Ref_0))) == INSTANCE_TAG by {
            assert(obj(h1, nodes[m].key->Ref_0) == obj(h, nodes[m].key->Ref_0));
        }
    }
    assert(weak_keys_maps(ap, ss, h1, nodes, ncb)) by {
        assert forall|m: int| 0 <= m < ncb && (#[trigger] nodes[m]).kind != KIND_TOIT && nodes[m].key is Ref
            && from(h1, nodes[m].key->Ref_0) implies is_map(ap, ss.heap[nodes[m].key->Ref_0]) by {
            assert(from(h, nodes[m].key->Ref_0));
        }
    }
    assert forall|i: int| 0 <= i < ss.heap.len() && #[trigger] from(h1, i) implies !ss.heap[i].ro by {
        assert(from(h, i));
    }
    lemma_fin_rep_w(ap, cb, ss, c, h1, hs, hw, hf, st, rv, nodes, nodes2, nodesw, nm, ncb, nn, main);
    lemma_weak_young(c, h1, hs, nodes, nodes2, hw, nodesw, hf, st, rv, nm, ncb, nn, main);
    assert forall|x: int| 0 <= x < h.objs.len() && !from(h, x) implies #[trigger] obj(hf, x) == obj(shadow(c, h), x) by {
        assert(!from(h1, x));
    }
    lemma_unshadow(c, h, hf);
    assert(c.nullid@ < h.objs.len() && !from(h, c.nullid@));
    assert(!yval(h, null2(ap)));
    assert(toit_verified_core::abs::addrs_ok(s.heap, h.addr));
    lemma_zapped_restore(ap, c, h, h1, hf, s);
    let s1p = fin_state_w(ap, c, ss, h1, hf);
    let s1 = fin_state_w(ap, c, s, h1, hf);
    let hm = unshadow(h, hf);
    assert forall|i: int| 0 <= i < n implies #[trigger] obj_rep(s1.heap[i], hm.objs[i], cb, n)
        && obj_model_ok(s1.heap[i], cb, h.addr) && s1.heap[i].ro == s.heap[i].ro by {
        if from(h, i) {
            assert(s1.heap[i] == s1p.heap[i] && hm.objs[i] == hf.objs[i]);
            assert(obj_rep(s1p.heap[i], hf.objs[i], cb, n));
            assert(obj_model_ok(s1p.heap[i], cb, hf.addr));
            assert(s1p.heap[i].ro == ss.heap[i].ro);
        } else {
            assert(s1.heap[i] == s.heap[i] && hm.objs[i] == h.objs[i]);
            assert(obj_ok(obj(h, i)));
            assert(obj_model_ok(s.heap[i], cb, h.addr));
            lemma_struct_words(s.heap[i], h.objs[i], cb, n, h.addr);
        }
    }
    assert(toit_verified_core::abs::addrs_ok(s1.heap, hm.addr));
}

// ---------------------------------------------------------------------------
// The minor statement for the chain `ip_done` names.

/// `gmin::lemma_minor_post` for given witnesses of `ip_done`: the minor
/// statement holds for the minor heap after weak processing,
/// `unshadow(h, hf)`.
pub proof fn lemma_minor_objs_at(c: Ctx, h: H, rem: spec_fn(int) -> bool, g: Seq<AVal>, gk: Seq<(int, int)>, st: St,
                                 rptr: *mut usize, rv: Seq<AVal>, nodes: Seq<Node>, hs: H, nodes2: Seq<Node>, hw: H,
                                 nodesw: Seq<Node>, hf: H, main: Set<int>, nm: Map<int, PointsTo<usize>>,
                                 ncb: int, nn: int, tused: *mut usize, tn: int)
    requires
        mheap_ok(c, h), rs_ok(h, rem), gathered(h, rem, g, gk),
        hide_ok(c, shadow(c, h), hs, nodes, nodes2, ncb), weak_ok(c, hs, hw, nodes2, nodesw, ncb), heap_ok(c, hf),
        ip_collected(c, hf, st, rptr, rv + g, fin_roots(rv + g, nodesw), tused, tn),
        fin_done(c, hw, hf, st, rv + g, nodesw, nm, ncb, nn, main),
        0 <= ncb <= nodes.len(),
    ensures
        minor_objs(unshadow(h, hf), rem, st, rptr, rv, fin_roots(rv, nodesw)),
        after_ok(c, h, unshadow(h, hf)),
{
    let h1 = shadow(c, h);
    let rv2 = rv + g;
    lemma_shadow_ok(c, h);
    lemma_weak_young(c, h1, hs, nodes, nodes2, hw, nodesw, hf, st, rv2, nm, ncb, nn, main);
    assert forall|x: int| 0 <= x < h.objs.len() && !from(h, x) implies #[trigger] obj(hf, x) == obj(shadow(c, h), x) by {
        assert(!from(h1, x));
    }
    lemma_unshadow(c, h, hf);
    let hm = unshadow(h, hf);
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
}

/// `bridge::lemma_roots_core_live` for the minor statement: with the C++
/// roots starting with the running task and the globals, the state's
/// values survive (the running stack's values through the task's stack
/// field and the minor statement's closure).
pub proof fn lemma_roots_minor_live(ap: Program2, cb: Seq<u16>, s: State2, h: H, rem: spec_fn(int) -> bool, st: St,
                                    rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>)
    requires
        minor_objs(h, rem, st, rptr, rv, rvp),
        roots_core(s, rv),
        toit_spec::v2::sound::running_ok(ap, s),
        h.objs.len() == saved(s).heap.len(),
        obj_rep(saved(s).heap[s.task as int], h.objs[s.task as int], cb, h.objs.len() as int),
        obj_rep(saved(s).heap[running_stack(s)], h.objs[running_stack(s)], cb, h.objs.len() as int),
    ensures state_live(s, h, st),
{
    let sh = saved(s).heap;
    let t = s.task as int;
    let sid = running_stack(s);
    let f = s.heap[t].body->Instance_0;
    assert(toit_spec::v2::sound::stack_ref(s.heap, f[0]));
    assert(sid != t);
    assert(wperm_ok(st.rp, 0, rptr, 0));
    assert(val_live(h, st, AVal::Ref(t)));
    assert forall|j: int| 0 <= j < s.globals.len() && (#[trigger] s.globals[j]) is Obj implies val_live(h, st, aval(s.globals[j])) by {
        assert(wperm_ok(st.rp, 1 + j, rptr, 1 + j));
    }
    assert(sh[t] == s.heap[t]);
    assert(obj_vals(sh[t])[0] == Value::Obj(sid as usize));
    let k0 = choose|k: int| is_ref(h.objs[t], k) && #[trigger] h.objs[t].words[k] == AVal::Ref(obj_vals(sh[t])[0]->Obj_0 as int);
    assert(live(h, st, t));
    assert(val_live(h, st, obj(h, t).words[k0]));
    assert(live(h, st, sid));
    assert(sh[sid].body == Body::Stack2(s.stack, s.frames, s.bci));
    assert forall|j: int| 0 <= j < s.stack.len() && (#[trigger] s.stack[j]) is Obj implies val_live(h, st, aval(s.stack[j])) by {
        assert(obj_vals(sh[sid])[j] == s.stack[j]);
        let k = choose|k: int| is_ref(h.objs[sid], k) && #[trigger] h.objs[sid].words[k] == AVal::Ref(obj_vals(sh[sid])[j]->Obj_0 as int);
        assert(val_live(h, st, obj(h, sid).words[k]));
    }
}

// ---------------------------------------------------------------------------
// The theorem.

/// The real state after weak processing for the chain `ip_done` names,
/// with what the minor bridge asks of it.
proof fn lemma_minor_s1(ap: Program2, cb: Seq<u16>, s: State2, n0: int, c: Ctx, h: H, rem: spec_fn(int) -> bool,
                        g: Seq<AVal>, gk: Seq<(int, int)>, st: St, rptr: *mut usize, rv: Seq<AVal>,
                        nodes: Seq<Node>, hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>,
                        nm: Map<int, PointsTo<usize>>, ncb: int, nn: int, tused: *mut usize, tn: int)
    requires
        mheap_ok(c, h), rs_ok(h, rem), gathered(h, rem, g, gk), keys_ok(h, nodes, ncb), c.map_cid != c.list_cid,
        0 <= ncb <= nn, nodes.len() == nn,
        hide_ok(c, shadow(c, h), hs, nodes, nodes2, ncb), weak_ok(c, hs, hw, nodes2, nodesw, ncb),
        heap_ok(c, hs), heap_ok(c, hw), heap_ok(c, hf),
        ip_collected(c, hf, st, rptr, rv + g, fin_roots(rv + g, nodesw), tused, tn),
        fin_done(c, hw, hf, st, rv + g, nodesw, nm, ncb, nn, main),
        nodesw.len() == nn,
        forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].kind == nodes[q].kind,
        toit_spec::v2::sound::running_ok(ap, s), roots_core(s, rv),
        h.objs.len() == s.heap.len(),
        forall|i: int| 0 <= i < s.heap.len() ==> #[trigger] obj_struct(saved(s).heap[i], h.objs[i], cb),
        heap_model_ok(s.heap, h.addr, cb),
        0 <= n0 <= s.heap.len(),
        forall|i: int| 0 <= i < s.heap.len() ==> (#[trigger] s.heap[i].ro <==> i < n0),
        forall|i: int| 0 <= i < s.heap.len() && #[trigger] from(h, i) ==> i >= n0,
        null2(ap) == Value::Obj(c.nullid@ as usize),
        weak_keys_maps(ap, saved(s), h, nodes, ncb), cids_ok(ap, c),
    ensures ({
        let s1 = fin_state_w(ap, c, saved(s), shadow(c, h), hf);
        let hm = unshadow(h, hf);
        &&& zapped(ap, saved(s), s1)
        &&& mheap_ok(c, hm)
        &&& minor_objs(hm, rem, st, rptr, rv, fin_roots(rv, nodesw))
        &&& rep(s1.heap, hm, cb)
        &&& heap_model_ok(s1.heap, hm.addr, cb)
        &&& forall|i: int| 0 <= i < s1.heap.len() ==> (#[trigger] s1.heap[i].ro <==> i < n0)
        &&& forall|i: int| 0 <= i < s1.heap.len() && #[trigger] from(hm, i) ==> i >= n0
        &&& forall|i: int| 0 <= i < s.heap.len() ==> (#[trigger] s1.heap[i]).ro == s.heap[i].ro
        &&& forall|i: int| 0 <= i < s.heap.len() && !from(h, i) ==> #[trigger] s1.heap[i] == saved(s).heap[i]
        &&& state_live(s1, hm, st)
        &&& live_seq(hm, st) == live_seq(h, st)
    }),
{
    let s0 = saved(s);
    let t = s.task as int;
    let sid = running_stack(s);
    lemma_saved_model(ap, s, h.addr, cb);
    assert forall|i: int| 0 <= i < s0.heap.len() && #[trigger] from(h, i) implies !s0.heap[i].ro by {
        assert(s0.heap[i].ro == s.heap[i].ro);
    }
    lemma_minor_weak(ap, cb, s0, c, h, hs, hw, hf, st, rv + g, nodes, nodes2, nodesw, nm, ncb, nn, main);
    lemma_minor_objs_at(c, h, rem, g, gk, st, rptr, rv, nodes, hs, nodes2, hw, nodesw, hf, main, nm, ncb, nn, tused, tn);
    let s1 = fin_state_w(ap, c, s0, shadow(c, h), hf);
    let hm = unshadow(h, hf);
    let n = s.heap.len() as int;
    // The task and its stack object are neither maps nor arrays: unchanged.
    assert(!is_map(ap, s0.heap[t]));
    assert(s0.heap[sid].body is Stack2);
    assert(s1.heap[t] == s0.heap[t] && s1.heap[sid] == s0.heap[sid]);
    assert(obj_rep(s1.heap[t], hm.objs[t], cb, n));
    assert(obj_rep(s1.heap[sid], hm.objs[sid], cb, n));
    lemma_roots_minor_live(ap, cb, s, hm, rem, st, rptr, rv, fin_roots(rv, nodesw));
    assert(state_live(s1, hm, st));
    assert forall|i: int| 0 <= i < s1.heap.len() implies (#[trigger] s1.heap[i].ro <==> i < n0) by {
        assert(s1.heap[i].ro == s0.heap[i].ro && s0.heap[i].ro == s.heap[i].ro);
    }
    assert forall|i: int| 0 <= i < s1.heap.len() && #[trigger] from(hm, i) implies i >= n0 by {
        assert(from(h, i));
    }
    assert forall|i: int| 0 <= i < s.heap.len() implies (#[trigger] s1.heap[i]).ro == s.heap[i].ro by {
        assert(s0.heap[i].ro == s.heap[i].ro);
    }
    assert(live_seq(hm, st) =~= live_seq(h, st));
}

/// The spec collection for the real state after weak processing: the minor
/// bridge (`gbridge::lemma_bridge_minor`) and the core's renumbering
/// (`gcbridge::lemma_collected`), as in `gbridge::lemma_spec_minor`.
proof fn lemma_minor_final(ap: Program2, cb: Seq<u16>, s: State2, s1: State2, n0: int, c: Ctx, h: H, hm: H,
                           rem: spec_fn(int) -> bool, st: St, rptr: *mut usize, rv: Seq<AVal>, rvp: Seq<AVal>)
    requires
        zapped(ap, saved(s), s1),
        mheap_ok(c, hm),
        minor_objs(hm, rem, st, rptr, rv, rvp),
        rep(s1.heap, hm, cb),
        heap_model_ok(s1.heap, hm.addr, cb),
        0 <= n0 <= s.heap.len(), s1.heap.len() == s.heap.len(),
        forall|i: int| 0 <= i < s1.heap.len() ==> (#[trigger] s1.heap[i].ro <==> i < n0),
        forall|i: int| 0 <= i < s1.heap.len() && #[trigger] from(hm, i) ==> i >= n0,
        forall|i: int| 0 <= i < s.heap.len() ==> (#[trigger] s1.heap[i]).ro == s.heap[i].ro,
        forall|i: int| 0 <= i < ap.roots.len() ==> gcbridge::ro_const(s.heap, #[trigger] ap.roots[i]),
        forall|i: int| 0 <= i < ap.literals.len() ==> gcbridge::ro_const(s.heap, #[trigger] ap.literals[i]),
        state_live(s1, hm, st),
        live_seq(hm, st) == live_seq(h, st),
        s1.stack == s.stack, s1.globals == s.globals,
    ensures ({
        let lv = live_seq(h, st);
        let ren = gcbridge::ren_of(lv);
        let back = gcbridge::back_of(lv);
        let a2 = Seq::new(back.len(), |k: int| st.addr2[back[k]]);
        &&& collection(ap, saved(s), renamed(s1, ren, back))
        &&& gc_steps(ap, saved(s), renamed(s1, ren, back))
        &&& heap_model_ok(renamed(s1, ren, back).heap, a2, cb)
        &&& enc_seq(a2, renamed(s1, ren, back).stack) == enc_seq(st.addr2, s.stack)
        &&& enc_seq(a2, renamed(s1, ren, back).globals) == enc_seq(st.addr2, s.globals)
    }),
{
    let s0 = saved(s);
    assert forall|i: int| 0 <= i < ap.roots.len() implies gcbridge::ro_const(s1.heap, #[trigger] ap.roots[i]) by {
        assert(gcbridge::ro_const(s.heap, ap.roots[i]));
        if ap.roots[i] is Obj { assert(s1.heap[ap.roots[i]->Obj_0 as int].ro == s.heap[ap.roots[i]->Obj_0 as int].ro); }
    }
    assert forall|i: int| 0 <= i < ap.literals.len() implies gcbridge::ro_const(s1.heap, #[trigger] ap.literals[i]) by {
        assert(gcbridge::ro_const(s.heap, ap.literals[i]));
        if ap.literals[i] is Obj { assert(s1.heap[ap.literals[i]->Obj_0 as int].ro == s.heap[ap.literals[i]->Obj_0 as int].ro); }
    }
    lemma_bridge_minor(ap, cb, s1, n0, c, hm, rem, st, rptr, rv, rvp);
    let lv = live_seq(h, st);
    gcbridge::lemma_collected(ap, cb, s0, s1, lv, st.addr2, n0);
    let s2 = renamed(s1, gcbridge::ren_of(lv), gcbridge::back_of(lv));
    let tr = seq![s0, s2];
    assert(gc_chain(ap, tr)) by {
        assert forall|i: int| 0 <= i < tr.len() - 1 implies #[trigger] collection(ap, tr[i], tr[i + 1]) by {
            assert(i == 0);
        }
    }
    assert(tr[0] == s0 && tr.last() == s2);
}

/// The theorem from the chain `ip_done` names (the theorem's hypotheses
/// with `minor_done` replaced by the two parts of it this proof uses).
proof fn lemma_minor_exists(ap: Program2, cb: Seq<u16>, s: State2, n0: int,
                            c: Ctx, h: H, rem: spec_fn(int) -> bool,
                            st: St, rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>,
                            nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>, ncb: int, nn: int,
                            tused: *mut usize, tn: int)
    requires
        mheap_ok(c, h), rs_ok(h, rem), keys_ok(h, nodes, ncb), c.map_cid != c.list_cid,
        0 <= ncb <= nn, nodes.len() == nn,
        gathered(h, rem, g, gk),
        ip_done(c, shadow(c, h), st, rptr, rv + g, nodes, nm, ncb, nn, tused, tn),
        toit_spec::v2::sound::running_ok(ap, s),
        roots_core(s, rv),
        h.objs.len() == s.heap.len(),
        forall|i: int| 0 <= i < s.heap.len() ==> #[trigger] obj_struct(saved(s).heap[i], h.objs[i], cb),
        heap_model_ok(s.heap, h.addr, cb),
        0 <= n0 <= s.heap.len(),
        forall|i: int| 0 <= i < s.heap.len() ==> (#[trigger] s.heap[i].ro <==> i < n0),
        forall|i: int| 0 <= i < s.heap.len() && #[trigger] from(h, i) ==> i >= n0,
        forall|i: int| 0 <= i < ap.roots.len() ==> gcbridge::ro_const(s.heap, #[trigger] ap.roots[i]),
        forall|i: int| 0 <= i < ap.literals.len() ==> gcbridge::ro_const(s.heap, #[trigger] ap.literals[i]),
        null2(ap) == Value::Obj(c.nullid@ as usize),
        weak_keys_maps(ap, saved(s), h, nodes, ncb), cids_ok(ap, c),
    ensures ({
        let lv = live_seq(h, st);
        let ren = gcbridge::ren_of(lv);
        let back = gcbridge::back_of(lv);
        let a2 = Seq::new(back.len(), |k: int| st.addr2[back[k]]);
        exists|s1: State2| #[trigger] zapped(ap, saved(s), s1)
            && (forall|i: int| 0 <= i < s.heap.len() && !from(h, i) ==> #[trigger] s1.heap[i] == saved(s).heap[i])
            && collection(ap, saved(s), renamed(s1, ren, back))
            && gc_steps(ap, saved(s), renamed(s1, ren, back))
            && heap_model_ok(renamed(s1, ren, back).heap, a2, cb)
            && enc_seq(a2, renamed(s1, ren, back).stack) == enc_seq(st.addr2, s.stack)
            && enc_seq(a2, renamed(s1, ren, back).globals) == enc_seq(st.addr2, s.globals)
    }),
{
    let rv2 = rv + g;
    let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
        #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb), fin_done(c, hw, hf, st, rv2, nodesw, nm, ncb, nn, main)]
        hide_ok(c, shadow(c, h), hs, nodes, nodes2, ncb) && weak_ok(c, hs, hw, nodes2, nodesw, ncb)
        && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf) && ip_collected(c, hf, st, rptr, rv2, fin_roots(rv2, nodesw), tused, tn)
        && fin_done(c, hw, hf, st, rv2, nodesw, nm, ncb, nn, main)
        && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key && nodesw[q].lam == nodes[q].lam
            && nodesw[q].kind == nodes[q].kind);
    lemma_minor_s1(ap, cb, s, n0, c, h, rem, g, gk, st, rptr, rv, nodes, hs, nodes2, hw, nodesw, hf, main, nm, ncb, nn, tused, tn);
    let s1 = fin_state_w(ap, c, saved(s), shadow(c, h), hf);
    let hm = unshadow(h, hf);
    assert(s1.heap.len() == s.heap.len());
    lemma_minor_final(ap, cb, s, s1, n0, c, h, hm, rem, st, rptr, rv, fin_roots(rv, nodesw));
}

/// THE END-TO-END THEOREM OF A MINOR COLLECTION. For the core's state `s`
/// at a collection point (the hypotheses of `bridge::
/// lemma_spec_collection_core_ip_w`, with from-space, the young objects,
/// inside the non-program heap instead of equal to it), the minor heap `h`
/// in the VM's layout representing the saved state, `minor_collect`'s
/// precondition (the part about the heap: `mheap_ok`, the remembered-set
/// invariant, the finalizer keys) and its postcondition `minor_done`:
/// there is a state `s1` after weak processing (`zapped` from the saved
/// state; old objects untouched) such that renumbering the live objects
/// (every old object, the promoted young ones) is a collection of the spec
/// from the saved state, hence a `gc_steps` step, and the core's heap model
/// represents the result at the collector's new addresses.
pub proof fn theorem_minor_collection(ap: Program2, cb: Seq<u16>, s: State2, n0: int,
                                      c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool,
                                      st: St, rptr: *mut usize, rv: Seq<AVal>, g: Seq<AVal>, gk: Seq<(int, int)>,
                                      nodes: Seq<Node>, nm: Map<int, PointsTo<usize>>, ncb: int, nn: int,
                                      tused: *mut usize, tn: int, op: Map<(int, int), PointsTo<usize>>)
    requires
        // minor_collect's precondition (the heap, the invariant, the nodes).
        mheap_ok(c, h), rs_ok(h, rem), keys_ok(h, nodes, ncb), c.map_cid != c.list_cid,
        0 <= ncb <= nn, nodes.len() == nn,
        // minor_collect's postcondition (MINOR_DONE).
        minor_done(c, oc, h, ol, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn, op),
        // The core's state at the collection point.
        toit_spec::v2::sound::running_ok(ap, s),
        roots_core(s, rv),
        h.objs.len() == s.heap.len(),
        forall|i: int| 0 <= i < s.heap.len() ==> #[trigger] obj_struct(saved(s).heap[i], h.objs[i], cb),
        heap_model_ok(s.heap, h.addr, cb),
        0 <= n0 <= s.heap.len(),
        forall|i: int| 0 <= i < s.heap.len() ==> (#[trigger] s.heap[i].ro <==> i < n0),
        forall|i: int| 0 <= i < s.heap.len() && #[trigger] from(h, i) ==> i >= n0,
        forall|i: int| 0 <= i < ap.roots.len() ==> gcbridge::ro_const(s.heap, #[trigger] ap.roots[i]),
        forall|i: int| 0 <= i < ap.literals.len() ==> gcbridge::ro_const(s.heap, #[trigger] ap.literals[i]),
        null2(ap) == Value::Obj(c.nullid@ as usize),
        weak_keys_maps(ap, saved(s), h, nodes, ncb), cids_ok(ap, c),
    ensures ({
        let lv = live_seq(h, st);
        let ren = gcbridge::ren_of(lv);
        let back = gcbridge::back_of(lv);
        let a2 = Seq::new(back.len(), |k: int| st.addr2[back[k]]);
        exists|s1: State2| #[trigger] zapped(ap, saved(s), s1)
            && (forall|i: int| 0 <= i < s.heap.len() && !from(h, i) ==> #[trigger] s1.heap[i] == saved(s).heap[i])
            && collection(ap, saved(s), renamed(s1, ren, back))
            && gc_steps(ap, saved(s), renamed(s1, ren, back))
            && heap_model_ok(renamed(s1, ren, back).heap, a2, cb)
            && enc_seq(a2, renamed(s1, ren, back).stack) == enc_seq(st.addr2, s.stack)
            && enc_seq(a2, renamed(s1, ren, back).globals) == enc_seq(st.addr2, s.globals)
    }),
{
    lemma_minor_exists(ap, cb, s, n0, c, h, rem, st, rptr, rv, g, gk, nodes, nm, ncb, nn, tused, tn);
}

} // verus!
