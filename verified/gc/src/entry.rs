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
/// What the C++ does with the results is the PROPOSED assumption
/// `sandbox_gc_sweep_verdicts` (SWEEP.md section 6, not in force);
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
/// table; what it does before and after the call is the PROPOSED extension
/// of `sandbox_gc_sweep_verdicts` (EVACUATE.md 9.8), not in force.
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
// src/sandbox_gc.cc declares it and calls it, EVACUATE.md 9.8, PROPOSED):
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
