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

//! The minor collection's card scan and write-back (GENERATIONAL.md,
//! stage A): the executable pieces the reduction of `gen.rs` needs around
//! the unchanged `icollect::collect_ip`.
//!
//! - `gather`: skips every old page whose card bytes are all zero
//!   (`page_clean`) and walks every other one from its start to its used words,
//!   object by object (the pages are tiled by objects and one-word
//!   fillers, `otiled`), reads the card byte of each object's header, and
//!   for each object on a dirty card appends the young references of its
//!   reference slots to the root array (after the `rlen` real roots) and
//!   the slot's address to the slot buffer. Proved: the appended values
//!   and their slots are exactly `gen::gathered` for the remembered set of
//!   the card bytes (`rem_bytes`), in address order (so the slots are
//!   distinct). If the buffers are full it returns `false` (the caller then
//!   runs a full collection instead).
//! - `scatter`: writes each extra root word back into its slot. Proved:
//!   each gathered slot holds the value of its root word, every other old
//!   page word is unchanged.
//! - `lemma_old_words`: after the write-back of root words that hold the
//!   gathered values under the new address map, every word of every old
//!   object is its abstract word under the new map.
//!
//! The old space is described like the from-space: a table of old page
//! starts (`OCtx::otab`), their used words (`oused`), the address of each
//! page's first card byte (`cdtab`, the C++ `GcMetadata::
//! remembered_set_for(page)`; card `q` of a page covers its words `32 q ..
//! 32 q + 31`, one byte, dirty when not zero), the location of each old
//! object of the process heap (`ol`: page, word offset), the permissions
//! of every old page word (`op`) and of every card byte (`cp`).

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::cheney::*;
use crate::statement::*;
#[cfg(verus_keep_ghost)]
use crate::tail::{filler_word, lemma_filler_tag};
use crate::gen::*;
#[cfg(verus_keep_ghost)]
use crate::collect::{lemma_from_addr, lemma_tag_odd};

