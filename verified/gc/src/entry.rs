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

//! The VM's C entries into the proved collector (src/sandbox_gc.cc):
//! - `toit_gc_collect_inplace`: compacting full collection (`icollect::collect_ip`),
//!   0-page working reservation (`TOIT_SANDBOX_RUST_GC`).
//! - `toit_gc_collect_sweep`: O(1) `FreeListRegion` non-compacting full collection
//!   (`freelist::collect_sw_fl`), populating reusable `FreeRun`s (`feature = "sweep"`).
//! - `toit_gc_collect_minor`: object-granular Cheney minor collection
//!   (`scav_run::scavenge_minor`, `feature = "minor"`): a capacity pre-check
//!   before the first write (refused: nothing changed, proved), then the dirty
//!   old cards scanned in place, young survivors copied into the free runs
//!   that pass `load_runs`'s checks, open old tails and pre-reserved spare
//!   pages (`SlicePageSource`), finalizer verdicts by `scav_fin_pass` (old
//!   keys KEEP, promoted keys KEEP, the others by kind), every young page
//!   left empty. Proved: memory safety, no panic, the refusal's "no change",
//!   cards cleared on success; not proved: that the result is a collection
//!   (`entry_scav_ok`'s placeholders `scav_heap_model` give the shape of what
//!   such a proof needs; they are not yet tied to the heap).
//!
//! The crate's trusted items are those of verified/TRUSTED.toml (checked by
//! `verified/gc/check.sh audit`): the two derivation points `derive` and
//! `derive_scavenge` (`external_body`, with their `assume_new` ghost state),
//! the three C entries (plain Rust outside `verus!`, for `no_mangle`) and one
//! layout fact (`size_of`). No `unsafe`.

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
use crate::gscan::CARD_WORDS;
use crate::freelist::*;
use crate::scavenge::*;
use crate::scav_run::*;
use crate::heap::MAX_FREE_RUNS;

verus! {

/// Maximum old pages handled by a single minor scavenge (stack-allocated
/// descriptor shadow tables in `collect_minor`, zero heap allocation):
/// 4096 pages = 128 MB on 64-bit hosts (`large-mark-stack`), 128 pages =
/// 512 KB on 32-bit devices. Heaps above this bound cleanly fall back to full GC.
#[cfg(feature = "large-mark-stack")]
pub const MAX_OLD_PAGES: usize = 4096;
#[cfg(not(feature = "large-mark-stack"))]
pub const MAX_OLD_PAGES: usize = 128;

/// Maximum pre-reserved spare old pages accepted per minor scavenge.
pub const MAX_SPARES: usize = 64;

/// Result of a minor collection that cannot proceed (capacity bound or out of
/// pre-reserved old space): the caller runs a full collection.
pub const MINOR_RESULT_FULL: usize = usize::MAX;

/// Result of a minor collection that found an entry assumption violated possibly
/// after writes (`scav_run::ScavOutcome::Abort`): the heap is partly
/// scavenged, and the caller must stop (the glue: FATAL), never run a full
/// collection on it.
pub const MINOR_RESULT_ABORT: usize = usize::MAX - 1;

/// What the full-GC derivation gives: the contexts built from the C++'s
/// arguments and the ghost state of the collection.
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
    pub runp: Tracked<Map<int, PointsTo<usize>>>,
    pub rcntp: Tracked<Map<int, PointsTo<usize>>>,
}

/// Entry obligations for full collections (`collect_ip` and `collect_sw_fl`).
pub open spec fn entry_ok(d: Derived, rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize,
                          tused: *mut usize, runs_out: *mut usize, runs_cap: usize, run_cnt_out: *mut usize) -> bool {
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
    // (E6) Optional output buffer for swept reusable FreeRuns (3 words per run).
    &&& (runs_cap > 0 ==>
            runs_cap <= MAX_FREE_RUNS
            && runs_out@.addr + 3 * runs_cap * W <= usize::MAX
            && (forall|k: int| 0 <= k < 3 * runs_cap ==> #[trigger] wperm_ok(d.runp@, k, runs_out, k))
            && run_cnt_out@.addr + W <= usize::MAX
            && wperm_ok(d.rcntp@, 0, run_cnt_out, 0))
}

/// Words `3 * k .. 3 * k + 3` of the free-run output buffer hold run `r` as
/// `(page, off, len)`.
pub open spec fn run_out(runp: Map<int, PointsTo<usize>>, k: int, r: FreeRun) -> bool {
    &&& runp[3 * k].is_init() && runp[3 * k].value() == r.page
    &&& runp[3 * k + 1].is_init() && runp[3 * k + 1].value() == r.off
    &&& runp[3 * k + 2].is_init() && runp[3 * k + 2].value() == r.len
}

/// TRUSTED (derivation point 1 of 2): hands over a process heap satisfying
/// `entry_ok` for a full collection (`collect_inplace` or `collect_sweep`).
#[verifier::external_body]
fn derive(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize, sw: usize, null: usize,
          smin: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
          mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
          rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize,
          runs_out: *mut usize, runs_cap: usize, run_cnt_out: *mut usize) -> (d: Derived)
    ensures
        d.c.base == base, d.c.ftab == ftab, d.c.nf == nf, d.c.pw == pw, d.c.ctab == ctab, d.c.ncls == ncls,
        d.c.sw == sw, d.c.null == null, d.c.fused == core::ptr::null_mut::<usize>(), !d.c.tail, d.c.smin == smin,
        d.c.map_cid == map_cid, d.c.list_cid == list_cid, d.c.tomb_cid == tomb_cid, d.c.large_cid == large_cid,
        d.m.mtab == mtab, d.m.mbase == mbase, d.l.ltab == ltab, d.l.lbase == lbase,
        entry_ok(d, rptr, rlen, nptr, ncb, nn, tused, runs_out, runs_cap, run_cnt_out),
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
        runp: Tracked::assume_new(),
        rcntp: Tracked::assume_new(),
    }
}

/// One compacting in-place full collection (`icollect::collect_ip`).
/// Returns `tn` (`1 <= tn <= nf`) pages kept, or `0` if `ftab` was refused.
pub fn collect_inplace(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize, sw: usize,
                       null: usize, smin: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                       mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                       rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize) -> (tn: usize)
    ensures tn == 0 || 1 <= tn <= nf,
{
    let d = derive(base, ftab, nf, pw, ctab, ncls, sw, null, smin, map_cid, list_cid, tomb_cid, large_cid,
                   mtab, mbase, ltab, lbase, rptr, rlen, nptr, ncb, nn, tused,
                   core::ptr::null_mut::<usize>(), 0, core::ptr::null_mut::<usize>());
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

/// One O(1) `FreeListRegion` sweeping full collection (`freelist::collect_sw_fl`).
/// Writes O(1) 3-word `FreeListRegion` headers for dead gaps >= 3 words,
/// records up to `runs_cap` reusable `FreeRun`s (>= 8 words) into `runs_out`
/// (as `(page, off, len)` triples) and `*run_cnt_out`, and writes new page
/// tops into `tused[0..nf)`. Returns `lw + 1` (1 more than total live words),
/// or `0` if `ftab` was refused.
pub fn collect_sweep(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize, sw: usize,
                     null: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                     mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                     rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize, tused: *mut usize,
                     runs_out: *mut usize, runs_cap: usize, run_cnt_out: *mut usize) -> (r: usize)
    ensures r == 0 || 1 <= r <= nf * pw,
{
    let cap_clamped = if runs_cap <= MAX_FREE_RUNS { runs_cap } else { MAX_FREE_RUNS };
    let d = derive(base, ftab, nf, pw, ctab, ncls, sw, null, usize::MAX, map_cid, list_cid, tomb_cid, large_cid,
                   mtab, mbase, ltab, lbase, rptr, rlen, nptr, ncb, nn, tused, runs_out, cap_clamped, run_cnt_out);
    let Tracked(mut st) = d.st;
    let Tracked(ro) = d.ro;
    let Tracked(mtp) = d.mtp;
    let Tracked(mut nm) = d.nm;
    let Tracked(mut tup) = d.tup;
    let Tracked(mut runp) = d.runp;
    let Tracked(mut rcntp) = d.rcntp;
    let mut runs_buf: [FreeRun; MAX_FREE_RUNS] = [FreeRun { page: 0, off: 0, len: 0 }; MAX_FREE_RUNS];
    let mut run_cnt: usize = 0;
    match collect_sw_fl(&d.c, &d.m, rptr, rlen, nptr, ncb, nn, tused,
                        &mut runs_buf, &mut run_cnt,
                        d.h, d.rv, d.nodes, Tracked(&mut st), Tracked(&ro),
                        Tracked(&mtp), d.mb, Tracked(&mut nm), Tracked(&mut tup)) {
        Some((lw, _mk)) => {
            // THE STATEMENT (`sweepst::sw_fl_done`): every survivor in place
            // with its contents, the finalizer and weak-map verdicts, the new
            // tops, the pages region-swept, and the recorded runs dead gaps in
            // (page, offset) order; `swbridge::lemma_sw_spec` takes it to the
            // spec's `collection`.
            let ghost runs_rec = runs_buf@.subrange(0, run_cnt as int);
            proof {
                assert(crate::sweepst::sw_fl_done(d.c, d.h@, crate::sweepst::sw_st(d.c, d.h@, _mk@, st.fp, st.rp, tup), rptr, d.rv@,
                    d.nodes@, nm, ncb as int, nn as int, tused, _mk@, lw as int, runs_rec));
            }
            if cap_clamped > 0 {
                proof { lemma_w(); }
                let out_n = if run_cnt <= cap_clamped { run_cnt } else { cap_clamped };
                let mut i: usize = 0;
                while i < out_n
                    invariant
                        i <= out_n, out_n <= cap_clamped, cap_clamped <= MAX_FREE_RUNS,
                        out_n <= run_cnt, run_cnt <= MAX_FREE_RUNS, runs_rec == runs_buf@.subrange(0, run_cnt as int),
                        runs_out@.addr + 3 * cap_clamped * W <= usize::MAX,
                        forall|k: int| 0 <= k < 3 * cap_clamped ==> #[trigger] wperm_ok(runp, k, runs_out, k),
                        // The words written so far are the first `i` recorded runs.
                        forall|k: int| 0 <= k < i ==> #[trigger] run_out(runp, k, runs_rec[k]),
                    decreases out_n - i,
                {
                    let idx = 3 * i;
                    proof {
                        assert((idx + 2) * W < 3 * cap_clamped * W) by (nonlinear_arith)
                            requires idx == 3 * i, i < cap_clamped, W > 0;
                        assert(wperm_ok(runp, idx as int, runs_out, idx as int));
                        assert(wperm_ok(runp, (idx + 1) as int, runs_out, (idx + 1) as int));
                        assert(wperm_ok(runp, (idx + 2) as int, runs_out, (idx + 2) as int));
                    }
                    let ghost rp0 = runp;
                    wr(runs_out, idx, runs_buf[i].page, Ghost(idx as int), Tracked(&mut runp));
                    wr(runs_out, idx + 1, runs_buf[i].off, Ghost((idx + 1) as int), Tracked(&mut runp));
                    wr(runs_out, idx + 2, runs_buf[i].len, Ghost((idx + 2) as int), Tracked(&mut runp));
                    proof {
                        assert forall|k: int| 0 <= k < 3 * cap_clamped implies #[trigger] wperm_ok(runp, k, runs_out, k) by {
                            assert(wperm_ok(rp0, k, runs_out, k));
                        }
                        assert(runs_buf@[i as int] == runs_rec[i as int]);
                        assert forall|k: int| 0 <= k < i + 1 implies #[trigger] run_out(runp, k, runs_rec[k]) by {
                            if k < i {
                                assert(run_out(rp0, k, runs_rec[k]));
                                assert(3 * k + 2 < idx);
                            }
                        }
                    }
                    i = i + 1;
                }
                proof { assert(wperm_ok(rcntp, 0, run_cnt_out, 0)); }
                wr(run_cnt_out, 0, out_n, Ghost(0int), Tracked(&mut rcntp));
                proof {
                    // The runs handed to the C++ (`runs_out[0..3 * out_n)`, `*run_cnt_out`):
                    // the first `out_n` recorded runs, themselves dead gaps of the swept
                    // heap in (page, offset) order.
                    assert(rcntp[0].is_init() && rcntp[0].value() == out_n);
                    assert forall|k: int| 0 <= k < out_n implies #[trigger] run_out(runp, k, runs_rec[k]) by {}
                }
            }
            lw + 1
        },
        None => 0,
    }
}

