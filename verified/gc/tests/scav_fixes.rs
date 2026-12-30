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

//! Regression tests for the defects D1 to D4 that the review of 2026-12-29
//! found in the object-granular minor scavenger (`scav_run::scavenge_minor`,
//! `entry::load_runs`), on small constructed heaps (pw = 64 words).
//! - D1: with too few spares the scavenge used to copy, forward and rewrite,
//!   then return `OutOfOldSpace` with the heap half scavenged. Now it is
//!   `Refused` before the first write, with nothing changed.
//! - D2: a young reference that does not decode used to stay unforwarded
//!   (the result was still `Done`); overlapping "objects" exhausted the
//!   spares mid-way. Both are now `Abort`.
//! - D3: a VM finalizer key that is not a byte array or string used to get
//!   `FREE`; now `Abort`. A dead byte array still gets `FREE`.
//! - D4: a stale or duplicated free run used to be loaded and overwritten;
//!   now it is dropped.

use toit_gc::entry::{collect_minor, load_runs};
use toit_gc::freelist::FreeRun;
use toit_gc::model::Ctx;
use toit_gc::scav_run::{scavenge_minor, ScavOutcome};
use toit_gc::scavenge::SlicePageSource;
use vstd::prelude::*;

const W: usize = std::mem::size_of::<usize>();
const PW: usize = 64;
const NC: usize = PW / 32;
const MAX_FIELDS: usize = 24;
const CLS_INST: usize = 8;
const CLS_MAP: usize = CLS_INST + MAX_FIELDS + 1;
const CLS_LIST: usize = CLS_INST + MAX_FIELDS + 2;
const CLS_TOMB: usize = CLS_INST + MAX_FIELDS + 3;
const CLS_LARGE_ARRAY: usize = CLS_INST + MAX_FIELDS + 4;
const FINALIZER_BIT: usize = 1 << 5;
const VERDICT_FREE: usize = 3;

fn class_table() -> Vec<u16> {
    let mut cb = vec![0u16; CLS_LARGE_ARRAY + 1];
    cb[CLS_MAP] = (5 << 5) | 2;
    cb[CLS_LIST] = (3 << 5) | 2;
    cb[CLS_TOMB] = (2 << 5) | 2;
    cb[CLS_LARGE_ARRAY] = (3 << 5) | 2;
    cb[6] = (1 << 5) | 3; // oddball
    for k in 0..=MAX_FIELDS {
        cb[CLS_INST + k] = (((1 + k) as u16) << 5) | 2;
    }
    cb
}

fn hdr(cid: usize, tag: usize) -> usize { ((cid << 5) | tag) << 1 }

/// A heap of `npages` pages in one vector: page 0 holds the null object,
/// then `nold` old pages, `nf` young pages and `nsp` spares.
struct Heap {
    mem: Vec<usize>,
    cards: Vec<u8>,
    nold: usize,
    nf: usize,
    nsp: usize,
}

impl Heap {
    fn new(nold: usize, nf: usize, nsp: usize) -> Heap {
        let n = 1 + nold + nf + nsp;
        let mut h = Heap { mem: vec![0usize; n * PW], cards: vec![0u8; (nold + nsp) * NC], nold, nf, nsp };
        let p0 = h.page(0);
        h.wr(p0, hdr(6, 3));
        h
    }
    fn page(&self, p: usize) -> usize { self.mem.as_ptr() as usize + p * PW * W }
    fn old(&self, i: usize) -> usize { self.page(1 + i) }
    fn young(&self, i: usize) -> usize { self.page(1 + self.nold + i) }
    fn spare(&self, i: usize) -> usize { self.page(1 + self.nold + self.nf + i) }
    fn null(&self) -> usize { self.page(0) + 1 }
    fn wr(&mut self, a: usize, v: usize) { let i = (a - self.mem.as_ptr() as usize) / W; self.mem[i] = v; }
    fn rd(&self, a: usize) -> usize { self.mem[(a - self.mem.as_ptr() as usize) / W] }
    /// A filler array that makes the words `off..PW - 1` of `page` used.
    fn fill_to_top(&mut self, page: usize, off: usize) {
        self.wr(page + off * W, hdr(0, 0));
        self.wr(page + (off + 1) * W, PW - 1 - off - 2);
    }
}

