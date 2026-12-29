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

//! PROTOTYPE of the full-collector design study
//! (opentoit-sandbox-artifacts/full-gc-study/README.md, section 5). Proof
//! only; nothing here is linked into the VM, nothing is trusted, and no
//! other module uses it. Verified with the bridge (`toit_gc_bridge`).
//!
//! 1. A partial (generational) collection is a collection of the spec as
//!    the spec stands: `lemma_partial_is_collection`. The live set of a
//!    minor collection keeps the program heap, EVERY old object (garbage
//!    or not) and the young objects the minor trace marks. It is closed
//!    under references exactly when every reference from an old object to
//!    a young one starts at a remembered object (`rs_abs`) and the trace
//!    marks the young referents of the remembered objects. Then
//!    `gcbridge::collected` holds for it and `gcbridge::lemma_collected`
//!    gives `toit_spec::v2::gc::collection`. No change to `gc_steps`.
//! 2. The barrier invariant on the core's stores, from the core's own
//!    contracts (`Heap::set_field`, `Heap::set_element`,
//!    `Heap::array_copy`, unchanged): a store keeps "every old object with
//!    a reference to a young object has its card marked" (`rs_inv`), and
//!    so does appending a young object. Young objects are the ids from
//!    `yb` on (objects are appended at allocation, so the objects
//!    allocated since the last collection).

use vstd::prelude::*;
use toit_spec::types::{Value, HeapObj, Body};
use toit_spec::v2::types::{State2, Program2};
use toit_spec::v2::gc::{obj_vals, zapped, collection, renamed};
use toit_verified_core::abs::obj_model_ok;
use toit_verified_core::view::{Heap, card_index};
use toit_verified_core::gcbridge;