// ---------------------------------------------------------------------------
// Object-granular minor scavenge entry (`derive_scavenge`, `collect_minor`,
// `toit_gc_collect_minor`; crate feature `minor`, CMake TOIT_SANDBOX_RUST_GC_GEN).

/// Ghost & tracked state derived for one object-granular minor scavenge.
pub struct DerivedScavenge {
    pub c: Ctx,
    pub ro: Tracked<Ro>,
    pub fp: Tracked<Map<(int, int), PointsTo<usize>>>,
    pub op: Tracked<Map<(int, int), PointsTo<usize>>>,
    pub cp: Tracked<Map<(int, int), PointsTo<u8>>>,
    pub rp: Tracked<Map<int, PointsTo<usize>>>,
    pub np: Tracked<Map<int, PointsTo<usize>>>,
    pub ob_g: Ghost<Seq<usize>>,
    pub ou_g: Ghost<Seq<usize>>,
    pub oc_g: Ghost<Seq<usize>>,
    pub sp_b_g: Ghost<Seq<usize>>,
    pub sp_c_g: Ghost<Seq<usize>>,
    pub otab_p: Tracked<Map<int, PointsTo<usize>>>,
    pub oused_p: Tracked<Map<int, PointsTo<usize>>>,
    pub cdtab_p: Tracked<Map<int, PointsTo<usize>>>,
    pub runs_p: Tracked<Map<int, PointsTo<usize>>>,
    pub nruns_p: Tracked<Map<int, PointsTo<usize>>>,
    pub tail_p: Tracked<Map<int, PointsTo<usize>>>,
    pub sp_b_p: Tracked<Map<int, PointsTo<usize>>>,
    pub sp_c_p: Tracked<Map<int, PointsTo<usize>>>,
    pub sp_ops: Tracked<Map<int, Map<int, PointsTo<usize>>>>,
    pub sp_cps: Tracked<Map<int, Map<int, PointsTo<u8>>>>,
}

/// Entry obligations for `collect_minor`:
/// - Well-formed young pages (`ctx_ok`, `ftab_ok`, `ctab_ok`, `fp_init`)
/// - Well-formed roots (`roots_init`) and finalizer nodes (`nodes_mem`, all initialized)
/// - Old-generation pages `0..no` (`op_init`, `old_cards_shape`, `otab`/`oused`/`cdtab` perms for `0..ocap`)
/// - Reusable `FreeRun` I/O buffer (`runs_io`, `nruns_io`, `tail_pg_io`)
/// - Pre-reserved spare old pages `0..nspares` (`sp_bases`, `sp_cards`, `sp_ops`, `sp_cps`)
/// - (S6) the placeholders `scav_heap_wf`, `scav_cards_complete`, `scav_runs_dead`
///   and `scav_roots_complete` over one heap model (`scav_heap_model`): the
///   shape of the functional proof's assumptions, not yet tied to the pages
///   (see their section)
pub open spec fn entry_scav_ok(
    ds: DerivedScavenge, cbase: *mut u8,
    rptr: *mut usize, rlen: usize,
    nptr: *mut usize, ncb: usize, nn: usize,
    otab: *mut usize, oused: *mut usize, cdtab: *mut usize, ocap: usize, no: usize,
    runs_io: *mut usize, runs_cap: usize, nruns_io: *mut usize, tail_pg_io: *mut usize,
    sp_bases: *mut usize, sp_cards: *mut usize, nspares: usize,
) -> bool {
    let c = ds.c;
    // (S1) Young pages & class table.
    &&& ctx_ok(c) &&& ftab_ok(c, ds.ro@.ftp) &&& ctab_ok(c, ds.ro@.ctp)
    &&& c.pw >= 4 &&& c.pw % CARD_WORDS == 0 &&& c.pw * W < usize::MAX
    &&& fp_init(c, ds.fp@)
    // (S2) Roots & finalizer nodes.
    &&& rptr@.addr + rlen * W <= usize::MAX
    &&& roots_init(ds.rp@, rptr, rlen as int)
    &&& ncb <= nn &&& nodes_mem(ds.np@, nptr, nn as int)
    &&& forall|q: int| 0 <= q < 6 * nn ==> #[trigger] ds.np@[q].is_init()
    // (S3) Old pages & descriptor tables `0..ocap`.
    &&& no <= ocap &&& ocap <= MAX_OLD_PAGES &&& nspares <= MAX_SPARES &&& no + nspares <= ocap
    &&& ds.ob_g@.len() == no &&& ds.ou_g@.len() == no &&& ds.oc_g@.len() == no
    &&& op_init(c.base, ds.ob_g@, no as int, c.pw as int, ds.op@)
    &&& old_cards_shape(cbase, ds.oc_g@, no as int, c.pw as int, ds.cp@)
    &&& forall|i: int| 0 <= i < no ==> #[trigger] ds.ou_g@[i] <= c.pw - 1
    &&& otab@.addr + ocap * W <= usize::MAX
    &&& oused@.addr + ocap * W <= usize::MAX
    &&& cdtab@.addr + ocap * W <= usize::MAX
    &&& (forall|i: int| 0 <= i < ocap ==> #[trigger] wperm_ok(ds.otab_p@, i, otab, i)
            && wperm_ok(ds.oused_p@, i, oused, i)
            && wperm_ok(ds.cdtab_p@, i, cdtab, i))
    &&& (forall|i: int| 0 <= i < no ==>
            ds.otab_p@[i].is_init() && (#[trigger] ds.otab_p@[i]).value() == ds.ob_g@[i]
            && ds.oused_p@[i].is_init() && ds.oused_p@[i].value() == ds.ou_g@[i]
            && ds.cdtab_p@[i].is_init() && ds.cdtab_p@[i].value() == ds.oc_g@[i])
    // (S4) FreeRun & tail cursor I/O buffers.
    &&& runs_cap <= MAX_FREE_RUNS
    &&& nruns_io@.addr + W <= usize::MAX &&& wperm_ok(ds.nruns_p@, 0, nruns_io, 0) &&& ds.nruns_p@[0].is_init()
    &&& tail_pg_io@.addr + W <= usize::MAX &&& wperm_ok(ds.tail_p@, 0, tail_pg_io, 0) &&& ds.tail_p@[0].is_init()
    &&& (runs_cap > 0 ==>
            runs_io@.addr + 3 * runs_cap * W <= usize::MAX
            && forall|k: int| 0 <= k < 3 * runs_cap ==> #[trigger] wperm_ok(ds.runs_p@, k, runs_io, k) && ds.runs_p@[k].is_init())
    // (S5) Pre-reserved spare old pages `0..nspares`.
    &&& ds.sp_b_g@.len() == nspares &&& ds.sp_c_g@.len() == nspares
    &&& sp_bases@.addr + nspares * W <= usize::MAX &&& sp_cards@.addr + nspares * W <= usize::MAX
    &&& spares_ok(c, cbase, nspares as int, ds.sp_b_p@, ds.sp_c_p@, sp_bases, sp_cards, ds.sp_b_g@, ds.sp_c_g@,
                  ds.sp_ops@, ds.sp_cps@)
    // (S6) Placeholders, tied to no page word or card byte (see their section
    // below): not yet the statements that the heap is well formed, the
    // remembered set and the roots complete and the free runs dead.
    &&& scav_heap_model(c, ds.op@, ds.cp@, ds.ob_g@, ds.ou_g@, ds.rp@, rptr, rlen, ds.np@, nn,
                        runs_in(ds.runs_p@, runs_cap, ds.nruns_p@))
}

// ---------------------------------------------------------------------------
// PLACEHOLDERS for the minor collection's entry assumptions (review of
// 2026-12-29, D2 to D5; review of gc/scavenger-fixes, point 4). They give the
// SHAPE of what the scavenger's functional proof (stages S1 to S6 of the
// review's plan) will need of the handed-over heap, over one heap model
// (`scav_heap_model`, part of `entry_scav_ok`, so `derive_scavenge` hands it
// over). They are NOT yet statements about the real heap: no clause ties the
// model `h` to the old pages' words or addresses, or to the young pages, and
// no proof uses them. `lemma_scav_placeholder_constrains_no_words_or_cards`
// proves that they hold for any old-page words and any card bytes. What they
// constrain in real memory today is only this:
// - every handed-over run (`runs_in`, before `load_runs` filters) lies on a
//   page `< no`, is at least `MIN_REUSE_WORDS` long and below its page's top,
//   is a 3-word `FreeListRegion` of its length (word 2 = 0), and the runs are
//   pairwise disjoint;
// - root and node words that point into young pages point at distinct
//   positions with room below the sentinel;
// - the class table has a class that can serve as the null object.
// Before they mean what their names say, three changes are needed (the
// first step of stage S1, on its own branch and review): tie `h` to the
// pages (`gscan::old_ok`, `gscan::owords_ok`, the young pages' words); make
// the card exemption the object at `ol` location `(run_p, run_o)` (the
// running stack; none when `run_p >= no`) instead of "some old object";
// state `scav_runs_dead` over `load_runs`' output instead of the raw runs.
// Then the satisfiability witness has to be redone: the lemma below fails
// once the predicate is tied, by design.

/// The runs handed over: words `3 * k .. 3 * k + 3` of `runs_io` for the
/// first `min(*nruns_io, runs_cap)` runs, as `(page, off, len)`.
pub open spec fn runs_in(runs_p: Map<int, PointsTo<usize>>, runs_cap: usize, nruns_p: Map<int, PointsTo<usize>>) -> Seq<FreeRun> {
    let n = if (nruns_p[0].value() as int) <= runs_cap as int { nruns_p[0].value() as int } else { runs_cap as int };
    Seq::new(n as nat, |k: int| FreeRun {
        page: runs_p[3 * k].value(), off: runs_p[3 * k + 1].value(), len: runs_p[3 * k + 2].value(),
    })
}

/// PLACEHOLDER (for D2: a well-formed heap). The shape: a minor collection's
/// heap model (`gen::mheap_ok`) whose old objects `ol` tile the old pages
/// over their used words together with fillers and `FreeListRegion`s
/// (`freelist::rtiled`). Untied: `rtiled` reads the page words only at
/// fillers and regions, and `h`'s objects, addresses and words are chosen
/// freely, so any page can be tiled. The real assumption (decodable pages,
/// disjoint young objects, references to object starts) is what makes
/// `ScavOutcome::Abort` unreachable; that is argued, not proved (stage S2).
pub open spec fn scav_heap_wf(c: Ctx, oc: crate::gscan::OCtx, h: H, ol: Map<int, (int, int)>,
                              op: Map<(int, int), PointsTo<usize>>) -> bool {
    &&& crate::gen::mheap_ok(c, h)
    &&& rtiled(c, oc, h, ol, op)
    &&& forall|j: int| #[trigger] ol.contains_key(j) ==> crate::gen::old_obj(h, j)
}

/// PLACEHOLDER (for D5: the remembered set). The shape: in the model, every
/// old object with a reference to a young object has a non-zero card byte at
/// the card of its header word, one object excepted. Untied, it says nothing
/// about the real card bytes: the model's objects need not have the real
/// words (an old object holding a young reference on a clean card satisfies
/// it), and the exception is "some old object" (the null object qualifies),
/// not the running stack. The real invariant is established by the write
/// barrier (`GcMetadata::insert_into_remembered_set`; the verified core's
/// marked stores) and the collections' card clearing; verify mode checks it
/// on the real heap before every minor collection (hosts). Violated, a young
/// object reachable only through a clean card is not promoted and the old
/// slot dangles (no abort).
pub open spec fn scav_cards_complete(h: H, ol: Map<int, (int, int)>, cp: Map<(int, int), PointsTo<u8>>) -> bool {
    exists|x: int| #![trigger crate::gen::old_obj(h, x)] crate::gen::old_obj(h, x) && crate::gen::rs_ok(h, |j: int| j == x || (ol.contains_key(j)
        && cp[(ol[j].0, ol[j].1 / (CARD_WORDS as int))].value() != 0u8))
}