struct Run {
    out: ScavOutcome,
    taken: usize,
    no: usize,
    ou: Vec<usize>,
    roots: Vec<usize>,
    nodes: Vec<usize>,
}

/// Runs `scavenge_minor` on `h` with the old pages' used words `used`.
fn scavenge(h: &mut Heap, used: &[usize], roots: Vec<usize>, nodes: Vec<usize>, ncb: usize) -> Run {
    let mut cb = class_table();
    let mut ftab: Vec<usize> = (0..h.nf).map(|i| h.young(i)).collect();
    let mut roots = roots;
    let mut nodes = nodes;
    let nn = nodes.len() / 6;
    let cbase = h.cards.as_mut_ptr();
    let c = Ctx {
        base: h.mem.as_mut_ptr(), ftab: ftab.as_mut_ptr(), nf: h.nf, pw: PW,
        ctab: cb.as_mut_ptr(), ncls: cb.len(), sw: 8, null: h.null(),
        nullid: Ghost::assume_new(), fused: core::ptr::null_mut(), tail: false,
        smin: usize::MAX, map_cid: CLS_MAP, list_cid: CLS_LIST, tomb_cid: CLS_TOMB, large_cid: CLS_LARGE_ARRAY,
        fss: Ghost::assume_new(), cbs: Ghost::assume_new(),
    };
    let ocap = h.nold + h.nsp;
    let mut ob: Vec<usize> = (0..ocap).map(|i| if i < h.nold { h.old(i) } else { 0 }).collect();
    let mut ou: Vec<usize> = (0..ocap).map(|i| if i < h.nold { used[i] } else { 0 }).collect();
    let mut oc: Vec<usize> = (0..ocap).map(|i| if i < h.nold { cbase as usize + i * NC } else { 0 }).collect();
    let snap = ou.clone();
    let mut no = h.nold;
    let mut runs = [FreeRun { page: 0, off: 0, len: 0 }; 4];
    let mut nruns = 0usize;
    let mut tail_pg = 0usize;
    let sb: Vec<usize> = (0..h.nsp).map(|k| h.spare(k)).collect();
    let sc: Vec<usize> = (0..h.nsp).map(|k| cbase as usize + (h.nold + k) * NC).collect();
    let mut src = SlicePageSource { bases: &sb, cards: &sc, taken: 0, ops: Tracked::assume_new(), cps: Tracked::assume_new() };
    let out = scavenge_minor(
        &c, cbase, roots.as_mut_ptr(), roots.len(), nodes.as_mut_ptr(), ncb, nn,
        &mut ob, &mut ou, &mut oc, &mut no, &snap, &mut runs, &mut nruns, &mut tail_pg, &mut src, usize::MAX, 0,
        Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
        Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
    );
    let taken = src.taken;
    Run { out, taken, no, ou, roots, nodes }
}

/// The review's reproducer: an old array A = [y1, y2] on a dirty card, two
/// 42-word young arrays, no old tail room and ONE spare. Before the fix:
/// `OutOfOldSpace` with A[0] rewritten into the spare (which the glue then
/// freed) and y1's header a forwarding pointer.
fn d1_heap(nsp: usize) -> (Heap, usize, usize) {
    let mut h = Heap::new(1, 2, nsp);
    let (old, y1, y2) = (h.old(0), h.young(0), h.young(1));
    for &y in &[y1, y2] {
        h.wr(y, hdr(0, 0));
        h.wr(y + W, 40);
        for k in 0..40 { h.wr(y + (2 + k) * W, 0x1000 + 2 * k); }
    }
    h.wr(old, hdr(0, 0));
    h.wr(old + W, 2);
    h.wr(old + 2 * W, y1 + 1);
    h.wr(old + 3 * W, y2 + 1);
    h.fill_to_top(old, 4);
    h.cards[0] = 1;
    (h, y1, y2)
}