verus! {

/// Words per card (both word sizes: 256 B / 8, 128 B / 4).
pub const CARD_WORDS: usize = 32;

/// The old space.
pub struct OCtx {
    /// The old page starts (`no` words), their used words, and the address
    /// of each one's first card byte.
    pub otab: *mut usize,
    pub oused: *mut usize,
    pub cdtab: *mut usize,
    pub no: usize,
    /// A pointer with the card bytes' provenance.
    pub cbase: *mut u8,
    /// The tables' contents.
    pub oss: Ghost<Seq<usize>>,
    pub ous: Ghost<Seq<usize>>,
    pub cds: Ghost<Seq<usize>>,
}

pub open spec fn os(oc: OCtx, p: int) -> int { oc.oss@[p] as int }

pub open spec fn oend(oc: OCtx, p: int) -> int { oc.ous@[p] as int }

/// The pointer of old page `p`.
pub open spec fn optr(c: Ctx, oc: OCtx, p: int) -> *mut usize { ppage(c, os(oc, p)) }

/// The pointer of card byte `q` of old page `p`.
pub open spec fn cptr(oc: OCtx, p: int, q: int) -> *mut u8 {
    ptr_mut_from_data::<u8>(PtrData::<u8> { addr: (oc.cds@[p] + q) as usize, provenance: oc.cbase@.provenance, metadata: () })
}

/// The old space's shape: page starts word-aligned with room above, used
/// words below the sentinel, card bytes in the address space.
pub open spec fn octx_ok(c: Ctx, oc: OCtx) -> bool {
    &&& oc.oss@.len() == oc.no && oc.ous@.len() == oc.no && oc.cds@.len() == oc.no
    &&& oc.no <= 0x1_0000
    &&& c.pw % CARD_WORDS == 0
    &&& forall|p: int| 0 <= p < oc.no ==> #[trigger] os(oc, p) % (W as int) == 0 && os(oc, p) + pbytes(c) < usize::MAX
            && oend(oc, p) <= c.pw - 1 && oc.cds@[p] + c.pw as int / (CARD_WORDS as int) <= usize::MAX
}

/// The permissions of the three tables.
pub open spec fn otabs_ok(oc: OCtx, otp: Map<int, PointsTo<usize>>, oup: Map<int, PointsTo<usize>>,
                          cdp: Map<int, PointsTo<usize>>) -> bool {
    &&& oc.otab@.addr + oc.no * W <= usize::MAX
    &&& oc.oused@.addr + oc.no * W <= usize::MAX
    &&& oc.cdtab@.addr + oc.no * W <= usize::MAX
    &&& forall|p: int| 0 <= p < oc.no ==> #[trigger] wperm_ok(otp, p, oc.otab, p) && otp[p].is_init() && otp[p].value() == oc.oss@[p]
    &&& forall|p: int| 0 <= p < oc.no ==> #[trigger] wperm_ok(oup, p, oc.oused, p) && oup[p].is_init() && oup[p].value() == oc.ous@[p]
    &&& forall|p: int| 0 <= p < oc.no ==> #[trigger] wperm_ok(cdp, p, oc.cdtab, p) && cdp[p].is_init() && cdp[p].value() == oc.cds@[p]
}

pub open spec fn opg(ol: Map<int, (int, int)>, j: int) -> int { ol[j].0 }

pub open spec fn ooff(ol: Map<int, (int, int)>, j: int) -> int { ol[j].1 }

/// Old object `j` lies in its old page below the used words, at its
/// address.
pub open spec fn oobj_ok(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, j: int) -> bool {
    &&& 0 <= opg(ol, j) < oc.no
    &&& 0 <= ooff(ol, j)
    &&& ooff(ol, j) + size(h, j) <= oend(oc, opg(ol, j))
    &&& h.addr[j] == os(oc, opg(ol, j)) + ooff(ol, j) * W + 1
}

/// Two old objects do not overlap.
pub open spec fn odisjoint(h: H, ol: Map<int, (int, int)>, j1: int, j2: int) -> bool {
    opg(ol, j1) != opg(ol, j2)
    || ooff(ol, j1) + size(h, j1) <= ooff(ol, j2)
    || ooff(ol, j2) + size(h, j2) <= ooff(ol, j1)
}

/// The located old objects are old objects of the heap, in place, apart.
pub open spec fn old_ok(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>) -> bool {
    &&& forall|j: int| #[trigger] ol.contains_key(j) ==> old_obj(h, j) && oobj_ok(c, oc, h, ol, j)
    &&& forall|j1: int, j2: int| ol.contains_key(j1) && ol.contains_key(j2) && j1 != j2 ==> #[trigger] odisjoint(h, ol, j1, j2)
}

/// The permissions of every old page word, and the old objects' words
/// under the old address map.
pub open spec fn owords_ok(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& forall|p: int, k: int| 0 <= p < oc.no && 0 <= k < c.pw ==> #[trigger] wperm_ok(op, (p, k), optr(c, oc, p), k)
    &&& forall|j: int, k: int| ol.contains_key(j) && 0 <= k < size(h, j) ==>
            (#[trigger] op[(opg(ol, j), ooff(ol, j) + k)]).is_init()
            && op[(opg(ol, j), ooff(ol, j) + k)].value() == wval(obj(h, j), h.addr, k)
}

/// An old object starts at offset `o` of old page `p`.
pub open spec fn oobj_at(ol: Map<int, (int, int)>, p: int, o: int) -> bool {
    exists|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o
}

/// Word `o` of old page `p` is a one-word filler.
pub open spec fn ofiller(op: Map<(int, int), PointsTo<usize>>, p: int, o: int) -> bool {
    op[(p, o)].is_init() && op[(p, o)].value() == filler_word()
}

/// Offset `o` of old page `p` is strictly inside an old object.
pub open spec fn oinside(h: H, ol: Map<int, (int, int)>, p: int, o: int) -> bool {
    exists|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o < ooff(ol, j) + size(h, j)
}

pub open spec fn ostart_ok(ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>, p: int, o: int) -> bool {
    oobj_at(ol, p, o) || ofiller(op, p, o)
}

/// The old objects and one-word fillers tile each old page from offset 0
/// up to its used words (`tail::tiled` for the old pages).
pub open spec fn otiled(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& forall|p: int| 0 <= p < oc.no && oend(oc, p) > 0 ==> #[trigger] ostart_ok(ol, op, p, 0)
    &&& forall|j: int| #[trigger] ol.contains_key(j) ==>
            ooff(ol, j) + size(h, j) == oend(oc, opg(ol, j)) || ostart_ok(ol, op, opg(ol, j), ooff(ol, j) + size(h, j))
    &&& forall|p: int, o: int| 0 <= p < oc.no && 0 <= o < oend(oc, p) && #[trigger] ofiller(op, p, o)
            && !oobj_at(ol, p, o) && !oinside(h, ol, p, o) ==> o + 1 == oend(oc, p) || ostart_ok(ol, op, p, o + 1)
}

/// The permissions of every card byte of every old page (initialized).
pub open spec fn cshape(c: Ctx, oc: OCtx, cp: Map<(int, int), PointsTo<u8>>) -> bool {
    forall|p: int, q: int| 0 <= p < oc.no && 0 <= q < c.pw as int / (CARD_WORDS as int) ==>
        #[trigger] cp.contains_key((p, q)) && cp[(p, q)].ptr() == cptr(oc, p, q) && cp[(p, q)].is_init()
}

/// The remembered set of the card bytes: the located old objects whose
/// header lies on a card whose byte is not zero.
pub open spec fn rem_bytes(ol: Map<int, (int, int)>, cp: Map<(int, int), PointsTo<u8>>) -> spec_fn(int) -> bool {
    |j: int| ol.contains_key(j) && cp[(opg(ol, j), ooff(ol, j) / (CARD_WORDS as int))].value() != 0u8
}

/// The address of word `o` of old page `p`.
pub open spec fn oaddr(oc: OCtx, p: int, o: int) -> int { os(oc, p) + o * W }

/// The gathered entries so far: root word `rlen + i` holds `g[i]` under
/// the old map, slot word `i` the address of `g[i]`'s slot; each entry is
/// a young reference in a reference slot of a remembered old object; the
/// slots are in address order (page, then offset).
pub open spec fn bufs_ok(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool,
                         rp: Map<int, PointsTo<usize>>, rptr: *mut usize, rlen: int,
                         sp: Map<int, PointsTo<usize>>, sptr: *mut usize, g: Seq<AVal>, gk: Seq<(int, int)>) -> bool {
    &&& g.len() == gk.len()
    &&& forall|i: int| 0 <= i < g.len() ==> #[trigger] wperm_ok(rp, rlen + i, rptr, rlen + i) && rp[rlen + i].is_init()
            && rp[rlen + i].value() == enc(h.addr, g[i])
    &&& forall|i: int| 0 <= i < g.len() ==> #[trigger] wperm_ok(sp, i, sptr, i) && sp[i].is_init()
            && sp[i].value() == oaddr(oc, opg(ol, gk[i].0), ooff(ol, gk[i].0) + gk[i].1)
    &&& forall|i: int| 0 <= i < g.len() ==> (#[trigger] gk[i]).0 == gk[i].0 && ol.contains_key(gk[i].0) && old_obj(h, gk[i].0)
            && rem(gk[i].0) && is_ref(obj(h, gk[i].0), gk[i].1) && g[i] == obj(h, gk[i].0).words[gk[i].1] && yref(h, g[i])
}

/// The slot of entry `i` as (page, word).
pub open spec fn gslot(ol: Map<int, (int, int)>, gk: Seq<(int, int)>, i: int) -> (int, int) {
    (opg(ol, gk[i].0), ooff(ol, gk[i].0) + gk[i].1)
}

/// The entries' slots lie before word `o` of old page `p` (address order).
pub open spec fn before_slot(ol: Map<int, (int, int)>, gk: Seq<(int, int)>, p: int, o: int) -> bool {
    forall|i: int| 0 <= i < gk.len() ==> #[trigger] gslot(ol, gk, i).0 < p || (gslot(ol, gk, i).0 == p && gslot(ol, gk, i).1 < o)
}

/// The entries' slots are distinct (they are in strictly increasing order).
pub open spec fn slots_distinct(ol: Map<int, (int, int)>, gk: Seq<(int, int)>) -> bool {
    forall|i1: int, i2: int| 0 <= i1 < i2 < gk.len() ==> #[trigger] gslot(ol, gk, i1) != #[trigger] gslot(ol, gk, i2)
}

/// Every young reference in slot `k` of remembered object `j` is gathered.
pub open spec fn has_slot(gk: Seq<(int, int)>, j: int, k: int) -> bool {
    exists|i: int| 0 <= i < gk.len() && #[trigger] gk[i] == (j, k)
}

// ---------------------------------------------------------------------------
// Reading.

/// Word `i` of a table of `n` words.
#[inline(always)]
fn trd(t: *mut usize, i: usize, Ghost(n): Ghost<int>, Tracked(tp): Tracked<&Map<int, PointsTo<usize>>>) -> (v: usize)
    requires wperm_ok(*tp, i as int, t, i as int), tp[i as int].is_init(), i < n, t@.addr + n * W <= usize::MAX,
    ensures v == tp[i as int].value(),
{
    proof {
        lemma_w();
        assert(i * W <= n * W) by (nonlinear_arith) requires i <= n, W > 0;
    }
    rd(t, i, Ghost(i as int), Tracked(tp))
}

/// `w`, the word of value `v` in a reference slot, refers to a young
/// object: the tag bit and the from-space page search.
pub fn is_young(c: &Ctx, w: usize, Ghost(h): Ghost<H>, Ghost(v): Ghost<AVal>, Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>) -> (r: bool)
    requires
        ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), mheap_ok(*c, h),
        w == enc(h.addr, v), slot_ok(*c, h.objs.len() as int, v),
    ensures r == yref(h, v),
{
    proof {
        assert((w & 1usize == 1usize) == (w % 2 == 1)) by (bit_vector);
        lemma_shadow_ok(*c, h);
        if let AVal::Ref(i) = v {
            if from(h, i) {
                lemma_from_addr(*c, shadow(*c, h), i);
            }
        }
    }
    if w & 1 != 1 {
        proof {
            if let AVal::Ref(i) = v { if from(h, i) { assert(w % 2 == 1); } }
        }
        return false;
    }
    let pi = find_page(c, w, Tracked(ftp));
    proof {
        match v {
            AVal::Ref(i) => {
                if from(h, i) {
                    if pi == c.nf { assert(!in_fpage(*c, fpg(shadow(*c, h), i), w)); }
                } else {
                    assert(!in_from(*c, h.addr[i]));
                    if pi < c.nf { assert(in_fpage(*c, pi as int, w)); assert(in_from(*c, w)); }
                }
            }
            AVal::Raw(x) => {
                if pi < c.nf { assert(in_fpage(*c, pi as int, w)); assert(in_from(*c, w)); }
            }
        }
    }
    pi < c.nf
}

/// The buffers' capacity: root words `rlen .. rcap` and slot words
/// `0 .. rcap - rlen`, their permissions.
pub open spec fn bufcap_ok(rp: Map<int, PointsTo<usize>>, rptr: *mut usize, rlen: int, rcap: int,
                           sp: Map<int, PointsTo<usize>>, sptr: *mut usize) -> bool {
    &&& 0 <= rlen <= rcap
    &&& rptr@.addr + rcap * W <= usize::MAX
    &&& sptr@.addr + (rcap - rlen) * W <= usize::MAX
    &&& forall|i: int| rlen <= i < rcap ==> #[trigger] wperm_ok(rp, i, rptr, i)
    &&& forall|i: int| 0 <= i < rcap - rlen ==> #[trigger] wperm_ok(sp, i, sptr, i)
}

/// What a scan step keeps: the capacity, the real roots, the entries
/// before (prefix).
pub open spec fn bufs_grow(rp0: Map<int, PointsTo<usize>>, rp1: Map<int, PointsTo<usize>>, rptr: *mut usize, rlen: int, rcap: int,
                           sp0: Map<int, PointsTo<usize>>, sp1: Map<int, PointsTo<usize>>, sptr: *mut usize,
                           g0: Seq<AVal>, g1: Seq<AVal>, gk0: Seq<(int, int)>, gk1: Seq<(int, int)>) -> bool {
    &&& bufcap_ok(rp1, rptr, rlen, rcap, sp1, sptr)
    &&& rp1.dom() == rp0.dom() && sp1.dom() == sp0.dom()
    &&& forall|i: int| 0 <= i < rlen ==> #[trigger] rp1[i] == rp0[i]
    &&& g0.len() <= g1.len() && gk0.len() == g0.len() && gk1.len() == g1.len()
    &&& forall|i: int| 0 <= i < g0.len() ==> #[trigger] g1[i] == g0[i] && gk1[i] == gk0[i]
}

/// The slot buffer's words `n .. cap` are those of `sp0` (the card scan
/// writes word `n` only when it appends the `n`-th entry).
pub open spec fn sbuf_rest(sp0: Map<int, PointsTo<usize>>, sp1: Map<int, PointsTo<usize>>, n: int, cap: int) -> bool {
    forall|i: int| n <= i < cap ==> #[trigger] sp1[i] == sp0[i]
}

/// `sbuf_rest` is transitive (the count only grows).
pub proof fn lemma_rest_trans(sp0: Map<int, PointsTo<usize>>, sp1: Map<int, PointsTo<usize>>, sp2: Map<int, PointsTo<usize>>,
                              n1: int, n2: int, cap: int)
    requires sbuf_rest(sp0, sp1, n1, cap), sbuf_rest(sp1, sp2, n2, cap), n1 <= n2,
    ensures sbuf_rest(sp0, sp2, n2, cap),
{
    assert forall|i: int| n2 <= i < cap implies #[trigger] sp2[i] == sp0[i] by { assert(sp2[i] == sp1[i]); }
}

/// Growing is transitive.
pub proof fn lemma_grow_trans(rp0: Map<int, PointsTo<usize>>, rp1: Map<int, PointsTo<usize>>, rp2: Map<int, PointsTo<usize>>,
                              rptr: *mut usize, rlen: int, rcap: int,
                              sp0: Map<int, PointsTo<usize>>, sp1: Map<int, PointsTo<usize>>, sp2: Map<int, PointsTo<usize>>, sptr: *mut usize,
                              g0: Seq<AVal>, g1: Seq<AVal>, g2: Seq<AVal>, gk0: Seq<(int, int)>, gk1: Seq<(int, int)>, gk2: Seq<(int, int)>)
    requires
        bufs_grow(rp0, rp1, rptr, rlen, rcap, sp0, sp1, sptr, g0, g1, gk0, gk1),
        bufs_grow(rp1, rp2, rptr, rlen, rcap, sp1, sp2, sptr, g1, g2, gk1, gk2),
    ensures bufs_grow(rp0, rp2, rptr, rlen, rcap, sp0, sp2, sptr, g0, g2, gk0, gk2),
{
    assert forall|i: int| 0 <= i < rlen implies #[trigger] rp2[i] == rp0[i] by { assert(rp2[i] == rp1[i]); }
    assert forall|i: int| 0 <= i < g0.len() implies #[trigger] g2[i] == g0[i] && gk2[i] == gk0[i] by {
        assert(g2[i] == g1[i] && gk2[i] == gk1[i]);
    }
}

/// Card byte `q` of old page `p` (`cd` its first card byte's address).
#[inline(always)]
fn card_byte(oc: &OCtx, cd: usize, q: usize, Ghost(p): Ghost<int>, Ghost(pw): Ghost<int>,
             Tracked(cp): Tracked<&Map<(int, int), PointsTo<u8>>>) -> (b: u8)
    requires
        cp.contains_key((p, q as int)), cp[(p, q as int)].ptr() == cptr(*oc, p, q as int), cp[(p, q as int)].is_init(),
        cd == oc.cds@[p], cd + pw <= usize::MAX, q < pw,
    ensures b == cp[(p, q as int)].value(),
{
    let ptr = oc.cbase.with_addr(cd + q);
    *ptr_ref(ptr, Tracked(cp.tracked_borrow((p, q as int))))
}

/// The card scan of one old object `j` at offset `o` of old page `p`
/// (start `s`, pointer `page`, first card byte `cd`; reference slots
/// `lo .. hi`, size `sz`): if its header's card byte is not zero, appends
/// every young reference of its slots (value and slot address) to the
/// buffers, in slot order. Returns `false` if the buffers filled up.
pub fn scan_obj(c: &Ctx, oc: &OCtx, page: *mut usize, s: usize, cd: usize, p: usize, o: usize, sz: usize, lo: usize, hi: usize,
                rptr: *mut usize, rlen: usize, rcap: usize, sptr: *mut usize, cnt: &mut usize,
                Ghost(h): Ghost<H>, Ghost(ol): Ghost<Map<int, (int, int)>>, Ghost(j): Ghost<int>,
                g: &mut Ghost<Seq<AVal>>, gk: &mut Ghost<Seq<(int, int)>>,
                Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(op): Tracked<&Map<(int, int), PointsTo<usize>>>,
                Tracked(cp): Tracked<&Map<(int, int), PointsTo<u8>>>,
                Tracked(rp): Tracked<&mut Map<int, PointsTo<usize>>>, Tracked(sp): Tracked<&mut Map<int, PointsTo<usize>>>) -> (ok: bool)
    requires
        ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), mheap_ok(*c, h),
        octx_ok(*c, *oc), old_ok(*c, *oc, h, ol), owords_ok(*c, *oc, h, ol, *op), cshape(*c, *oc, *cp),
        ol.contains_key(j), opg(ol, j) == p, ooff(ol, j) == o, p < oc.no,
        s == os(*oc, p as int), page == optr(*c, *oc, p as int), cd == oc.cds@[p as int],
        sz == size(h, j), lo == lay(obj(h, j)).lo, hi == lay(obj(h, j)).hi,
        bufcap_ok(*old(rp), rptr, rlen as int, rcap as int, *old(sp), sptr),
        *old(cnt) == old(g)@.len(), rlen + *old(cnt) <= rcap,
        bufs_ok(*c, *oc, h, ol, rem_bytes(ol, *cp), *old(rp), rptr, rlen as int, *old(sp), sptr, old(g)@, old(gk)@),
        before_slot(ol, old(gk)@, p as int, o as int), slots_distinct(ol, old(gk)@),
    ensures
        bufs_grow(*old(rp), *final(rp), rptr, rlen as int, rcap as int, *old(sp), *final(sp), sptr, old(g)@, final(g)@, old(gk)@, final(gk)@),
        sbuf_rest(*old(sp), *final(sp), final(g)@.len() as int, rcap - rlen),
        ok ==> *final(cnt) == final(g)@.len() && rlen + *final(cnt) <= rcap
            && bufs_ok(*c, *oc, h, ol, rem_bytes(ol, *cp), *final(rp), rptr, rlen as int, *final(sp), sptr, final(g)@, final(gk)@)
            && before_slot(ol, final(gk)@, p as int, o + sz) && slots_distinct(ol, final(gk)@)
            && (forall|k: int| rem_bytes(ol, *cp)(j) && is_ref(obj(h, j), k) && #[trigger] yref(h, obj(h, j).words[k])
                    ==> has_slot(final(gk)@, j, k))
            && (forall|j2: int, k: int| #[trigger] has_slot(old(gk)@, j2, k) ==> has_slot(final(gk)@, j2, k)),
{
    proof {
        lemma_w();
        assert(old_obj(h, j) && oobj_ok(*c, *oc, h, ol, j));
        assert(obj_ok(obj(h, j)));
        assert(slots_ok(*c, h, j));
        assert(o + sz <= oend(*oc, p as int) && oend(*oc, p as int) <= c.pw - 1);
        assert(os(*oc, p as int) + pbytes(*c) < usize::MAX);
        assert(page@.addr == s);
        assert(c.pw * W == pbytes(*c));
        vstd::arithmetic::div_mod::lemma_div_is_ordered(o as int, c.pw - 1, CARD_WORDS as int);
        vstd::arithmetic::div_mod::lemma_div_multiples_vanish((c.pw / CARD_WORDS) as int, CARD_WORDS as int);
        vstd::arithmetic::div_mod::lemma_fundamental_div_mod(c.pw as int, CARD_WORDS as int);
        assert(cd + c.pw / CARD_WORDS <= usize::MAX);
    }
    let q = o / CARD_WORDS;
    proof {
        assert((q as int) < c.pw as int / (CARD_WORDS as int)) by (nonlinear_arith)
            requires q == o / 32, o < c.pw, c.pw % 32 == 0, c.pw > 0;
        assert(cp.contains_key((p as int, q as int)));
    }
    let b = card_byte(oc, cd, q, Ghost(p as int), Ghost((c.pw / CARD_WORDS) as int), Tracked(cp));
    let ghost rem = rem_bytes(ol, *cp);
    let ghost g0 = g@;
    let ghost gk0 = gk@;
    let ghost rp0 = *rp;
    let ghost sp0 = *sp;
    if b == 0 {
        proof {
            assert(!rem(j));
            assert(before_slot(ol, gk@, p as int, o + sz)) by {
                assert forall|i: int| 0 <= i < gk@.len() implies #[trigger] gslot(ol, gk@, i).0 < p
                    || (gslot(ol, gk@, i).0 == p && gslot(ol, gk@, i).1 < o + sz) by {
                    assert(gslot(ol, gk0, i).0 < p || (gslot(ol, gk0, i).0 == p && gslot(ol, gk0, i).1 < o));
                }
            }
        }
        return true;
    }
    proof { assert(rem(j)); }
    let mut k: usize = lo;
    while k < hi
        invariant
            ctx_ok(*c), ftab_ok(*c, *ftp), fpages_ok(*c), mheap_ok(*c, h),
            octx_ok(*c, *oc), old_ok(*c, *oc, h, ol), owords_ok(*c, *oc, h, ol, *op), cshape(*c, *oc, *cp),
            rem == rem_bytes(ol, *cp), rem(j),
            rp0 == *old(rp), sp0 == *old(sp), g0 == old(g)@, gk0 == old(gk)@,
            ol.contains_key(j), opg(ol, j) == p, ooff(ol, j) == o, p < oc.no, old_obj(h, j), obj_ok(obj(h, j)), slots_ok(*c, h, j),
            s == os(*oc, p as int), page == optr(*c, *oc, p as int), page@.addr == s,
            os(*oc, p as int) + pbytes(*c) < usize::MAX, c.pw * W == pbytes(*c),
            o + sz <= c.pw - 1,
            sz == size(h, j), lo == lay(obj(h, j)).lo, hi == lay(obj(h, j)).hi, lo <= k <= hi, hi <= sz,
            bufs_grow(rp0, *rp, rptr, rlen as int, rcap as int, sp0, *sp, sptr, g0, g@, gk0, gk@),
            sbuf_rest(sp0, *sp, g@.len() as int, rcap - rlen),
            *cnt == g@.len(), rlen + *cnt <= rcap,
            bufs_ok(*c, *oc, h, ol, rem, *rp, rptr, rlen as int, *sp, sptr, g@, gk@),
            before_slot(ol, gk@, p as int, o + k), slots_distinct(ol, gk@),
            forall|k2: int| lo <= k2 < k && is_ref(obj(h, j), k2) && #[trigger] yref(h, obj(h, j).words[k2]) ==> has_slot(gk@, j, k2),
            forall|j2: int, k2: int| #[trigger] has_slot(gk0, j2, k2) ==> has_slot(gk@, j2, k2),
        decreases hi - k,
    {
        let ghost v = obj(h, j).words[k as int];
        proof {
            assert(is_ref(obj(h, j), k as int));
            assert(slot_ok(*c, h.objs.len() as int, v));
            assert(op[(opg(ol, j), ooff(ol, j) + k)].is_init());
            assert(wperm_ok(*op, (p as int, o + k), optr(*c, *oc, p as int), o + k));
            assert((o + k) * W <= c.pw * W) by (nonlinear_arith) requires o + k <= c.pw, W > 0;
        }
        let w = rd(page, o + k, Ghost((p as int, (o + k) as int)), Tracked(op));
        proof { assert(w == wval(obj(h, j), h.addr, k as int)); }
        let y = is_young(c, w, Ghost(h), Ghost(v), Tracked(ftp));
        if y {
            if rlen + *cnt >= rcap {
                return false;
            }
            let ghost i = g@.len() as int;
            proof {
                assert(wperm_ok(*rp, rlen + i, rptr, rlen + i));
                assert(wperm_ok(*sp, i, sptr, i));
                assert((rlen + i) * W <= rcap * W) by (nonlinear_arith) requires rlen + i <= rcap, W > 0;
                assert(i * W <= (rcap - rlen) * W) by (nonlinear_arith) requires i <= rcap - rlen, W > 0;
            }
            let ghost rp1 = *rp;
            let ghost sp1 = *sp;
            wr(rptr, rlen + *cnt, w, Ghost(rlen + i), Tracked(rp));
            let a = s + (o + k) * W;
            wr(sptr, *cnt, a, Ghost(i), Tracked(sp));
            let ghost gk1 = gk@;
            let ghost g1 = g@;
            proof {
                g@ = g@.push(v);
                gk@ = gk@.push((j, k as int));
                assert(gslot(ol, gk@, i) == (p as int, (o + k) as int));
                assert(bufs_ok(*c, *oc, h, ol, rem, *rp, rptr, rlen as int, *sp, sptr, g@, gk@)) by {
                    assert forall|i2: int| 0 <= i2 < g@.len() implies #[trigger] wperm_ok(*rp, rlen + i2, rptr, rlen + i2)
                        && rp[rlen + i2].is_init() && rp[rlen + i2].value() == enc(h.addr, g@[i2]) by {
                        if i2 < i { assert(rp[rlen + i2] == rp1[rlen + i2]); assert(wperm_ok(rp1, rlen + i2, rptr, rlen + i2)); }
                    }
                    assert forall|i2: int| 0 <= i2 < g@.len() implies #[trigger] wperm_ok(*sp, i2, sptr, i2) && sp[i2].is_init()
                        && sp[i2].value() == oaddr(*oc, opg(ol, gk@[i2].0), ooff(ol, gk@[i2].0) + gk@[i2].1) by {
                        if i2 < i { assert(sp[i2] == sp1[i2]); assert(gk@[i2] == gk1[i2]); assert(wperm_ok(sp1, i2, sptr, i2)); }
                    }
                    assert forall|i2: int| 0 <= i2 < g@.len() implies (#[trigger] gk@[i2]).0 == gk@[i2].0 && ol.contains_key(gk@[i2].0)
                        && old_obj(h, gk@[i2].0) && rem(gk@[i2].0) && is_ref(obj(h, gk@[i2].0), gk@[i2].1)
                        && g@[i2] == obj(h, gk@[i2].0).words[gk@[i2].1] && yref(h, g@[i2]) by {
                        if i2 < i { assert(gk@[i2] == gk1[i2]); }
                    }
                }
                assert forall|i2: int| 0 <= i2 < i implies #[trigger] gslot(ol, gk@, i2) == gslot(ol, gk1, i2) by {
                    assert(gk@[i2] == gk1[i2]);
                }
                assert(before_slot(ol, gk@, p as int, o + k + 1)) by {
                    assert forall|i2: int| 0 <= i2 < gk@.len() implies #[trigger] gslot(ol, gk@, i2).0 < p
                        || (gslot(ol, gk@, i2).0 == p && gslot(ol, gk@, i2).1 < o + k + 1) by {
                        if i2 < i { assert(gslot(ol, gk1, i2).0 < p || (gslot(ol, gk1, i2).0 == p && gslot(ol, gk1, i2).1 < o + k)); }
                    }
                }
                assert(slots_distinct(ol, gk@)) by {
                    assert forall|i1: int, i2: int| 0 <= i1 < i2 < gk@.len() implies #[trigger] gslot(ol, gk@, i1) != #[trigger] gslot(ol, gk@, i2) by {
                        if i2 < i {
                            assert(gslot(ol, gk1, i1) != gslot(ol, gk1, i2));
                        } else {
                            assert(gslot(ol, gk1, i1).0 < p || (gslot(ol, gk1, i1).0 == p && gslot(ol, gk1, i1).1 < o + k));
                        }
                    }
                }
                assert(has_slot(gk@, j, k as int)) by { assert(gk@[i] == (j, k as int)); }
                assert forall|k2: int| lo <= k2 < k + 1 && is_ref(obj(h, j), k2) && #[trigger] yref(h, obj(h, j).words[k2])
                    implies has_slot(gk@, j, k2) by {
                    if k2 < k {
                        let i2 = choose|i2: int| 0 <= i2 < gk1.len() && #[trigger] gk1[i2] == (j, k2);
                        assert(gk@[i2] == gk1[i2]);
                    }
                }
                assert forall|j2: int, k2: int| #[trigger] has_slot(gk0, j2, k2) implies has_slot(gk@, j2, k2) by {
                    assert(has_slot(gk1, j2, k2));
                    let i2 = choose|i2: int| 0 <= i2 < gk1.len() && #[trigger] gk1[i2] == (j2, k2);
                    assert(gk@[i2] == gk1[i2]);
                }
                assert(bufs_grow(rp0, *rp, rptr, rlen as int, rcap as int, sp0, *sp, sptr, g0, g@, gk0, gk@)) by {
                    assert forall|i2: int| rlen <= i2 < rcap implies #[trigger] wperm_ok(*rp, i2, rptr, i2) by { assert(wperm_ok(rp1, i2, rptr, i2)); }
                    assert forall|i2: int| 0 <= i2 < rcap - rlen implies #[trigger] wperm_ok(*sp, i2, sptr, i2) by { assert(wperm_ok(sp1, i2, sptr, i2)); }
                    assert forall|i2: int| 0 <= i2 < g0.len() implies #[trigger] g@[i2] == g0[i2] && gk@[i2] == gk0[i2] by {
                        assert(g1[i2] == g0[i2] && gk1[i2] == gk0[i2]);
                    }
                    assert forall|i2: int| 0 <= i2 < rlen implies #[trigger] rp[i2] == rp0[i2] by {
                        assert(rp[i2] == rp1[i2]);
                    }
                }
                assert(sbuf_rest(sp0, *sp, g@.len() as int, rcap - rlen)) by {
                    assert forall|i2: int| g@.len() <= i2 < rcap - rlen implies #[trigger] sp[i2] == sp0[i2] by {
                        assert(sp[i2] == sp1[i2]);
                    }
                }
            }
            *cnt = *cnt + 1;
        } else {
            proof {
                assert(before_slot(ol, gk@, p as int, o + k + 1)) by {
                    assert forall|i2: int| 0 <= i2 < gk@.len() implies #[trigger] gslot(ol, gk@, i2).0 < p
                        || (gslot(ol, gk@, i2).0 == p && gslot(ol, gk@, i2).1 < o + k + 1) by {
                        assert(gslot(ol, gk@, i2).0 < p || (gslot(ol, gk@, i2).0 == p && gslot(ol, gk@, i2).1 < o + k));
                    }
                }
            }
        }
        k += 1;
    }
    proof {
        assert(before_slot(ol, gk@, p as int, o + sz)) by {
            assert forall|i2: int| 0 <= i2 < gk@.len() implies #[trigger] gslot(ol, gk@, i2).0 < p
                || (gslot(ol, gk@, i2).0 == p && gslot(ol, gk@, i2).1 < o + sz) by {
                assert(gslot(ol, gk@, i2).0 < p || (gslot(ol, gk@, i2).0 == p && gslot(ol, gk@, i2).1 < o + k));
            }
        }
        assert forall|k2: int| rem(j) && is_ref(obj(h, j), k2) && #[trigger] yref(h, obj(h, j).words[k2])
            implies has_slot(gk@, j, k2) by {}
    }
    true
}