/// PLACEHOLDER (for D4: dead runs). The shape, in the sweep proof's
/// vocabulary: the runs are `freelist::runs_free` (no model object overlaps
/// them, pairwise disjoint) and `runs_regions` (each a `FreeListRegion` of
/// its length in the real words). Only `runs_regions` reads real memory; it
/// ranges over the raw handed-over runs, not over `load_runs`' output.
/// Backing of the real assumption, link by link: (1) a sweep records only
/// dead gaps (`sweepst::lemma_sw_fl_old`: proved); (2) the remap in
/// `rust_gen_after_full` (C++; it keeps a run only in order and with its
/// header words intact); (3) nothing writes into a run before the minor
/// collection uses it (C++; `SandboxRustCollector::collect_minor` checks the
/// current allocation top against the recorded tops); (4) runs one minor
/// collection passes to the next stay free (not proved). `load_runs` proves of
/// the runs it loads: the bounds, the three region words as read, pairwise
/// disjointness; nothing checks that a run's interior is dead. Violated, a promoted object overwrites a live
/// one.
pub open spec fn scav_runs_dead(oc: crate::gscan::OCtx, h: H, ol: Map<int, (int, int)>,
                                op: Map<(int, int), PointsTo<usize>>, runs: Seq<FreeRun>) -> bool {
    &&& runs_free(oc, h, ol, runs)
    &&& runs_regions(op, runs)
}

/// PLACEHOLDER (for D3: complete roots). The shape: the roots
/// `rptr[0..rlen]` and the finalizer nodes `0..nn` are values and nodes of
/// the model (`roots_in`, `fin::node_in`). Untied, it says only that root and
/// node words into young pages point at distinct positions below the
/// sentinel (a word that is not a young pointer can be `Raw`); it does not
/// say that the model holds every reachable object. The real assumption
/// (with the remembered set) makes an unpromoted young key unreachable, so
/// that `FREE` frees memory no one uses; a VM node's key being a byte array
/// or string is checked (abort otherwise).
pub open spec fn scav_roots_complete(c: Ctx, h: H, rp: Map<int, PointsTo<usize>>, rptr: *mut usize, rlen: usize,
                                     np: Map<int, PointsTo<usize>>, nn: usize) -> bool {
    exists|rv: Seq<AVal>, nodes: Seq<Node>| #![trigger roots_in(c, h, rp, rptr, rv), nodes.len()]
        rv.len() == rlen && nodes.len() == nn && roots_in(c, h, rp, rptr, rv)
        && forall|i: int| 0 <= i < nn ==> #[trigger] node_in(np, h, nodes[i], i)
}

/// The one heap model the four placeholders share (old-page tables `ob`,
/// `ou`). Untied to the pages: see the section comment above.
pub open spec fn scav_heap_model(c: Ctx, op: Map<(int, int), PointsTo<usize>>, cp: Map<(int, int), PointsTo<u8>>,
                                 ob: Seq<usize>, ou: Seq<usize>, rp: Map<int, PointsTo<usize>>, rptr: *mut usize,
                                 rlen: usize, np: Map<int, PointsTo<usize>>, nn: usize, runs: Seq<FreeRun>) -> bool {
    exists|oc: crate::gscan::OCtx, h: H, ol: Map<int, (int, int)>| #![trigger rtiled(c, oc, h, ol, op)]
        oc.no as int == ob.len() && oc.oss@ == ob && oc.ous@ == ou
        && scav_heap_wf(c, oc, h, ol, op)
        && scav_cards_complete(h, ol, cp)
        && scav_runs_dead(oc, h, ol, op, runs)
        && scav_roots_complete(c, h, rp, rptr, rlen, np, nn)
}