#[test]
fn d1_too_few_spares_is_refused_and_changes_nothing() {
    let (mut h, _y1, _y2) = d1_heap(1);
    let mem0 = h.mem.clone();
    let cards0 = h.cards.clone();
    let r = scavenge(&mut h, &[63], vec![0], vec![], 0);
    assert_eq!(r.out, ScavOutcome::Refused);
    assert_eq!(r.taken, 0, "no spare taken");
    assert_eq!(r.no, 1);
    assert_eq!(r.ou[0], 63);
    assert_eq!(r.roots, vec![0]);
    assert!(r.nodes.is_empty());
    assert!(h.mem == mem0, "no heap word changed");
    assert!(h.cards == cards0, "no card byte changed");
}

#[test]
fn d1_enough_spares_completes() {
    // 2 young pages: the budget is 2 * 63 words; 4 spares of 64 words hold it.
    let (mut h, y1, y2) = d1_heap(4);
    let r = scavenge(&mut h, &[63], vec![0], vec![], 0);
    assert_eq!(r.out, ScavOutcome::Done);
    let old = h.old(0);
    let a0 = h.rd(old + 2 * W);
    let a1 = h.rd(old + 3 * W);
    assert_eq!(a0, h.spare(0) + 1, "y1 copied to the first spare");
    assert_eq!(a1, h.spare(1) + 1, "y2 does not fit the first spare: the second one");
    assert_eq!(h.rd(y1), a0);
    assert_eq!(h.rd(y2), a1);
    for k in 0..40 { assert_eq!(h.rd(a0 - 1 + (2 + k) * W), 0x1000 + 2 * k); }
    assert_eq!(r.taken, 2);
    assert_eq!(r.no, 3);
    assert!(h.cards.iter().all(|&b| b == 0), "cards cleared");
}

#[test]
fn d2_undecodable_young_reference_aborts() {
    let mut h = Heap::new(1, 1, 2);
    let (old, y) = (h.old(0), h.young(0));
    h.wr(y, hdr(0, 9)); // tag 9: no object
    h.wr(old, hdr(0, 0));
    h.wr(old + W, 1);
    h.wr(old + 2 * W, y + 1);
    h.fill_to_top(old, 3);
    h.cards[0] = 1;
    let r = scavenge(&mut h, &[63], vec![0], vec![], 0);
    // Before the fix: Done, with the slot still pointing into the young page.
    assert_eq!(r.out, ScavOutcome::Abort);
}

#[test]
fn d2_undecodable_old_page_aborts() {
    let mut h = Heap::new(1, 1, 2);
    let old = h.old(0);
    h.wr(old, hdr(0, 10)); // tag 10 on a dirty card: the page does not parse
    h.cards[0] = 1;
    let r = scavenge(&mut h, &[63], vec![0], vec![], 0);
    // Before the fix: the rest of the page was skipped and the result Done.
    assert_eq!(r.out, ScavOutcome::Abort);
}

#[test]
fn d2_overlapping_young_objects_exhaust_the_budget_and_abort() {
    // A young page of zero words: every offset decodes as a 2-word array.
    // An old array refers to 61 offsets of it: 122 words to copy from a
    // young generation of 63, which no well-formed heap does.
    let mut h = Heap::new(1, 1, 2);
    let (old, y) = (h.old(0), h.young(0));
    h.wr(old, hdr(0, 0));
    h.wr(old + W, 61);
    for k in 0..61 { h.wr(old + (2 + k) * W, y + k * W + 1); }
    h.cards[0] = 1;
    let r = scavenge(&mut h, &[63], vec![0], vec![], 0);
    // Before the fix: the spares ran out mid-way (`OutOfOldSpace`, the D1 state).
    assert_eq!(r.out, ScavOutcome::Abort);
    assert!(r.taken <= 2);
}

