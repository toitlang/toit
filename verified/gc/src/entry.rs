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

/// One SWEEPING collection of the heap the arguments describe (SWEEP.md,
/// stage S1): `sweepst::collect_sw` through the same derivation point,
/// with `smin` the largest word (no stack shrinks in a sweep; `entry_ok`
/// does not mention `smin`, so the C++'s obligations are those of
/// `collect_inplace`). Every page stays in the table with its new top in
/// `tused[0..nf)` (0: no live object; the C++ frees such pages). Returns 0
/// if the page table fails `collect_sw`'s check (nothing was written),
/// else one more than the live words, the sum of the marked objects'
/// sizes (`swlive::tlive`), which is at most the sum of the new tops.
/// What the C++ does with the results is the assumption
/// `sandbox_gc_sweep_verdicts` (SWEEP.md 6.1, in force since 2026-12-19);
/// the VM calls this only with CMake TOIT_SANDBOX_RUST_GC_SWEEP (hosts).
pub fn collect_sweep(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize, sw: usize,
                     null: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                     mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                     rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize) -> (r: usize)
    ensures r == 0 || 1 <= r <= nf * pw,
{
    let d = derive(base, ftab, nf, pw, ctab, ncls, sw, null, usize::MAX, map_cid, list_cid, tomb_cid, large_cid,
                   mtab, mbase, ltab, lbase, rptr, rlen, nptr, ncb, nn, tused);
    let Tracked(mut st) = d.st;
    let Tracked(ro) = d.ro;
    let Tracked(mtp) = d.mtp;
    let Tracked(mut nm) = d.nm;
    let Tracked(mut tup) = d.tup;
    match crate::sweepst::collect_sw(&d.c, &d.m, rptr, rlen, nptr, ncb, nn, tused, d.h, d.rv, d.nodes, Tracked(&mut st), Tracked(&ro),
                                     Tracked(&mtp), d.mb, Tracked(&mut nm), Tracked(&mut tup)) {
        Some((lw, _mk)) => lw + 1,
        None => 0,
    }
}