/// Every young reference of every remembered object of old page `p` whose
/// offset is below `o` is gathered.
pub open spec fn page_done(h: H, ol: Map<int, (int, int)>, rem: spec_fn(int) -> bool, gk: Seq<(int, int)>, p: int, o: int) -> bool {
    forall|j: int, k: int| ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o && rem(j) && is_ref(obj(h, j), k)
        && #[trigger] yref(h, obj(h, j).words[k]) ==> has_slot(gk, j, k)
}

/// The static facts of a card scan.
pub open spec fn scan_ctx(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, ftp: Map<int, PointsTo<usize>>,
                          ctp: Map<int, PointsTo<u16>>, op: Map<(int, int), PointsTo<usize>>, cp: Map<(int, int), PointsTo<u8>>) -> bool {
    &&& ctx_ok(c) && ftab_ok(c, ftp) && fpages_ok(c) && mheap_ok(c, h) && ctab_ok(c, ctp)
    &&& octx_ok(c, oc) && old_ok(c, oc, h, ol) && owords_ok(c, oc, h, ol, op) && otiled(c, oc, h, ol, op) && cshape(c, oc, cp)
}

/// The walk of old page `p` is at offset `o`: an object or a filler starts
/// there (unless it is the end), the objects before it end before it,
/// the entries' slots lie before it, and the remembered objects before it
/// are done.
pub open spec fn walk_ok(oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>, rem: spec_fn(int) -> bool,
                         gk: Seq<(int, int)>, p: int, o: int) -> bool {
    &&& 0 <= o <= oend(oc, p)
    &&& o < oend(oc, p) ==> ostart_ok(ol, op, p, o)
    &&& forall|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o ==> ooff(ol, j) + size(h, j) <= o
    &&& before_slot(ol, gk, p, o)
    &&& page_done(h, ol, rem, gk, p, o)
}

