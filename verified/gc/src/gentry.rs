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

//! What the minor collection's VM entry (`entry::collect_minor`, stage C,
//! GENERATIONAL.md section 15) checks at run time instead of trusting it,
//! and the small facts it needs between the derivation and the driver:
//! - `check_octx`: the old space's shape (`gscan::octx_ok`: page starts
//!   word-aligned with a page of room above them, used words below each
//!   page's last word, card bytes in the address space, at most 2^16 old
//!   pages, cards dividing a page), read from the three tables the C++
//!   hands over, before anything else is read (like `space::check_ftab`);
//! - `lemma_ol_in`: the located old objects lie inside the old pages, so
//!   the running stack's card can be dirtied (`grun::mark_running`).

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::gen::*;
use crate::gscan::*;
use crate::grun::*;

verus! {

/// The lengths of the old-space tables' ghost contents (the part of
/// `octx_ok` that is not a property of the tables' words).
pub open spec fn octx_shape(oc: OCtx) -> bool {
    oc.oss@.len() == oc.no && oc.ous@.len() == oc.no && oc.cds@.len() == oc.no
}

/// Word `i` of an old-space table of `n` words.
#[inline(always)]
fn otab_at(t: *mut usize, i: usize, Ghost(n): Ghost<int>, Tracked(tp): Tracked<&Map<int, PointsTo<usize>>>) -> (v: usize)
    requires wperm_ok(*tp, i as int, t, i as int), tp[i as int].is_init(), i < n, t@.addr + n * W <= usize::MAX,
    ensures v == tp[i as int].value(),
{
    proof {
        lemma_w();
        assert(i * W <= n * W) by (nonlinear_arith) requires i <= n, W > 0;
    }
    rd(t, i, Ghost(i as int), Tracked(tp))
}

/// THE OLD SPACE'S RUN-TIME CHECK: `true` only if `octx_ok` holds. Reads
/// only the three tables.
pub fn check_octx(c: &Ctx, oc: &OCtx, Tracked(otp): Tracked<&Map<int, PointsTo<usize>>>,
                  Tracked(oup): Tracked<&Map<int, PointsTo<usize>>>, Tracked(cdp): Tracked<&Map<int, PointsTo<usize>>>) -> (r: bool)
    requires ctx_ok(*c), octx_shape(*oc), otabs_ok(*oc, *otp, *oup, *cdp),
    ensures r ==> octx_ok(*c, *oc),
{
    if oc.no > 0x1_0000 || c.pw % CARD_WORDS != 0 {
        return false;
    }
    proof { lemma_w(); }
    let pb = c.pw * W;
    let cw = c.pw / CARD_WORDS;
    let mut i: usize = 0;
    while i < oc.no
        invariant
            ctx_ok(*c), octx_shape(*oc), otabs_ok(*oc, *otp, *oup, *cdp),
            oc.no <= 0x1_0000, c.pw % CARD_WORDS == 0, pb == pbytes(*c), cw == c.pw / CARD_WORDS, i <= oc.no,
            forall|p: int| 0 <= p < i ==> #[trigger] os(*oc, p) % (W as int) == 0 && os(*oc, p) + pbytes(*c) < usize::MAX
                && oend(*oc, p) <= c.pw - 1 && oc.cds@[p] + c.pw as int / (CARD_WORDS as int) <= usize::MAX,
        decreases oc.no - i,
    {
        proof {
            assert(wperm_ok(*otp, i as int, oc.otab, i as int));
            assert(wperm_ok(*oup, i as int, oc.oused, i as int));
            assert(wperm_ok(*cdp, i as int, oc.cdtab, i as int));
        }
        let s = otab_at(oc.otab, i, Ghost(oc.no as int), Tracked(otp));
        let u = otab_at(oc.oused, i, Ghost(oc.no as int), Tracked(oup));
        let d = otab_at(oc.cdtab, i, Ghost(oc.no as int), Tracked(cdp));
        if s % W != 0 || s >= usize::MAX - pb || u > c.pw - 1 || d > usize::MAX - cw {
            return false;
        }
        i += 1;
    }
    true
}

/// The located old objects lie inside the old pages (`grun::ol_in`), and a
/// located object's offset is below the page's words.
pub proof fn lemma_ol_in(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>)
    requires mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol),
    ensures ol_in(c, oc, ol),
{
    assert forall|j: int| #[trigger] ol.contains_key(j) implies 0 <= ol[j].0 < oc.no && 0 <= ol[j].1 < c.pw by {
        assert(oobj_ok(c, oc, h, ol, j));
        assert(old_obj(h, j));
        assert(obj_ok(obj(h, j)));
        assert(oend(oc, opg(ol, j)) <= c.pw - 1);
    }
}

} // verus!
