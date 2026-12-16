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

//! The running stack's card (GENERATIONAL.md section 3.3, item 5). The core
//! writes the running task's stack words without a barrier, so its
//! remembered-set invariant (`view::rs_inv`) leaves that object out. Before
//! the card scan of a minor collection, `mark_running` dirties the card of
//! the running stack's header (when it is an old object); then the
//! invariant without the exception holds (`lemma_rs_running`), which is
//! `gmin::minor_collect`'s precondition. Nothing here is linked into the VM
//! (generations are off).

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::cheney::*;
use crate::gen::*;
use crate::gscan::*;
use crate::gage::*;

verus! {

/// The remembered-set invariant except for object `x` (the running stack).
pub open spec fn rs_ok_but(h: H, rem: spec_fn(int) -> bool, x: int) -> bool {
    forall|j: int, k: int| old_obj(h, j) && j != x && is_ref(obj(h, j), k) && #[trigger] yref(h, obj(h, j).words[k])
        ==> rem(j)
}

/// The invariant but for `x`, with a remembered set that contains the old
/// one and `x` (if `x` is old), is the invariant.
pub proof fn lemma_rs_running(h: H, rem: spec_fn(int) -> bool, rem2: spec_fn(int) -> bool, x: int)
    requires
        rs_ok_but(h, rem, x),
        forall|j: int| #[trigger] rem(j) ==> rem2(j),
        old_obj(h, x) ==> rem2(x),
    ensures rs_ok(h, rem2),
{
    assert forall|j: int, k: int| old_obj(h, j) && is_ref(obj(h, j), k) && #[trigger] yref(h, obj(h, j).words[k])
        implies rem2(j) by {
        if j != x {
            assert(rem(j));
        }
    }
}

/// The located old objects lie inside the old pages (`gmin::lemma_ol_inj`
/// derives it from `old_ok`).
pub open spec fn ol_in(c: Ctx, oc: OCtx, ol: Map<int, (int, int)>) -> bool {
    forall|j: int| #[trigger] ol.contains_key(j) ==> 0 <= ol[j].0 < oc.no && 0 <= ol[j].1 < c.pw
}

/// THE RUNNING STACK'S CARD: dirties card byte `o / CARD_WORDS` of old page
/// `p` (`cd` its first card byte), the card of the header of the old object
/// `x` located at `(p, o)`. Every card byte that was not zero stays so, and
/// `x` is remembered afterwards.
pub fn mark_running(c: &Ctx, oc: &OCtx, cd: usize, p: usize, o: usize, Ghost(ol): Ghost<Map<int, (int, int)>>, Ghost(x): Ghost<int>,
                    Tracked(cp): Tracked<&mut Map<(int, int), PointsTo<u8>>>)
    requires
        octx_ok(*c, *oc), cshape(*c, *oc, *old(cp)), ol_in(*c, *oc, ol),
        p < oc.no, o < c.pw, cd == oc.cds@[p as int],
        ol.contains_key(x), ol[x] == (p as int, o as int),
    ensures
        cshape(*c, *oc, *final(cp)),
        final(cp).dom() == old(cp).dom(),
        forall|j: int| #[trigger] rem_bytes(ol, *old(cp))(j) ==> rem_bytes(ol, *final(cp))(j),
        rem_bytes(ol, *final(cp))(x),
        // No card byte that was not zero becomes zero (every card byte, not
        // only the located objects': `gmut`'s chain theorems take it so).
        marks_kept(*old(cp), *final(cp)),
{
    let q = o / CARD_WORDS;
    let ghost key = (p as int, q as int);
    let ghost pw = c.pw as int;
    proof {
        assert(c.pw % CARD_WORDS == 0);
        assert((q as int) < pw / (CARD_WORDS as int)) by (nonlinear_arith)
            requires o < pw, q == o / CARD_WORDS, CARD_WORDS == 32, pw % 32 == 0, pw >= 0;
        assert(os(*oc, p as int) % (W as int) == 0);
        assert(oc.cds@[p as int] + pw / (CARD_WORDS as int) <= usize::MAX);
        assert(cp.contains_key(key) && cp[key].ptr() == cptr(*oc, p as int, q as int));
    }
    let ghost cp0 = *cp;
    let ptr = oc.cbase.with_addr(cd + q);
    ptr_mut_write(ptr, Tracked(cp.tracked_borrow_mut(key)), 1u8);
    proof {
        assert forall|pp: int, qq: int| 0 <= pp < oc.no && 0 <= qq < c.pw as int / (CARD_WORDS as int) implies
            #[trigger] cp.contains_key((pp, qq)) && cp[(pp, qq)].ptr() == cptr(*oc, pp, qq) && cp[(pp, qq)].is_init() by {
            assert(cp0.contains_key((pp, qq)));
        }
        assert forall|j: int| #[trigger] rem_bytes(ol, cp0)(j) implies rem_bytes(ol, *cp)(j) by {
            let kj = (opg(ol, j), ooff(ol, j) / (CARD_WORDS as int));
            if kj != key {
                assert(ol.contains_key(j));
                let oj = ooff(ol, j);
                assert(0 <= oj / (CARD_WORDS as int) < pw / (CARD_WORDS as int)) by (nonlinear_arith)
                    requires 0 <= oj < pw, pw % 32 == 0, CARD_WORDS == 32;
                assert(cp0.contains_key(kj));
                assert(cp[kj] == cp0[kj]);
            }
        }
        assert(opg(ol, x) == p as int && ooff(ol, x) / (CARD_WORDS as int) == q as int);
        assert(cp.dom() =~= cp0.dom());
        assert forall|k2: (int, int)| #[trigger] cp0[k2].value() != 0u8 implies cp[k2].value() != 0u8 by {
            if k2 != key {
                assert(cp[k2] == cp0[k2]);
            }
        }
    }
}

} // verus!