/// A located old object is well formed and at least one word long.
proof fn lemma_oobj(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, j: int)
    requires mheap_ok(c, h), old_ok(c, oc, h, ol), ol.contains_key(j),
    ensures old_obj(h, j), oobj_ok(c, oc, h, ol, j), obj_ok(obj(h, j)), cls_ok(c, obj(h, j)), slots_ok(c, h, j), size(h, j) >= 1,
{
    assert(old_obj(h, j) && oobj_ok(c, oc, h, ol, j));
    assert(obj_ok(obj(h, j)) && cls_ok(c, obj(h, j)) && slots_ok(c, h, j));
}

/// A filler word at the walk's offset: the walk steps over it.
proof fn lemma_filler_step(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>,
                           rem: spec_fn(int) -> bool, gk: Seq<(int, int)>, p: int, o: int)
    requires
        mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), owords_ok(c, oc, h, ol, op), otiled(c, oc, h, ol, op),
        0 <= p < oc.no, walk_ok(oc, h, ol, op, rem, gk, p, o), o < oend(oc, p),
        op[(p, o)].is_init(), op[(p, o)].value() == filler_word(),
    ensures walk_ok(oc, h, ol, op, rem, gk, p, o + 1),
{
    lemma_filler_tag();
    if oobj_at(ol, p, o) {
        let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) == o;
        lemma_oobj(c, oc, h, ol, j);
        assert(op[(opg(ol, j), ooff(ol, j) + 0)].value() == wval(obj(h, j), h.addr, 0));
        assert(htag(hdr(obj(h, j))) == 10);
        assert(false);
    }
    if oinside(h, ol, p, o) {
        let k = choose|k: int| #[trigger] ol.contains_key(k) && opg(ol, k) == p && ooff(ol, k) < o < ooff(ol, k) + size(h, k);
        assert(false);
    }
    assert(ofiller(op, p, o));
    assert forall|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o + 1 implies ooff(ol, j) + size(h, j) <= o + 1 by {
        if ooff(ol, j) == o { assert(oobj_at(ol, p, o)); }
    }
    assert forall|j: int, k: int| ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < o + 1 && rem(j) && is_ref(obj(h, j), k)
        && #[trigger] yref(h, obj(h, j).words[k]) implies has_slot(gk, j, k) by {
        if ooff(ol, j) == o { assert(oobj_at(ol, p, o)); }
    }
    assert forall|i: int| 0 <= i < gk.len() implies #[trigger] gslot(ol, gk, i).0 < p
        || (gslot(ol, gk, i).0 == p && gslot(ol, gk, i).1 < o + 1) by {
        assert(gslot(ol, gk, i).0 < p || (gslot(ol, gk, i).0 == p && gslot(ol, gk, i).1 < o));
    }
}

