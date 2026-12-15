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

//! The evacuating collection's reference translation (EVACUATE.md, stage
//! E3a): after the evacuated objects were copied, the new value of a
//! reference slot from the page table, the new tops and the forwarding
//! words alone, no line words and no popcount.
//!
//! - `fwd_ok`: the evacuated pages (`ev`) have top 0 in `tused`; a page
//!   outside `ev` that holds a marked object has a non-zero top; the first
//!   word of every marked object of an evacuated page holds the object's
//!   destination address (`dest::daddr`, tagged): its forwarding word.
//! - `ev_word`: the new word of a slot holding `w`, the encoding of `v`
//!   under the old map: if `w` is a tagged address into a page with top 0,
//!   the forwarding word at it, else `w` (the referent keeps its place).
//!   It ensures exactly what `update::new_word` ensures for the slide: the
//!   encoding of `v` under the new address map `update::naddr`.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::plk::*;
use crate::layout::*;
use crate::space::*;
use crate::cheney::*;
use crate::copy::*;
use crate::collect::*;
use crate::mark::*;
use crate::dest::*;
use crate::update::*;
use crate::evplace::*;

verus! {

/// The flags and forwarding words of an evacuation `ev` with placement `pl`.
pub open spec fn fwd_ok(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, fp: Map<(int, int), PointsTo<usize>>,
                        tused: *mut usize, tup: Map<int, PointsTo<usize>>) -> bool {
    &&& tused@.addr + c.nf * W <= usize::MAX
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(tup, p, tused, p) && tup[p].is_init()
    &&& forall|p: int| #[trigger] ev.contains(p) ==> 0 <= p < c.nf && tup[p].value() == 0
    &&& forall|j: int| #[trigger] marked(mk, j) && from(h, j) && !ev.contains(fpg(h, j)) ==> tup[fpg(h, j)].value() != 0
    &&& forall|j: int| #[trigger] marked(mk, j) && from(h, j) && ev.contains(fpg(h, j)) ==>
            fp[fkey(h, j, 0)].is_init() && fp[fkey(h, j, 0)].value() == daddr(c, pl, j)
}

/// A kept object's destination address is its address.
pub proof fn lemma_kept_addr(c: Ctx, h: H, mk: Mk, ev: Set<int>, pl: Map<int, (int, int)>, j: int)
    requires ctx_ok(c), fpages_ok(c), heap_ok(c, h), ev_ok(c, h, mk, ev, pl), marked(mk, j), from(h, j), !ev.contains(fpg(h, j)),
    ensures naddr(c, h, mk, pl)[j] == h.addr[j],
{
    lemma_from_obj(c, h, j);
    assert(pl[j] == h.loc[j]);
    assert(daddr(c, pl, j) == h.addr[j]);
}

/// The new word of a slot holding `w` (the encoding of `v` under the old
/// map): the forwarding word of a referent on a page with top 0, else `w`.
pub fn ev_word(c: &Ctx, lk: Lk, tused: *mut usize, w: usize, Ghost(h): Ghost<H>, Ghost(v): Ghost<AVal>, Ghost(mk): Ghost<Mk>,
               Ghost(ev): Ghost<Set<int>>, Ghost(pl): Ghost<Map<int, (int, int)>>,
               Tracked(ro): Tracked<&Ro>, Tracked(fp): Tracked<&Map<(int, int), PointsTo<usize>>>,
               Tracked(tup): Tracked<&Map<int, PointsTo<usize>>>) -> (r: (bool, usize))
    requires
        ctx_ok(*c), fpages_ok(*c), lk_ok(*c, lk), ftab_ok(*c, ro.ftp), heap_ok(*c, h), mbk_ok(h, mk),
        ev_ok(*c, h, mk, ev, pl), fshape(*c, *fp), fwd_ok(*c, h, mk, ev, pl, *fp, tused, *tup),
        w == enc(h.addr, v), slot_ok(*c, h.objs.len() as int, v),
        v is Ref && from(h, v->Ref_0) ==> marked(mk, v->Ref_0),
    ensures
        r.1 == enc(naddr(*c, h, mk, pl), v),
        !r.0 ==> r.1 == w,
{
    proof {
        if v is Ref && from(h, v->Ref_0) { lemma_from_addr(*c, h, v->Ref_0); }
    }
    if w % 2 == 1 {
        #[cfg(not(feature = "page-bounds"))]
        let pi = find_page(c, w, Tracked(&ro.ftp));
        #[cfg(feature = "page-bounds")]
        let pi = find_page_lk(c, lk, w, Tracked(&ro.ftp));
        if pi < c.nf {
            let ghost j = v->Ref_0;
            proof {
                lemma_decode(*c, h, v, w, pi as int);
                lemma_w();
                assert(wperm_ok(*tup, pi as int, tused, pi as int));
                assert(pi * W <= c.nf * W) by (nonlinear_arith) requires pi <= c.nf, W > 0;
            }
            let t = rd(tused, pi, Ghost(pi as int), Tracked(tup));
            if t == 0 {
                let s = ftab_at(c, pi, Tracked(&ro.ftp));
                let off = (w - 1 - s) / W;
                let page = c.base.with_addr(s);
                proof {
                    assert(marked(mk, j));
                    assert(ev.contains(pi as int));
                    lemma_from_obj(*c, h, j);
                    assert(page == fptr(*c, pi as int));
                    assert(fkey(h, j, 0) == (pi as int, off as int));
                    assert(wperm_ok(*fp, (pi as int, off as int), fptr(*c, pi as int), off as int));
                    assert((off as int) * W <= c.pw * W) by (nonlinear_arith) requires off <= c.pw, W > 0;
                    lemma_ev_in(*c, h, mk, ev, pl);
                    lemma_daddr_in(*c, h, mk, pl, j);
                    assert(naddr(*c, h, mk, pl)[j] == daddr(*c, pl, j) as usize);
                }
                let d = rd(page, off, Ghost((pi as int, off as int)), Tracked(fp));
                return (true, d);
            }
            proof {
                assert(marked(mk, j));
                lemma_kept_addr(*c, h, mk, ev, pl, j);
            }
        }
    }
    (false, w)
}

} // verus!