/// THE PLACEHOLDER CONSTRAINS NO OLD-PAGE WORD AND NO CARD BYTE: for ANY old-page words `op`
/// and ANY card bytes `cp` (so also for a heap whose only old object holds a
/// young reference on a clean card), one old page with 3 used words, no
/// roots, no nodes and no runs satisfy `scav_heap_model`. So it is not
/// vacuous, and it constrains nothing about the old pages' words or the
/// cards. (The witness of the review of gc/scavenger-fixes, point 4.) Once
/// `scav_heap_model` is tied to the pages (stage S1) this lemma fails: replace
/// it then by a witness for the tied predicate.
pub proof fn lemma_scav_placeholder_constrains_no_words_or_cards(
    c: Ctx, op: Map<(int, int), PointsTo<usize>>, cp: Map<(int, int), PointsTo<u8>>,
    s0: usize, rp: Map<int, PointsTo<usize>>, rptr: *mut usize, np: Map<int, PointsTo<usize>>,
    otab: *mut usize, cbase: *mut u8, hn: usize, ha: usize, a1: usize)
    requires
        c.nullid@ == 0, c.null % 4 == 1, !in_from(c, c.null),
        a1 % 4 == 1, a1 != c.null, !in_from(c, a1),
        // The null object: an oddball of a class with at least one word.
        htag(hn) == ODDBALL_TAG, hn % 2 == 0, (hcid(hn) as int) < c.ncls, c.cbs@.len() == c.ncls,
        isize_bits(c.cbs@[hcid(hn) as int]) >= 1,
        // An array header.
        htag(ha) == ARRAY_TAG, ha % 2 == 0, (hcid(ha) as int) < c.ncls,
        rptr@.addr <= usize::MAX,
    ensures
        scav_heap_model(c, op, cp, seq![s0], seq![3usize], rp, rptr, 0, np, 0, Seq::<FreeRun>::empty()),
{
    let sn = isize_bits(c.cbs@[hcid(hn) as int]);
    let nobj = AObj { words: Seq::new(sn as nat, |k: int| AVal::Raw(if k == 0 { hn } else { 0usize })),
                      cbits: c.cbs@[hcid(hn) as int], sw: c.sw as int };
    let arr = AObj { words: seq![AVal::Raw(ha), AVal::Raw(1usize), AVal::Ref(0)],
                     cbits: c.cbs@[hcid(ha) as int], sw: c.sw as int };
    let h = H { objs: seq![nobj, arr], addr: seq![c.null, a1], loc: Map::empty() };
    let ol: Map<int, (int, int)> = Map::empty().insert(1int, (0int, 0int));
    let oc = crate::gscan::OCtx { otab: otab, oused: otab, cdtab: otab, no: 1, cbase: cbase,
                                  oss: Ghost(seq![s0]), ous: Ghost(seq![3usize]), cds: Ghost(seq![0usize]) };
    assert(lay(nobj).size == sn);
    assert(obj_ok(nobj));
    assert(lay(arr).size == 3);
    assert(obj_ok(arr));
    assert(crate::gen::mheap_ok(c, h)) by {
        assert(forall|j: int| !from(h, j));
        assert forall|j: int| 0 <= j < 2 implies #[trigger] slots_ok(c, h, j) by {
            if j == 1 { assert(slot_ok(c, 2, arr.words[2])); }
        }
        assert forall|j: int| 0 <= j < 2 implies #[trigger] obj_ok(obj(h, j)) by {}
        assert forall|j: int| 0 <= j < 2 implies #[trigger] cls_ok(c, obj(h, j)) by {}
    }
    assert(crate::gscan::oend(oc, 0) == 3);
    assert(size(h, 1) == 3);
    assert(rtiled_from(oc, h, ol, op, 0, 3));
    assert(crate::gscan::oobj_at(ol, 0, 0)) by { assert(ol.contains_key(1) && crate::gscan::opg(ol, 1) == 0 && crate::gscan::ooff(ol, 1) == 0); }
    assert(rtiled_from(oc, h, ol, op, 0, 0)) by {
        assert(ol.contains_key(1) && crate::gscan::opg(ol, 1) == 0 && crate::gscan::ooff(ol, 1) == 0
            && 1 <= size(h, 1) && 0 + size(h, 1) <= crate::gscan::oend(oc, 0)
            && rtiled_from(oc, h, ol, op, 0, 0 + size(h, 1)));
    }
    assert(rtiled(c, oc, h, ol, op));
    assert(scav_heap_wf(c, oc, h, ol, op)) by {
        assert forall|j: int| #[trigger] ol.contains_key(j) implies crate::gen::old_obj(h, j) by {}
    }
    assert(crate::gen::old_obj(h, 0));
    assert(crate::gen::rs_ok(h, |j: int| j == 0 || (ol.contains_key(j)
        && cp[(ol[j].0, ol[j].1 / (CARD_WORDS as int))].value() != 0u8))) by {
        assert(forall|v: AVal| !#[trigger] crate::gen::yref(h, v));
    }
    assert(scav_cards_complete(h, ol, cp));
    assert(scav_runs_dead(oc, h, ol, op, Seq::<FreeRun>::empty()));
    let rv = Seq::<AVal>::empty();
    let nodes = Seq::<Node>::empty();
    assert(roots_in(c, h, rp, rptr, rv));
    assert(nodes.len() == 0);
    assert(scav_roots_complete(c, h, rp, rptr, 0, np, 0));
    assert(oc.no as int == seq![s0].len() && oc.oss@ == seq![s0] && oc.ous@ == seq![3usize]);
}

/// The spare pages handed over (`entry_scav_ok`, S5): per spare `i`, its
/// base and card addresses read from `sp_bases`/`sp_cards`, aligned, in
/// range, with permissions for every word of the page and every card byte.
pub open spec fn spares_ok(c: Ctx, cbase: *mut u8, nspares: int,
                          sp_b_p: Map<int, PointsTo<usize>>, sp_c_p: Map<int, PointsTo<usize>>,
                          sp_bases: *mut usize, sp_cards: *mut usize, bg: Seq<usize>, cg: Seq<usize>,
                          sp_ops: Map<int, Map<int, PointsTo<usize>>>, sp_cps: Map<int, Map<int, PointsTo<u8>>>) -> bool {
    forall|i: int| 0 <= i < nspares ==>
        #[trigger] wperm_ok(sp_b_p, i, sp_bases, i) && sp_b_p[i].is_init() && sp_b_p[i].value() == bg[i]
        && wperm_ok(sp_c_p, i, sp_cards, i) && sp_c_p[i].is_init() && sp_c_p[i].value() == cg[i]
        && bg[i] % W == 0
        && bg[i] + c.pw * W < usize::MAX
        && cg[i] + c.pw / CARD_WORDS <= usize::MAX
        && sp_ops.contains_key(i) && sp_cps.contains_key(i)
        && (forall|k: int| 0 <= k < c.pw ==>
                #[trigger] sp_ops[i].contains_key(k)
                && sp_ops[i][k].ptr() == at(c.base.with_addr(bg[i]), k))
        && (forall|q: int| 0 <= q < (c.pw / CARD_WORDS) as int ==>
                #[trigger] sp_cps[i].contains_key(q)
                && sp_cps[i][q].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
                    addr: (cg[i] + q) as usize,
                    provenance: cbase@.provenance,
                    metadata: (),
                }))
}

/// The spare pages handed over make a `SlicePageSource` with its invariant
/// (taken out of `collect_minor`, whose long body made this step depend on
/// solver luck: review of the sweep proof, F5). The spare clause is
/// `entry_scav_ok`'s, word for word.
proof fn lemma_slice_src_inv(src: SlicePageSource, c: Ctx, cbase: *mut u8, nspares: int,
                             bg: Seq<usize>, cg: Seq<usize>,
                             sp_b_p: Map<int, PointsTo<usize>>, sp_c_p: Map<int, PointsTo<usize>>,
                             sp_bases: *mut usize, sp_cards: *mut usize,
                             sp_ops: Map<int, Map<int, PointsTo<usize>>>, sp_cps: Map<int, Map<int, PointsTo<u8>>>)
    requires
        c.pw >= 4, c.pw % CARD_WORDS == 0, c.pw * W < usize::MAX,
        src.bases@.len() == nspares, src.cards@.len() == nspares, src.taken == 0,
        src.ops@ == sp_ops, src.cps@ == sp_cps,
        bg.len() == nspares, cg.len() == nspares,
        forall|k: int| 0 <= k < nspares ==> #[trigger] src.bases[k] == bg[k],
        forall|k: int| 0 <= k < nspares ==> #[trigger] src.cards[k] == cg[k],
        spares_ok(c, cbase, nspares, sp_b_p, sp_c_p, sp_bases, sp_cards, bg, cg, sp_ops, sp_cps),
    ensures
        src.src_inv(c.base, cbase, c.pw as int),
{
    assert forall|k: int| 0 <= k < nspares implies
        (#[trigger] src.bases[k]) % W == 0
        && src.bases[k] + c.pw * W < usize::MAX
        && src.cards[k] + (c.pw as int) / (CARD_WORDS as int) <= usize::MAX
        && src.ops@.contains_key(k) && src.cps@.contains_key(k) by {
        assert(wperm_ok(sp_b_p, k, sp_bases, k));
        assert(src.bases[k] == bg[k] && src.cards[k] == cg[k]);
    }
    assert forall|k: int, w: int| 0 <= k < nspares && 0 <= w < c.pw implies
        #[trigger] src.ops@[k].contains_key(w)
        && src.ops@[k][w].ptr() == at(c.base.with_addr(src.bases[k]), w) by {
        assert(wperm_ok(sp_b_p, k, sp_bases, k));
        assert(src.bases[k] == bg[k]);
        assert(sp_ops[k].contains_key(w));
    }
    assert forall|k: int, q: int| 0 <= k < nspares && 0 <= q < (c.pw as int) / (CARD_WORDS as int) implies
        #[trigger] src.cps@[k].contains_key(q)
        && src.cps@[k][q].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
            addr: (src.cards[k] + q) as usize,
            provenance: cbase@.provenance,
            metadata: (),
        }) by {
        assert(wperm_ok(sp_b_p, k, sp_bases, k));
        assert(src.cards[k] == cg[k]);
        assert(sp_cps[k].contains_key(q));
    }
}

/// The old-space tables' permissions (one word per page, `0..ocap`); opaque
/// so that `collect_minor`'s long body carries it as one fact.
#[verifier::opaque]
pub open spec fn old_tabs_ok(otab_p: Map<int, PointsTo<usize>>, oused_p: Map<int, PointsTo<usize>>,
                             cdtab_p: Map<int, PointsTo<usize>>, otab: *mut usize, oused: *mut usize,
                             cdtab: *mut usize, ocap: int) -> bool {
    forall|k: int| 0 <= k < ocap ==> #[trigger] wperm_ok(otab_p, k, otab, k)
        && wperm_ok(oused_p, k, oused, k) && wperm_ok(cdtab_p, k, cdtab, k)
}