/// One VM finalizer node (ncb = 0) on an unreferenced young key with its
/// finalizer bit set.
fn d3_run(key_hdr: usize, word1: usize) -> Run {
    let mut h = Heap::new(1, 1, 2);
    let (old, y) = (h.old(0), h.young(0));
    h.fill_to_top(old, 0);
    h.wr(y, key_hdr | FINALIZER_BIT);
    h.wr(y + W, word1);
    let nodes = vec![4, y + 1, 0, 0, 0, 0]; // KIND_VM
    scavenge(&mut h, &[63], vec![0], nodes, 0)
}

#[test]
fn d3_dead_external_byte_array_gets_free() {
    let r = d3_run(hdr(0, 5), 8);
    assert_eq!(r.out, ScavOutcome::Done);
    assert_eq!(r.nodes[3], VERDICT_FREE);
}

#[test]
fn d3_vm_key_that_is_not_a_byte_array_or_string_aborts() {
    // Before the fix: FREE, and the glue freed external memory for an
    // object that has none (or a live one).
    let r = d3_run(hdr(CLS_INST + 1, 2), 0);
    assert_eq!(r.out, ScavOutcome::Abort);
}

#[test]
fn d4_stale_and_overlapping_runs_are_dropped() {
    const FRW: usize = usize::MAX - 45;
    let mut mem = vec![0usize; PW];
    let page = mem.as_mut_ptr() as usize;
    // A live array at 0..10, a free region at 20..36, a fake region header
    // at 24 inside it, a region at 40..50.
    mem[0] = hdr(0, 0);
    mem[1] = 8;
    mem[20] = FRW;
    mem[21] = 16 * W;
    mem[24] = FRW;
    mem[25] = 8 * W;
    mem[40] = FRW;
    mem[41] = 10 * W;
    let mut ob = [0usize; toit_gc::entry::MAX_OLD_PAGES];
    let mut ou = [0usize; toit_gc::entry::MAX_OLD_PAGES];
    ob[0] = page;
    ou[0] = 60;
    // (page, off, len): stale over the live array, valid, overlapping,
    // duplicate, valid, wrong length.
    let mut io: Vec<usize> = vec![0, 0, 10, 0, 20, 16, 0, 24, 8, 0, 20, 16, 0, 40, 10, 0, 40, 12];
    let mut buf = [FreeRun { page: 0, off: 0, len: 0 }; toit_gc::heap::MAX_FREE_RUNS];
    let n = load_runs(mem.as_mut_ptr(), PW, &ob, &ou, 1, io.as_mut_ptr(), 6, 6, &mut buf,
                      Tracked::assume_new(), Tracked::assume_new());
    assert_eq!(n, 2);
    assert_eq!((buf[0].page, buf[0].off, buf[0].len), (0, 20, 16));
    assert_eq!((buf[1].page, buf[1].off, buf[1].len), (0, 40, 10));
}

/// The C++ side of one call of `entry::collect_minor` (the entry the glue
/// calls, through `derive_scavenge`): the old tables, the run table, the run
/// count and the tail cursor.
struct EntryTabs {
    otab: Vec<usize>,
    oused: Vec<usize>,
    cdtab: Vec<usize>,
    runs: Vec<usize>,
    nruns: usize,
    tail: usize,
}

