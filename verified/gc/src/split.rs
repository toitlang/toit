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

//! Parts of proofs split off into queries of their own, for robustness
//! under Z3 seeds and crate names (GENERATIONAL.md section 13): a proof
//! that failed in some variant keeps its statement and calls these.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::cheney::*;
use crate::copy::*;
use crate::collect::*;
use crate::fin::*;

verus! {

/// `weak::lemma_restore`, the heap: replacing a from-space object by one of
/// the same shape that differs in words 3 and 4 only (raw there before)
/// keeps the heap well formed and every size.
pub proof fn lemma_restore_heap(c: Ctx, h: H, j: int, o2: AObj)
    requires
        heap_ok(c, h), from(h, j),
        same_shape(c, h.objs.len() as int, obj(h, j), o2), o2.words.len() == obj(h, j).words.len(),
        lay(obj(h, j)).lo <= 3, 5 <= lay(obj(h, j)).hi,
        obj(h, j).words[3] is Raw, obj(h, j).words[4] is Raw,
        forall|i: int| 0 <= i < o2.words.len() && i != 3 && i != 4 ==> #[trigger] o2.words[i] == obj(h, j).words[i],
    ensures
        heap_ok(c, with_obj(h, j, o2)),
        forall|x: int| #[trigger] size(with_obj(h, j, o2), x) == size(h, x),
        forall|x: int| #[trigger] from(with_obj(h, j, o2), x) == from(h, x),
{
    let h2 = with_obj(h, j, o2);
    let n = h.objs.len() as int;
    lemma_from_obj(c, h, j);
    assert forall|x: int| #[trigger] size(h2, x) == size(h, x) by {
        if x == j { assert(obj(h2, x) == o2); }
    }
    assert forall|x: int| #[trigger] from(h2, x) == from(h, x) by {}
    assert forall|x: int| 0 <= x < n implies #[trigger] obj_ok(obj(h2, x)) by {
        if x != j { assert(obj_ok(obj(h, x))); }
    }
    assert forall|x: int| 0 <= x < n implies #[trigger] cls_ok(c, obj(h2, x)) by {
        if x != j { assert(cls_ok(c, obj(h, x))); }
    }
    assert forall|x: int| 0 <= x < n implies #[trigger] slots_ok(c, h2, x) by {
        if x != j { assert(slots_ok(c, h, x)); assert(obj(h2, x) == obj(h, x)); }
    }
    assert forall|x: int| #[trigger] from(h2, x) implies 0 <= x < n && fobj_ok(c, h2, x) by {
        assert(fobj_ok(c, h, x));
        assert(size(h2, x) == size(h, x));
    }
    assert forall|x1: int, x2: int| from(h2, x1) && from(h2, x2) && x1 != x2 implies #[trigger] fdisjoint(h2, x1, x2) by {
        assert(fdisjoint(h, x1, x2));
        assert(size(h2, x1) == size(h, x1) && size(h2, x2) == size(h, x2));
    }
    assert forall|x: int, q: int| 0 <= x < n && !from(h2, x) && lay(obj(h2, x)).lo <= q < lay(obj(h2, x)).hi implies
        #[trigger] prog_ref_ok(h2, obj(h2, x).words[q]) by {
        assert(x != j);
        assert(prog_ref_ok(h, obj(h, x).words[q]));
    }
    assert(heap_ok(c, h2));
}

} // verus!