verus! {

// ---------------------------------------------------------------------------
// 1. The partial collection.

/// `v` is a young object: neither in the program heap (`id < n0`) nor old.
pub open spec fn young_val(n0: int, old: Seq<bool>, v: Value) -> bool {
    match v {
        Value::Obj(id) => n0 <= id < old.len() && !old[id as int],
        _ => false,
    }
}

/// `v` refers into the heap, if it is an object.
pub open spec fn in_heap(n: int, v: Value) -> bool {
    match v {
        Value::Obj(id) => (id as int) < n,
        _ => true,
    }
}

/// The remembered-set invariant on the abstract heap: every reference
/// from an old object to a young object starts at a remembered object.
pub open spec fn rs_abs(h: Seq<HeapObj>, n0: int, old: Seq<bool>, rem: Seq<bool>) -> bool {
    forall|i: int, j: int| 0 <= i < h.len() && old[i] && 0 <= j < obj_vals(h[i]).len()
        && young_val(n0, old, #[trigger] obj_vals(h[i])[j]) ==> rem[i]
}

/// What the minor trace delivers: the young values of the roots are
/// marked, and so are the young referents of every remembered or marked
/// object (closure).
pub open spec fn minor_traced(s: State2, n0: int, old: Seq<bool>, rem: Seq<bool>, yl: Seq<bool>) -> bool {
    let h = s.heap;
    &&& old.len() == h.len() && rem.len() == h.len() && yl.len() == h.len()
    &&& forall|j: int| 0 <= j < s.stack.len() && young_val(n0, old, #[trigger] s.stack[j])
            ==> yl[s.stack[j]->Obj_0 as int]
    &&& forall|j: int| 0 <= j < s.globals.len() && young_val(n0, old, #[trigger] s.globals[j])
            ==> yl[s.globals[j]->Obj_0 as int]
    &&& young_val(n0, old, Value::Obj(s.task)) ==> yl[s.task as int]
    &&& forall|i: int, j: int| 0 <= i < h.len() && (rem[i] || yl[i]) && 0 <= j < obj_vals(h[i]).len()
            && young_val(n0, old, #[trigger] obj_vals(h[i])[j]) ==> yl[obj_vals(h[i])[j]->Obj_0 as int]
}

/// The live set of the partial collection.
pub open spec fn partial_live(n0: int, old: Seq<bool>, yl: Seq<bool>) -> Seq<bool> {
    Seq::new(old.len(), |i: int| i < n0 || old[i] || yl[i])
}

/// The heap facts the closure needs: references stay in the heap, and the
/// program heap refers only to itself (`gcbridge::collected`'s other
/// conjuncts and `heap_model_ok` give both).
pub open spec fn refs_ok(s: State2, n0: int) -> bool {
    let h = s.heap;
    &&& 0 <= n0 <= h.len()
    &&& forall|i: int, j: int| 0 <= i < h.len() && 0 <= j < obj_vals(h[i]).len()
            ==> in_heap(h.len() as int, #[trigger] obj_vals(h[i])[j])
    &&& forall|i: int, j: int| 0 <= i < n0 && 0 <= j < obj_vals(h[i]).len()
            ==> in_heap(n0, #[trigger] obj_vals(h[i])[j])
    &&& forall|j: int| 0 <= j < s.stack.len() ==> in_heap(h.len() as int, #[trigger] s.stack[j])
    &&& forall|j: int| 0 <= j < s.globals.len() ==> in_heap(h.len() as int, #[trigger] s.globals[j])
    &&& (s.task as int) < h.len()
}

/// The closure: the partial live set holds the roots and every reference
/// of a live object.
pub proof fn lemma_partial_closed(s: State2, n0: int, old: Seq<bool>, rem: Seq<bool>, yl: Seq<bool>)
    requires
        refs_ok(s, n0),
        rs_abs(s.heap, n0, old, rem),
        minor_traced(s, n0, old, rem, yl),
    ensures ({
        let live = partial_live(n0, old, yl);
        let h = s.heap;
        &&& live.len() == h.len()
        &&& forall|i: int| 0 <= i < n0 ==> #[trigger] live[i]
        &&& forall|j: int| 0 <= j < s.stack.len() ==> gcbridge::val_live_in(live, #[trigger] s.stack[j])
        &&& forall|j: int| 0 <= j < s.globals.len() ==> gcbridge::val_live_in(live, #[trigger] s.globals[j])
        &&& live[s.task as int]
        &&& forall|i: int, j: int| 0 <= i < h.len() && live[i] && 0 <= j < obj_vals(h[i]).len()
                ==> gcbridge::val_live_in(live, #[trigger] obj_vals(h[i])[j])
    }),
{
    let live = partial_live(n0, old, yl);
    let h = s.heap;
    assert forall|j: int| 0 <= j < s.stack.len() implies gcbridge::val_live_in(live, #[trigger] s.stack[j]) by {
        assert(in_heap(h.len() as int, s.stack[j]));
        if young_val(n0, old, s.stack[j]) {
            assert(yl[s.stack[j]->Obj_0 as int]);
        }
    }
    assert forall|j: int| 0 <= j < s.globals.len() implies gcbridge::val_live_in(live, #[trigger] s.globals[j]) by {
        assert(in_heap(h.len() as int, s.globals[j]));
        if young_val(n0, old, s.globals[j]) {
            assert(yl[s.globals[j]->Obj_0 as int]);
        }
    }
    if young_val(n0, old, Value::Obj(s.task)) {
        assert(yl[s.task as int]);
    }
    assert forall|i: int, j: int| 0 <= i < h.len() && live[i] && 0 <= j < obj_vals(h[i]).len()
        implies gcbridge::val_live_in(live, #[trigger] obj_vals(h[i])[j]) by {
        let v = obj_vals(h[i])[j];
        assert(in_heap(h.len() as int, v));
        if i < n0 {
            assert(in_heap(n0, v));
        } else if young_val(n0, old, v) {
            if old[i] {
                assert(rem[i]);
            }
            assert(rem[i] || yl[i]);
            assert(yl[v->Obj_0 as int]);
        }
    }
}

/// What the collector proves about the new addresses (the address part of
/// `gcbridge::collected`, unchanged).
pub open spec fn addrs_part(cb: Seq<u16>, h: Seq<HeapObj>, live: Seq<bool>, addr2: Seq<usize>, n0: int) -> bool {
    &&& addr2.len() == h.len()
    &&& h.len() < 0x4000_0000
    &&& forall|i: int| 0 <= i < h.len() ==> (#[trigger] h[i].ro <==> i < n0)
    &&& forall|i: int| 0 <= i < h.len() && #[trigger] live[i] ==> addr2[i] & 3 == 1 && obj_model_ok(h[i], cb, addr2)
    &&& forall|i: int, j: int| 0 <= i < h.len() && 0 <= j < h.len() && live[i] && live[j] && i != j
            ==> #[trigger] addr2[i] != #[trigger] addr2[j]
}

/// A minor collection is a collection of the spec: the partial live set,
/// renumbered, is `collection(ap, s, s2)` for `s2 = renamed(s1, ...)`,
/// where `s1` is the state after weak processing.
pub proof fn lemma_partial_is_collection(ap: Program2, cb: Seq<u16>, s: State2, s1: State2, n0: int,
                                         old: Seq<bool>, rem: Seq<bool>, yl: Seq<bool>, addr2: Seq<usize>)
    requires
        zapped(ap, s, s1),
        refs_ok(s1, n0),
        rs_abs(s1.heap, n0, old, rem),
        minor_traced(s1, n0, old, rem, yl),
        addrs_part(cb, s1.heap, partial_live(n0, old, yl), addr2, n0),
        forall|i: int| 0 <= i < ap.roots.len() ==> gcbridge::ro_const(s1.heap, #[trigger] ap.roots[i]),
        forall|i: int| 0 <= i < ap.literals.len() ==> gcbridge::ro_const(s1.heap, #[trigger] ap.literals[i]),
    ensures ({
        let live = partial_live(n0, old, yl);
        collection(ap, s, renamed(s1, gcbridge::ren_of(live), gcbridge::back_of(live)))
    }),
{
    let live = partial_live(n0, old, yl);
    lemma_partial_closed(s1, n0, old, rem, yl);
    assert(gcbridge::collected(ap, cb, s1, live, addr2, n0));
    gcbridge::lemma_collected(ap, cb, s, s1, live, addr2, n0);
}

/// Without the remembered set the closure can fail: an old garbage object
/// whose only young referent the trace did not mark leaves a live object
/// with a reference outside the live set, which `ren_ok`'s `refs_live`
/// forbids. A concrete two-object heap (old instance 0 holding young
/// instance 1; no roots reach either; nothing remembered, nothing marked).
pub proof fn lemma_unremembered_not_closed(o0: HeapObj, o1: HeapObj)
    requires
        o0.body == Body::Instance(seq![Value::Obj(1)]),
        o1.body == Body::Instance(Seq::<Value>::empty()),
    ensures ({
        let h = seq![o0, o1];
        let old = seq![true, false];
        let yl = seq![false, false];
        let live = partial_live(0, old, yl);
        &&& live[0]
        &&& !gcbridge::val_live_in(live, obj_vals(h[0])[0])
        &&& !rs_abs(h, 0, old, seq![false, false])
    }),
{
    let h = seq![o0, o1];
    let old = seq![true, false];
    let yl = seq![false, false];
    let live = partial_live(0, old, yl);
    assert(obj_vals(h[0]) == seq![Value::Obj(1)]);
    assert(obj_vals(h[0])[0] == Value::Obj(1));
    assert(young_val(0, old, obj_vals(h[0])[0]));
    assert(!live[1]);
}

// ---------------------------------------------------------------------------
// 2. The barrier invariant on the core's stores.

/// The young objects: the ids from `yb` on.
pub open spec fn young_ref(yb: int, v: Value) -> bool {
    match v {
        Value::Obj(id) => id as int >= yb,
        _ => false,
    }
}

/// Every old, writable object that holds a reference to a young object has
/// its card marked.
pub open spec fn rs_inv(h: Heap, yb: int) -> bool {
    forall|i: int, j: int| 0 <= i < h.objs().len() && i < yb && !h.objs()[i].ro
        && 0 <= j < obj_vals(h.objs()[i]).len() && young_ref(yb, #[trigger] obj_vals(h.objs()[i])[j])
        ==> h.card_marked(h.addrs()[i])
}

/// The frame of a store into object `id`: the other objects and the
/// addresses are unchanged, no card is unmarked, `id`'s card is marked.
pub proof fn lemma_rs_store(h1: Heap, h2: Heap, yb: int, id: int)
    requires
        rs_inv(h1, yb),
        0 <= id < h1.objs().len(),
        h2.objs().len() == h1.objs().len(),
        h2.addrs() == h1.addrs(),
        forall|i: int| 0 <= i < h1.objs().len() && i != id ==> h2.objs()[i] == h1.objs()[i],
        h2.objs()[id].ro == h1.objs()[id].ro,
        forall|a: usize| h1.card_marked(a) ==> #[trigger] h2.card_marked(a),
        h2.card_marked(h1.addrs()[id]),
    ensures rs_inv(h2, yb),
{
    assert forall|i: int, j: int| 0 <= i < h2.objs().len() && i < yb && !h2.objs()[i].ro
        && 0 <= j < obj_vals(h2.objs()[i]).len() && young_ref(yb, #[trigger] obj_vals(h2.objs()[i])[j])
        implies h2.card_marked(h2.addrs()[i]) by {
        if i != id {
            assert(h2.objs()[i] == h1.objs()[i]);
            assert(h1.card_marked(h1.addrs()[i]));
        }
    }
}

/// The plain field store (`Heap::set_field`, as the handlers of STORE_FIELD
/// call it: fields.rs, rfields.rs) keeps the invariant.
pub fn store_field_rs(heap: &mut Heap, obj: usize, f: usize, w: usize, Ghost(id): Ghost<int>,
                      Ghost(v): Ghost<Value>, Ghost(yb): Ghost<int>)
    requires
        0 <= id < old(heap).objs().len(),
        old(heap).addrs().len() == old(heap).objs().len(),
        obj == old(heap).addrs()[id],
        old(heap).objs()[id].body is Instance,
        f < old(heap).objs()[id].body->Instance_0.len(),
        !old(heap).objs()[id].ro,
        w == toit_verified_core::abs::enc(old(heap).addrs(), v),
        toit_verified_core::abs::encodable(old(heap).addrs(), v),
        rs_inv(*old(heap), yb),
    ensures
        rs_inv(*final(heap), yb),
        final(heap).objs() == old(heap).objs().update(id, HeapObj {
            body: Body::Instance(old(heap).objs()[id].body->Instance_0.update(f as int, v)),
            ..old(heap).objs()[id]
        }),
{
    let ghost h1 = *heap;
    heap.set_field(obj, f, w, Ghost(id), Ghost(v));
    proof { lemma_rs_store(h1, *heap, yb, id); }
}

/// The element store (`Heap::set_element`: rarrays.rs, prims/array.rs).
pub fn store_element_rs(heap: &mut Heap, obj: usize, i: usize, w: usize, Ghost(id): Ghost<int>,
                        Ghost(v): Ghost<Value>, Ghost(yb): Ghost<int>)
    requires
        0 <= id < old(heap).objs().len(),
        old(heap).addrs().len() == old(heap).objs().len(),
        obj == old(heap).addrs()[id],
        old(heap).objs()[id].body is Array,
        i < old(heap).objs()[id].body->Array_0.len(),
        !old(heap).objs()[id].ro,
        w == toit_verified_core::abs::enc(old(heap).addrs(), v),
        toit_verified_core::abs::encodable(old(heap).addrs(), v),
        rs_inv(*old(heap), yb),
    ensures rs_inv(*final(heap), yb),
{
    let ghost h1 = *heap;
    heap.set_element(obj, i, w, Ghost(id), Ghost(v));
    proof { lemma_rs_store(h1, *heap, yb, id); }
}

/// The array copy (`Heap::array_copy`: prims/array.rs), including n == 0
/// (no barrier, no change).
pub fn copy_elements_rs(heap: &mut Heap, dst: usize, to: usize, src: usize, from: usize, n: usize,
                        Ghost(d): Ghost<int>, Ghost(s): Ghost<int>, Ghost(yb): Ghost<int>)
    requires
        0 <= d < old(heap).objs().len(),
        0 <= s < old(heap).objs().len(),
        old(heap).addrs().len() == old(heap).objs().len(),
        dst == old(heap).addrs()[d],
        src == old(heap).addrs()[s],
        old(heap).objs()[d].body is Array,
        old(heap).objs()[s].body is Array,
        !old(heap).objs()[d].ro,
        to + n <= old(heap).objs()[d].body->Array_0.len(),
        from + n <= old(heap).objs()[s].body->Array_0.len(),
        rs_inv(*old(heap), yb),
    ensures rs_inv(*final(heap), yb),
{
    let ghost h1 = *heap;
    heap.array_copy(dst, to, src, from, n, Ghost(d), Ghost(s));
    proof {
        let h2 = *heap;
        if n != 0 {
            lemma_rs_store(h1, h2, yb, d);
        } else {
            let e1 = h1.objs()[d].body->Array_0;
            let e2 = Seq::new(e1.len(), |k: int| if to <= k < to + n { h1.objs()[s].body->Array_0[k - to + from] } else { e1[k] });
            assert(e2 =~= e1);
            assert(h2.objs()[d] == HeapObj { body: Body::Array(e2), ..h1.objs()[d] });
            assert(h2.objs()[d] == h1.objs()[d]);
            assert(h2.objs() =~= h1.objs());
            assert forall|a: usize| h1.card_marked(a) implies #[trigger] h2.card_marked(a) by {}
            assert forall|i: int, j: int| 0 <= i < h2.objs().len() && i < yb && !h2.objs()[i].ro
                && 0 <= j < obj_vals(h2.objs()[i]).len() && young_ref(yb, #[trigger] obj_vals(h2.objs()[i])[j])
                implies h2.card_marked(h2.addrs()[i]) by {
                assert(h1.card_marked(h1.addrs()[i]));
            }
        }
    }
}

/// An allocation appends a young object (its id is the old length, at
/// least `yb`) and unmarks no card (`Heap::register_inline`'s and the
/// allocators' contracts): the invariant stays.
pub proof fn lemma_rs_alloc(h1: Heap, h2: Heap, yb: int, o: HeapObj)
    requires
        rs_inv(h1, yb),
        yb <= h1.objs().len(),
        h1.addrs().len() == h1.objs().len(),
        h2.objs() == h1.objs().push(o),
        h2.addrs().len() == h1.addrs().len() + 1,
        forall|i: int| 0 <= i < h1.addrs().len() ==> #[trigger] h2.addrs()[i] == h1.addrs()[i],
        forall|a: usize| h1.card_marked(a) ==> #[trigger] h2.card_marked(a),
    ensures rs_inv(h2, yb),
{
    assert forall|i: int, j: int| 0 <= i < h2.objs().len() && i < yb && !h2.objs()[i].ro
        && 0 <= j < obj_vals(h2.objs()[i]).len() && young_ref(yb, #[trigger] obj_vals(h2.objs()[i])[j])
        implies h2.card_marked(h2.addrs()[i]) by {
        assert(i < h1.objs().len());
        assert(h2.objs()[i] == h1.objs()[i]);
        assert(h1.card_marked(h1.addrs()[i]));
    }
}

} // verus!