/// An object at the walk's offset: scans it (`scan_obj`) and steps over
/// it. Returns its size, and `false` if the buffers filled up.
fn scan_step(c: &Ctx, oc: &OCtx, page: *mut usize, s: usize, cd: usize, p: usize, o: usize,
             rptr: *mut usize, rlen: usize, rcap: usize, sptr: *mut usize, cnt: &mut usize,
             Ghost(h): Ghost<H>, Ghost(ol): Ghost<Map<int, (int, int)>>,
             g: &mut Ghost<Seq<AVal>>, gk: &mut Ghost<Seq<(int, int)>>,
             Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ctp): Tracked<&Map<int, PointsTo<u16>>>,
             Tracked(op): Tracked<&Map<(int, int), PointsTo<usize>>>, Tracked(cp): Tracked<&Map<(int, int), PointsTo<u8>>>,
             Tracked(rp): Tracked<&mut Map<int, PointsTo<usize>>>, Tracked(sp): Tracked<&mut Map<int, PointsTo<usize>>>) -> (r: (bool, usize))
    requires
        scan_ctx(*c, *oc, h, ol, *ftp, *ctp, *op, *cp),
        p < oc.no, s == os(*oc, p as int), cd == oc.cds@[p as int], page == optr(*c, *oc, p as int),
        walk_ok(*oc, h, ol, *op, rem_bytes(ol, *cp), old(gk)@, p as int, o as int), o < oend(*oc, p as int),
        oobj_at(ol, p as int, o as int),
        bufcap_ok(*old(rp), rptr, rlen as int, rcap as int, *old(sp), sptr),
        *old(cnt) == old(g)@.len(), rlen + *old(cnt) <= rcap,
        bufs_ok(*c, *oc, h, ol, rem_bytes(ol, *cp), *old(rp), rptr, rlen as int, *old(sp), sptr, old(g)@, old(gk)@),
        slots_distinct(ol, old(gk)@),
    ensures
        bufs_grow(*old(rp), *final(rp), rptr, rlen as int, rcap as int, *old(sp), *final(sp), sptr, old(g)@, final(g)@, old(gk)@, final(gk)@),
        sbuf_rest(*old(sp), *final(sp), final(g)@.len() as int, rcap - rlen),
        r.0 ==> *final(cnt) == final(g)@.len() && rlen + *final(cnt) <= rcap && r.1 >= 1 && o + r.1 <= oend(*oc, p as int)
            && bufs_ok(*c, *oc, h, ol, rem_bytes(ol, *cp), *final(rp), rptr, rlen as int, *final(sp), sptr, final(g)@, final(gk)@)
            && slots_distinct(ol, final(gk)@)
            && walk_ok(*oc, h, ol, *op, rem_bytes(ol, *cp), final(gk)@, p as int, o + r.1)
            && (forall|j2: int, k: int| #[trigger] has_slot(old(gk)@, j2, k) ==> has_slot(final(gk)@, j2, k)),
{
    let ghost pg = p as int;
    let ghost o0 = o as int;
    let ghost rem = rem_bytes(ol, *cp);
    let ghost j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == pg && ooff(ol, j) == o0;
    let ghost ob = obj(h, j);
    let ghost gk0 = gk@;
    proof {
        lemma_w();
        lemma_oobj(*c, *oc, h, ol, j);
        assert(os(*oc, pg) + pbytes(*c) < usize::MAX && oend(*oc, pg) <= c.pw - 1);
        assert(page@.addr + c.pw * W <= usize::MAX);
        assert forall|k: int| 0 <= k < lay(ob).size && #[trigger] ob.words[k] is Raw implies
            wperm_ok(*op, (pg, o + k), page, o + k) && op[(pg, o + k)].is_init()
            && op[(pg, o + k)].value() == raw(ob.words[k]) by {
            assert(op[(opg(ol, j), ooff(ol, j) + k)].is_init());
        }
    }
    let (sz, lo, hi) = obj_layout(c, page, o, Ghost(pg), Tracked(op), Ghost(ob), Ghost(c.pw as int), Tracked(ctp));
    let ok = scan_obj(c, oc, page, s, cd, p, o, sz, lo, hi, rptr, rlen, rcap, sptr, cnt, Ghost(h), Ghost(ol), Ghost(j),
                      g, gk, Tracked(ftp), Tracked(op), Tracked(cp), Tracked(rp), Tracked(sp));
    if !ok {
        return (false, sz);
    }
    proof {
        let o2 = o + sz;
        assert(sz == size(h, j) && 1 <= sz);
        assert forall|k: int| #[trigger] ol.contains_key(k) && opg(ol, k) == pg && ooff(ol, k) < o2 implies ooff(ol, k) + size(h, k) <= o2 by {
            if ooff(ol, k) >= o0 && k != j {
                lemma_oobj(*c, *oc, h, ol, k);
                assert(odisjoint(h, ol, j, k));
            }
        }
        assert forall|j2: int, k: int| ol.contains_key(j2) && opg(ol, j2) == pg && ooff(ol, j2) < o2 && rem(j2) && is_ref(obj(h, j2), k)
            && #[trigger] yref(h, obj(h, j2).words[k]) implies has_slot(gk@, j2, k) by {
            if j2 != j {
                if ooff(ol, j2) >= o0 {
                    lemma_oobj(*c, *oc, h, ol, j2);
                    assert(odisjoint(h, ol, j, j2));
                    assert(false);
                }
                assert(has_slot(gk0, j2, k));
            }
        }
        if o2 < oend(*oc, pg) {
            assert(ooff(ol, j) + size(h, j) == oend(*oc, opg(ol, j)) || ostart_ok(ol, *op, opg(ol, j), ooff(ol, j) + size(h, j)));
        }
    }
    (true, sz)
}