/// One EVACUATING collection of the heap the arguments describe
/// (EVACUATE.md, stage E4): `evst::collect_ev` through the same derivation
/// point, with `smin` the largest word (as `collect_sweep`; `entry_ok` does
/// not mention `smin`, so the C++'s obligations are those of
/// `collect_inplace`). `budget` is the most words to evacuate and `maxocc`
/// the highest occupancy (per cent) of a page to evacuate; any values are
/// safe. With `budget` 0, or when the sweep leaves no page with top 0 (no
/// target), the collection is `collect_sweep`'s. Every page stays in the
/// table with its new top in `tused[0..nf)` (0: no live object; among them
/// the evacuated pages); the roots and the node slots hold the survivors'
/// new addresses (as after a compaction); the pages the copies went to are
/// those whose first line word is `evshared::TG_MARK`. Returns 0 if the
/// page table fails `collect_ev`'s check (nothing was written), else one
/// more than the live words (`swlive::tlive`). The C++ glue
/// (src/sandbox_gc.cc, CMake TOIT_SANDBOX_RUST_GC_EVACUATE, hosts only)
/// calls it through the C entry below after adding target pages to the
/// table; what it does before and after the call is the extension
/// of `sandbox_gc_sweep_verdicts` (EVACUATE.md 9.8, in force since 2026-12-19).
/// `#[inline]` (as `evst::collect_ev`): compiled only where used (the C
/// entry), so the device library, which does not use it, is unchanged.
#[inline]
pub fn collect_evacuate(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize, sw: usize,
                        null: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                        mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                        rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize,
                        budget: usize, maxocc: usize) -> (r: usize)
    ensures r == 0 || 1 <= r <= nf * pw,
{
    let d = derive(base, ftab, nf, pw, ctab, ncls, sw, null, usize::MAX, map_cid, list_cid, tomb_cid, large_cid,
                   mtab, mbase, ltab, lbase, rptr, rlen, nptr, ncb, nn, tused);
    let Tracked(mut st) = d.st;
    let Tracked(ro) = d.ro;
    let Tracked(mtp) = d.mtp;
    let Tracked(ltp) = d.ltp;
    let Tracked(mut lw) = d.lw;
    let Tracked(mut nm) = d.nm;
    let Tracked(mut tup) = d.tup;
    match crate::evst::collect_ev(&d.c, &d.m, &d.l, rptr, rlen, nptr, ncb, nn, tused, budget, maxocc, d.h, d.rv, d.nodes,
                                  Tracked(&mut st), Tracked(&ro), Tracked(&mtp), Tracked(&ltp), d.mb, Tracked(&mut lw),
                                  Tracked(&mut nm), Tracked(&mut tup)) {
        Some((lwv, _moved, _mk, _ev, _tg, _pl)) => lwv + 1,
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

/// The minor entry obligations (T1, clauses E1-E9; in force since
/// 2026-12-19): `gmin::minor_collect`'s precondition for the derived state, but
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

/// TRUSTED (derivation point of the minor collection, the crate's second;
/// GENERATIONAL.md section 9, T1, and TRUSTED.md section 11). In force
/// since 2026-12-19 by independent review (GENERATIONAL.md section 9 names
/// the reports). Not in scope: the experimental device build
/// (`TOIT_SANDBOX_RUST_GC_EXPERIMENT`).
///
/// **The derivation point of a minor collection.** The C++ caller
/// (`SandboxRustCollector::collect_minor`, src/sandbox_gc.cc; CMake `TOIT_SANDBOX_RUST_GC_GEN`,
/// hosts only, default off; not the experimental device build `TOIT_SANDBOX_RUST_GC_EXPERIMENT`)
/// runs a minor collection of a process heap that the proved collector
/// collects. Two cases, which differ only in the backing of E1-E5 and of E7: **case U**, the heap
/// of an untrusted (sandboxed) process (`TOIT_SANDBOX_GC=rust-inplace-minor` selects these heaps only, and
/// so do `rust-minor-sweep` and `rust-minor-evacuate` (in a VM built with CMake `TOIT_SANDBOX_RUST_GC_GEN`
/// and `_SWEEP` / `_EVACUATE`)); **case T**, the heap of a trusted process (the system process,
/// a trusted container, the program `toit.run` runs: `TOIT_SANDBOX_GC=rust-inplace-minor-all`, `rust-minor-sweep-all`
/// or `rust-minor-evacuate-all` selects every heap), which also
/// rests on the named hypotheses H-ROOTS-T (E1-E5, below) and H-CARDS-T (E7). It hands over a
/// process heap whose pages are split into the young pages (`ftab`, `nf >= 1` pages: the pages the
/// heap took since the last collection that ran, the fresh page that collection kept among them if it
/// kept one and, when the last collection that ran was a minor collection that kept its page young
/// (with aging) or its last kept page young (with the split rule, `TOIT_SANDBOX_GC_SPLIT` > 0), that
/// page, in address order) and the old pages (`otab`, `no` pages, in the
/// protocol's order), and exclusive access to every word described below for the duration of the
/// call. Its postcondition is `gmin::minor_collect`'s precondition but for two parts that the
/// verified `entry::collect_minor` establishes before it calls `minor_collect` (Verus checks the
/// call): `octx_ok`, by the run-time check `gentry::check_octx`, and the running stack's card, by
/// `grun::mark_running`. Clauses E1-E5 are `entry::derive`'s (TRUSTED.md section 10, approved,
/// with their backing there) — approved for the heaps of untrusted processes (case U). In case T
/// they are assumed for trusted heaps too: **H-ROOTS-T**, root completeness (`sandbox_gc_roots`, E2
/// and E4: no C++ reference into the heap outside the enumerated slots; the program heap refers to
/// no process object), the heap's well-formedness between collections (E1) and exclusivity (E3)
/// for the heap of a trusted process. Not proved, and not argued beyond the untrusted case.
/// Evidence: the verify mode's whole-heap checks after every collection [tested]. In both cases
/// E1-E5 apply with these changes: in E1, `mheap_ok` replaces `heap_ok` (objects outside the young
/// pages may refer to young objects) and `others_rest` replaces `others_ok` (header permissions
/// only for the objects that are on no page: the program heap); in E2 the root array has room for
/// `rcap` words, the first `rlen` the roots of `sandbox_gc_roots`; in E3 the mark and line words
/// are those of the young pages only; in E4 a callback node whose key is an object on an old page
/// is handed over with the queued Toit kind (`KIND_TOIT_QUEUED`: its verdict is KEEP,
/// `gfin::theorem_queued_keep` [proved]; the C++ keeps it in its own list) and a VM node whose key
/// is an object on an old page is left out (the collector would DELETE it,
/// `gfin::theorem_old_key_delete` [proved]; its key does not move and it has no lambda)
/// [model-checked: `gen-glue-nodes`, the count and the array, with `is_old` a harness function of
/// the key (slow tier: LP64 0/445, ILP32 0/445); the VM's `rust_gen_is_old`
/// answers exactly "on an old page" from the sorted old starts alone: `gen-glue-is-old` (LP64
/// 0/245, ILP32 0/245)]. New clauses:
///
/// - **E6, the old pages.**
///   - `octx_ok` [checked: `gentry::check_octx`, which reads only the three tables]: at most 65536
///     old pages; the words per page a multiple of a card's 32 words; for each old page, its start
///     word-aligned and a page above it without overflow, its used words at most `pw - 1`, and
///     `cdtab[p] + pw / 32` without overflow. Nothing else of E6 is checked at run time.
///   - `otabs_ok`, the tables' permissions and contents: `otab[p]`, `oused[p]` and `cdtab[p]` are
///     old page `p`'s start, its used words and `GcMetadata::remembered_set_for(otab[p])`, for the
///     old pages in the protocol's order [model-checked: `gen-glue-old-tables` (LP64 0/295, ILP32
///     0/295), from the records `rust_gen_old_`, `rust_gen_used_`, which `rust_gen_relink` writes
///     after a minor collection (model-checked: `gen-glue-relink`, LP64 0/365, ILP32 0/366) and
///     `rust_gen_after_full` after a full one (model-checked: `gen-glue-full`, LP64 0/443, ILP32
///     0/449, one or two kept pages; its card clearing by the contract `gen-glue-cards` checks,
///     LP64 0/252, ILP32 0/252)]; the records are the page list's first `no` pages in order
///     [checked: the glue stops the VM ("the page list lost its old prefix")]; the old pages are
///     distinct pages of this heap, none of them young [reviewed: distinct chunks of the heap's page
///     list].
///   - `cshape`, the permission of every card byte of every old page: that
///     `remembered_set_for(otab[p])` is the published table's byte of the page's first card
///     [VeriFast: `heap/remembered_card.render`, `published_card_address`, with the layout check of
///     `CARD_SIZE_LOG_2`]; that the page's `pw / 32` card bytes exist [the metadata reservation:
///     `GcMetadata::set_up` commits a byte for every card of the reserved heap range, and on hosts
///     every page comes from that range: model-checked `gc-host-pages`; reviewed in
///     `cxx/annotated/README.md`, "The card clause"]; that nothing else accesses them during the
///     call [reviewed: as the heap's words, the exclusivity of TRUSTED.md section 8].
///   - `old_ok`: every object of the process heap that is not on a young page is located on an old
///     page (page, word offset), below the page's used words, at its address, and located objects
///     do not overlap. [reviewed, with checked and model-checked parts:] the old pages are the pages
///     the last collection that ran kept, with the used words it returned; when that
///     collection was a minor collection that kept its page young, the old pages and their used
///     words are those it was handed: it adds no old page and changes no entry of the records,
///     their count or their byte total [model-checked: `gen-glue-age`, group `aging_old` (LP64
///     0/470, ILP32 0/471, all six groups); reviewed: before `rust_gen_age`, `collect_minor` only
///     grows the record arrays (`rust_gen_old_reserve` may move the two arrays, copying their
///     entries: `gen-glue-old-reserve`, LP64 0/300, ILP32 0/301), and it returns right after an aging
///     one]; when it was a minor collection with the split rule, the old pages are those it was
///     handed, unchanged and in their order, with their used words, then its kept pages `0 .. tn - 2`
///     in table order with their new tops as used words [model-checked: `gen-glue-split`, group
///     `split_old` (LP64 0/538, ILP32 0/546); reviewed: before `rust_gen_split`, `collect_minor` only
///     grows the record arrays, and it returns right after a split one] (T2; [model-checked:
///     `gen-glue-relink` after a minor collection, `gen-glue-full`
///     after a full one]); since then allocation took young pages (the tail of a page kept
///     young included), with two exceptions, in both of which no minor collection runs: (a)
///     generations off (the last collection left the old space under `TOIT_SANDBOX_GC_GEN_MIN_KB`,
///     or a full collection could not grow the records, T2: the page list is the proved collector's
///     and the last kept page's tail is allocated into; `rust_gen_active` is false and changes only
///     at a collection that ran), (b) the tail of the last old page reopened where the fresh page
///     is not taken: `max_external_allocation()` leaves less than a page (the heap's limit, its
///     quota or the sandbox heap floor; on hosts also the test knob
///     `TOIT_SANDBOX_GC_GEN_TAIL_SKIP`), the proved collector's tables for a page more can't be
///     had (a sandboxed heap; a trusted heap takes the page without them), or the page provider
///     refused it (the system heap, or the trusted heaps' page pool) (`copying_allocate_slow`,
///     which sets `rust_gen_full_next_` in each case, cleared only after a full collection that
///     ran) [model-checked: `heap-quota-rust-gen-grow` (LP64, ILP32, ILP32-4k, ILP32-esp32;
///     ILP32-abi), in the configuration without `TOIT_SANDBOX_RUST_GC_EXPERIMENT`, from a state
///     with the window closed at the last old page's top (H-GEN-FRESH): every placement in that
///     tail sets the flag (mutants `-refused-not-owed`, `-tables-not-owed`, `-limit-not-owed`)
///     and no allocation clears it (mutant `-page-clears`); reviewed: these are the paths that
///     allocate into an old page; the C++
///     allocation `ObjectHeap::allocate_raw` -> `copying_allocate` takes young pages but for these
///     two (heap.h: "old space is never used"); the tail-chunk reopening `rust_tail_chunk_` is off
///     under generations; large objects never go to an old page in this mode]. `collect_minor`
///     refuses, before reading or writing anything, unless `rust_gen_minor_allowed`
///     (`!rust_gen_full_next_ && rust_gen_active()`) [checked]; a full collection that is skipped
///     keeps the flag and every other part of the generational state [model-checked:
///     `gen-glue-skipped` (LP64 0/354, ILP32 0/354), the skipped branch of `rust_gen_after_full`
///     only; model-checked in the configuration without the option: `gc-rebuild-*`, a collection
///     without its tables or without its first page changes nothing (on this line: `gc-rebuild-empty`
///     in four ABIs, `gc-rebuild/ILP32`, `gc-rebuild/ILP32-abi`; slow tier: `gc-rebuild/LP64`
///     0/1218, `gc-rebuild/ILP32-esp32` 0/1209, `gc-rebuild-two` in four ABIs (LP64 0/1221, ILP32
///     0/1221, ILP32-abi 0/1221, ILP32-esp32 0/1212), and the `gc-rebuild-sweep*` and `-evac*` jobs
///     of SWEEP.md 6.1 (e) and EVACUATE.md 9.8 (e)) (on its skip paths
///     `SandboxRustCollector::collect` differs with the option only by the test knob's
///     `|| rust_gen_take_test_skip()`; its other difference, storing `chunks_` and `tused_`, comes
///     after both skip points); reviewed: `TwoSpaceHeap::collect`'s sequencing with the option (the
///     pages taken since the last collection read before the collection and handed in,
///     `!collector.skipped()` handed in as `ran`)].
///   - `owords_ok`: the permissions of every word of every old page, holding the old objects' words
///     under the old address map [as E1's well-formedness of the heap, TRUSTED.md section 10].
///   - `otiled`: the old objects and one-word fillers tile each old page from offset 0 up to its
///     used words. When the last collection that ran returned, this was a theorem [proved:
///     `tiling::theorem_next_old_tiled` after a minor collection (the old pages after the write-back
///     with the kept young pages appended, from the old pages' tiling before it, `minor_done` and
///     the write-back's frame) (after a minor collection that kept its page young, the old
///     pages alone, with their used words, objects, places and sizes, and the words between objects
///     as after the write-back: `gage::theorem_old_tiled_aging` [proved]; in the debug
///     configuration of (ii) the verify walks may shrink stacks in place (the running one after the
///     write-back, the others before the call, the kept pages' after a full collection); the tiling
///     then rests on (ii)'s argument, not on this theorem) (after a minor collection with the split
///     rule,
///     the old pages then kept pages `0 .. tn - 2`: `gpart::lemma_split_after` (`split_old_all`)
///     [proved]); `tiling::lemma_kept_otiled` after a
///     compacting full one; after a sweeping full collection
///     `gsweep::theorem_sw_next_minor`, after an evacuating one `gsweep::theorem_ev_next_minor`
///     (the old pages any selection of the table's pages that contains every page with a non-zero
///     new top, used words the new tops)]. What is derived here on top: (i) no word of an old page
///     has changed since in what an object's size depends on (`layout::lay`: the header's class
///     tag, word bits 1-4, and class id, bits 6 and up, through the class table; an array's length
///     word; the length bits of a string's word 1; for a byte array, whether word 1 is above
///     `usize::MAX / 2` (its top bit: external, `layout::ba_words`) and, when it is not, its value;
///     a stack's length word), and no filler word has changed [proved, for runs of the mutator's
///     step model (no located object changes its size, no filler word is written): the chain
///     theorems' tiling (`gmut::theorem_minor_chain` after a minor collection;
///     `gnext::theorem_chain_after_compaction`, `theorem_chain_after_sweep`,
///     `theorem_chain_after_evacuation` after a full one; `gmut::
///     theorem_minor_chain_aging` after an aging one, `gpart::theorem_minor_chain_split` after a
///     split one); carried into this derivation's numbering
///     of objects by `gnext::theorem_next_derivation`; reviewed: that the VM's steps are such steps,
///     and that this derivation and the chain's last state describe the same memory
///     (`gnext::embeds`)]. These change and the tiling does not read them: the header's finalizer
///     bit (word bit 5: `add_finalizer`, `remove_finalizer`, `MessageEncoder::take_buffer`'s
///     `clear_has_active_finalizer`), a string's hash code (the low half of word 1), an external
///     byte array's address and length (word 1 is `-1 - length`, so its top bit stays set:
///     `ByteArray::neuter` from `process_send`, `ByteArray::resize_external` from the socket, pipe,
///     file, TLS and crypto reads), and a stack's top. A stack's top bounds its reference slots
///     (`lay`'s `lo` is `sw + top`), so the card scan does read it: the derivation takes it at the
///     call (E1's well-formedness), and a moved top is harmless for the remembered set: a stack
///     other than `x` whose top moved since the last collection ran since, so it was the running
///     stack then, and it was marked when it stopped running (H-CARDS-U (b)); the slots between its
///     old and its new top are no longer reference slots, and a task writes such a slot before it
///     reads it again. (ii) No object changes its size in place between collections in this mode
///     (stacks are shrunk only by the C++ collectors' root walks, which do not run here; the proved
///     collector shrinks them itself), except in a `TOIT_DEBUG` build run with
///     `-Xshrink_stacks_a_lot` in verify mode: there the verify walks' `roots_do` shrink stacks in
///     place: `verify_minor_before` the old stacks but the running one (after the old tables were
///     built, before the call), `verify_minor_after` the running stack and the kept pages' stacks
///     (after the write-back, before the kept pages are recorded), and after a full collection
///     `verify_and_poison` and `verify_sweep` the kept pages' stacks (before `rust_gen_after_full`
///     records them); the tiling survives and the tables stay right, because the shrink fills the
///     freed words with one-word fillers, moves no header and changes no page's used words, and the
///     derivation takes the stack as it is at the call [reviewed; tested by hand, not in the gate,
///     for the shrinks in `verify_minor_before`, `verify_minor_after` and `verify_sweep` (not
///     observed in `verify_and_poison`): minor-test `shrink` in a 64-bit `TOIT_DEBUG` host build,
///     the verify mode's checks of tiling and remembered set; the writers of these words are gated:
///     `size-writers`]. (iii) The C++ hands the old pages over in the protocol's order (the
///     previous old
///     pages, then the kept young pages in table order (with aging: the previous old pages only; with
///     the split rule: the previous old pages, then the kept young pages but the last)) with the used
///     words the collection returned (with aging: those it was handed, unchanged [model-checked:
///     `gen-glue-age`, group `aging_old`]; with the split rule: those it was handed, then the new
///     tops of the promoted pages [model-checked: `gen-glue-split` (LP64 0/538, ILP32 0/546), group
///     `split_old`]) [model-checked:
///     `gen-glue-relink`, `gen-glue-full`, `gen-glue-old-tables`; checked: the old prefix].
/// - **E7, the remembered-set invariant** `rs_ok_but(h, rem_bytes(ol, cp), x)` for the running
///   stack `x`: every old object other than `x` holding a reference to a young object in a
///   reference slot has a non-zero byte at the card of its header; `x`'s place is `(run_p, run_o)`
///   when it is on an old page and `run_p >= no` when it is no old object [model-checked:
///   `gen-glue-running` (LP64 0/254, ILP32 0/254)]. `collect_minor` then marks `x`'s card
///   (`grun::mark_running`, whose ensures say that no non-zero card byte becomes zero and that `x`
///   is remembered) and has `rs_ok`, `minor_collect`'s precondition [proved:
///   `grun::lemma_rs_running`]. Why the rest holds:
///   - when the last collection that ran returned, no object was young (T2: every survivor is on a
///     page that became old, and the card bytes cleared are the heap's own pages' only), so any
///     card state was a remembered set [proved: `gen::lemma_rs_empty_young`]; with the barrier
///     bullets below, this clause at the next minor collection, `minor_collect`'s `rs_ok` after
///     `grun::mark_running` and the old pages' tiling hold [proved, for runs of the mutator's step
///     model `gmut::vstep`: `gmut::theorem_minor_chain` after a minor collection, from its result
///     (the start heap `gmut::promoted_heap`, which the memory after the Rust write-back holds: its
///     ensures); after a full collection, from that collection's result and the old space the glue
///     hands over: `gnext::theorem_chain_after_compaction` (from `icollect::ip_done`; the start
///     heap's memory link proved), `gnext::theorem_chain_after_sweep` (from
///     `sweepst::sw_done`), `gnext::theorem_chain_after_evacuation` (from `evst::ev_done`) (for
///     these two the start heap's memory link is not proved: that the memory after a sweep or an
///     evacuation holds `gnext::swept_heap` is reviewed; the old space the glue hands over,
///     `gsweep::sw_next_old` / `ev_next_old`, is T2's combined-mode sentence: reviewed, no
///     model-checker job), each through `gmut::theorem_chain_nothing_young`; carried into this
///     derivation's numbering of objects (dead objects dropped, shrunk stacks' extra words ignored)
///     by `gnext::theorem_next_derivation`, which takes from this derivation E1 (`mheap_ok`), E6
///     (`old_ok`) and the running stack's place above, and an embedding `gnext::embeds` of this
///     derivation's view into the chain's last state]; that the VM's steps are such steps, and the
///     embedding [reviewed: the mapping of every store path, SMALLHEAPS.md 5.10, independently
///     reviewed in `trusted-review-mutator/`; the embedding's parts from E1, E6, E8 and the
///     mapping, SMALLHEAPS.md 5.11, by the authors and in `trusted-review-package/`]. The
///     embedding says:
///     - every object handed over at this call is a distinct object of the chain's last state
///       with the same layout, the same references in its reference slots, the same age (young or
///       old) and, when old, the same page and offset;
///     - every old object the chain locates is handed over;
///     - the running stacks agree (or the chain's is no old object);
///     - the old pages, their used words, their words below them and the card byte of each old
///       object's header are the same.
///
///     With the mapping it is one claim: the VM's run between the two collections is, step by
///     step, one sequence of `gmut::vstep`s from the proved start heap whose last state is the
///     heap handed over at this call;
///     or, after a minor collection that kept its page young, the young objects were that
///     collection's survivors (and objects allocated since): the collection changes no old object's
///     abstract words (their memory words after the Rust write-back are those words under the new
///     address map [proved: `gmin::minor_done`; that this memory holds the heap the chain starts
///     from, `gmut::aged_heap`: `gmut::theorem_minor_chain_aging`'s ensures]), so an old object
///     that refers to a young object after the collection referred to one at the card scan, and its
///     header's card was non-zero in the card bytes the scan read (`minor_collect`'s precondition,
///     after `grun::mark_running`); the collection's glue cleared no card byte after the scan (T2);
///     the steps since kept the invariant, so that it holds at the next minor collection, and after
///     `grun::mark_running` `minor_collect`'s `rs_ok` holds, and the old pages stay tiled [proved:
///     `gmut::theorem_minor_chain_aging`, for runs of `gmut::vstep`; in this derivation's numbering
///     by `gnext::theorem_next_derivation`]; [tested: the verify mode checks this invariant, the
///     running stack included, after every minor collection that kept its page young
///     (`verify_minor_aged`)]; or, after a minor collection with the split rule, the young objects
///     were the survivors on the page kept young (and objects allocated since): the collection
///     changes no old object's abstract words, so an old object that refers to one of them after the
///     collection held a young reference at the card scan, in a slot the card scan gathered
///     (`gage::theorem_aging_remembered`), and its header's card was non-zero in the card bytes the
///     scan read; the glue left every card byte of that slot's page as it was (T2: the keep test); a
///     promoted survivor that refers to one lies on a promoted page, all of whose card bytes the glue
///     set (T2); the steps since kept the invariant, so that it holds at the next minor collection,
///     and after `grun::mark_running` `minor_collect`'s `rs_ok` holds, and the old pages (the
///     promoted ones included) stay tiled [proved: `gpart::theorem_minor_chain_split`, for runs of
///     `gmut::vstep`; in this derivation's numbering `gpart::theorem_minor_chain_split_next`];
///     [tested: the verify mode checks this invariant, the running stack included, the promoted
///     pages' card bytes and the page list after every minor collection with the split rule
///     (`verify_minor_split`; ctests `minor-test.toit-*-split-*`)];
///   - objects allocated since are young, or lie in an old page's tail while no minor collection
///     may run (E6, `old_ok`), so a new object needs no mark;
///   - every store of a reference into an existing object since went through a barrier that marks
///     the card of the object's header:
///     - by the verified core (format 2; trusted and untrusted programs alike, the unchecked mode
///       of trusted programs included: every store into a heap object is a mutator of `view::Heap`)
///       [proved: the reference stores mark the card of the written object unconditionally:
///       `Heap::set_field` and `Heap::set_element` ensure `final(self).card_marked(obj)`
///       (verified/core/src/view.rs, in each function's ensures), `Heap::array_copy` ensures `n != 0
///       ==> final(self).card_marked(dst)` (also when `dst == src`), each with "no other mark
///       changes but that card"; `Heap::lemma_card_byte` makes `card_marked(obj)` the byte at
///       `card_index(obj) + bias`, the C++ card of the object's header (`remembered_card.render`);
///       the blob stores (`set_byte_at`, `content_set`, `content_copy`, `content_fill`,
///       `set_string_hash_field`) ensure that the bias and every card byte stay; inline allocation
///       keeps every mark; the core reads a mark as the byte `NEW_SPACE_POINTERS` (1), the chain
///       theorems as a non-zero byte: on card bytes that are 0 or 1 the two agree
///       (`gnext::lemma_cards01`, `gnext::lemma_vstep_ones`), and every writer of a card byte
///       writes 0 or 1 [reviewed: the core's barrier and `set_word` write `NEW_SPACE_POINTERS`,
///       which the layout check ties to the C++ constant; `GcMetadata::insert_into_remembered_set`
///       writes `NEW_SPACE_POINTERS`; `mark_running` writes 1; with the split rule
///       `rust_gen_set_cards` writes `NEW_SPACE_POINTERS` on the promoted pages; the clearing writes
///       `NO_NEW_SPACE_POINTERS` (0); a new card table is zero pages; also the default C++
///       collectors' scavenge and mark-sweep (1 and 0), which never run on these heaps]; that the
///       type invariant
///       `rs_held` holds for every young boundary adds nothing to this (stage D); the checked
///       loop's stores go through `Heap::set_word`, whose body marks the card (its contract is a
///       trusted text, in force since 2026-12-19, in `verified/core/TRUSTED.md`)]; the running stack is
///       written without a barrier and is `x` above;
///     - case U, by the C++ code an untrusted process reaches [assumed: **H-CARDS-U**: between two
///       collections that ran, (a) a store by that code that puts a reference into a reference
///       slot of an existing object marks the card of the object's header (by the end of the C++
///       call that made the store: the set-up sites write a stack, then mark it), unless every
///       reference to a young object that the object holds in a reference slot afterwards it held
///       in one of its reference slots before (a copy within the object: `array_replace` with
///       `dest == source`, which the C++ primitive does not mark; reached only by trusted programs
///       on the checked loop); (b) the core writes only the running task's stack without a
///       barrier, and that stack has its header's card marked before the core writes another
///       stack: at a task switch (`Interpreter::v2_task_transfer`, src/interpreter_v2.cc 190), at
///       every exit from the core (228), before a collection (`v2_gc`, 326), before a C++
///       primitive (565) and again after a collection in its retry (547), and at stack growth
///       (456); when a collection runs inside a stack growth after that mark (and may clear it,
///       T2), the old stack is either replaced by the new one and not written again, or, when the
///       growth fails for want of memory (`TOIT_V2_OUT_OF_MEMORY`), stays the running stack (the
///       core throws on it) and is marked again when it stops running; (c) no card byte of an old
///       page that is non-zero becomes zero]. Its primitive part is proved per primitive in
///       `verified/CONTRACTS.toml` `[prim_cards]`, for all 150 primitives of the untrusted set (none
///       open): the card clause "every object of the heap before the call whose reference words
///       the call changed has its header's card marked, and no card byte was cleared" by VeriFast
///       for 97 bodies (`carded` with `marks_kept` over the card table for the 8 copy-on-write
///       writers, `refs_kept`, no reference written into an existing object, for 89), by ESBMC,
///       bounded, for 11 (task_transfer's `card:` group; 10 that write no such reference), and 42
///       are ports to Rust that never fall back (the core's stores), under the hypothesis `covered`
///       of those proofs (every heap object's header card is in the table: the metadata reservation
///       above). The 42 ports replace their C++ primitive on the verified loop [proved:
///       `rarrays::rust_primitive_r`'s ensures], and an untrusted program runs only on the verified
///       loop: one the launch verifier did not accept is refused, with or without the checked loop
///       (primitive_programs_registry.cc 157-187, `ProcessGroup::create` process_group.cc 74-92)
///       [reviewed]; so for case U those 42 C++ bodies never run (the approved `[unreachable]`
///       table). What stays assumed of H-CARDS-U: the ESBMC jobs beyond their bounds, and the VM's
///       own stores between primitives [reviewed: the stack sites of (b); `Task::set_stack` goes
///       through `Instance::at_put`; `at_put_no_write_barrier` is used only on fresh objects;
///       finalizer and weak processing write malloc'd nodes, null or tombstones; messages decode
///       into fresh objects; (c): the C++ clears card bytes only in the collectors' glue
///       (`rust_gen_clear_cards`) and when a page is given to a space (`Chunk::set_owner`,
///       `initialize_metadata`), and no page of a live heap is given to a space between
///       collections].
///     - case T, additionally, by every other C++ path of a trusted process [assumed:
///       **H-CARDS-T**: the trusted-only primitives (outside the 150) and the trusted services' C++
///       keep (a) and (c) of H-CARDS-U, and nothing writes a reference to a process-heap object into
///       the program heap; (b) is the same code for trusted processes (on the checked loop, used
///       for a trusted program only when `TOIT_TRUSTED_CHECKED_LOOP` is set (hosts), every primitive
///       is the C++ one, the 42 ports' C++ bodies included [reviewed: `array_at_put` and `list_add`
///       store through `Array::at_put` and `Instance::at_put`, which mark; `array_replace` marks
///       `dest` unless `dest == source`, (a)'s exception; the others store no reference or only
///       Smis])]. The C++ format-1 interpreter is not part of it: the proved collector, and with
///       it every minor collection, collects only the heaps of format-2 programs
///       (`sandbox_copying_gc_wanted`, src/sandbox_gc.cc: every `rust-*` selection requires
///       `program()->is_format2()`), so no heap a minor collection collects is written by the
///       format-1 interpreter. Not proved. Backing: a sample of 11 stores of references, 9 of them
///       trusted-only (the second review of these texts: `file.stat`, `pipe`, `udp.receive` into an
///       existing argument array, TLS internals, a crypto key pair, the Linux GPIO chip and line
///       information, the terminal size, the programs registry, `process_messages`; and two that
///       are not trusted-only: `list_add`, a port of the untrusted set that never falls back on the
///       verified loop, and `fast_at`'s put, which serves `list_add` and the format-1 interpreter)
///       all store through `Array::at_put` or `Instance::at_put`, which mark the header's card, or
///       into fresh objects: a sample, not an inventory; the default C++ generational collector
///       relies on the very same card marks for every trusted heap (a store that missed the barrier
///       is a defect of the default build too); the verify mode `TOIT_SANDBOX_GC_VERIFY=1` checks
///       the invariant itself before every minor collection and stops the VM naming the object and
///       slot (the card half only: it walks the old pages, not the program heap, so it does not
///       check that no process reference was written into the program heap), and the minor-mode
///       test runs found no violation [tested: evidence, not proof].
///   - the program heap holds no young reference: case U, it is immutable for an untrusted process
///     [reviewed: the core's stores require `!ro`, the copy-on-write writers refuse the program
///     heap (`in_program_heap`), the C++ `array_replace` refuses it (`on_program_heap`)]; case T,
///     part of H-CARDS-T.
/// - **E8, the young table is sorted and the young pages are the from-space** (as E1 for `ftab`)
///   [checked: `space::check_ftab` in `minor_collect`: word-aligned starts, each page in the address
///   space with room above it, sorted and disjoint; model-checked: `gen-glue-young-table` (LP64
///   0/316, ILP32 0/316), the table holds exactly the page list's pages after the old ones; checked:
///   the glue stops the VM on a chunk that is not one page].
/// - **E9, the buffers.** `bufcap_ok`: the root array's words `rlen .. rcap` and the slot buffer's
///   `rcap - rlen` words with their permissions, distinct from every other word described
///   [reviewed: slices of one malloc'd table, `TwoSpaceHeap::rust_gen_tables_`, cut in sequence;
///   model-checked: a failed growth leaves the tables as they were, `gen-glue-reserve` (LP64 0/260,
///   ILP32 0/261)].
///
/// What the C++ does with the results is the assumption `sandbox_gc_minor_verdicts` (T2).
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
/// parameters; the C++ meaning of each in TRUSTED.md section
/// 11). Returns:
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
    let ghost sp0 = sp;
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
            // The slot buffer as the glue's keep test with the split rule
            // reads it (`rust_gen_split_keep`): E9's `rcap - rlen` words, the
            // gathered slots' addresses first, none 0, then the words as the
            // C++ handed them over (`gpart::lemma_split_keep_cards`).
            assert(sbuf_post(c, oc, ol, _gk@, sp0, sp, sptr, rcap - rlen));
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

// The C entry of the sweeping collection (crate feature `sweep`, CMake
// TOIT_SANDBOX_RUST_GC_SWEEP, hosts only; src/sandbox_gc.cc declares it):
// `collect_sweep`. Outside `verus!`; it only forwards.
#[cfg(feature = "sweep")]
#[no_mangle]
pub extern "C" fn toit_gc_collect_sweep(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize,
                                        sw: usize, null: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                                        mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                                        roots: *mut usize, nroots: usize, nodes: *mut usize, ncb: usize, nn: usize,
                                        tused: *mut usize) -> usize {
    collect_sweep(base, ftab, nf, pw, ctab, ncls, sw, null, map_cid, list_cid, tomb_cid, large_cid,
                  mtab, mbase, ltab, lbase, roots, nroots, nodes, ncb, nn, tused)
}

// The C entry of the evacuating collection (crate feature `evacuate`, which
// implies `sweep`; CMake TOIT_SANDBOX_RUST_GC_EVACUATE, hosts only;
// src/sandbox_gc.cc declares it and calls it, EVACUATE.md 9.8, in force since 2026-12-19):
// `collect_evacuate`. Outside `verus!`; it only forwards.
#[cfg(feature = "evacuate")]
#[no_mangle]
pub extern "C" fn toit_gc_collect_evacuate(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize,
                                           sw: usize, null: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                                           mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                                           roots: *mut usize, nroots: usize, nodes: *mut usize, ncb: usize, nn: usize,
                                           tused: *mut usize, budget: usize, maxocc: usize) -> usize {
    collect_evacuate(base, ftab, nf, pw, ctab, ncls, sw, null, map_cid, list_cid, tomb_cid, large_cid,
                     mtab, mbase, ltab, lbase, roots, nroots, nodes, ncb, nn, tused, budget, maxocc)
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