/// Calls `entry::collect_minor` on `h` (old pages' used words `used`, the
/// run table `runs` with `nruns` runs).
fn collect_entry(h: &mut Heap, used: &[usize], roots: &mut Vec<usize>, runs: Vec<usize>, nruns: usize) -> (usize, EntryTabs) {
    let mut cb = class_table();
    let mut ftab: Vec<usize> = (0..h.nf).map(|i| h.young(i)).collect();
    let mut nodes = vec![0usize; 6];
    let cbase = h.cards.as_mut_ptr();
    let ocap = h.nold + h.nsp;
    let mut t = EntryTabs {
        otab: (0..ocap).map(|i| if i < h.nold { h.old(i) } else { 0 }).collect(),
        oused: (0..ocap).map(|i| if i < h.nold { used[i] } else { 0 }).collect(),
        cdtab: (0..ocap).map(|i| if i < h.nold { cbase as usize + i * NC } else { 0 }).collect(),
        runs,
        nruns,
        tail: 0,
    };
    let runs_cap = t.runs.len() / 3;
    let mut sb: Vec<usize> = (0..h.nsp).map(|k| h.spare(k)).collect();
    let mut sc: Vec<usize> = (0..h.nsp).map(|k| cbase as usize + (h.nold + k) * NC).collect();
    let r = collect_minor(
        h.mem.as_mut_ptr(), ftab.as_mut_ptr(), h.nf, PW, cb.as_mut_ptr(), cb.len(), 8, h.null(),
        CLS_MAP, CLS_LIST, CLS_TOMB, CLS_LARGE_ARRAY,
        roots.as_mut_ptr(), roots.len(), nodes.as_mut_ptr(), 0, 0,
        t.otab.as_mut_ptr(), t.oused.as_mut_ptr(), t.cdtab.as_mut_ptr(), ocap, h.nold, cbase,
        usize::MAX, 0,
        t.runs.as_mut_ptr(), runs_cap, &mut t.nruns, &mut t.tail,
        sb.as_mut_ptr(), sc.as_mut_ptr(), h.nsp,
    );
    (r, t)
}

/// Review of gc/scavenger-fixes, mutant M03b (`Abort` reported as
/// `MINOR_RESULT_FULL`) and M03 (`Refused` reported as done): the entry's
/// outcome mapping. The d1 heap with one spare through the entry: FULL, and
/// every page word, card byte, root, table entry, run word, the run count and
/// the tail cursor unchanged.
#[test]
fn entry_refused_minor_is_full_and_changes_nothing() {
    let (mut h, _y1, _y2) = d1_heap(1);
    let mem0 = h.mem.clone();
    let cards0 = h.cards.clone();
    let mut roots = vec![0usize];
    // One (unusable: too short for the copies) run on the old page.
    let runs0 = vec![0usize, 60, 3, 7, 7, 7];
    let (r, t) = collect_entry(&mut h, &[63], &mut roots, runs0.clone(), 1);
    assert_eq!(r, toit_gc::entry::MINOR_RESULT_FULL);
    assert!(h.mem == mem0, "no heap word changed");
    assert!(h.cards == cards0, "no card byte changed");
    assert_eq!(roots, vec![0]);
    assert_eq!(t.otab[0], h.old(0));
    assert_eq!(&t.otab[1..], &[0]);
    assert_eq!(t.oused, vec![63, 0]);
    assert_eq!(t.cdtab[1], 0);
    assert_eq!(t.runs, runs0, "run table unchanged");
    assert_eq!(t.nruns, 1);
    assert_eq!(t.tail, 0);
}

/// The same heap with enough spares through the entry: done, two spares
/// adopted as old pages 1 and 2, tables written, cards cleared.
#[test]
fn entry_completed_minor_writes_the_tables() {
    let (mut h, _y1, _y2) = d1_heap(4);
    let mut roots = vec![0usize];
    let (r, t) = collect_entry(&mut h, &[63], &mut roots, vec![0usize; 3], 0);
    assert_eq!(r, 3 + 1, "new_no + 1");
    assert_eq!(t.otab[1], h.spare(0));
    assert_eq!(t.otab[2], h.spare(1));
    assert!(t.oused[1] > 0 && t.oused[2] > 0);
    assert!(h.cards.iter().all(|&b| b == 0), "cards cleared");
}

