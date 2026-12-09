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

//! The VM's entry into the in-place collector: the C function
//! `toit_gc_collect_inplace`, which src/sandbox_gc.cc calls for a
//! collection of a sandboxed (untrusted) process's heap when the VM is
//! built with TOIT_SANDBOX_RUST_GC (TRUSTED.md section 10).
//!
//! The one trusted step is `derive`: from the C++'s arguments it produces
//! the ghost description of the heap and the permissions of the words the
//! collection reads and writes, and assumes that they satisfy
//! `icollect::collect_ip`'s preconditions (`entry_ok`). Everything after it
//! is verified: `collect_inplace` calls `collect_ip` with what `derive`
//! gave, so Verus checks that `entry_ok` is exactly enough.

use vstd::prelude::*;
use vstd::raw_ptr::*;
use crate::*;
use crate::model::*;
use crate::layout::*;
use crate::space::*;
use crate::cheney::*;
use crate::fin::*;
use crate::weak::*;
use crate::mark::*;
use crate::dest::*;
use crate::statement::*;
use crate::icollect::*;
use crate::inplace::*;
use crate::gen::*;
use crate::gscan::*;
use crate::gmin::*;
use crate::grun::*;
use crate::gentry::*;

verus! {

/// What the derivation gives: the contexts built from the C++'s arguments
/// (their executable fields are the arguments, `derive`'s postcondition)
/// and the ghost state of the collection.
pub struct Derived {
    pub c: Ctx,
    pub m: MCtx,
    pub l: LCtx,
    pub h: Ghost<H>,
    pub rv: Ghost<Seq<AVal>>,
    pub nodes: Ghost<Seq<Node>>,
    pub st: Tracked<St>,
    pub ro: Tracked<Ro>,
    pub mtp: Tracked<Map<int, PointsTo<usize>>>,
    pub ltp: Tracked<Map<int, PointsTo<usize>>>,
    pub mb: Tracked<Map<(int, int), PointsTo<u32>>>,
    pub lw: Tracked<Map<(int, int), PointsTo<usize>>>,
    pub nm: Tracked<Map<int, PointsTo<usize>>>,
    pub tup: Tracked<Map<int, PointsTo<usize>>>,
}

/// The entry obligations: `collect_ip`'s preconditions for the derived
/// state, with the root array at `rptr` (`rlen` words), the node array at
/// `nptr` (`nn` nodes of six words, the first `ncb` the callback
/// finalizers) and the new tops at `tused`. TRUSTED.md section 10 says
/// which C++ code establishes each clause.
pub open spec fn entry_ok(d: Derived, rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize,
                          tused: *mut usize) -> bool {
    let c = d.c;
    let h = d.h@;
    let rv = d.rv@;
    let nodes = d.nodes@;
    let st = d.st@;
    let ro = d.ro@;
    // (E1) The heap: well formed, its pages and the class table.
    &&& ctx_ok(c) &&& ftab_ok(c, ro.ftp) &&& ctab_ok(c, ro.ctp)
    &&& heap_ok(c, h) &&& others_ok(h, ro.others) &&& from_ok(c, h, st.fp)
    // (E2) The roots.
    &&& roots_in(c, h, st.rp, rptr, rv) &&& rv.len() == rlen
    // (E3) The mark bits and line words of the pages.
    &&& mctx_ok(c, d.m) &&& mtab_ok(c, d.m, d.mtp@) &&& mperm(c, d.m, d.mb@)
    &&& lctx_ok(c, d.l) &&& ltab_ok(c, d.l, d.ltp@) &&& lshape(c, d.l, d.lw@)
    // (E4) The finalizer nodes.
    &&& c.map_cid != c.list_cid &&& keys_ok(h, nodes, ncb as int)
    &&& ncb <= nn &&& nodes.len() == nn
    &&& forall|q: int| 0 <= q < ncb ==> (#[trigger] nodes[q]).kind <= KIND_WEAK_QUEUED
    &&& forall|q: int| ncb <= q < nn ==> (#[trigger] nodes[q]).kind == KIND_VM
    &&& forall|q: int| 0 <= q < nn ==> slot_ok(c, h.objs.len() as int, (#[trigger] nodes[q]).key)
            && slot_ok(c, h.objs.len() as int, nodes[q].lam) && !nodes[q].hid && !nodes[q].zap
    &&& nodes_mem(d.nm@, nptr, nn as int)
    &&& forall|q: int| 0 <= q < nn ==> #[trigger] node_in(d.nm@, h, nodes[q], q)
    // (E5) The table of new tops.
    &&& c.nf >= 1 &&& tused@.addr + c.nf * W <= usize::MAX
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(d.tup@, p, tused, p)
}

/// TRUSTED (derivation point, the only one of the crate): the C++ caller
/// (`SandboxRustCollector`, src/sandbox_gc.cc) hands over a process heap
/// that satisfies `entry_ok` for the given arguments, and exclusive access
/// to every word it describes for the duration of the call (TRUSTED.md
/// sections 8 and 10).
#[verifier::external_body]
fn derive(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize, sw: usize, null: usize,
          smin: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
          mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
          rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize) -> (d: Derived)
    ensures
        d.c.base == base, d.c.ftab == ftab, d.c.nf == nf, d.c.pw == pw, d.c.ctab == ctab, d.c.ncls == ncls,
        d.c.sw == sw, d.c.null == null, d.c.fused == core::ptr::null_mut::<usize>(), !d.c.tail, d.c.smin == smin,
        d.c.map_cid == map_cid, d.c.list_cid == list_cid, d.c.tomb_cid == tomb_cid, d.c.large_cid == large_cid,
        d.m.mtab == mtab, d.m.mbase == mbase, d.l.ltab == ltab, d.l.lbase == lbase,
        entry_ok(d, rptr, rlen, nptr, ncb, nn, tused),
{
    Derived {
        c: Ctx { base, ftab, nf, pw, ctab, ncls, sw, null, nullid: Ghost::assume_new(), fused: core::ptr::null_mut(),
                 tail: false, smin, map_cid, list_cid, tomb_cid, large_cid, fss: Ghost::assume_new(), cbs: Ghost::assume_new() },
        m: MCtx { mtab, mbase, mss: Ghost::assume_new() },
        l: LCtx { ltab, lbase, lss: Ghost::assume_new() },
        h: Ghost::assume_new(),
        rv: Ghost::assume_new(),
        nodes: Ghost::assume_new(),
        st: Tracked::assume_new(),
        ro: Tracked::assume_new(),
        mtp: Tracked::assume_new(),
        ltp: Tracked::assume_new(),
        mb: Tracked::assume_new(),
        lw: Tracked::assume_new(),
        nm: Tracked::assume_new(),
        tup: Tracked::assume_new(),
    }
}

/// One in-place collection of the heap the arguments describe (`derive`'s
/// parameters; the C++ meaning of each is in TRUSTED.md section 10).
/// Returns the number of pages in use after the collection, `tn >= 1`,
/// with `tused[0..tn)` their new tops in words; the C++ frees the pages
/// from `tn` on. Returns 0 if the page table fails the checks of
/// `collect_ip` (`check_ftab`, `check_pages_high`): then nothing was
/// written.
///
/// The heap never grows in a collection (the heap quota, docs/
/// sandbox-guarantee.md clause 10): the pages in use afterwards are some of
/// the `nf` pages it had, `tn <= nf`; the collection takes no page (it has
/// no to-space), so its working reservation of pages is 0.
pub fn collect_inplace(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize, sw: usize,
                       null: usize, smin: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                       mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                       rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize) -> (tn: usize)
    ensures tn == 0 || 1 <= tn <= nf,
{
    let d = derive(base, ftab, nf, pw, ctab, ncls, sw, null, smin, map_cid, list_cid, tomb_cid, large_cid,
                   mtab, mbase, ltab, lbase, rptr, rlen, nptr, ncb, nn, tused);
    let Tracked(mut st) = d.st;
    let Tracked(ro) = d.ro;
    let Tracked(mtp) = d.mtp;
    let Tracked(ltp) = d.ltp;
    let Tracked(mut lw) = d.lw;
    let Tracked(mut nm) = d.nm;
    let Tracked(mut tup) = d.tup;
    match collect_ip(&d.c, &d.m, &d.l, rptr, rlen, nptr, ncb, nn, tused, d.h, d.rv, d.nodes, Tracked(&mut st), Tracked(&ro),
                     Tracked(&mtp), Tracked(&ltp), d.mb, Tracked(&mut lw), Tracked(&mut nm), Tracked(&mut tup)) {
        Some((tn, mk, pl)) => {
            proof {
                let c = d.c;
                let h = d.h@;
                let sti = ip_st(c, h, mk@, pl@, st.fp, st.rp, tup, tn as int);
                let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
                    #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb as int), fin_done(c, hw, hf, sti, d.rv@, nodesw, nm, ncb as int, nn as int, main)]
                    hide_ok(c, h, hs, d.nodes@, nodes2, ncb as int) && weak_ok(c, hs, hw, nodes2, nodesw, ncb as int)
                    && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
                    && ip_collected(c, hf, sti, rptr, d.rv@, fin_roots(d.rv@, nodesw), tused, tn as int)
                    && fin_done(c, hw, hf, sti, d.rv@, nodesw, nm, ncb as int, nn as int, main)
                    && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == d.nodes@[q].key
                        && nodesw[q].lam == d.nodes@[q].lam && nodesw[q].kind == d.nodes@[q].kind);
                assert(ip_pages(c, hf, sti, tused, tn as int));
            }
            tn
        },
        None => 0,
    }
}

// ---------------------------------------------------------------------------
// The minor collection's entry (GENERATIONAL.md sections 9 and 15; CMake
// TOIT_SANDBOX_RUST_GC_GEN, hosts only, default off).

/// What the minor derivation gives: the whole-heap derivation's contexts
/// and ghost state for the young pages (`d`), the old space (`oc`, its
/// located objects `ol`, the tables', words' and card bytes' permissions),
/// the running stack's object id `x` (or an id that is no old object) and
/// the slot buffer's permissions.
pub struct DerivedMinor {
    pub d: Derived,
    pub oc: OCtx,
    pub ol: Ghost<Map<int, (int, int)>>,
    pub x: Ghost<int>,
    pub otp: Tracked<Map<int, PointsTo<usize>>>,
    pub oup: Tracked<Map<int, PointsTo<usize>>>,
    pub cdp: Tracked<Map<int, PointsTo<usize>>>,
    pub op: Tracked<Map<(int, int), PointsTo<usize>>>,
    pub cp: Tracked<Map<(int, int), PointsTo<u8>>>,
    pub sp: Tracked<Map<int, PointsTo<usize>>>,
}

/// The minor entry obligations (T1, clauses E1-E9; PROPOSED: awaiting the
/// owner): `gmin::minor_collect`'s precondition for the derived state, but
/// for what `collect_minor` establishes itself: `octx_ok` (checked at run
/// time, `gentry::check_octx`; only the tables' lengths are derived) and
/// the running stack's card (E7 is derived for every old object but the
/// running stack `x`; `collect_minor` dirties `x`'s card with
/// `grun::mark_running` when it is on an old page, at `(run_p, run_o)`;
/// `run_p >= no` says the running stack is no old object).
pub open spec fn entry_minor_ok(dm: DerivedMinor, rptr: *mut usize, rlen: usize, rcap: usize, sptr: *mut usize,
                                nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize, run_p: usize, run_o: usize) -> bool {
    let d = dm.d;
    let c = d.c;
    let h = d.h@;
    let rv = d.rv@;
    let nodes = d.nodes@;
    let st = d.st@;
    let ro = d.ro@;
    let oc = dm.oc;
    let ol = dm.ol@;
    let x = dm.x@;
    // (E1) The young pages and the minor heap: mheap_ok for heap_ok, the
    // header permissions of the objects on no page (the program heap).
    &&& ctx_ok(c) &&& ftab_ok(c, ro.ftp) &&& ctab_ok(c, ro.ctp)
    &&& mheap_ok(c, h) &&& others_rest(h, ol, ro.others) &&& from_ok(c, h, st.fp)
    // (E2) The roots, the first rlen words of the root array.
    &&& roots_in(c, h, st.rp, rptr, rv) &&& rv.len() == rlen
    // (E3) The mark bits and line words of the young pages.
    &&& mctx_ok(c, d.m) &&& mtab_ok(c, d.m, d.mtp@) &&& mperm(c, d.m, d.mb@)
    &&& lctx_ok(c, d.l) &&& ltab_ok(c, d.l, d.ltp@) &&& lshape(c, d.l, d.lw@)
    // (E4) The finalizer nodes.
    &&& c.map_cid != c.list_cid &&& keys_ok(h, nodes, ncb as int)
    &&& ncb <= nn &&& nodes.len() == nn
    &&& forall|q: int| 0 <= q < ncb ==> (#[trigger] nodes[q]).kind <= KIND_WEAK_QUEUED
    &&& forall|q: int| ncb <= q < nn ==> (#[trigger] nodes[q]).kind == KIND_VM
    &&& forall|q: int| 0 <= q < nn ==> slot_ok(c, h.objs.len() as int, (#[trigger] nodes[q]).key)
            && slot_ok(c, h.objs.len() as int, nodes[q].lam) && !nodes[q].hid && !nodes[q].zap
    &&& nodes_mem(d.nm@, nptr, nn as int)
    &&& forall|q: int| 0 <= q < nn ==> #[trigger] node_in(d.nm@, h, nodes[q], q)
    // (E5) The table of new tops.
    &&& c.nf >= 1 &&& tused@.addr + c.nf * W <= usize::MAX
    &&& forall|p: int| 0 <= p < c.nf ==> #[trigger] wperm_ok(d.tup@, p, tused, p)
    // (E6) The old pages (octx_ok's table properties are checked at run time).
    &&& octx_shape(oc) &&& otabs_ok(oc, dm.otp@, dm.oup@, dm.cdp@)
    &&& old_ok(c, oc, h, ol) &&& owords_ok(c, oc, h, ol, dm.op@) &&& otiled(c, oc, h, ol, dm.op@)
    &&& cshape(c, oc, dm.cp@)
    // (E7) The remembered-set invariant but for the running stack, and
    // where the running stack is.
    &&& rs_ok_but(h, rem_bytes(ol, dm.cp@), x)
    &&& run_p < oc.no ==> ol.contains_key(x) && ol[x] == (run_p as int, run_o as int)
    &&& run_p >= oc.no ==> !old_obj(h, x)
    // (E8) The young table sorted and the young pages the from-space: as
    // E1 for ftab, checked at run time (space::check_ftab in minor_collect).
    // (E9) The buffers.
    &&& bufcap_ok(st.rp, rptr, rlen as int, rcap as int, dm.sp@, sptr)
}

/// PROPOSED: awaiting the owner. TRUSTED (derivation point of the minor
/// collection, the crate's second; GENERATIONAL.md section 9, T1, and
/// TRUSTED.md "PROPOSED: awaiting the owner"):
///
/// The C++ caller (`SandboxRustCollector::collect_minor`, src/sandbox_gc.cc,
/// CMake `TOIT_SANDBOX_RUST_GC_GEN`, default off) hands over a process heap
/// whose pages are split into the young pages (`ftab`, `nf` pages: the pages
/// allocated since the last collection, in address order) and the old pages
/// (`otab`, `no` pages), and exclusive access to every word described below
/// for the duration of the call. Its postcondition is `gmin::minor_collect`'s
/// precondition word for word (Verus checks that: the verified
/// `entry::collect_minor` calls `minor_collect` with what `derive_minor`
/// returns). Clauses E1-E5 are `entry::derive`'s (TRUSTED.md section 10)
/// with three changes: in E1, `mheap_ok` replaces `heap_ok` (objects outside
/// the young pages may refer to young objects) and `others_rest` replaces
/// `others_ok` (header permissions only for the objects that are on no
/// page: the program heap); in E2 the root array has room for `rcap`
/// words, the first `rlen` the roots of `sandbox_gc_roots`; in E3 the mark
/// and line words are those of the young pages only. [Stage C amendment,
/// GENERATIONAL.md section 15.3: in E4 a callback node whose key is an
/// object on an old page is handed over with the queued Toit kind
/// (`KIND_TOIT_QUEUED`: its verdict is KEEP, `gfin::theorem_queued_keep`;
/// the C++ keeps it in its own list), and a VM node whose key is an object
/// on an old page is left out (the collector would DELETE it,
/// `gfin::theorem_old_key_delete`; its key does not move and it has no
/// lambda).] New clauses:
///
/// - E6, the old pages. `octx_ok`: each old page start word-aligned with a
///   page of room above it, its used words below its last word, its first
///   card byte at `cdtab[p] = GcMetadata::remembered_set_for(otab[p])` with
///   `pw / 32` card bytes in the address space (checked at run time, like
///   `space::check_ftab`, before anything is read; the collection is skipped
///   otherwise); `otabs_ok`: the three tables' permissions and contents;
///   `old_ok`: every object of the process heap that is not on a young page
///   is located on an old page (page, word offset), below the page's used
///   words, at its address, and located objects do not overlap; `owords_ok`:
///   the permissions of every word of every old page, holding the old
///   objects' words under the old address map; `otiled`: the old objects and
///   one-word fillers tile each old page from offset 0 up to its used words
///   (the old pages are the pages previous collections kept, compacted:
///   their tiling when the last collection returned is a theorem,
///   `tiling::theorem_next_old_tiled` after a minor collection and
///   `tiling::lemma_kept_otiled` after a full one; derived here are only
///   three things: (i) no header word and no filler word of an old page
///   changed since that collection returned, (ii) no object changed its size
///   in place, (iii) the C++ hands the old pages over in the protocol's order
///   (the previous old pages, then the kept young pages in table order) with
///   the used words the collection returned); `cshape`: the permission of
///   every card byte of every old page.
/// - E7, the remembered-set invariant. `rs_ok(h, rem_bytes(ol, cp))`: every
///   old object holding a reference to a young object in a reference slot
///   has a non-zero byte at the card of its header. Why it holds: the last
///   collection left no young object (`gen::lemma_rs_empty_young`); since
///   then every store of a reference into an existing object went through a
///   barrier that marks the card of the object's header: the verified core's
///   `Heap::set_field`, `set_element`, `array_copy` and `set_word` (their
///   contracts imply the invariant's preservation: stage D, `view::rs_inv`),
///   the C++ primitives of the untrusted set (none writes a reference into
///   an existing object without the barrier: study (e), to be proved per
///   primitive in stage E), the running stack (its card is marked by the
///   minor collection itself before the scan: `grun::mark_running`, called
///   by `collect_minor`; so the derived form is `grun::rs_ok_but` for the
///   running stack `x`, with `x`'s place `(run_p, run_o)` when it is on an
///   old page and `run_p >= no` when it is no old object); allocation
///   appends young objects only (no direct old-space allocation in this
///   design); the program heap holds no young reference (it is immutable and
///   built before any process heap).
/// - E8, the young table is sorted and the young pages are the from-space
///   (as E1 for `ftab`; `check_ftab` checks it at run time).
/// - E9, the buffers. `bufcap_ok`: the root array's words `rlen .. rcap` and
///   the slot buffer's `rcap - rlen` words with their permissions, distinct
///   from every other word described (the glue's tables,
///   `TwoSpaceHeap::rust_gen_tables_`, grown with the old space).
///
/// What the C++ does with the results is the assumption
/// `sandbox_gc_minor_verdicts` (T2, PROPOSED: awaiting the owner).
#[verifier::external_body]
fn derive_minor(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize, sw: usize, null: usize,
                smin: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                rptr: *mut usize, rlen: usize, rcap: usize, sptr: *mut usize, nptr: *mut usize, ncb: usize, nn: usize,
                tused: *mut usize, otab: *mut usize, oused: *mut usize, cdtab: *mut usize, no: usize, cbase: *mut u8,
                run_p: usize, run_o: usize) -> (dm: DerivedMinor)
    ensures
        dm.d.c.base == base, dm.d.c.ftab == ftab, dm.d.c.nf == nf, dm.d.c.pw == pw, dm.d.c.ctab == ctab, dm.d.c.ncls == ncls,
        dm.d.c.sw == sw, dm.d.c.null == null, dm.d.c.fused == core::ptr::null_mut::<usize>(), !dm.d.c.tail, dm.d.c.smin == smin,
        dm.d.c.map_cid == map_cid, dm.d.c.list_cid == list_cid, dm.d.c.tomb_cid == tomb_cid, dm.d.c.large_cid == large_cid,
        dm.d.m.mtab == mtab, dm.d.m.mbase == mbase, dm.d.l.ltab == ltab, dm.d.l.lbase == lbase,
        dm.oc.otab == otab, dm.oc.oused == oused, dm.oc.cdtab == cdtab, dm.oc.no == no, dm.oc.cbase == cbase,
        entry_minor_ok(dm, rptr, rlen, rcap, sptr, nptr, ncb, nn, tused, run_p, run_o),
{
    DerivedMinor {
        d: Derived {
            c: Ctx { base, ftab, nf, pw, ctab, ncls, sw, null, nullid: Ghost::assume_new(), fused: core::ptr::null_mut(),
                     tail: false, smin, map_cid, list_cid, tomb_cid, large_cid, fss: Ghost::assume_new(), cbs: Ghost::assume_new() },
            m: MCtx { mtab, mbase, mss: Ghost::assume_new() },
            l: LCtx { ltab, lbase, lss: Ghost::assume_new() },
            h: Ghost::assume_new(),
            rv: Ghost::assume_new(),
            nodes: Ghost::assume_new(),
            st: Tracked::assume_new(),
            ro: Tracked::assume_new(),
            mtp: Tracked::assume_new(),
            ltp: Tracked::assume_new(),
            mb: Tracked::assume_new(),
            lw: Tracked::assume_new(),
            nm: Tracked::assume_new(),
            tup: Tracked::assume_new(),
        },
        oc: OCtx { otab, oused, cdtab, no, cbase, oss: Ghost::assume_new(), ous: Ghost::assume_new(), cds: Ghost::assume_new() },
        ol: Ghost::assume_new(),
        x: Ghost::assume_new(),
        otp: Tracked::assume_new(),
        oup: Tracked::assume_new(),
        cdp: Tracked::assume_new(),
        op: Tracked::assume_new(),
        cp: Tracked::assume_new(),
        sp: Tracked::assume_new(),
    }
}

/// The result of a minor collection that ran out of root-buffer room
/// (`MINOR_FULL`): the caller runs a full collection.
pub const MINOR_RESULT_FULL: usize = usize::MAX;

/// One minor collection of the heap the arguments describe (`derive_minor`'s
/// parameters; the C++ meaning of each in TRUSTED.md, "PROPOSED: awaiting the
/// owner"). Returns:
/// - `1 <= tn <= nf`: `MINOR_DONE` with `tn` young pages kept, their new tops
///   in `tused[0..tn)`; the C++ relinks them as old pages (T2);
/// - `MINOR_RESULT_FULL`: the root buffer filled up; nothing of the heap
///   changed (the running stack's card may be dirty): the C++ runs a full
///   collection;
/// - 0: a table failed its run-time check (`check_octx`, `check_ftab`);
///   nothing of the heap changed: the C++ runs a full collection.
pub fn collect_minor(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize, sw: usize,
                     null: usize, smin: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                     mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                     rptr: *mut usize, rlen: usize, rcap: usize, sptr: *mut usize, nptr: *mut usize, ncb: usize, nn: usize,
                     tused: *mut usize, otab: *mut usize, oused: *mut usize, cdtab: *mut usize, no: usize, cbase: *mut u8,
                     run_p: usize, run_o: usize) -> (r: usize)
    ensures r == 0 || r == MINOR_RESULT_FULL || 1 <= r <= nf,
{
    let dm = derive_minor(base, ftab, nf, pw, ctab, ncls, sw, null, smin, map_cid, list_cid, tomb_cid, large_cid,
                          mtab, mbase, ltab, lbase, rptr, rlen, rcap, sptr, nptr, ncb, nn, tused,
                          otab, oused, cdtab, no, cbase, run_p, run_o);
    let d = dm.d;
    let oc = dm.oc;
    let Ghost(ol) = dm.ol;
    let Ghost(x) = dm.x;
    let Tracked(mut st) = d.st;
    let Tracked(ro) = d.ro;
    let Tracked(mtp) = d.mtp;
    let Tracked(ltp) = d.ltp;
    let Tracked(mut lw) = d.lw;
    let Tracked(mut nm) = d.nm;
    let Tracked(mut tup) = d.tup;
    let Tracked(otp) = dm.otp;
    let Tracked(oup) = dm.oup;
    let Tracked(cdp) = dm.cdp;
    let Tracked(mut op) = dm.op;
    let Tracked(mut cp) = dm.cp;
    let Tracked(mut sp) = dm.sp;
    if !check_octx(&d.c, &oc, Tracked(&otp), Tracked(&oup), Tracked(&cdp)) {
        return 0;
    }
    let ghost h = d.h@;
    let ghost cp0 = cp;
    proof { lemma_ol_in(d.c, oc, h, ol); }
    if run_p < oc.no {
        proof {
            lemma_w();
            assert(wperm_ok(cdp, run_p as int, oc.cdtab, run_p as int));
            assert(run_p * W <= oc.no * W) by (nonlinear_arith) requires run_p <= oc.no, W > 0;
            assert(ol.contains_key(x));
        }
        let cd = rd(oc.cdtab, run_p, Ghost(run_p as int), Tracked(&cdp));
        mark_running(&d.c, &oc, cd, run_p, run_o, Ghost(ol), Ghost(x), Tracked(&mut cp));
        proof { lemma_rs_running(h, rem_bytes(ol, cp0), rem_bytes(ol, cp), x); }
    } else {
        proof { lemma_rs_running(h, rem_bytes(ol, cp0), rem_bytes(ol, cp0), x); }
    }
    let ghost nodes = d.nodes@;
    let (code, tn, sti, _g, _gk) = minor_collect(&d.c, &d.m, &d.l, &oc, rptr, rlen, rcap, sptr, nptr, ncb, nn, tused,
                                                 d.h, Ghost(ol), d.rv, d.nodes, Tracked(&mut st), Tracked(ro),
                                                 Tracked(&mtp), Tracked(&ltp), d.mb, Tracked(&mut lw), Tracked(&mut nm),
                                                 Tracked(&mut tup), Tracked(&otp), Tracked(&oup), Tracked(&cdp),
                                                 Tracked(&mut op), Tracked(&cp), Tracked(&mut sp));
    if code == MINOR_DONE {
        proof {
            let c = d.c;
            let h1 = shadow(c, h);
            let s = sti@;
            let rv2 = d.rv@ + _g@;
            assert(ip_done(c, h1, s, rptr, rv2, nodes, nm, ncb as int, nn as int, tused, tn as int));
            let (hs, nodes2, hw, nodesw, hf, main) = choose|hs: H, nodes2: Seq<Node>, hw: H, nodesw: Seq<Node>, hf: H, main: Set<int>|
                #![trigger weak_ok(c, hs, hw, nodes2, nodesw, ncb as int), fin_done(c, hw, hf, s, rv2, nodesw, nm, ncb as int, nn as int, main)]
                hide_ok(c, h1, hs, nodes, nodes2, ncb as int) && weak_ok(c, hs, hw, nodes2, nodesw, ncb as int)
                && heap_ok(c, hs) && heap_ok(c, hw) && heap_ok(c, hf)
                && ip_collected(c, hf, s, rptr, rv2, fin_roots(rv2, nodesw), tused, tn as int)
                && fin_done(c, hw, hf, s, rv2, nodesw, nm, ncb as int, nn as int, main)
                && nodesw.len() == nn && (forall|q: int| 0 <= q < nn ==> (#[trigger] nodesw[q]).key == nodes[q].key
                    && nodesw[q].lam == nodes[q].lam && nodesw[q].kind == nodes[q].kind)
                && crate::tiling::kept_dense(hf, s, tn as int);
            assert(ip_pages(c, hf, s, tused, tn as int));
        }
        tn
    } else if code == MINOR_FULL {
        MINOR_RESULT_FULL
    } else {
        0
    }
}

} // verus!

// The C entry (src/sandbox_gc.cc declares it): `collect_inplace`. Outside
// `verus!` (Verus does not take `no_mangle`); it only forwards.
#[no_mangle]
pub extern "C" fn toit_gc_collect_inplace(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize,
                                          sw: usize, null: usize, smin: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                                          mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                                          roots: *mut usize, nroots: usize, nodes: *mut usize, ncb: usize, nn: usize,
                                          tused: *mut usize) -> usize {
    collect_inplace(base, ftab, nf, pw, ctab, ncls, sw, null, smin, map_cid, list_cid, tomb_cid, large_cid,
                    mtab, mbase, ltab, lbase, roots, nroots, nodes, ncb, nn, tused)
}

// The C entry of the minor collection (src/sandbox_gc.cc declares it with
// TOIT_SANDBOX_RUST_GC_GEN): `collect_minor`. Outside `verus!` like the one
// above; it only forwards. Only with the crate's feature `minor`.
#[cfg(feature = "minor")]
#[no_mangle]
pub extern "C" fn toit_gc_collect_minor(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize,
                                        sw: usize, null: usize, smin: usize, map_cid: usize, list_cid: usize, tomb_cid: usize,
                                        large_cid: usize, mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                                        roots: *mut usize, nroots: usize, rcap: usize, slots: *mut usize,
                                        nodes: *mut usize, ncb: usize, nn: usize, tused: *mut usize,
                                        otab: *mut usize, oused: *mut usize, cdtab: *mut usize, no: usize, cbase: *mut u8,
                                        run_p: usize, run_o: usize) -> usize {
    collect_minor(base, ftab, nf, pw, ctab, ncls, sw, null, smin, map_cid, list_cid, tomb_cid, large_cid,
                  mtab, mbase, ltab, lbase, roots, nroots, rcap, slots, nodes, ncb, nn, tused,
                  otab, oused, cdtab, no, cbase, run_p, run_o)
}