/// Loads the FreeRuns `runs_io[0..load_n]` that pass the checks the entry
/// can afford (D4 of the review of 2026-12-29), before the scavenge's first
/// write: on an old page `< no`, at least `MIN_REUSE_WORDS` long, below the
/// page's top, a `FreeListRegion` of exactly its length (words
/// `[free_region_word, len * W, 0]`), and disjoint from every run loaded
/// before. The others are dropped (their space stays a free region; it is
/// not reused). All of this is proved (the ensures). That the loaded runs
/// hold no live object is not checked (the placeholder `scav_runs_dead`
/// names its shape).
pub fn load_runs(base: *mut usize, pw: usize, ob: &[usize; MAX_OLD_PAGES], ou: &[usize; MAX_OLD_PAGES], no: usize,
             runs_io: *mut usize, runs_cap: usize, load_n: usize,
             runs_buf: &mut [FreeRun; MAX_FREE_RUNS],
             Tracked(op): Tracked<&Map<(int, int), PointsTo<usize>>>,
             Tracked(runs_p): Tracked<&Map<int, PointsTo<usize>>>) -> (nruns: usize)
    requires
        no <= MAX_OLD_PAGES,
        op_init(base, ob@, no as int, pw as int, *op),
        forall|i: int| 0 <= i < no ==> #[trigger] ou[i] <= pw - 1,
        load_n <= runs_cap, runs_cap <= MAX_FREE_RUNS,
        runs_cap > 0 ==> runs_io@.addr + 3 * runs_cap * W <= usize::MAX
            && forall|k: int| 0 <= k < 3 * runs_cap ==> #[trigger] wperm_ok(*runs_p, k, runs_io, k) && runs_p[k].is_init(),
    ensures
        runs_ok(final(runs_buf)@, nruns as int, ou@, no as int),
        // Each loaded run is a FreeListRegion of its length, as read
        // (`[free_region_word, len * W, 0]`), and the loaded runs are pairwise
        // disjoint (review of gc/scavenger-fixes, 3(a)).
        runs_regions(*op, final(runs_buf)@.subrange(0, nruns as int)),
        forall|i: int, k: int| 0 <= i < nruns && 0 <= k < nruns && i != k ==>
            runs_disjoint(#[trigger] final(runs_buf)[i], #[trigger] final(runs_buf)[k]),
{
    proof { lemma_w(); }
    let mut nruns: usize = 0;
    let mut ri: usize = 0;
    while ri < load_n
        invariant
            ri <= load_n, load_n <= runs_cap, runs_cap <= MAX_FREE_RUNS,
            nruns <= ri, no <= MAX_OLD_PAGES,
            op_init(base, ob@, no as int, pw as int, *op),
            forall|i: int| 0 <= i < no ==> #[trigger] ou[i] <= pw - 1,
            runs_cap > 0 ==> runs_io@.addr + 3 * runs_cap * W <= usize::MAX
                && forall|k: int| 0 <= k < 3 * runs_cap ==> #[trigger] wperm_ok(*runs_p, k, runs_io, k) && runs_p[k].is_init(),
            runs_ok(runs_buf@, nruns as int, ou@, no as int),
            runs_regions(*op, runs_buf@.subrange(0, nruns as int)),
            forall|i: int, k: int| 0 <= i < nruns && 0 <= k < nruns && i != k ==>
                runs_disjoint(#[trigger] runs_buf[i], #[trigger] runs_buf[k]),
        decreases load_n - ri,
    {
        let idx = 3 * ri;
        proof {
            assert((idx + 2) * W < 3 * runs_cap * W) by (nonlinear_arith)
                requires idx == 3 * ri, ri < runs_cap, W > 0;
            assert(wperm_ok(*runs_p, idx as int, runs_io, idx as int));
            assert(wperm_ok(*runs_p, (idx + 1) as int, runs_io, (idx + 1) as int));
            assert(wperm_ok(*runs_p, (idx + 2) as int, runs_io, (idx + 2) as int));
        }
        let rp_i = rd(runs_io, idx, Ghost(idx as int), Tracked(runs_p));
        let ro_i = rd(runs_io, idx + 1, Ghost((idx + 1) as int), Tracked(runs_p));
        let rl_i = rd(runs_io, idx + 2, Ghost((idx + 2) as int), Tracked(runs_p));
        if rp_i < no && nruns < MAX_FREE_RUNS && rl_i >= MIN_REUSE_WORDS && ro_i <= ou[rp_i] && rl_i <= ou[rp_i] - ro_i {
            // The run starts with a FreeListRegion header of its length.
            let page = base.with_addr(ob[rp_i]);
            proof {
                assert(ro_i + 1 < pw);
                assert(ro_i * W <= pw * W) by (nonlinear_arith) requires ro_i <= pw, W > 0;
                assert((ro_i + 1) * W <= pw * W) by (nonlinear_arith) requires ro_i + 1 <= pw, W > 0;
                assert(wperm_ok(*op, (rp_i as int, ro_i as int), page, ro_i as int));
                assert(wperm_ok(*op, (rp_i as int, ro_i + 1), page, ro_i + 1));
                assert((ro_i + 2) * W <= pw * W) by (nonlinear_arith) requires ro_i + 2 <= pw, W > 0;
                assert(wperm_ok(*op, (rp_i as int, ro_i + 2), page, ro_i + 2));
                assert(rl_i * W <= pw * W) by (nonlinear_arith) requires rl_i <= pw, W > 0;
            }
            let h0 = rd(page, ro_i, Ghost((rp_i as int, ro_i as int)), Tracked(op));
            let h1 = rd(page, ro_i + 1, Ghost((rp_i as int, ro_i + 1)), Tracked(op));
            let h2 = rd(page, ro_i + 2, Ghost((rp_i as int, ro_i + 2)), Tracked(op));
            let frw: usize = usize::MAX - 45;
            let mut ok = h0 == frw && h1 == rl_i * W && h2 == 0;
            let ghost nr = FreeRun { page: rp_i, off: ro_i, len: rl_i };
            // Disjoint from the runs loaded so far.
            let mut j: usize = 0;
            while j < nruns && ok
                invariant
                    j <= nruns, nruns < MAX_FREE_RUNS, no <= MAX_OLD_PAGES,
                    rp_i < no, ro_i <= ou[rp_i as int], rl_i <= ou[rp_i as int] - ro_i,
                    runs_ok(runs_buf@, nruns as int, ou@, no as int),
                    forall|i: int| 0 <= i < no ==> #[trigger] ou[i] <= pw - 1,
                    ok ==> forall|jj: int| 0 <= jj < j ==> runs_disjoint(#[trigger] runs_buf[jj], nr),
                    runs_regions(*op, runs_buf@.subrange(0, nruns as int)),
                    forall|i: int, k: int| 0 <= i < nruns && 0 <= k < nruns && i != k ==>
                        runs_disjoint(#[trigger] runs_buf[i], #[trigger] runs_buf[k]),
                    ok ==> h0 == frw && h1 == rl_i * W && h2 == 0,
                    nr == (FreeRun { page: rp_i, off: ro_i, len: rl_i }),
                decreases nruns - j,
            {
                let r = runs_buf[j];
                if r.page == rp_i && ro_i < r.off + r.len && r.off < ro_i + rl_i {
                    ok = false;
                }
                proof {
                    assert(r == runs_buf[j as int]);
                    if ok { assert(runs_disjoint(runs_buf[j as int], nr)); }
                }
                j = j + 1;
            }
            if ok {
                let ghost rb0 = runs_buf@;
                proof {
                    assert(free_region(*op, rp_i as int, ro_i as int, rl_i as int));
                }
                runs_buf[nruns] = FreeRun { page: rp_i, off: ro_i, len: rl_i };
                proof {
                    assert(runs_buf@.subrange(0, nruns + 1) =~= rb0.subrange(0, nruns as int).push(nr));
                    assert forall|i: int, k: int| 0 <= i < nruns + 1 && 0 <= k < nruns + 1 && i != k implies
                        runs_disjoint(#[trigger] runs_buf[i], #[trigger] runs_buf[k]) by {
                        if i < nruns && k < nruns { assert(runs_buf[i] == rb0[i] && runs_buf[k] == rb0[k]); }
                        else if i < nruns { assert(runs_disjoint(rb0[i], nr)); }
                        else { assert(runs_disjoint(rb0[k], nr)); }
                    }
                }
                nruns = nruns + 1;
            }
        }
        ri = ri + 1;
    }
    nruns
}

/// TRUSTED (derivation point 2 of 2): hands over a generational heap split
/// into young pages (`ftab[0..nf]`), old pages (`otab[0..no]`), the free-run
/// table (`runs_io`), and pre-reserved spare old pages (`sp_bases[0..nspares]`),
/// as `entry_scav_ok` states: permissions and layout of every page, table,
/// root and node word, and the four placeholders of `scav_heap_model`, which
/// are not yet tied to the pages' words and constrain the real heap only as
/// their section lists (the handed-over runs are disjoint FreeListRegions
/// below their pages' tops; root and node words into young pages point at
/// distinct positions below the sentinel).
#[verifier::external_body]
fn derive_scavenge(
    base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize, sw: usize, null: usize,
    map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
    rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize,
    otab: *mut usize, oused: *mut usize, cdtab: *mut usize, ocap: usize, no: usize, cbase: *mut u8,
    runs_io: *mut usize, runs_cap: usize, nruns_io: *mut usize, tail_pg_io: *mut usize,
    sp_bases: *mut usize, sp_cards: *mut usize, nspares: usize,
) -> (ds: DerivedScavenge)
    ensures
        ds.c.base == base, ds.c.ftab == ftab, ds.c.nf == nf, ds.c.pw == pw, ds.c.ctab == ctab, ds.c.ncls == ncls,
        ds.c.sw == sw, ds.c.null == null, ds.c.fused == core::ptr::null_mut::<usize>(), !ds.c.tail,
        ds.c.smin == usize::MAX, ds.c.map_cid == map_cid, ds.c.list_cid == list_cid,
        ds.c.tomb_cid == tomb_cid, ds.c.large_cid == large_cid,
        entry_scav_ok(ds, cbase, rptr, rlen, nptr, ncb, nn, otab, oused, cdtab, ocap, no,
                      runs_io, runs_cap, nruns_io, tail_pg_io, sp_bases, sp_cards, nspares),
{
    DerivedScavenge {
        c: Ctx { base, ftab, nf, pw, ctab, ncls, sw, null, nullid: Ghost::assume_new(), fused: core::ptr::null_mut(),
                 tail: false, smin: usize::MAX, map_cid, list_cid, tomb_cid, large_cid,
                 fss: Ghost::assume_new(), cbs: Ghost::assume_new() },
        ro: Tracked::assume_new(),
        fp: Tracked::assume_new(),
        op: Tracked::assume_new(),
        cp: Tracked::assume_new(),
        rp: Tracked::assume_new(),
        np: Tracked::assume_new(),
        ob_g: Ghost::assume_new(),
        ou_g: Ghost::assume_new(),
        oc_g: Ghost::assume_new(),
        sp_b_g: Ghost::assume_new(),
        sp_c_g: Ghost::assume_new(),
        otab_p: Tracked::assume_new(),
        oused_p: Tracked::assume_new(),
        cdtab_p: Tracked::assume_new(),
        runs_p: Tracked::assume_new(),
        nruns_p: Tracked::assume_new(),
        tail_p: Tracked::assume_new(),
        sp_b_p: Tracked::assume_new(),
        sp_c_p: Tracked::assume_new(),
        sp_ops: Tracked::assume_new(),
        sp_cps: Tracked::assume_new(),
    }
}

/// One object-granular minor scavenge (`scav_run::scavenge_minor`).
/// Returns:
/// - `1 <= r <= ocap + 1`: `Done`, with `new_no = r - 1` old pages written back
///   to `otab`/`oused`/`cdtab` (`new_no - no` spares consumed from `sp_bases`),
///   updated `runs_io`/`nruns_io`/`tail_pg_io`, all old cards cleared, and ALL
///   `nf` young pages empty and immediately reclaimable.
/// - `MINOR_RESULT_FULL`: a table bound exceeded, or the capacity pre-check
///   refused (`ScavOutcome::Refused`): nothing was written (the old tables, the
///   runs and the tail cursor are written back only on `Done`).
/// - `MINOR_RESULT_ABORT`: an entry assumption was violated possibly after
///   writes (`ScavOutcome::Abort`); the caller must stop.
/// - `0`: `ftab` failed `check_ftab` (nothing written).
///
/// The statements about the heap are proved for `collect_minor_derived`, on
/// the permissions `derive_scavenge` hands over: this C-facing function has no
/// permissions in its signature, so its own ensures can speak only of `r`.
pub fn collect_minor(
    base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize, sw: usize, null: usize,
    map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
    rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize,
    otab: *mut usize, oused: *mut usize, cdtab: *mut usize, ocap: usize, no: usize, cbase: *mut u8,
    run_p: usize, run_o: usize,
    runs_io: *mut usize, runs_cap: usize, nruns_io: *mut usize, tail_pg_io: *mut usize,
    sp_bases: *mut usize, sp_cards: *mut usize, nspares: usize,
) -> (r: usize)
    ensures r == 0 || r == MINOR_RESULT_FULL || r == MINOR_RESULT_ABORT || (1 <= r && r - 1 <= ocap),
{
    if nf == 0 || ocap > MAX_OLD_PAGES || nspares > MAX_SPARES || no > ocap || nspares > ocap - no || runs_cap > MAX_FREE_RUNS {
        return MINOR_RESULT_FULL;
    }
    let ds = derive_scavenge(base, ftab, nf, pw, ctab, ncls, sw, null, map_cid, list_cid, tomb_cid, large_cid,
                             rptr, rlen, nptr, ncb, nn, otab, oused, cdtab, ocap, no, cbase,
                             runs_io, runs_cap, nruns_io, tail_pg_io, sp_bases, sp_cards, nspares);
    let (r, Ghost(_fin)) = collect_minor_derived(ds, pw, rptr, rlen, nptr, ncb, nn, otab, oused, cdtab, ocap, no, cbase,
                                                 run_p, run_o, runs_io, runs_cap, nruns_io, tail_pg_io,
                                                 sp_bases, sp_cards, nspares);
    r
}

/// The permissions a minor collection leaves (`collect_minor_derived`): the
/// young and old page words, the card bytes, the roots, the finalizer nodes,
/// the old tables, the run table, the run count and the tail cursor.
pub struct MinorFinal {
    pub fp: Map<(int, int), PointsTo<usize>>,
    pub op: Map<(int, int), PointsTo<usize>>,
    pub cp: Map<(int, int), PointsTo<u8>>,
    pub rp: Map<int, PointsTo<usize>>,
    pub np: Map<int, PointsTo<usize>>,
    pub otab_p: Map<int, PointsTo<usize>>,
    pub oused_p: Map<int, PointsTo<usize>>,
    pub cdtab_p: Map<int, PointsTo<usize>>,
    pub runs_p: Map<int, PointsTo<usize>>,
    pub nruns_p: Map<int, PointsTo<usize>>,
    pub tail_p: Map<int, PointsTo<usize>>,
}

/// Nothing the minor collection can write was changed: every young- and
/// old-page word, card byte, root, node word, old-table entry, run-table
/// word, the run count and the tail cursor are as `derive_scavenge` handed
/// them over. (The spare pages are not in it; on `Refused` `scavenge_minor`
/// leaves its spare source unchanged, and the glue frees the spares.)
pub open spec fn minor_unchanged(ds: DerivedScavenge, f: MinorFinal) -> bool {
    &&& f.fp == ds.fp@ && f.op == ds.op@ && f.cp == ds.cp@ && f.rp == ds.rp@ && f.np == ds.np@
    &&& f.otab_p == ds.otab_p@ && f.oused_p == ds.oused_p@ && f.cdtab_p == ds.cdtab_p@
    &&& f.runs_p == ds.runs_p@ && f.nruns_p == ds.nruns_p@ && f.tail_p == ds.tail_p@
}

/// The first `n` values of a table.
pub open spec fn tab_vals(t: Map<int, PointsTo<usize>>, n: int) -> Seq<usize> {
    Seq::new(n as nat, |i: int| t[i].value())
}

/// A completed minor collection with `n` old pages: the old tables were
/// written (entries `0..n`, at least the `no` handed over), they describe
/// the pages and card bytes the permissions cover, every old page's used
/// words are below its last word, every card byte of every old page is 0,
/// and the run count written is at most the run table's capacity.
pub open spec fn minor_done(ds: DerivedScavenge, f: MinorFinal, n: int, cbase: *mut u8, runs_cap: usize) -> bool {
    &&& ds.ob_g@.len() <= n
    &&& forall|i: int| 0 <= i < n ==> (#[trigger] f.otab_p[i]).is_init() && f.oused_p[i].is_init()
            && f.cdtab_p[i].is_init() && f.oused_p[i].value() <= ds.c.pw - 1
    &&& op_init(ds.c.base, tab_vals(f.otab_p, n), n, ds.c.pw as int, f.op)
    &&& old_cards_shape(cbase, tab_vals(f.cdtab_p, n), n, ds.c.pw as int, f.cp)
    &&& forall|p: int, q: int| 0 <= p < n && 0 <= q < (ds.c.pw / CARD_WORDS) as int ==>
            #[trigger] f.cp[(p, q)].value() == 0u8
    &&& f.nruns_p[0].is_init() && f.nruns_p[0].value() <= runs_cap
}

/// `op_init` and `old_cards_shape` read the tables only at `0..n`.
proof fn lemma_tabs_ext(base: *mut usize, cbase: *mut u8, b1: Seq<usize>, b2: Seq<usize>, c1: Seq<usize>, c2: Seq<usize>,
                        n: int, pw: int, op: Map<(int, int), PointsTo<usize>>, cp: Map<(int, int), PointsTo<u8>>)
    requires
        op_init(base, b1, n, pw, op), old_cards_shape(cbase, c1, n, pw, cp),
        b2.len() == n, c2.len() == n,
        forall|i: int| 0 <= i < n ==> #[trigger] b2[i] == b1[i],
        forall|i: int| 0 <= i < n ==> #[trigger] c2[i] == c1[i],
    ensures
        op_init(base, b2, n, pw, op), old_cards_shape(cbase, c2, n, pw, cp),
{
    assert forall|p: int| 0 <= p < n implies #[trigger] b2[p] % W == 0 && b2[p] + pw * W < usize::MAX by {
        assert(b1[p] % W == 0 && b1[p] + pw * W < usize::MAX);
    }
    assert forall|p: int, k: int| 0 <= p < n && 0 <= k < pw implies
        #[trigger] wperm_ok(op, (p, k), base.with_addr(b2[p]), k) by {
        assert(b2[p] == b1[p]);
        assert(wperm_ok(op, (p, k), base.with_addr(b1[p]), k));
    }
    assert forall|p: int| 0 <= p < n implies #[trigger] c2[p] + pw / (CARD_WORDS as int) <= usize::MAX by {
        assert(c1[p] + pw / (CARD_WORDS as int) <= usize::MAX);
    }
    assert forall|p: int, q: int| 0 <= p < n && 0 <= q < pw / (CARD_WORDS as int) implies
        #[trigger] cp.contains_key((p, q))
        && cp[(p, q)].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
            addr: (c2[p] + q) as usize,
            provenance: cbase@.provenance,
            metadata: (),
        }) by {
        assert(c2[p] == c1[p]);
    }
}