/// The card scan of old page `p` (start `s`, first card byte `cd`, used
/// words `e`): walks it from offset 0 to `e`, object by object, stepping
/// over fillers, and scans each object (`scan_obj`).
pub fn scan_page(c: &Ctx, oc: &OCtx, s: usize, cd: usize, e: usize, p: usize,
                 rptr: *mut usize, rlen: usize, rcap: usize, sptr: *mut usize, cnt: &mut usize,
                 Ghost(h): Ghost<H>, Ghost(ol): Ghost<Map<int, (int, int)>>,
                 g: &mut Ghost<Seq<AVal>>, gk: &mut Ghost<Seq<(int, int)>>,
                 Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ctp): Tracked<&Map<int, PointsTo<u16>>>,
                 Tracked(op): Tracked<&Map<(int, int), PointsTo<usize>>>, Tracked(cp): Tracked<&Map<(int, int), PointsTo<u8>>>,
                 Tracked(rp): Tracked<&mut Map<int, PointsTo<usize>>>, Tracked(sp): Tracked<&mut Map<int, PointsTo<usize>>>) -> (ok: bool)
    requires
        scan_ctx(*c, *oc, h, ol, *ftp, *ctp, *op, *cp),
        p < oc.no, s == os(*oc, p as int), cd == oc.cds@[p as int], e == oend(*oc, p as int),
        bufcap_ok(*old(rp), rptr, rlen as int, rcap as int, *old(sp), sptr),
        *old(cnt) == old(g)@.len(), rlen + *old(cnt) <= rcap,
        bufs_ok(*c, *oc, h, ol, rem_bytes(ol, *cp), *old(rp), rptr, rlen as int, *old(sp), sptr, old(g)@, old(gk)@),
        before_slot(ol, old(gk)@, p as int, 0), slots_distinct(ol, old(gk)@),
    ensures
        bufs_grow(*old(rp), *final(rp), rptr, rlen as int, rcap as int, *old(sp), *final(sp), sptr, old(g)@, final(g)@, old(gk)@, final(gk)@),
        sbuf_rest(*old(sp), *final(sp), final(g)@.len() as int, rcap - rlen),
        ok ==> *final(cnt) == final(g)@.len() && rlen + *final(cnt) <= rcap
            && bufs_ok(*c, *oc, h, ol, rem_bytes(ol, *cp), *final(rp), rptr, rlen as int, *final(sp), sptr, final(g)@, final(gk)@)
            && before_slot(ol, final(gk)@, p + 1, 0) && slots_distinct(ol, final(gk)@)
            && page_done(h, ol, rem_bytes(ol, *cp), final(gk)@, p as int, c.pw as int)
            && (forall|j2: int, k: int| #[trigger] has_slot(old(gk)@, j2, k) ==> has_slot(final(gk)@, j2, k)),
{
    proof { lemma_w(); lemma_filler_tag(); }
    let fw: usize = usize::MAX - 107;
    let page = c.base.with_addr(s);
    let ghost pg = p as int;
    let ghost rem = rem_bytes(ol, *cp);
    let ghost g0 = g@;
    let ghost gk0 = gk@;
    let ghost rp0 = *rp;
    let ghost sp0 = *sp;
    proof {
        assert(octx_ok(*c, *oc) && otiled(*c, *oc, h, ol, *op));
        assert(os(*oc, pg) + pbytes(*c) < usize::MAX && oend(*oc, pg) <= c.pw - 1);
        assert(page == optr(*c, *oc, pg));
        if e > 0 { assert(ostart_ok(ol, *op, pg, 0)); }
        assert(walk_ok(*oc, h, ol, *op, rem, gk@, pg, 0));
    }
    let mut o: usize = 0;
    while o < e
        invariant
            scan_ctx(*c, *oc, h, ol, *ftp, *ctp, *op, *cp),
            fw == filler_word(), rem == rem_bytes(ol, *cp),
            rp0 == *old(rp), sp0 == *old(sp), g0 == old(g)@, gk0 == old(gk)@,
            pg == p, p < oc.no, s == os(*oc, pg), cd == oc.cds@[pg], e == oend(*oc, pg), e <= c.pw - 1,
            page == optr(*c, *oc, pg), page@.addr == s, os(*oc, pg) + pbytes(*c) < usize::MAX,
            walk_ok(*oc, h, ol, *op, rem, gk@, pg, o as int),
            bufs_grow(rp0, *rp, rptr, rlen as int, rcap as int, sp0, *sp, sptr, g0, g@, gk0, gk@),
            sbuf_rest(sp0, *sp, g@.len() as int, rcap - rlen),
            *cnt == g@.len(), rlen + *cnt <= rcap,
            bufs_ok(*c, *oc, h, ol, rem, *rp, rptr, rlen as int, *sp, sptr, g@, gk@),
            slots_distinct(ol, gk@),
            forall|j2: int, k2: int| #[trigger] has_slot(gk0, j2, k2) ==> has_slot(gk@, j2, k2),
        decreases e - o,
    {
        let ghost o0 = o as int;
        proof {
            assert(page@.addr + c.pw * W <= usize::MAX);
            assert(owords_ok(*c, *oc, h, ol, *op));
            assert(wperm_ok(*op, (pg, o0), page, o0));
            assert(ostart_ok(ol, *op, pg, o0));
            if oobj_at(ol, pg, o0) {
                let j = choose|j: int| #[trigger] ol.contains_key(j) && opg(ol, j) == pg && ooff(ol, j) == o0;
                lemma_oobj(*c, *oc, h, ol, j);
                assert(op[(opg(ol, j), ooff(ol, j) + 0)].is_init());
            }
            assert(o * W <= c.pw * W) by (nonlinear_arith) requires o <= c.pw, W >= 1;
        }
        let hd = rd(page, o, Ghost((pg, o0)), Tracked(op));
        if hd == fw {
            proof { lemma_filler_step(*c, *oc, h, ol, *op, rem, gk@, pg, o0); }
            o = o + 1;
        } else {
            let ghost rp1 = *rp;
            let ghost sp1 = *sp;
            let ghost g1 = g@;
            let ghost gk1 = gk@;
            proof { assert(!ofiller(*op, pg, o0)); assert(oobj_at(ol, pg, o0)); }
            let (ok, sz) = scan_step(c, oc, page, s, cd, p, o, rptr, rlen, rcap, sptr, cnt, Ghost(h), Ghost(ol), g, gk,
                                     Tracked(ftp), Tracked(ctp), Tracked(op), Tracked(cp), Tracked(rp), Tracked(sp));
            proof {
                lemma_grow_trans(rp0, rp1, *rp, rptr, rlen as int, rcap as int, sp0, sp1, *sp, sptr, g0, g1, g@, gk0, gk1, gk@);
                lemma_rest_trans(sp0, sp1, *sp, g1.len() as int, g@.len() as int, rcap - rlen);
            }
            if !ok {
                return false;
            }
            proof {
                assert forall|j2: int, k2: int| #[trigger] has_slot(gk0, j2, k2) implies has_slot(gk@, j2, k2) by {
                    assert(has_slot(gk1, j2, k2));
                }
            }
            o = o + sz;
        }
    }
    proof {
        assert(before_slot(ol, gk@, p + 1, 0)) by {
            assert forall|i: int| 0 <= i < gk@.len() implies #[trigger] gslot(ol, gk@, i).0 < p + 1
                || (gslot(ol, gk@, i).0 == p + 1 && gslot(ol, gk@, i).1 < 0) by {
                assert(gslot(ol, gk@, i).0 < pg || (gslot(ol, gk@, i).0 == pg && gslot(ol, gk@, i).1 < o));
            }
        }
        assert forall|j: int, k: int| ol.contains_key(j) && opg(ol, j) == pg && ooff(ol, j) < c.pw && rem(j) && is_ref(obj(h, j), k)
            && #[trigger] yref(h, obj(h, j).words[k]) implies has_slot(gk@, j, k) by {
            lemma_oobj(*c, *oc, h, ol, j);
        }
    }
    true
}



/// Whether every card byte of old page `p` (first card byte `cd`) is zero:
/// a clean page holds no remembered object and is not walked.
pub fn page_clean(c: &Ctx, oc: &OCtx, cd: usize, p: usize, Tracked(cp): Tracked<&Map<(int, int), PointsTo<u8>>>) -> (r: bool)
    requires ctx_ok(*c), octx_ok(*c, *oc), cshape(*c, *oc, *cp), p < oc.no, cd == oc.cds@[p as int],
    ensures r ==> forall|q: int| 0 <= q < c.pw as int / (CARD_WORDS as int) ==> #[trigger] cp[(p as int, q)].value() == 0u8,
{
    let nc = c.pw / CARD_WORDS;
    proof { assert(os(*oc, p as int) % (W as int) == 0); assert(oc.cds@[p as int] + c.pw as int / (CARD_WORDS as int) <= usize::MAX); }
    let mut q: usize = 0;
    while q < nc
        invariant
            ctx_ok(*c), octx_ok(*c, *oc), cshape(*c, *oc, *cp), p < oc.no, cd == oc.cds@[p as int],
            nc == c.pw as int / (CARD_WORDS as int), cd + nc <= usize::MAX, q <= nc,
            forall|q2: int| 0 <= q2 < q ==> #[trigger] cp[(p as int, q2)].value() == 0u8,
        decreases nc - q,
    {
        proof { assert(cp.contains_key((p as int, q as int))); }
        let b = card_byte(oc, cd, q, Ghost(p as int), Ghost(nc as int), Tracked(cp));
        if b != 0 {
            return false;
        }
        q += 1;
    }
    true
}