/// A d2 heap (an old slot into an undecodable young word) through the
/// entry: ABORT, not FULL (with FULL the glue would run a full collection
/// on a partly scavenged heap: D1 again).
#[test]
fn entry_aborted_minor_is_abort_not_full() {
    let mut h = Heap::new(1, 1, 2);
    let (old, y) = (h.old(0), h.young(0));
    h.wr(y, hdr(0, 9));
    h.wr(old, hdr(0, 0));
    h.wr(old + W, 1);
    h.wr(old + 2 * W, y + 1);
    h.fill_to_top(old, 3);
    h.cards[0] = 1;
    let mut roots = vec![0usize];
    let (r, _t) = collect_entry(&mut h, &[63], &mut roots, vec![0usize; 3], 0);
    assert_eq!(r, toit_gc::entry::MINOR_RESULT_ABORT);
}

/// Review of gc/scavenger-fixes, mutant M05: a run whose header word is
/// right but whose length word is not, and one whose third word is not 0,
/// are dropped (no overlap with any other run, so only those checks can
/// drop them).
#[test]
fn d4_wrong_length_word_or_third_word_is_dropped() {
    const FRW: usize = usize::MAX - 45;
    let mut mem = vec![0usize; PW];
    let page = mem.as_mut_ptr() as usize;
    mem[10] = FRW;
    mem[11] = 9 * W; // the run below says 10 words
    mem[30] = FRW;
    mem[31] = 10 * W;
    mem[32] = 7; // not a FreeListRegion's third word
    mem[45] = FRW;
    mem[46] = 10 * W;
    let mut ob = [0usize; toit_gc::entry::MAX_OLD_PAGES];
    let mut ou = [0usize; toit_gc::entry::MAX_OLD_PAGES];
    ob[0] = page;
    ou[0] = 60;
    let mut io: Vec<usize> = vec![0, 10, 10, 0, 30, 10, 0, 45, 10];
    let mut buf = [FreeRun { page: 0, off: 0, len: 0 }; toit_gc::heap::MAX_FREE_RUNS];
    let n = load_runs(mem.as_mut_ptr(), PW, &ob, &ou, 1, io.as_mut_ptr(), 3, 3, &mut buf,
                      Tracked::assume_new(), Tracked::assume_new());
    assert_eq!(n, 1);
    assert_eq!((buf[0].page, buf[0].off, buf[0].len), (0, 45, 10));
}

/// Review of gc/scavenger-fixes, mutant M15: a VM finalizer node whose young
/// key is "forwarded" to an address on no old page aborts (before: the key
/// was taken as inactive and the node deleted).
#[test]
fn d3_forwarded_key_off_the_old_pages_aborts() {
    let mut h = Heap::new(1, 1, 2);
    let (old, y) = (h.old(0), h.young(0));
    h.fill_to_top(old, 0);
    h.wr(y, y + 20 * W + 1); // a forwarding header into the young page itself
    let nodes = vec![4, y + 1, 0, 0, 0, 0]; // KIND_VM
    let r = scavenge(&mut h, &[63], vec![0], nodes, 0);
    assert_eq!(r.out, ScavOutcome::Abort);
}

/// A finalizer key on neither the young nor the old pages, or one that is
/// not a heap reference, aborts (before: a silent DELETE).
#[test]
fn d3_key_on_neither_space_aborts() {
    for key in [0x40usize, 0x41usize] {
        let mut h = Heap::new(1, 1, 2);
        let old = h.old(0);
        h.fill_to_top(old, 0);
        let nodes = vec![4, key, 0, 0, 0, 0]; // KIND_VM
        let r = scavenge(&mut h, &[63], vec![0], nodes, 0);
        assert_eq!(r.out, ScavOutcome::Abort, "key {:#x}", key);
    }
}