/// The minor collection on the heap `derive_scavenge` handed over. Proved:
/// on `0` and `MINOR_RESULT_FULL` nothing was changed (`minor_unchanged`);
/// on `Done` (`1 <= r <= ocap + 1`) the tables were written and every old
/// card byte is 0 (`minor_done`). On `MINOR_RESULT_ABORT` nothing is stated
/// (the heap is partly scavenged; the caller stops).
pub fn collect_minor_derived(
    ds: DerivedScavenge, pw: usize,
    rptr: *mut usize, rlen: usize, nptr: *mut usize, ncb: usize, nn: usize,
    otab: *mut usize, oused: *mut usize, cdtab: *mut usize, ocap: usize, no: usize, cbase: *mut u8,
    run_p: usize, run_o: usize,
    runs_io: *mut usize, runs_cap: usize, nruns_io: *mut usize, tail_pg_io: *mut usize,
    sp_bases: *mut usize, sp_cards: *mut usize, nspares: usize,
) -> (res: (usize, Ghost<MinorFinal>))
    requires
        ds.c.nf != 0, ocap <= MAX_OLD_PAGES, nspares <= MAX_SPARES, no <= ocap, nspares <= ocap - no,
        runs_cap <= MAX_FREE_RUNS, ds.c.pw == pw,
        ds.c.fused == core::ptr::null_mut::<usize>(), !ds.c.tail, ds.c.smin == usize::MAX,
        entry_scav_ok(ds, cbase, rptr, rlen, nptr, ncb, nn, otab, oused, cdtab, ocap, no,
                      runs_io, runs_cap, nruns_io, tail_pg_io, sp_bases, sp_cards, nspares),
    ensures
        res.0 == 0 || res.0 == MINOR_RESULT_FULL || res.0 == MINOR_RESULT_ABORT || (1 <= res.0 && res.0 - 1 <= ocap),
        (res.0 == 0 || res.0 == MINOR_RESULT_FULL) ==> minor_unchanged(ds, res.1@),
        (1 <= res.0 && res.0 - 1 <= ocap) ==> minor_done(ds, res.1@, res.0 - 1, cbase, runs_cap),
{
    let ghost ds0 = ds;
    let Tracked(ro) = ds.ro;
    let Tracked(mut fp) = ds.fp;
    let Tracked(mut op) = ds.op;
    let Tracked(mut cp) = ds.cp;
    let Tracked(mut rp) = ds.rp;
    let Tracked(mut np) = ds.np;
    let Tracked(mut otab_p) = ds.otab_p;
    let Tracked(mut oused_p) = ds.oused_p;
    let Tracked(mut cdtab_p) = ds.cdtab_p;
    let Tracked(mut runs_p) = ds.runs_p;
    let Tracked(mut nruns_p) = ds.nruns_p;
    let Tracked(mut tail_p) = ds.tail_p;
    let Tracked(sp_b_p) = ds.sp_b_p;
    let Tracked(sp_c_p) = ds.sp_c_p;

    if !check_ftab(&ds.c, Tracked(&ro.ftp)) {
        return (0, Ghost(MinorFinal { fp, op, cp, rp, np, otab_p, oused_p, cdtab_p, runs_p, nruns_p, tail_p }));
    }

    proof { lemma_w(); }

    let mut ob_buf: [usize; MAX_OLD_PAGES] = [0; MAX_OLD_PAGES];
    let mut ou_buf: [usize; MAX_OLD_PAGES] = [0; MAX_OLD_PAGES];
    let mut oc_buf: [usize; MAX_OLD_PAGES] = [0; MAX_OLD_PAGES];
    let mut orig_snap: [usize; MAX_OLD_PAGES] = [0; MAX_OLD_PAGES];

    let mut i: usize = 0;
    while i < no && i < MAX_OLD_PAGES
        invariant
            i <= no, no <= ocap, ocap <= MAX_OLD_PAGES,
            ds.ob_g@.len() == no, ds.ou_g@.len() == no, ds.oc_g@.len() == no,
            otab@.addr + ocap * W <= usize::MAX,
            oused@.addr + ocap * W <= usize::MAX,
            cdtab@.addr + ocap * W <= usize::MAX,
            forall|k: int| 0 <= k < ocap ==> #[trigger] wperm_ok(otab_p, k, otab, k)
                && wperm_ok(oused_p, k, oused, k) && wperm_ok(cdtab_p, k, cdtab, k),
            forall|k: int| 0 <= k < no ==>
                otab_p[k].is_init() && (#[trigger] otab_p[k]).value() == ds.ob_g@[k]
                && oused_p[k].is_init() && oused_p[k].value() == ds.ou_g@[k]
                && cdtab_p[k].is_init() && cdtab_p[k].value() == ds.oc_g@[k],
            forall|k: int| 0 <= k < i ==>
                ob_buf[k] == ds.ob_g@[k] && ou_buf[k] == ds.ou_g@[k]
                && oc_buf[k] == ds.oc_g@[k] && orig_snap[k] == ds.ou_g@[k],
        decreases no - i,
    {
        proof {
            assert(i * W <= ocap * W) by (nonlinear_arith) requires i <= ocap, W > 0;
            assert(wperm_ok(otab_p, i as int, otab, i as int));
            assert(otab_p[i as int].is_init());
        }
        let b = rd(otab, i, Ghost(i as int), Tracked(&otab_p));
        let u = rd(oused, i, Ghost(i as int), Tracked(&oused_p));
        let cd = rd(cdtab, i, Ghost(i as int), Tracked(&cdtab_p));
        ob_buf[i] = b;
        ou_buf[i] = u;
        oc_buf[i] = cd;
        orig_snap[i] = u;
        i = i + 1;
    }
    proof {
        reveal(old_tabs_ok);
        assert(old_tabs_ok(otab_p, oused_p, cdtab_p, otab, oused, cdtab, ocap as int));
    }

    let mut sp_b_buf: [usize; MAX_SPARES] = [0; MAX_SPARES];
    let mut sp_c_buf: [usize; MAX_SPARES] = [0; MAX_SPARES];
    let mut si: usize = 0;
    while si < nspares && si < MAX_SPARES
        invariant
            si <= nspares, nspares <= MAX_SPARES,
            ds.sp_b_g@.len() == nspares, ds.sp_c_g@.len() == nspares,
            sp_bases@.addr + nspares * W <= usize::MAX,
            sp_cards@.addr + nspares * W <= usize::MAX,
            forall|k: int| 0 <= k < nspares ==>
                #[trigger] wperm_ok(sp_b_p, k, sp_bases, k) && sp_b_p[k].is_init() && sp_b_p[k].value() == ds.sp_b_g@[k]
                && wperm_ok(sp_c_p, k, sp_cards, k) && sp_c_p[k].is_init() && sp_c_p[k].value() == ds.sp_c_g@[k],
            forall|k: int| 0 <= k < si ==> sp_b_buf[k] == ds.sp_b_g@[k] && sp_c_buf[k] == ds.sp_c_g@[k],
        decreases nspares - si,
    {
        proof {
            assert(si * W <= nspares * W) by (nonlinear_arith) requires si <= nspares, W > 0;
            assert(wperm_ok(sp_b_p, si as int, sp_bases, si as int));
        }
        sp_b_buf[si] = rd(sp_bases, si, Ghost(si as int), Tracked(&sp_b_p));
        sp_c_buf[si] = rd(sp_cards, si, Ghost(si as int), Tracked(&sp_c_p));
        si = si + 1;
    }

    // Reusable FreeRuns: loaded with checks (`load_runs`) once `op_init` is known.
    let mut runs_buf: [FreeRun; MAX_FREE_RUNS] = [FreeRun { page: 0, off: 0, len: 0 }; MAX_FREE_RUNS];
    proof { assert(wperm_ok(nruns_p, 0, nruns_io, 0)); assert(wperm_ok(tail_p, 0, tail_pg_io, 0)); }
    let in_nruns = rd(nruns_io, 0, Ghost(0int), Tracked(&nruns_p));
    let mut tail_pg = rd(tail_pg_io, 0, Ghost(0int), Tracked(&tail_p));
    let load_n = if in_nruns <= runs_cap { in_nruns } else { runs_cap };

    let mut cur_no = no;
    let sp_len = if nspares <= MAX_SPARES { nspares } else { MAX_SPARES };
    let mut src = SlicePageSource {
        bases: &sp_b_buf[..sp_len],
        cards: &sp_c_buf[..sp_len],
        taken: 0,
        ops: ds.sp_ops,
        cps: ds.sp_cps,
    };

    proof {
        assert(op_init(ds.c.base, ob_buf@, cur_no as int, ds.c.pw as int, op)) by {
            assert forall|p: int| 0 <= p < cur_no implies
                #[trigger] ob_buf[p] % W == 0 && ob_buf[p] + ds.c.pw * W < usize::MAX by {
                assert(ob_buf[p] == ds.ob_g@[p]);
            }
            assert forall|p: int, k: int| 0 <= p < cur_no && 0 <= k < ds.c.pw implies
                #[trigger] wperm_ok(op, (p, k), ds.c.base.with_addr(ob_buf[p]), k) && op[(p, k)].is_init() by {
                assert(ob_buf[p] == ds.ob_g@[p]);
                assert(wperm_ok(op, (p, k), ds.c.base.with_addr(ds.ob_g@[p]), k));
                assert(op[(p, k)].is_init());
            }
        }
        assert(old_cards_shape(cbase, oc_buf@, cur_no as int, ds.c.pw as int, cp)) by {
            assert forall|p: int| 0 <= p < cur_no implies
                #[trigger] oc_buf[p] + (ds.c.pw / CARD_WORDS) as int <= usize::MAX by {
                assert(oc_buf[p] == ds.oc_g@[p]);
            }
            assert forall|p: int, q: int| 0 <= p < cur_no && 0 <= q < (ds.c.pw / CARD_WORDS) as int implies
                #[trigger] cp.contains_key((p, q))
                && cp[(p, q)].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
                    addr: (oc_buf[p] + q) as usize,
                    provenance: cbase@.provenance,
                    metadata: (),
                })
                && cp[(p, q)].is_init() by {
                assert(oc_buf[p] == ds.oc_g@[p]);
                assert(cp.contains_key((p, q)));
            }
        }
        assert forall|k: int| 0 <= k < nspares implies #[trigger] src.bases[k] == ds.sp_b_g@[k] by {
            assert(sp_b_buf[k] == ds.sp_b_g@[k]);
        }
        assert forall|k: int| 0 <= k < nspares implies #[trigger] src.cards[k] == ds.sp_c_g@[k] by {
            assert(sp_c_buf[k] == ds.sp_c_g@[k]);
        }
        lemma_slice_src_inv(src, ds.c, cbase, nspares as int, ds.sp_b_g@, ds.sp_c_g@, ds.sp_b_p@, ds.sp_c_p@,
                            sp_bases, sp_cards, ds.sp_ops@, ds.sp_cps@);
    }

    proof {
        assert forall|i: int| 0 <= i < cur_no implies #[trigger] ou_buf[i] <= ds.c.pw - 1 by {
            assert(ou_buf[i] == ds.ou_g@[i]);
        }
    }
    let mut nruns = load_runs(ds.c.base, pw, &ob_buf, &ou_buf, cur_no, runs_io, runs_cap, load_n, &mut runs_buf,
                              Tracked(&op), Tracked(&runs_p));

    let oc_len = if ocap <= MAX_OLD_PAGES { ocap } else { MAX_OLD_PAGES };
    let res = scavenge_minor(
        &ds.c, cbase, rptr, rlen, nptr, ncb, nn,
        &mut ob_buf[..oc_len], &mut ou_buf[..oc_len], &mut oc_buf[..oc_len], &mut cur_no,
        &orig_snap[..oc_len],
        &mut runs_buf, &mut nruns, &mut tail_pg,
        &mut src, run_p, run_o,
        Tracked(&ro), Tracked(&mut fp), Tracked(&mut op), Tracked(&mut cp), Tracked(&mut rp), Tracked(&mut np),
    );
    match res {
        ScavOutcome::Refused => {
            proof {
                assert(op == ds0.op@ && cp == ds0.cp@ && fp == ds0.fp@);
            }
            (MINOR_RESULT_FULL, Ghost(MinorFinal { fp, op, cp, rp, np, otab_p, oused_p, cdtab_p, runs_p, nruns_p, tail_p }))
        }
        ScavOutcome::Abort => (MINOR_RESULT_ABORT, Ghost(MinorFinal { fp, op, cp, rp, np, otab_p, oused_p, cdtab_p, runs_p, nruns_p, tail_p })),
        ScavOutcome::Done => {
            // Write updated old tables back to C++.
            let mut wi: usize = 0;
            while wi < cur_no && wi < MAX_OLD_PAGES
                invariant
                    wi <= cur_no, cur_no <= ocap, ocap <= MAX_OLD_PAGES,
                    otab@.addr + ocap * W <= usize::MAX,
                    oused@.addr + ocap * W <= usize::MAX,
                    cdtab@.addr + ocap * W <= usize::MAX,
                    old_tabs_ok(otab_p, oused_p, cdtab_p, otab, oused, cdtab, ocap as int),
                    forall|k: int| 0 <= k < wi ==> (#[trigger] otab_p[k]).is_init() && otab_p[k].value() == ob_buf[k]
                        && oused_p[k].is_init() && oused_p[k].value() == ou_buf[k]
                        && cdtab_p[k].is_init() && cdtab_p[k].value() == oc_buf[k],
                decreases cur_no - wi,
            {
                proof {
                    reveal(old_tabs_ok);
                    assert(wi * W <= ocap * W) by (nonlinear_arith) requires wi <= ocap, W > 0;
                    assert(wperm_ok(otab_p, wi as int, otab, wi as int));
                }
                let ghost (obp0, oup0, ocp0) = (otab_p, oused_p, cdtab_p);
                wr(otab, wi, ob_buf[wi], Ghost(wi as int), Tracked(&mut otab_p));
                wr(oused, wi, ou_buf[wi], Ghost(wi as int), Tracked(&mut oused_p));
                wr(cdtab, wi, oc_buf[wi], Ghost(wi as int), Tracked(&mut cdtab_p));
                proof {
                    assert forall|k: int| 0 <= k < ocap implies #[trigger] wperm_ok(otab_p, k, otab, k)
                        && wperm_ok(oused_p, k, oused, k) && wperm_ok(cdtab_p, k, cdtab, k) by {
                        assert(wperm_ok(obp0, k, otab, k));
                    }
                    reveal(old_tabs_ok);
                    assert(old_tabs_ok(otab_p, oused_p, cdtab_p, otab, oused, cdtab, ocap as int));
                    assert forall|k: int| 0 <= k < wi + 1 implies (#[trigger] otab_p[k]).is_init() && otab_p[k].value() == ob_buf[k]
                        && oused_p[k].is_init() && oused_p[k].value() == ou_buf[k]
                        && cdtab_p[k].is_init() && cdtab_p[k].value() == oc_buf[k] by {
                        if k < wi { assert(obp0[k] == otab_p[k] && oup0[k] == oused_p[k] && ocp0[k] == cdtab_p[k]); }
                    }
                }
                wi = wi + 1;
            }
            // Write updated FreeRuns and tail_pg back to C++.
            let out_runs = if nruns <= runs_cap { nruns } else { runs_cap };
            let mut wri: usize = 0;
            while wri < out_runs && wri < MAX_FREE_RUNS
                invariant
                    wri <= out_runs, out_runs <= runs_cap, runs_cap <= MAX_FREE_RUNS,
                    runs_cap > 0 ==> runs_io@.addr + 3 * runs_cap * W <= usize::MAX
                        && forall|k: int| 0 <= k < 3 * runs_cap ==> #[trigger] wperm_ok(runs_p, k, runs_io, k),
                decreases out_runs - wri,
            {
                let idx = 3 * wri;
                proof {
                    assert((idx + 2) * W < 3 * runs_cap * W) by (nonlinear_arith)
                        requires idx == 3 * wri, wri < runs_cap, W > 0;
                    assert(wperm_ok(runs_p, idx as int, runs_io, idx as int));
                    assert(wperm_ok(runs_p, (idx + 1) as int, runs_io, (idx + 1) as int));
                    assert(wperm_ok(runs_p, (idx + 2) as int, runs_io, (idx + 2) as int));
                }
                let ghost rp0 = runs_p;
                wr(runs_io, idx, runs_buf[wri].page, Ghost(idx as int), Tracked(&mut runs_p));
                wr(runs_io, idx + 1, runs_buf[wri].off, Ghost((idx + 1) as int), Tracked(&mut runs_p));
                wr(runs_io, idx + 2, runs_buf[wri].len, Ghost((idx + 2) as int), Tracked(&mut runs_p));
                proof {
                    assert forall|k: int| 0 <= k < 3 * runs_cap implies #[trigger] wperm_ok(runs_p, k, runs_io, k) by {
                        assert(wperm_ok(rp0, k, runs_io, k));
                    }
                }
                wri = wri + 1;
            }
            proof { assert(wperm_ok(nruns_p, 0, nruns_io, 0)); assert(wperm_ok(tail_p, 0, tail_pg_io, 0)); }
            wr(nruns_io, 0, out_runs, Ghost(0int), Tracked(&mut nruns_p));
            wr(tail_pg_io, 0, tail_pg, Ghost(0int), Tracked(&mut tail_p));
            let ghost fin = MinorFinal { fp, op, cp, rp, np, otab_p, oused_p, cdtab_p, runs_p, nruns_p, tail_p };
            proof {
                let n = cur_no as int;
                assert(op_init(ds0.c.base, ob_buf@.subrange(0, oc_len as int), n, pw as int, op));
                assert(old_cards_shape(cbase, oc_buf@.subrange(0, oc_len as int), n, pw as int, cp));
                assert(wi == cur_no);
                assert(tab_vals(otab_p, n).len() == n && tab_vals(cdtab_p, n).len() == n);
                assert forall|i: int| 0 <= i < n implies #[trigger] tab_vals(otab_p, n)[i] == ob_buf@.subrange(0, oc_len as int)[i] by {
                    assert(otab_p[i].value() == ob_buf[i]);
                }
                assert forall|i: int| 0 <= i < n implies #[trigger] tab_vals(cdtab_p, n)[i] == oc_buf@.subrange(0, oc_len as int)[i] by {
                    assert(otab_p[i].is_init());
                    assert(cdtab_p[i].value() == oc_buf[i]);
                }
                lemma_tabs_ext(ds0.c.base, cbase, ob_buf@.subrange(0, oc_len as int), tab_vals(otab_p, n),
                               oc_buf@.subrange(0, oc_len as int), tab_vals(cdtab_p, n), n, pw as int, op, cp);
                assert(minor_done(ds0, fin, n, cbase, runs_cap));
            }
            (cur_no + 1, Ghost(fin))
        }
    }
}

} // verus!