/// A clean page is done: none of its objects is remembered.
proof fn lemma_clean_done(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, cp: Map<(int, int), PointsTo<u8>>,
                          gk: Seq<(int, int)>, p: int)
    requires
        mheap_ok(c, h), octx_ok(c, oc), old_ok(c, oc, h, ol), 0 <= p < oc.no,
        forall|q: int| 0 <= q < c.pw as int / (CARD_WORDS as int) ==> #[trigger] cp[(p, q)].value() == 0u8,
    ensures page_done(h, ol, rem_bytes(ol, cp), gk, p, c.pw as int),
{
    assert forall|j: int, k: int| ol.contains_key(j) && opg(ol, j) == p && ooff(ol, j) < c.pw && rem_bytes(ol, cp)(j)
        && is_ref(obj(h, j), k) && #[trigger] yref(h, obj(h, j).words[k]) implies has_slot(gk, j, k) by {
        lemma_oobj(c, oc, h, ol, j);
        let o = ooff(ol, j);
        assert(o < c.pw - 1);
        assert(o / 32 < c.pw as int / 32) by (nonlinear_arith) requires 0 <= o < c.pw, c.pw % 32 == 0;
        assert(cp[(p, o / (CARD_WORDS as int))].value() == 0u8);
    }
}
/// THE CARD SCAN: every old page in table order (`scan_page`). Either the
/// buffers overflowed (`false`; the real roots are unchanged), or the root
/// words `rlen ..` and the slot words hold exactly the gathered young
/// references of the remembered objects of the card bytes (`gen::
/// gathered`), with distinct slots, and the real roots are unchanged.
pub fn gather(c: &Ctx, oc: &OCtx, rptr: *mut usize, rlen: usize, rcap: usize, sptr: *mut usize,
              Ghost(h): Ghost<H>, Ghost(ol): Ghost<Map<int, (int, int)>>,
              Tracked(ftp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(ctp): Tracked<&Map<int, PointsTo<u16>>>,
              Tracked(otp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(oup): Tracked<&Map<int, PointsTo<usize>>>,
              Tracked(cdp): Tracked<&Map<int, PointsTo<usize>>>,
              Tracked(op): Tracked<&Map<(int, int), PointsTo<usize>>>, Tracked(cp): Tracked<&Map<(int, int), PointsTo<u8>>>,
              Tracked(rp): Tracked<&mut Map<int, PointsTo<usize>>>, Tracked(sp): Tracked<&mut Map<int, PointsTo<usize>>>)
              -> (r: (bool, usize, Ghost<Seq<AVal>>, Ghost<Seq<(int, int)>>))
    requires
        scan_ctx(*c, *oc, h, ol, *ftp, *ctp, *op, *cp), otabs_ok(*oc, *otp, *oup, *cdp),
        bufcap_ok(*old(rp), rptr, rlen as int, rcap as int, *old(sp), sptr),
    ensures
        bufcap_ok(*final(rp), rptr, rlen as int, rcap as int, *final(sp), sptr),
        final(rp).dom() == old(rp).dom() && final(sp).dom() == old(sp).dom(),
        forall|i: int| 0 <= i < rlen ==> #[trigger] final(rp)[i] == old(rp)[i],
        sbuf_rest(*old(sp), *final(sp), r.2@.len() as int, rcap - rlen),
        r.0 ==> r.1 == r.2@.len() && rlen + r.1 <= rcap
            && bufs_ok(*c, *oc, h, ol, rem_bytes(ol, *cp), *final(rp), rptr, rlen as int, *final(sp), sptr, r.2@, r.3@)
            && gathered(h, rem_bytes(ol, *cp), r.2@, r.3@) && slots_distinct(ol, r.3@),
{
    let ghost rem = rem_bytes(ol, *cp);
    let ghost rp0 = *rp;
    let ghost sp0 = *sp;
    let mut g: Ghost<Seq<AVal>> = Ghost(Seq::empty());
    let mut gk: Ghost<Seq<(int, int)>> = Ghost(Seq::empty());
    let mut cnt: usize = 0;
    let mut p: usize = 0;
    proof {
        assert(bufs_grow(rp0, *rp, rptr, rlen as int, rcap as int, sp0, *sp, sptr, g@, g@, gk@, gk@));
    }
    while p < oc.no
        invariant
            scan_ctx(*c, *oc, h, ol, *ftp, *ctp, *op, *cp), otabs_ok(*oc, *otp, *oup, *cdp),
            rem == rem_bytes(ol, *cp), rp0 == *old(rp), sp0 == *old(sp),
            p <= oc.no,
            bufs_grow(rp0, *rp, rptr, rlen as int, rcap as int, sp0, *sp, sptr, Seq::<AVal>::empty(), g@, Seq::<(int, int)>::empty(), gk@),
            sbuf_rest(sp0, *sp, g@.len() as int, rcap - rlen),
            cnt == g@.len(), rlen + cnt <= rcap,
            bufs_ok(*c, *oc, h, ol, rem, *rp, rptr, rlen as int, *sp, sptr, g@, gk@),
            before_slot(ol, gk@, p as int, 0), slots_distinct(ol, gk@),
            forall|p2: int| 0 <= p2 < p ==> #[trigger] page_done(h, ol, rem, gk@, p2, c.pw as int),
        decreases oc.no - p,
    {
        proof {
            assert(octx_ok(*c, *oc) && otabs_ok(*oc, *otp, *oup, *cdp));
            assert(wperm_ok(*otp, p as int, oc.otab, p as int) && wperm_ok(*oup, p as int, oc.oused, p as int));
            assert(wperm_ok(*cdp, p as int, oc.cdtab, p as int));
        }
        let s = trd(oc.otab, p, Ghost(oc.no as int), Tracked(otp));
        let e = trd(oc.oused, p, Ghost(oc.no as int), Tracked(oup));
        let cd = trd(oc.cdtab, p, Ghost(oc.no as int), Tracked(cdp));
        let ghost rp1 = *rp;
        let ghost sp1 = *sp;
        let ghost g1 = g@;
        let ghost gk1 = gk@;
        let clean = page_clean(c, oc, cd, p, Tracked(cp));
        let ok = if clean {
            proof {
                lemma_clean_done(*c, *oc, h, ol, *cp, gk@, p as int);
                assert(before_slot(ol, gk@, p + 1, 0)) by {
                    assert forall|i: int| 0 <= i < gk@.len() implies #[trigger] gslot(ol, gk@, i).0 < p + 1
                        || (gslot(ol, gk@, i).0 == p + 1 && gslot(ol, gk@, i).1 < 0) by {
                        assert(gslot(ol, gk@, i).0 < p || (gslot(ol, gk@, i).0 == p && gslot(ol, gk@, i).1 < 0));
                    }
                }
            }
            true
        } else {
            scan_page(c, oc, s, cd, e, p, rptr, rlen, rcap, sptr, &mut cnt, Ghost(h), Ghost(ol), &mut g, &mut gk,
                      Tracked(ftp), Tracked(ctp), Tracked(op), Tracked(cp), Tracked(rp), Tracked(sp))
        };
        proof {
            lemma_grow_trans(rp0, rp1, *rp, rptr, rlen as int, rcap as int, sp0, sp1, *sp, sptr,
                             Seq::<AVal>::empty(), g1, g@, Seq::<(int, int)>::empty(), gk1, gk@);
            lemma_rest_trans(sp0, sp1, *sp, g1.len() as int, g@.len() as int, rcap - rlen);
        }
        if !ok {
            return (false, cnt, g, gk);
        }
        proof {
            assert forall|p2: int| 0 <= p2 < p + 1 implies #[trigger] page_done(h, ol, rem, gk@, p2, c.pw as int) by {
                if p2 < p {
                    assert(page_done(h, ol, rem, gk1, p2, c.pw as int));
                    assert forall|j: int, k: int| ol.contains_key(j) && opg(ol, j) == p2 && ooff(ol, j) < c.pw && rem(j)
                        && is_ref(obj(h, j), k) && #[trigger] yref(h, obj(h, j).words[k]) implies has_slot(gk@, j, k) by {
                        assert(has_slot(gk1, j, k));
                    }
                }
            }
        }
        p += 1;
    }
    proof {
        assert(gathered(h, rem, g@, gk@)) by {
            assert forall|i: int| 0 <= i < g@.len() implies old_obj(h, (#[trigger] gk@[i]).0) && rem(gk@[i].0)
                && is_ref(obj(h, gk@[i].0), gk@[i].1) && g@[i] == obj(h, gk@[i].0).words[gk@[i].1] && yref(h, g@[i]) by {}
            assert forall|j: int, k: int| rem(j) && old_obj(h, j) && is_ref(obj(h, j), k)
                && #[trigger] yref(h, obj(h, j).words[k]) implies exists|i: int| 0 <= i < gk@.len() && #[trigger] gk@[i] == (j, k) by {
                assert(ol.contains_key(j));
                assert(old_ok(*c, *oc, h, ol));
                lemma_oobj(*c, *oc, h, ol, j);
                assert(octx_ok(*c, *oc));
                assert(page_done(h, ol, rem, gk@, opg(ol, j), c.pw as int));
                assert(has_slot(gk@, j, k));
            }
        }
    }
    (true, cnt, g, gk)
}

/// Entry `i`'s slot is one of the gathered ones.
pub open spec fn gslot_in(ol: Map<int, (int, int)>, gk: Seq<(int, int)>, key: (int, int)) -> bool {
    exists|i: int| 0 <= i < gk.len() && #[trigger] gslot(ol, gk, i) == key
}

/// The slot buffer: word `i` holds the address of entry `i`'s slot, which
/// is a word of an old page.
pub open spec fn sbuf_ok(c: Ctx, oc: OCtx, ol: Map<int, (int, int)>, gk: Seq<(int, int)>, sp: Map<int, PointsTo<usize>>,
                         sptr: *mut usize, n: int) -> bool {
    forall|i: int| 0 <= i < n ==> #[trigger] wperm_ok(sp, i, sptr, i) && sp[i].is_init()
        && 0 <= gslot(ol, gk, i).0 < oc.no && 0 <= gslot(ol, gk, i).1 < c.pw
        && sp[i].value() == oaddr(oc, gslot(ol, gk, i).0, gslot(ol, gk, i).1)
}

/// THE SLOT BUFFER AFTER A MINOR COLLECTION (what the glue's keep test of
/// the split rule reads, `rust_gen_split_keep`): its first `gk.len()` words,
/// at most `room`, are the gathered slots' addresses (`sbuf_ok`), none of
/// them 0; its words from `gk.len()` on, below `room`, are those of `sp0`
/// (before the call).
pub open spec fn sbuf_post(c: Ctx, oc: OCtx, ol: Map<int, (int, int)>, gk: Seq<(int, int)>, sp0: Map<int, PointsTo<usize>>,
                           sp1: Map<int, PointsTo<usize>>, sptr: *mut usize, room: int) -> bool {
    &&& gk.len() <= room
    &&& sbuf_ok(c, oc, ol, gk, sp1, sptr, gk.len() as int)
    &&& forall|i: int| 0 <= i < gk.len() ==> #[trigger] sp1[i].value() != 0usize
    &&& sbuf_rest(sp0, sp1, gk.len() as int, room)
}

/// THE WRITE-BACK: root word `rlen + i` into the slot of entry `i`, for
/// each of the `n` entries. Afterwards each gathered slot holds its root
/// word, every other old page word is unchanged.
pub fn scatter(c: &Ctx, oc: &OCtx, rptr: *mut usize, rlen: usize, sptr: *mut usize, n: usize,
               Ghost(ol): Ghost<Map<int, (int, int)>>, Ghost(gk): Ghost<Seq<(int, int)>>,
               Tracked(rp): Tracked<&Map<int, PointsTo<usize>>>, Tracked(sp): Tracked<&Map<int, PointsTo<usize>>>,
               Tracked(op): Tracked<&mut Map<(int, int), PointsTo<usize>>>)
    requires
        ctx_ok(*c), octx_ok(*c, *oc), gk.len() == n,
        forall|p: int, k: int| 0 <= p < oc.no && 0 <= k < c.pw ==> #[trigger] wperm_ok(*old(op), (p, k), optr(*c, *oc, p), k),
        rptr@.addr + (rlen + n) * W <= usize::MAX, sptr@.addr + n * W <= usize::MAX,
        forall|i: int| 0 <= i < n ==> #[trigger] wperm_ok(*rp, rlen + i, rptr, rlen + i) && rp[rlen + i].is_init(),
        sbuf_ok(*c, *oc, ol, gk, *sp, sptr, n as int),
        slots_distinct(ol, gk),
    ensures
        final(op).dom() == old(op).dom(),
        forall|p: int, k: int| 0 <= p < oc.no && 0 <= k < c.pw ==> #[trigger] wperm_ok(*final(op), (p, k), optr(*c, *oc, p), k),
        forall|i: int| 0 <= i < n ==> (#[trigger] final(op)[gslot(ol, gk, i)]).is_init()
            && final(op)[gslot(ol, gk, i)].value() == rp[rlen + i].value(),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] final(op)[key] == old(op)[key],
{
    let ghost op0 = *op;
    let mut i: usize = 0;
    while i < n
        invariant
            ctx_ok(*c), octx_ok(*c, *oc), gk.len() == n, i <= n, op0 == *old(op),
            op.dom() == op0.dom(),
            forall|p: int, k: int| 0 <= p < oc.no && 0 <= k < c.pw ==> #[trigger] wperm_ok(*op, (p, k), optr(*c, *oc, p), k),
            rptr@.addr + (rlen + n) * W <= usize::MAX, sptr@.addr + n * W <= usize::MAX,
            forall|i2: int| 0 <= i2 < n ==> #[trigger] wperm_ok(*rp, rlen + i2, rptr, rlen + i2) && rp[rlen + i2].is_init(),
            sbuf_ok(*c, *oc, ol, gk, *sp, sptr, n as int),
            slots_distinct(ol, gk),
            forall|i2: int| 0 <= i2 < i ==> (#[trigger] op[gslot(ol, gk, i2)]).is_init()
                && op[gslot(ol, gk, i2)].value() == rp[rlen + i2].value(),
            forall|key: (int, int)| !(exists|i2: int| 0 <= i2 < i && #[trigger] gslot(ol, gk, i2) == key) ==> #[trigger] op[key] == op0[key],
        decreases n - i,
    {
        let ghost ii = i as int;
        let ghost key = gslot(ol, gk, ii);
        proof {
            lemma_w();
            assert(wperm_ok(*rp, rlen + ii, rptr, rlen + ii));
            assert(wperm_ok(*sp, ii, sptr, ii));
            assert((rlen + i) * W <= (rlen + n) * W) by (nonlinear_arith) requires rlen + i <= rlen + n, W > 0;
            assert(i * W <= n * W) by (nonlinear_arith) requires i <= n, W > 0;
        }
        let v = rd(rptr, rlen + i, Ghost(rlen + ii), Tracked(rp));
        let a = rd(sptr, i, Ghost(ii), Tracked(sp));
        let slot = c.base.with_addr(a);
        proof {
            assert(wperm_ok(*op, key, optr(*c, *oc, key.0), key.1));
            assert(os(*oc, key.0) + pbytes(*c) < usize::MAX);
            assert(key.1 * W < pbytes(*c)) by (nonlinear_arith) requires key.1 < c.pw, pbytes(*c) == c.pw * W, W > 0;
            assert(at(slot, 0) == at(optr(*c, *oc, key.0), key.1));
        }
        let ghost op1 = *op;
        wr(slot, 0, v, Ghost(key), Tracked(op));
        proof {
            assert forall|p: int, k: int| 0 <= p < oc.no && 0 <= k < c.pw implies #[trigger] wperm_ok(*op, (p, k), optr(*c, *oc, p), k) by {
                assert(wperm_ok(op1, (p, k), optr(*c, *oc, p), k));
            }
            assert forall|i2: int| 0 <= i2 < i + 1 implies (#[trigger] op[gslot(ol, gk, i2)]).is_init()
                && op[gslot(ol, gk, i2)].value() == rp[rlen + i2].value() by {
                if i2 < ii {
                    assert(gslot(ol, gk, i2) != gslot(ol, gk, ii));
                    assert(op[gslot(ol, gk, i2)] == op1[gslot(ol, gk, i2)]);
                }
            }
            assert forall|key2: (int, int)| !(exists|i2: int| 0 <= i2 < i + 1 && #[trigger] gslot(ol, gk, i2) == key2)
                implies #[trigger] op[key2] == op0[key2] by {
                assert(key2 != key);
                assert(op[key2] == op1[key2]);
                if exists|i2: int| 0 <= i2 < i && #[trigger] gslot(ol, gk, i2) == key2 {
                    let i2 = choose|i2: int| 0 <= i2 < i && #[trigger] gslot(ol, gk, i2) == key2;
                    assert(false);
                }
            }
        }
        i += 1;
    }
    proof {
        assert forall|key: (int, int)| !gslot_in(ol, gk, key) implies #[trigger] op[key] == op0[key] by {
            if exists|i2: int| 0 <= i2 < n && #[trigger] gslot(ol, gk, i2) == key {
                let i2 = choose|i2: int| 0 <= i2 < n && #[trigger] gslot(ol, gk, i2) == key;
                assert(gslot_in(ol, gk, key));
            }
        }
    }
}