#[no_mangle]
pub extern "C" fn toit_gc_collect_inplace(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize,
                                          sw: usize, null: usize, smin: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                                          mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                                          roots: *mut usize, nroots: usize, nodes: *mut usize, ncb: usize, nn: usize,
                                          tused: *mut usize) -> usize {
    collect_inplace(base, ftab, nf, pw, ctab, ncls, sw, null, smin, map_cid, list_cid, tomb_cid, large_cid,
                    mtab, mbase, ltab, lbase, roots, nroots, nodes, ncb, nn, tused)
}

#[cfg(feature = "sweep")]
#[no_mangle]
pub extern "C" fn toit_gc_collect_sweep(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize,
                                        sw: usize, null: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                                        mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                                        roots: *mut usize, nroots: usize, nodes: *mut usize, ncb: usize, nn: usize,
                                        tused: *mut usize, runs_out: *mut usize, runs_cap: usize, run_cnt_out: *mut usize) -> usize {
    collect_sweep(base, ftab, nf, pw, ctab, ncls, sw, null, map_cid, list_cid, tomb_cid, large_cid,
                  mtab, mbase, ltab, lbase, roots, nroots, nodes, ncb, nn, tused,
                  runs_out, runs_cap, run_cnt_out)
}

#[cfg(feature = "minor")]
#[no_mangle]
pub extern "C" fn toit_gc_collect_minor(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize, ctab: *mut u16, ncls: usize,
                                        sw: usize, null: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                                        roots: *mut usize, nroots: usize, nodes: *mut usize, ncb: usize, nn: usize,
                                        otab: *mut usize, oused: *mut usize, cdtab: *mut usize, ocap: usize, no: usize, cbase: *mut u8,
                                        run_p: usize, run_o: usize,
                                        runs_io: *mut usize, runs_cap: usize, nruns_io: *mut usize, tail_pg_io: *mut usize,
                                        sp_bases: *mut usize, sp_cards: *mut usize, nspares: usize) -> usize {
    collect_minor(base, ftab, nf, pw, ctab, ncls, sw, null, map_cid, list_cid, tomb_cid, large_cid,
                  roots, nroots, nodes, ncb, nn, otab, oused, cdtab, ocap, no, cbase, run_p, run_o,
                  runs_io, runs_cap, nruns_io, tail_pg_io, sp_bases, sp_cards, nspares)
}