/// The old objects' words under the address map `a2`.
pub open spec fn old_words_ok(oc: OCtx, h: H, ol: Map<int, (int, int)>, op: Map<(int, int), PointsTo<usize>>, a2: Seq<usize>) -> bool {
    forall|j: int, k: int| ol.contains_key(j) && 0 <= k < size(h, j) ==>
        (#[trigger] op[(opg(ol, j), ooff(ol, j) + k)]).is_init() && op[(opg(ol, j), ooff(ol, j) + k)].value() == wval(obj(h, j), a2, k)
}

/// Slot `(j, k)` of a located old object is gathered as entry `i` when
/// entry `i`'s slot word is its word (old objects do not overlap).
proof fn lemma_slot_owner(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, gk: Seq<(int, int)>, i: int, j: int, k: int)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), 0 <= i < gk.len(), ol.contains_key(gk[i].0), is_ref(obj(h, gk[i].0), gk[i].1),
        ol.contains_key(j), 0 <= k < size(h, j), gslot(ol, gk, i) == (opg(ol, j), ooff(ol, j) + k),
    ensures gk[i] == (j, k),
{
    let j2 = gk[i].0;
    lemma_oobj(c, oc, h, ol, j2);
    if j2 != j {
        assert(odisjoint(h, ol, j, j2));
        assert(false);
    }
}

/// THE OLD OBJECTS AFTER THE WRITE-BACK: if the root words of the gathered
/// entries hold their values under the new address map `a2` (what the
/// whole-heap collection on the shadow proves for its roots) and were
/// written back (`scatter`), and `a2` keeps every old address, then under
/// the invariant every word of every located old object is its abstract
/// word under `a2`: references to promoted young objects point to their
/// new places, everything else is as it was.
pub proof fn lemma_old_words(c: Ctx, oc: OCtx, h: H, ol: Map<int, (int, int)>, op0: Map<(int, int), PointsTo<usize>>,
                             op1: Map<(int, int), PointsTo<usize>>, rem: spec_fn(int) -> bool, g: Seq<AVal>, gk: Seq<(int, int)>,
                             rp: Map<int, PointsTo<usize>>, rlen: int, a2: Seq<usize>)
    requires
        mheap_ok(c, h), old_ok(c, oc, h, ol), owords_ok(c, oc, h, ol, op0),
        rs_ok(h, rem), gathered(h, rem, g, gk),
        forall|i: int| 0 <= i < gk.len() ==> ol.contains_key((#[trigger] gk[i]).0),
        a2.len() == h.objs.len(),
        forall|j: int| 0 <= j < h.objs.len() && !from(h, j) ==> #[trigger] a2[j] == h.addr[j],
        forall|i: int| 0 <= i < gk.len() ==> (#[trigger] op1[gslot(ol, gk, i)]).is_init()
            && op1[gslot(ol, gk, i)].value() == rp[rlen + i].value(),
        forall|i: int| 0 <= i < gk.len() ==> #[trigger] rp[rlen + i].value() == enc(a2, g[i]),
        forall|key: (int, int)| !gslot_in(ol, gk, key) ==> #[trigger] op1[key] == op0[key],
    ensures old_words_ok(oc, h, ol, op1, a2),
{
    assert forall|j: int, k: int| ol.contains_key(j) && 0 <= k < size(h, j) implies
        (#[trigger] op1[(opg(ol, j), ooff(ol, j) + k)]).is_init() && op1[(opg(ol, j), ooff(ol, j) + k)].value() == wval(obj(h, j), a2, k) by {
        lemma_oobj(c, oc, h, ol, j);
        let o = obj(h, j);
        let key = (opg(ol, j), ooff(ol, j) + k);
        if is_ref(o, k) && yref(h, o.words[k]) {
            assert(rem(j));
            let i = choose|i: int| 0 <= i < gk.len() && #[trigger] gk[i] == (j, k);
            assert(gslot(ol, gk, i) == key);
            assert(rp[rlen + i].value() == enc(a2, g[i]));
        } else {
            if gslot_in(ol, gk, key) {
                let i = choose|i: int| 0 <= i < gk.len() && #[trigger] gslot(ol, gk, i) == key;
                assert(ol.contains_key(gk[i].0));
                lemma_slot_owner(c, oc, h, ol, gk, i, j, k);
                assert(false);
            }
            assert(op1[key] == op0[key]);
            assert(op0[key].value() == wval(o, h.addr, k));
            if is_ref(o, k) {
                assert(slot_ok(c, h.objs.len() as int, o.words[k]));
            } else {
                assert(o.words[k] is Raw);
            }
        }
    }
}
} // verus!
