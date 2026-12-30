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

//! Tests of the collector on concrete heaps (plain Rust: the ghost
//! arguments are erased, `Ghost::assume_new`/`Tracked::assume_new` stand in
//! for them). Heaps use the VM's object layouts (layout.rs): a class
//! table, instances, tasks, arrays, strings and byte arrays (internal and
//! external), doubles, large integers, stacks; oddballs in the program heap.
//!
//! Every collection is checked against an independent reference: the
//! from-space objects reachable from the roots (a breadth-first search
//! over the heap as built), the result read back from the to-space pages
//! (each page parsed from its start up to its used words, a zero sentinel
//! after them), and the old and new graphs compared up to renumbering by
//! walking them from the roots in parallel. Plus: the page count bound,
//! the failure cases (nothing changed).

use std::collections::{HashMap, HashSet, VecDeque};
use toit_gc::model::Ctx;
use toit_gc::space::PageSource;
use toit_gc::statement::{collect, GcError, Window};
use vstd::prelude::*;

const W: usize = std::mem::size_of::<usize>();

// ---------------------------------------------------------------------------
// A deterministic generator (xorshift64*).

struct Rng(u64);

impl Rng {
    fn next(&mut self) -> u64 {
        let mut x = self.0;
        x ^= x >> 12;
        x ^= x << 25;
        x ^= x >> 27;
        self.0 = x;
        x.wrapping_mul(0x2545_f491_4f6c_dd1d)
    }
    fn below(&mut self, n: usize) -> usize {
        (self.next() % (n as u64)) as usize
    }
}

// ---------------------------------------------------------------------------
// Memory: one arena of words; pages are carved out of it (one provenance,
// as the heap's exposed provenance in the VM).

struct Arena {
    words: Vec<usize>,
    pw: usize,
    /// Page indices of the arena not in use.
    free: Vec<usize>,
}

impl Arena {
    fn new(pages: usize, pw: usize) -> Arena {
        Arena { words: vec![0xdead_beef; pages * pw], pw, free: (0..pages).rev().collect() }
    }
    fn base(&mut self) -> *mut usize {
        self.words.as_mut_ptr()
    }
    fn page_addr(&mut self, p: usize) -> usize {
        self.base() as usize + p * self.pw * W
    }
    fn alloc(&mut self) -> Option<usize> {
        let p = self.free.pop()?;
        Some(self.page_addr(p))
    }
    fn read(&self, addr: usize) -> usize {
        let i = (addr - self.words.as_ptr() as usize) / W;
        self.words[i]
    }
    fn write(&mut self, addr: usize, v: usize) {
        let i = (addr - self.words.as_ptr() as usize) / W;
        self.words[i] = v;
    }
}

/// A page source over the arena: reserves while enough pages are free.
struct Source<'a> {
    arena: &'a mut Arena,
    reserved: usize,
    taken: usize,
    /// Fail every reservation (the failure case).
    refuse: bool,
    /// The pages asked for.
    asked: usize,
}

impl<'a> PageSource for Source<'a> {
    fn reserve(&mut self, n: usize) -> bool {
        self.asked = n;
        if self.refuse || self.arena.free.len() < n {
            return false;
        }
        self.reserved = n;
        true
    }
    fn take(&mut self, _key: Ghost<int>) -> (usize, Tracked<Map<(int, int), vstd::raw_ptr::PointsTo<usize>>>) {
        assert!(self.reserved > 0, "take without reservation");
        self.reserved -= 1;
        self.taken += 1;
        let a = self.arena.alloc().expect("reserved page");
        // Fill the page with garbage: the collector must not read it.
        for k in 0..self.arena.pw {
            self.arena.write(a + k * W, 0x5a5a_5a5b);
        }
        (a, Tracked::assume_new())
    }
    fn release(&mut self) {
        self.reserved = 0;
    }
}


// ---------------------------------------------------------------------------
// Heaps in the VM's layouts.

#[derive(Clone, Debug, PartialEq)]
enum V {
    Ref(usize), // object index
    Smi(usize), // an even word
    Raw(usize), // any word, outside reference slots
}

/// An object: all its words (header included) and its reference slots.
#[derive(Clone, Debug)]
struct Obj {
    words: Vec<V>,
    lo: usize,
    hi: usize,
}

#[cfg(target_pointer_width = "64")]
const VALUE_WORDS: usize = 1;
#[cfg(target_pointer_width = "32")]
const VALUE_WORDS: usize = 2;
const CONTENT: usize = 2 * W;
const SHIFT: usize = 4 * W; // the string length half word in word 1
const MASK: usize = if W == 8 { 0xffff_ffff } else { 0xffff };

// The class table: tags of src/objects.h; instance classes 8 + k have k fields.
const CLS_ARRAY: usize = 0;
const CLS_STRING: usize = 1;
const CLS_BYTES: usize = 2;
const CLS_DOUBLE: usize = 3;
const CLS_LARGE: usize = 4;
const CLS_STACK: usize = 5;
const CLS_ODDBALL: usize = 6;
const CLS_TASK: usize = 7;
const CLS_INST: usize = 8;
const CLS_MAP: usize = CLS_INST + MAX_FIELDS + 1;
const CLS_LIST: usize = CLS_INST + MAX_FIELDS + 2;
const CLS_TOMB: usize = CLS_INST + MAX_FIELDS + 3;
const CLS_LARGE_ARRAY: usize = CLS_INST + MAX_FIELDS + 4;
const MAX_FIELDS: usize = 24;
const TASK_FIELDS: usize = 3;

fn class_table() -> Vec<u16> {
    let mut cb = vec![0u16; CLS_LARGE_ARRAY + 1];
    cb[CLS_MAP] = (5 << 5) | 2;
    cb[CLS_LIST] = (3 << 5) | 2;
    cb[CLS_TOMB] = (2 << 5) | 2;
    cb[CLS_LARGE_ARRAY] = (3 << 5) | 2;
    cb[CLS_ARRAY] = 0;
    cb[CLS_STRING] = 1;
    cb[CLS_BYTES] = 5;
    cb[CLS_DOUBLE] = 4;
    cb[CLS_LARGE] = 6;
    cb[CLS_STACK] = 7;
    cb[CLS_ODDBALL] = (1 << 5) | 3;
    cb[CLS_TASK] = (((1 + TASK_FIELDS) as u16) << 5) | 8;
    for k in 0..=MAX_FIELDS {
        cb[CLS_INST + k] = (((1 + k) as u16) << 5) | 2;
    }
    cb
}

fn hdr(cid: usize, tag: usize) -> V { V::Raw(((cid << 5) | tag) << 1) }

fn inst(fields: Vec<V>) -> Obj {
    let k = fields.len();
    let mut w = vec![hdr(CLS_INST + k, 2)];
    w.extend(fields);
    Obj { words: w, lo: 1, hi: 1 + k }
}

fn task(fields: Vec<V>) -> Obj {
    assert_eq!(fields.len(), TASK_FIELDS);
    let mut w = vec![hdr(CLS_TASK, 8)];
    w.extend(fields);
    Obj { words: w, lo: 1, hi: 1 + TASK_FIELDS }
}

fn arr(elems: Vec<V>) -> Obj {
    let n = elems.len();
    let mut w = vec![hdr(CLS_ARRAY, 0), V::Raw(n)];
    w.extend(elems);
    Obj { words: w, lo: 2, hi: 2 + n }
}

fn raw_tail(n: usize, seed: usize) -> Vec<V> {
    (0..n).map(|k| V::Raw(seed.wrapping_mul(0x9e37_79b9).wrapping_add(k * 0x0101_0101) | 1)).collect()
}

fn string(len: usize, seed: usize) -> Obj {
    let size = (CONTENT + len + 1 + W - 1) / W;
    let mut w = vec![hdr(CLS_STRING, 1), V::Raw((len << SHIFT) | (seed & 0xff))];
    w.extend(raw_tail(size - 2, seed));
    Obj { words: w, lo: size, hi: size }
}

fn string_ext(len: usize, seed: usize) -> Obj {
    let w = vec![hdr(CLS_STRING, 1), V::Raw((0xffff << SHIFT) | 7), V::Raw(len), V::Raw(0x4000_1001 + seed * 8)];
    Obj { words: w, lo: 4, hi: 4 }
}

fn bytes(len: usize, seed: usize) -> Obj {
    let size = (CONTENT + len + W - 1) / W;
    let mut w = vec![hdr(CLS_BYTES, 5), V::Raw(len)];
    w.extend(raw_tail(size - 2, seed));
    Obj { words: w, lo: size, hi: size }
}

fn bytes_ext(len: usize, tag: usize) -> Obj {
    // A negative raw length -1 - len; an address that looks like a tagged pointer.
    let w = vec![hdr(CLS_BYTES, 5), V::Raw(usize::MAX - len), V::Raw(0x2000_0003), V::Raw(tag)];
    Obj { words: w, lo: 4, hi: 4 }
}

fn double(bits: u64) -> Obj {
    let mut w = vec![hdr(CLS_DOUBLE, 4)];
    for k in 0..VALUE_WORDS { w.push(V::Raw((bits >> (32 * k)) as usize | 1)); }
    Obj { lo: w.len(), hi: w.len(), words: w }
}

fn large(x: u64) -> Obj {
    let mut w = vec![hdr(CLS_LARGE, 6)];
    for k in 0..VALUE_WORDS { w.push(V::Raw((x >> (32 * k)) as usize)); }
    Obj { lo: w.len(), hi: w.len(), words: w }
}

/// A stack of `len` array words, the frame records below `top` (raw), the
/// object stack `values` above it.
fn stack(sw: usize, top: usize, values: Vec<V>) -> Obj {
    let len = top + values.len();
    let rt = top / 4;  // The records: the low quarter of the free area.
    let mut w = vec![hdr(CLS_STACK, 7), V::Raw(0), V::Raw(len), V::Raw(top), V::Raw(rt | (rt << 16)), V::Raw(17)];
    while w.len() < sw { w.push(V::Raw(0xcaad_abe7)); }
    for k in 0..top { w.push(V::Raw(k * 3 + 1)); }
    w.extend(values);
    Obj { words: w, lo: sw + top, hi: sw + len }
}

fn oddball() -> Obj {
    Obj { words: vec![hdr(CLS_ODDBALL, 3)], lo: 1, hi: 1 }
}

/// A built heap: objects (the first `nprog` are the program heap, outside
/// from-space), their addresses, the from-space pages, the roots, the
/// stack array word.
struct Heap {
    objs: Vec<Obj>,
    nprog: usize,
    addr: Vec<usize>,
    fpages: Vec<usize>,
    roots: Vec<V>,
    sw: usize,
    /// Finalizer nodes (kind, key, lambda): callback and queued nodes first,
    /// then VM finalizers.
    nodes: Vec<(usize, V, V)>,
    /// Give the collector the pages' used words (the tail bound).
    tail: bool,
    /// The room a shrunk stack keeps (`Ctx::smin`; usize::MAX: none).
    smin: usize,
}

fn enc(h: &Heap, v: &V) -> usize {
    match v {
        V::Ref(i) => h.addr[*i],
        V::Smi(w) | V::Raw(w) => *w,
    }
}

/// Lays out the objects: program objects next-fit in their own pages (not
/// in the table), heap objects next-fit in from-space pages (an object that
/// does not fit below the sentinel word starts a new page). `shuffle_pages`
/// takes pages out of order from the arena (the table is sorted anyway).
fn build(arena: &mut Arena, objs: Vec<Obj>, nprog: usize, roots: Vec<V>, sw: usize, rng: &mut Rng, shuffle_pages: bool) -> Heap {
    let pw = arena.pw;
    if shuffle_pages {
        let n = arena.free.len();
        for i in 0..n {
            let j = i + rng.below(n - i);
            arena.free.swap(i, j);
        }
    }
    let mut addr = vec![0; objs.len()];
    let mut fpages = vec![];
    let place = |arena: &mut Arena, pages: &mut Vec<usize>, cur: &mut Option<(usize, usize)>, words: usize| -> usize {
        assert!(words <= pw - 1, "object of {} words in pages of {}", words, pw);
        match cur {
            Some((p, top)) if *top + words <= pw - 1 => {
                let a = *p + *top * W;
                *top += words;
                a
            }
            _ => {
                let p = arena.alloc().expect("arena too small");
                pages.push(p);
                *cur = Some((p, words));
                p
            }
        }
    };
    let mut prog_pages = vec![];
    let mut pcur = None;
    let mut fcur = None;
    for (i, o) in objs.iter().enumerate() {
        let a = if i < nprog {
            place(arena, &mut prog_pages, &mut pcur, o.words.len())
        } else {
            place(arena, &mut fpages, &mut fcur, o.words.len())
        };
        addr[i] = a + 1;
    }
    let mut h = Heap { objs, nprog, addr, fpages, roots, sw, nodes: vec![], tail: false, smin: usize::MAX };
    for (i, o) in h.objs.iter().enumerate() {
        let a = h.addr[i] - 1;
        for (k, v) in o.words.iter().enumerate() {
            arena.write(a + k * W, enc(&h, v));
        }
    }
    h.fpages.sort();
    h
}


const NULL: usize = 0x11; // the null object's address in these tests (outside every page)
const FBIT: usize = 32; // the finalizer bit of a header word

/// Adds finalizer nodes; the keys of the active ones get the finalizer bit.
fn add_nodes(arena: &mut Arena, h: &mut Heap, nodes: Vec<(usize, V, V)>, active: &[bool]) {
    for (n, (_, key, _)) in nodes.iter().enumerate() {
        if let V::Ref(k) = key {
            if active[n] {
                if let V::Raw(hd) = h.objs[*k].words[0] {
                    h.objs[*k].words[0] = V::Raw(hd | FBIT);
                    arena.write(h.addr[*k] - 1, hd | FBIT);
                }
            }
        }
    }
    h.nodes = nodes;
}

fn header_bit(o: &Obj) -> bool {
    matches!(o.words[0], V::Raw(hd) if hd & FBIT != 0)
}

/// The from-space objects reachable from `start` in `objs`.
fn closure(objs: &[Obj], nprog: usize, start: impl IntoIterator<Item = usize>) -> HashSet<usize> {
    let mut seen = HashSet::new();
    let mut q: VecDeque<usize> = start.into_iter().collect();
    while let Some(i) = q.pop_front() {
        if !seen.insert(i) { continue; }
        let o = &objs[i];
        for v in &o.words[o.lo..o.hi] {
            if let V::Ref(j) = v { q.push_back(*j); }
        }
    }
    seen.retain(|i| *i >= nprog);
    seen
}

/// The expected result, written out from src/heap_roots.cc: the verdict of
/// each node, the heap after the finalizer pass (dead keys killed), and the
/// survivors. `ip`: the in-place collector's order (src/itrace.rs: the
/// marking is drained after each restored weak map and each finalizer root,
/// and the arraylets of a large-array backing are zapped too); otherwise
/// the copying collector's (one scan after the weak pass and one after the
/// finalizer pass; a large-array backing is traced strongly).
fn expected(h: &Heap, ip: bool) -> (Vec<usize>, Vec<Obj>, HashSet<usize>) {
    let roots = h.roots.iter().filter_map(|v| if let V::Ref(i) = v { Some(*i) } else { None });
    let mut objs = h.objs.clone();
    let from = |v: &V| matches!(v, V::Ref(i) if *i >= h.nprog);
    let idx = |v: &V| if let V::Ref(i) = v { *i } else { usize::MAX };
    let cid = |o: &Obj| if let V::Raw(hd) = o.words[0] { hd >> 6 } else { usize::MAX };
    let tag = |o: &Obj| if let V::Raw(hd) = o.words[0] { (hd >> 1) & 15 } else { usize::MAX };
    // Hide the index and backing of the weak maps with a node
    // (src/heap_roots.cc: their fields are not traced by the main scan).
    let mut hidden: Vec<Option<(V, V)>> = vec![None; h.nodes.len()];
    for (n, (kind, key, _)) in h.nodes.iter().enumerate() {
        if (*kind == 1 || *kind == 3) && from(key) {
            let k = idx(key);
            let o = &objs[k];
            if header_bit(o) && cid(o) == CLS_MAP && tag(o) == 2 && o.lo == 1 && o.hi >= 5 {
                hidden[n] = Some((o.words[3].clone(), o.words[4].clone()));
                objs[k].words[3] = V::Raw(0);
                objs[k].words[4] = V::Raw(0);
            }
        }
    }
    let mut copied = closure(&objs, h.nprog, roots);
    // Nulls the dead values of array `a` (odd elements: from-space objects
    // not copied, not tombstones); returns whether one was nulled.
    let zap = |objs: &mut Vec<Obj>, copied: &HashSet<usize>, a: usize| -> bool {
        let len = objs[a].hi - 2;
        let mut z = false;
        let mut i = 1;
        while i < len {
            let v = objs[a].words[2 + i].clone();
            if from(&v) && !copied.contains(&idx(&v)) && cid(&objs[idx(&v)]) != CLS_TOMB {
                objs[a].words[2 + i] = V::Raw(NULL);
                z = true;
            }
            i += 2;
        }
        z
    };
    // The weak pass: zap the dead values of each surviving hidden map, give
    // its fields back; reset each dead one.
    let mut zapped = vec![false; h.nodes.len()];
    for (n, (_, key, _)) in h.nodes.iter().enumerate() {
        let Some((ix, bk)) = hidden[n].clone() else { continue };
        let k = idx(key);
        if copied.contains(&k) {
            if from(&bk) && !copied.contains(&idx(&bk)) {
                let l = idx(&bk);
                if cid(&objs[l]) == CLS_LIST && tag(&objs[l]) == 2 && objs[l].lo == 1 && objs[l].hi >= 2 {
                    let av = objs[l].words[1].clone();
                    if from(&av) && !copied.contains(&idx(&av)) && tag(&objs[idx(&av)]) == 0 {
                        if zap(&mut objs, &copied, idx(&av)) { zapped[n] = true; }
                    } else if ip && from(&av) && tag(&objs[idx(&av)]) == 2 && cid(&objs[idx(&av)]) == CLS_LARGE_ARRAY
                        && objs[idx(&av)].lo == 1 && objs[idx(&av)].hi >= 3 {
                        // The arraylets: each from-space array element of
                        // the vector, in order, as the heap is then.
                        let vv = objs[idx(&av)].words[2].clone();
                        if from(&vv) && tag(&objs[idx(&vv)]) == 0 {
                            let v = idx(&vv);
                            let len = objs[v].hi - 2;
                            for e in 0..len {
                                let ev = objs[v].words[2 + e].clone();
                                if from(&ev) && tag(&objs[idx(&ev)]) == 0 && zap(&mut objs, &copied, idx(&ev)) {
                                    zapped[n] = true;
                                }
                            }
                        }
                    }
                }
            }
            if from(&ix) { copied.insert(idx(&ix)); }
            if from(&bk) { copied.insert(idx(&bk)); }
            objs[k].words[3] = ix;
            objs[k].words[4] = bk;
            if ip { copied = closure(&objs, h.nprog, copied); }
        } else {
            if let V::Raw(hd) = objs[k].words[0] { objs[k].words[0] = V::Raw(hd & !FBIT); }
            objs[k].words[1] = V::Raw(0);
            objs[k].words[2] = V::Raw(0);
            objs[k].words[3] = V::Raw(NULL);
            objs[k].words[4] = V::Raw(NULL);
        }
    }
    let mut copied = closure(&objs, h.nprog, copied);
    let mut verdicts = vec![];
    for (n, (kind, key, lam)) in h.nodes.iter().enumerate() {
        if *kind == 4 { continue; }
        let active = from(key) && header_bit(&objs[idx(key)]);
        let alive = !from(key) || copied.contains(&idx(key));
        if *kind == 2 {
            verdicts.push(0);
            if from(key) { copied.insert(idx(key)); }
            if from(lam) { copied.insert(idx(lam)); }
        } else if !active {
            verdicts.push(2);
        } else if alive {
            verdicts.push(if *kind == 1 && zapped[n] { 1 } else { 0 });
            if from(lam) { copied.insert(idx(lam)); }
        } else if *kind == 0 {
            verdicts.push(1);
            let k = idx(key);
            if let V::Raw(hd) = objs[k].words[0] { objs[k].words[0] = V::Raw(hd & !FBIT); }
            if from(lam) { copied.insert(idx(lam)); }
        } else {
            verdicts.push(2);
            let k = idx(key);
            if let V::Raw(hd) = objs[k].words[0] { objs[k].words[0] = V::Raw(hd & !FBIT); }
            if objs[k].lo == 1 && objs[k].hi >= 5 {
                objs[k].words[1] = V::Raw(0);
                objs[k].words[2] = V::Raw(0);
                objs[k].words[3] = V::Raw(NULL);
                objs[k].words[4] = V::Raw(NULL);
            }
        }
        if ip { copied = closure(&objs, h.nprog, copied); }
    }
    let copied = closure(&objs, h.nprog, copied);
    for (kind, key, _) in &h.nodes {
        if *kind != 4 { continue; }
        let active = from(key) && header_bit(&objs[idx(key)]);
        verdicts.push(if !active { 2 } else if copied.contains(&idx(key)) { 0 } else { 3 });
    }
    (verdicts, objs, copied)
}

/// The from-space objects reachable from the roots.
fn reachable(h: &Heap) -> HashSet<usize> {
    let roots = h.roots.iter().filter_map(|v| if let V::Ref(i) = v { Some(*i) } else { None });
    closure(&h.objs, h.nprog, roots)
}

/// Runs a collection and checks it.
fn run(arena: &mut Arena, h: &Heap, tcap_extra: isize, refuse: bool) -> Result<(Window, Vec<usize>, Vec<usize>), GcError> {
    let pw = arena.pw;
    let nf = h.fpages.len();
    let mut cb = class_table();
    let mut ftab = h.fpages.clone();
    let mut rootw: Vec<usize> = h.roots.iter().map(|v| enc(h, v)).collect();
    let tcap = ((2 * nf + 1) as isize + tcap_extra).max(0) as usize;
    let mut ttab = vec![0usize; tcap.max(1)];
    let mut tused = vec![0usize; tcap.max(1)];
    let ncb = h.nodes.iter().filter(|n| n.0 != 4).count();
    let mut nodew: Vec<usize> = vec![];
    for (kind, key, lam) in &h.nodes {
        nodew.extend([*kind, enc(h, key), enc(h, lam), 99, 0, 0]);
    }
    nodew.push(0);
    let nodes_before = nodew.clone();
    // The used words of each from-space page and the largest object (an
    // oracle for the tail bound).
    let mut fused = vec![0usize; nf.max(1)];
    let mut mx = 1usize;
    for (i, o) in h.objs.iter().enumerate().skip(h.nprog) {
        let a = h.addr[i] - 1;
        let p = h.fpages.iter().position(|s| a >= *s && a < *s + pw * W).unwrap();
        fused[p] = fused[p].max((a - h.fpages[p]) / W + o.words.len());
        mx = mx.max(o.words.len());
    }
    let rs = if h.tail { (2 * nf + 1).min(nf * pw / (pw - mx) + 1) } else { 2 * nf + 1 };
    let before: Vec<usize> = arena.words.clone();
    let roots_before = rootw.clone();
    let c = Ctx { base: arena.base(), ftab: ftab.as_mut_ptr(), nf, pw, ctab: cb.as_mut_ptr(), ncls: cb.len(), sw: h.sw,
                  null: NULL, nullid: Ghost::assume_new(), fused: fused.as_mut_ptr(), tail: h.tail, smin: h.smin, map_cid: CLS_MAP, list_cid: CLS_LIST, tomb_cid: CLS_TOMB, large_cid: CLS_LARGE_ARRAY, fss: Ghost::assume_new(), cbs: Ghost::assume_new() };
    let mut src = Source { arena, reserved: 0, taken: 0, refuse, asked: 0 };
    let r = collect(&c, &mut src, rootw.as_mut_ptr(), rootw.len(), ttab.as_mut_ptr(), tused.as_mut_ptr(), tcap,
                    nodew.as_mut_ptr(), ncb, h.nodes.len(),
                    Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                    Tracked::assume_new());
    let taken = src.taken;
    let asked = src.asked;
    match r {
        Err(e) => {
            // Nothing changed.
            assert_eq!(taken, 0);
            assert!(arena.words == before, "memory changed on failure");
            assert_eq!(rootw, roots_before, "roots changed on failure");
            assert_eq!(nodew, nodes_before, "nodes changed on failure");
            Err(e)
        }
        Ok(w) => {
            assert!(taken <= rs, "{} pages taken, reservation {}", taken, rs);
            assert_eq!(asked, rs, "reservation");
            check(arena, &cb, h, &rootw, &nodew, &ttab[..w.pages], &tused[..w.pages], &w, taken);
            let (a, b) = (ttab[..w.pages].to_vec(), tused[..w.pages].to_vec());
            Ok((w, a, b))
        }
    }
}

fn check(arena: &Arena, cb: &[u16], h: &Heap, rootw: &[usize], nodew: &[usize], ttab: &[usize], tused: &[usize], w: &Window,
         taken: usize) {
    let pw = arena.pw;
    let nf = h.fpages.len();
    assert!(w.pages >= 1 && w.pages <= 2 * nf + 1, "pages {} for nf {}", w.pages, nf);
    assert_eq!(w.pages, taken);
    assert_eq!(tused[w.pages - 1], w.top);
    // Parse the to-space pages.
    let mut copies = HashSet::new();
    for p in 0..w.pages {
        assert!(tused[p] <= pw - 1);
        assert_eq!(arena.read(ttab[p] + tused[p] * W), 0, "sentinel of page {}", p);
        let mut off = 0;
        while off < tused[p] {
            let a = ttab[p] + off * W;
            if arena.read(a) == FILLER { off += 1; continue; }
            copies.insert(a + 1);
            off += size_at(arena, cb, h.sw, a);
        }
        assert_eq!(off, tused[p], "objects end at the used words of page {}", p);
    }
    let (verdicts, objs, live) = expected(h, false);
    if std::env::var("WDBG").is_ok() {
        let rc: HashSet<usize> = (h.nprog..h.objs.len()).filter(|i| arena.read(h.addr[*i] - 1) % 2 == 1).collect();
        let mut only_o: Vec<_> = live.difference(&rc).cloned().collect(); only_o.sort();
        let mut only_r: Vec<_> = rc.difference(&live).cloned().collect(); only_r.sort();
        eprintln!("oracle only {:?} rust only {:?} verdicts {:?} rust {:?}", only_o, only_r, verdicts, (0..h.nodes.len()).map(|n| nodew[6 * n + 3]).collect::<Vec<_>>());
    }
    assert_eq!(copies.len(), live.len(), "copies vs expected survivors");
    // The nodes: verdicts, and the slots to walk from.
    let mut q = VecDeque::new();
    let mut start = |v: &V, word: usize, what: String, q: &mut VecDeque<(usize, usize)>| match v {
        V::Ref(j) if *j >= h.nprog => {
            assert!(copies.contains(&word), "{} not to a copy", what);
            q.push_back((*j, word));
        }
        _ => assert_eq!(word, enc(h, v), "{} changed", what),
    };
    for (n, (kind, key, lam)) in h.nodes.iter().enumerate() {
        let d = nodew[6 * n + 3];
        assert_eq!(d, verdicts[n], "verdict of node {} (kind {})", n, kind);
        match d {
            0 => {
                start(key, nodew[6 * n + 1], format!("key of node {}", n), &mut q);
                if *kind != 4 { start(lam, nodew[6 * n + 2], format!("lambda of node {}", n), &mut q); }
            }
            1 if *kind == 1 => {
                start(key, nodew[6 * n + 1], format!("key of zapped map node {}", n), &mut q);
                start(lam, nodew[6 * n + 2], format!("lambda of node {}", n), &mut q);
            }
            1 => {
                assert_eq!(nodew[6 * n + 1], NULL, "key of queued node {}", n);
                start(lam, nodew[6 * n + 2], format!("lambda of node {}", n), &mut q);
            }
            _ => {}
        }
        // A killed key: its words in from-space are the killed object's.
        if let V::Ref(k) = key {
            if *k >= h.nprog && (d == 1 || (d == 2 && *kind != 4 && header_bit(&h.objs[*k]) && !header_bit(&objs[*k]))) {
                let a = h.addr[*k] - 1;
                let hd = arena.read(a);
                if hd % 2 == 0 {
                    for (i, v) in objs[*k].words.iter().enumerate() {
                        if i < 5 { assert_eq!(arena.read(a + i * W), enc(h, v), "word {} of killed key {}", i, k); }
                    }
                }
            }
        }
    }
    for (i, v) in h.roots.iter().enumerate() {
        start(v, rootw[i], format!("root {}", i), &mut q);
    }
    // Compare the graphs (against the heap after the finalizer pass).
    let mut map: HashMap<usize, usize> = HashMap::new(); // old index -> new address
    while let Some((j, na)) = q.pop_front() {
        if let Some(prev) = map.get(&j) {
            assert_eq!(*prev, na, "object {} copied twice", j);
            continue;
        }
        map.insert(j, na);
        let o = &shrunk(&objs[j], h.smin);
        let a = na - 1;
        assert_eq!(size_at(arena, cb, h.sw, a), o.words.len(), "size of {}", j);
        for (k, v) in o.words.iter().enumerate() {
            let word = arena.read(a + k * W);
            match v {
                V::Ref(t) if *t >= h.nprog && k >= o.lo && k < o.hi => {
                    assert!(copies.contains(&word), "word {} of {} not to a copy", k, j);
                    q.push_back((*t, word));
                }
                _ => assert_eq!(word, enc(h, v), "word {} of {}", k, j),
            }
        }
    }
    assert_eq!(map.len(), live.len());
    let targets: HashSet<usize> = map.values().cloned().collect();
    assert_eq!(targets.len(), map.len(), "distinct copies");
}
/// The size in words of the object at `a` (untagged) in to-space: the C++
/// `HeapObject::size`, written out again (an oracle independent of the
/// verified code).
fn size_at(arena: &Arena, cb: &[u16], sw: usize, a: usize) -> usize {
    let hd = arena.read(a);
    assert_eq!(hd % 2, 0, "header expected at {:#x}", a);
    let v = hd >> 1;
    let (tag, cid) = (v & 15, v >> 5);
    match tag {
        0 => 2 + arena.read(a + W),
        1 => {
            let l = (arena.read(a + W) >> SHIFT) & MASK;
            if l == 0xffff { 4 } else { (CONTENT + l + 1 + W - 1) / W }
        }
        2 | 3 | 8 => ((cb[cid] >> 5) & 0x7ff) as usize,
        4 | 6 => 1 + VALUE_WORDS,
        5 => {
            let r = arena.read(a + W) as isize;
            if r >= 0 { (CONTENT + r as usize + W - 1) / W } else { 4 }
        }
        7 => sw + arena.read(a + 2 * W),
        _ => panic!("bad tag {}", tag),
    }
}

// ---------------------------------------------------------------------------
// Generators.

fn value(rng: &mut Rng, n: usize, refs_below: usize) -> V {
    match rng.below(4) {
        0 => V::Smi((rng.next() as usize) & !1),
        _ => V::Ref(rng.below(refs_below.max(1)).min(n - 1)),
    }
}

/// A random object of at most `maxw` words referring to objects below
/// `refs_below` (of `n`).
fn random_obj(rng: &mut Rng, n: usize, refs_below: usize, maxw: usize, sw: usize) -> Obj {
    loop {
        let o = match rng.below(10) {
            0 | 1 => {
                let k = rng.below(MAX_FIELDS.min(maxw - 1) + 1);
                inst((0..k).map(|_| value(rng, n, refs_below)).collect())
            }
            2 | 3 => {
                let k = rng.below(maxw - 1);
                arr((0..k).map(|_| value(rng, n, refs_below)).collect())
            }
            4 => task((0..TASK_FIELDS).map(|_| value(rng, n, refs_below)).collect()),
            5 => if rng.below(3) == 0 { string_ext(rng.below(5000), rng.below(1000)) } else { string(rng.below(maxw * W), rng.below(1000)) },
            6 => if rng.below(3) == 0 { bytes_ext(rng.below(9000), rng.below(3)) } else { bytes(rng.below(maxw * W), rng.below(1000)) },
            7 => double(rng.next()),
            8 => large(rng.next()),
            _ => {
                if maxw < sw + 2 { continue; }
                let len = rng.below(maxw - sw);
                let top = rng.below(len + 1);
                stack(sw, top, (0..len - top).map(|_| value(rng, n, refs_below)).collect())
            }
        };
        if o.words.len() <= maxw { return o; }
    }
}

/// A random heap of `n` objects (the first `nprog` program objects that
/// refer only to program objects, oddballs among them), `nroots` roots.
fn random_heap(rng: &mut Rng, n: usize, nprog: usize, nroots: usize, maxw: usize, sw: usize) -> (Vec<Obj>, Vec<V>) {
    let mut objs = vec![];
    for i in 0..n {
        if i < nprog {
            if rng.below(3) == 0 { objs.push(oddball()); } else { objs.push(random_obj(rng, n, nprog, maxw, sw)); }
        } else {
            objs.push(random_obj(rng, n, n, maxw, sw));
        }
    }
    let mut roots = vec![];
    for _ in 0..nroots {
        if rng.below(4) == 0 { roots.push(V::Smi(2 * rng.below(1000))); } else { roots.push(V::Ref(rng.below(n))); }
    }
    (objs, roots)
}

// ---------------------------------------------------------------------------
// Tests.

const PW: usize = 32;
const SW: usize = 10;

fn heap(arena: &mut Arena, objs: Vec<Obj>, nprog: usize, roots: Vec<V>) -> Heap {
    let mut rng = Rng(1);
    build(arena, objs, nprog, roots, SW, &mut rng, false)
}

#[test]
fn every_kind() {
    let mut arena = Arena::new(64, PW);
    let objs = vec![
        oddball(),                                                   // 0: null (program heap)
        inst(vec![V::Ref(0)]),                                       // 1: program instance
        inst(vec![V::Ref(3), V::Ref(4), V::Ref(1), V::Smi(6)]),      // 2
        arr(vec![V::Ref(2), V::Ref(5), V::Ref(6), V::Ref(7), V::Ref(8), V::Ref(9), V::Ref(10)]), // 3: cycle via 2
        task(vec![V::Ref(11), V::Ref(0), V::Smi(2)]),                // 4
        string(13, 1),                                               // 5
        string_ext(9000, 2),                                         // 6
        bytes(21, 3),                                                // 7
        bytes_ext(70000, 0),                                         // 8
        double(0x4009_21fb_5444_2d18),                               // 9
        large(0xffff_ffff_0000_0001),                                // 10
        stack(SW, 3, vec![V::Ref(2), V::Smi(8), V::Ref(4), V::Ref(12)]), // 11: refers to its task
        inst(vec![V::Ref(12)]),                                      // 12: self loop
        arr(vec![V::Ref(2)]),                                        // 13: garbage
    ];
    let h = heap(&mut arena, objs, 2, vec![V::Ref(2), V::Smi(10), V::Ref(0), V::Ref(2)]);
    run(&mut arena, &h, 0, false).ok().unwrap();
}

#[test]
fn stack_slots_only_above_top() {
    // A record below the top that holds a from-space address must not be
    // forwarded (it is raw); the object stack slots are.
    let mut arena = Arena::new(16, PW);
    let objs = vec![inst(vec![V::Smi(2)]), stack(SW, 0, vec![V::Ref(0)])];
    let mut h = heap(&mut arena, objs, 0, vec![V::Ref(1)]);
    // Put object 0's address in a record word (below top): top = 1 now.
    let mut s = stack(SW, 1, vec![V::Ref(0)]);
    s.words[SW] = V::Raw(h.addr[0]);
    h.objs[1] = s.clone();
    let a = h.addr[1] - 1;
    for (k, v) in s.words.iter().enumerate() { arena.write(a + k * W, enc(&h, v)); }
    run(&mut arena, &h, 0, false).ok().unwrap();
}

#[test]
fn nothing_survives() {
    let mut arena = Arena::new(16, PW);
    let objs = vec![inst(vec![V::Smi(2)]), inst(vec![])];
    let h = heap(&mut arena, objs, 0, vec![V::Smi(8)]);
    let (w, _, tused) = run(&mut arena, &h, 0, false).ok().unwrap();
    assert_eq!((w.pages, w.top, tused[0]), (1, 0, 0));
}

#[test]
fn no_from_space() {
    // Only program objects; nf = 0: the window page is the only page.
    let mut arena = Arena::new(8, PW);
    let objs = vec![oddball(), inst(vec![V::Ref(0)])];
    let h = heap(&mut arena, objs, 2, vec![V::Ref(1)]);
    let (w, _, _) = run(&mut arena, &h, 0, false).ok().unwrap();
    assert_eq!(w.pages, 1);
}

#[test]
fn exactly_full_pages() {
    // Arrays of pw - 1 words fill a page up to its sentinel word.
    let mut arena = Arena::new(64, PW);
    let mut objs = vec![];
    for i in 0..5 {
        objs.push(arr((0..PW - 3).map(|k| if k == 0 && i < 4 { V::Ref(i + 1) } else { V::Smi(2 * k) }).collect()));
    }
    let h = heap(&mut arena, objs, 0, vec![V::Ref(0)]);
    assert_eq!(h.fpages.len(), 5);
    let (w, _, tused) = run(&mut arena, &h, 0, false).ok().unwrap();
    assert_eq!(w.pages, 5);
    assert!(tused.iter().all(|u| *u == PW - 1));
}

#[test]
fn object_spanning_the_page_end() {
    // A 17-word array after a 17-word one does not fit a 31-word page: it
    // starts the next page (page-tail waste).
    let mut arena = Arena::new(64, PW);
    let fill = |next: V| arr(std::iter::once(next).chain((1..15).map(|k| V::Smi(2 * k))).collect());
    let objs = vec![fill(V::Ref(1)), fill(V::Ref(2)), inst(vec![V::Smi(2)])];
    let h = heap(&mut arena, objs, 0, vec![V::Ref(0)]);
    let (w, _, tused) = run(&mut arena, &h, 0, false).ok().unwrap();
    assert_eq!(w.pages, 2);
    assert_eq!(tused, vec![17, 19]);
}

#[test]
fn worst_case_placement() {
    // Alternating 16- and 2-word survivors: every page wastes words, the
    // bound 2 nf + 1 holds.
    let mut arena = Arena::new(400, PW);
    let mut objs = vec![];
    let n = 40;
    for i in 0..n {
        let next = if i + 1 < n { V::Ref(i + 1) } else { V::Smi(0) };
        if i % 2 == 0 {
            objs.push(arr(std::iter::once(next).chain((1..14).map(|k| V::Smi(2 * k))).collect()));
        } else {
            objs.push(inst(vec![next]));
        }
    }
    let h = heap(&mut arena, objs.clone(), 0, vec![V::Ref(0)]);
    run(&mut arena, &h, 0, false).ok().unwrap();
    let mut arena = Arena::new(400, PW);
    let mut h = heap(&mut arena, objs, 0, vec![V::Ref(0)]);
    // With the tail bound (largest object 16 words of 32): at most
    // floor(nf * 32 / 16) + 1 = 2 nf + 1 pages, the same here.
    h.tail = true;
    run(&mut arena, &h, 0, false).ok().unwrap();
}

#[test]
fn tail_bound_small_objects() {
    // Survivors of at most 4 words in pages of 32: the tail bound reserves
    // floor(nf * 32 / 28) + 1 pages instead of 2 nf + 1, and the collection
    // fits (the test source refuses a take beyond the reservation).
    let mut rng = Rng(11);
    for _ in 0..50 {
        let n = 20 + rng.below(200);
        let mut objs = vec![];
        for i in 0..n {
            let next = if i + 1 < n { V::Ref(i + 1) } else { V::Smi(0) };
            match rng.below(3) {
                0 => objs.push(inst(vec![next])),
                1 => objs.push(arr(vec![next, V::Smi(4)])),
                _ => objs.push(inst(vec![next, V::Ref(rng.below(n)), V::Smi(2)])),
            }
        }
        let mut arena = Arena::new(600, PW);
        let mut h = build(&mut arena, objs, 0, vec![V::Ref(0)], SW, &mut rng, true);
        h.tail = true;
        run(&mut arena, &h, 0, false).ok().unwrap();
    }
}

#[test]
fn reservation_failure_changes_nothing() {
    // Too few free pages for the reservation, at every count below it.
    let mut rng = Rng(7);
    let (objs, roots) = random_heap(&mut rng, 60, 4, 6, 12, SW);
    for spare in 0..64 {
        let mut arena = Arena::new(96, PW);
        let h = build(&mut arena, objs.clone(), 4, roots.clone(), SW, &mut rng, false);
        let need = 2 * h.fpages.len() + 1;
        while arena.free.len() > spare { arena.free.pop(); }
        let r = run(&mut arena, &h, 0, false);
        if spare >= need {
            assert!(r.is_ok());
        } else {
            assert!(matches!(r, Err(GcError::NoReservation)));
        }
    }
    let mut arena = Arena::new(96, PW);
    let h = build(&mut arena, objs, 4, roots, SW, &mut rng, false);
    assert!(matches!(run(&mut arena, &h, 0, true), Err(GcError::NoReservation)));
}

#[test]
fn small_table_changes_nothing() {
    let mut rng = Rng(9);
    let (objs, roots) = random_heap(&mut rng, 40, 2, 4, 12, SW);
    let mut arena = Arena::new(96, PW);
    let h = build(&mut arena, objs, 2, roots, SW, &mut rng, false);
    assert!(matches!(run(&mut arena, &h, -1, false), Err(GcError::SmallTable)));
}

#[test]
fn bad_table_changes_nothing() {
    let mut rng = Rng(11);
    let (objs, roots) = random_heap(&mut rng, 60, 2, 4, 12, SW);
    let mut arena = Arena::new(96, PW);
    let mut h = build(&mut arena, objs, 2, roots, SW, &mut rng, false);
    assert!(h.fpages.len() >= 2);
    h.fpages.swap(0, 1);
    assert!(matches!(run(&mut arena, &h, 0, false), Err(GcError::BadFromTable)));
}

#[test]
fn random_graphs() {
    for seed in 1..600u64 {
        let mut rng = Rng(seed * 0x9e37_79b9_7f4a_7c15 + 1);
        let sw = if rng.below(2) == 0 { 10 } else { 14 };
        let pw = [24, 32, 64, 128][rng.below(4)];
        let n = 1 + rng.below(150);
        let nprog = rng.below(n.min(8) + 1);
        let nroots = rng.below(12);
        let maxw = 3 + rng.below(pw - 4);
        let (objs, roots) = random_heap(&mut rng, n, nprog, nroots, maxw, sw);
        let mut arena = Arena::new(1200, pw);
        let mut h = build(&mut arena, objs, nprog, roots, sw, &mut rng, seed % 2 == 0);
        h.tail = seed % 3 != 0;
        h.smin = [usize::MAX, 0, 3, 17][(seed % 4) as usize];
        run(&mut arena, &h, 0, false).ok().unwrap();
    }
}

// ---------------------------------------------------------------------------
// Finalizers.

#[test]
fn finalizers() {
    let mut arena = Arena::new(64, PW);
    let objs = vec![
        oddball(),                                                  // 0: program heap
        inst(vec![V::Ref(2), V::Ref(3)]),                           // 1: root holder
        inst(vec![V::Smi(2)]),                                      // 2: live key (Toit finalizer)
        inst(vec![V::Ref(9), V::Smi(0), V::Ref(4), V::Ref(5)]),     // 3: live weak map
        arr(vec![V::Smi(4)]),                                       // 4
        arr(vec![V::Ref(6)]),                                       // 5
        inst(vec![V::Smi(6)]),                                      // 6
        inst(vec![V::Smi(8)]),                                      // 7: dead key (Toit finalizer)
        inst(vec![V::Ref(8), V::Ref(12)]),                          // 8: its lambda (revived), refers to the dead map
        bytes_ext(100, 0),                                          // 9: live VM key
        bytes_ext(200, 0),                                          // 10: dead VM key
        inst(vec![V::Smi(10)]),                                     // 11: inactive key
        inst(vec![V::Ref(13), V::Smi(2), V::Ref(4), V::Ref(13)]),   // 12: dead weak map (revived by 8)
        arr(vec![V::Smi(12)]),                                      // 13
        inst(vec![V::Ref(14)]),                                     // 14: lambda of the live key
        bytes_ext(300, 0),                                          // 15: VM key reached only from a queued lambda
        inst(vec![V::Ref(15)]),                                     // 16: queued node's lambda
        inst(vec![V::Smi(14)]),                                     // 17: queued node's key (otherwise dead)
    ];
    let mut h = heap(&mut arena, objs, 1, vec![V::Ref(1), V::Ref(0)]);
    let nodes = vec![
        (0, V::Ref(2), V::Ref(14)),   // KEEP
        (1, V::Ref(3), V::Ref(14)),   // KEEP (weak map traced strongly)
        (0, V::Ref(7), V::Ref(8)),    // QUEUE: key dead, lambda revived
        (0, V::Ref(11), V::Ref(14)),  // DELETE: no finalizer bit
        (1, V::Ref(12), V::Ref(14)),  // DELETE: dead weak map, reset
        (2, V::Ref(17), V::Ref(16)),  // queued: KEEP, both forwarded
        (4, V::Ref(9), V::Smi(0)),    // KEEP
        (4, V::Ref(10), V::Smi(0)),   // FREE
        (4, V::Ref(15), V::Smi(0)),   // KEEP: reached from a queued lambda
    ];
    let active = [true, true, true, false, true, false, true, true, true];
    add_nodes(&mut arena, &mut h, nodes, &active);
    run(&mut arena, &h, 0, false).ok().unwrap();
}

#[test]
fn random_finalizers() {
    for seed in 1..400u64 {
        let mut rng = Rng(seed * 0x2545_f491_4f6c_dd1d + 7);
        let pw = [32, 64, 128][rng.below(3)];
        let n = 2 + rng.below(120);
        let nprog = 1 + rng.below(4.min(n - 1));
        let nroots = rng.below(6);
        let maxw = 3 + rng.below(pw - 4);
        let (mut objs, roots) = random_heap(&mut rng, n, nprog, nroots, maxw, SW);
        // Some weak maps: instances with at least four fields.
        for i in nprog..n {
            if rng.below(6) == 0 {
                let k = 4 + rng.below(3);
                objs[i] = inst((0..k).map(|_| value(&mut rng, n, n)).collect());
            }
        }
        let mut arena = Arena::new(1200, pw);
        let mut h = build(&mut arena, objs, nprog, roots, SW, &mut rng, seed % 2 == 0);
        h.tail = seed % 2 == 1;
        h.smin = [usize::MAX, 0, 5][(seed % 3) as usize];
        let mut nodes = vec![];
        let mut active = vec![];
        let mut keys = HashSet::new();
        for _ in 0..rng.below(10) {
            let k = nprog + rng.below(n - nprog);
            if !keys.insert(k) { continue; }
            let is_weak = h.objs[k].lo == 1 && h.objs[k].hi >= 5;
            let kind = if is_weak && rng.below(2) == 0 { 1 } else { [0, 0, 2, 3][rng.below(4)] };
            let kind = if kind == 3 && !is_weak { 0 } else { kind };
            let lam = value(&mut rng, n, n);
            nodes.push((kind, V::Ref(k), lam));
            active.push(rng.below(5) != 0);
        }
        for _ in 0..rng.below(4) {
            let k = nprog + rng.below(n - nprog);
            if !keys.insert(k) { continue; }
            nodes.push((4, V::Ref(k), V::Smi(0)));
            active.push(rng.below(5) != 0);
        }
        add_nodes(&mut arena, &mut h, nodes, &active);
        run(&mut arena, &h, 0, false).ok().unwrap();
    }
}

/// The C++ one-word filler (`FreeListRegion::single_free_word_header()`).
const FILLER: usize = usize::MAX - 107;

fn rawv(v: &V) -> usize {
    match v { V::Smi(w) | V::Raw(w) => *w, V::Ref(_) => panic!("reference in a header word") }
}

/// The words a collection takes from a stack (src/objects.cc,
/// `Stack::shrink_v2_for_gc`, written out again as an oracle).
fn stack_red(o: &Obj, smin: usize) -> usize {
    if (rawv(&o.words[0]) >> 1) & 15 != 7 { return 0; }
    let (len, top, rt) = (rawv(&o.words[2]), rawv(&o.words[3]), rawv(&o.words[4]) & 0xffff);
    if top <= rt || top - rt <= smin { return 0; }
    let d = top - rt - smin;
    if d >= 8 && top > len / 2 { d } else { 0 }
}

/// The copy of `o` after shrinking (its words up to its new size).
fn shrunk(o: &Obj, smin: usize) -> Obj {
    let d = stack_red(o, smin);
    if d == 0 { return o.clone(); }
    let sw = o.lo - rawv(&o.words[3]);
    let (len, top) = (rawv(&o.words[2]), rawv(&o.words[3]));
    let mut w: Vec<V> = o.words[..sw + top - d].to_vec();
    w[2] = V::Raw(len - d);
    w[3] = V::Raw(top - d);
    w.extend(o.words[sw + top..sw + len].iter().cloned());
    Obj { words: w, lo: sw + top - d, hi: sw + len - d }
}

#[test]
fn stack_shrinking() {
    // A stack of length 43 with top 40 (records: 10 words) and room 5: the
    // collection takes 25 words (the object stack moves down, length 18,
    // top 15, fillers in the 25 words given up); a stack whose top is not
    // above half its length keeps its length.
    let mut arena = Arena::new(64, PW * 4);
    let objs = vec![
        inst(vec![V::Ref(1), V::Ref(3)]),                                  // 0: root holder
        stack(SW, 40, vec![V::Ref(2), V::Smi(6), V::Ref(0)]),              // 1: shrinks
        inst(vec![V::Smi(2)]),                                             // 2
        stack(SW, 12, vec![V::Ref(2); 30]),                                // 3: top 12 <= 42 / 2: stays
    ];
    let mut h = heap(&mut arena, objs, 0, vec![V::Ref(0)]);
    h.smin = 5;
    assert_eq!(stack_red(&h.objs[1], 5), 25);
    assert_eq!(stack_red(&h.objs[3], 5), 0);
    run(&mut arena, &h, 0, false).ok().unwrap();
}

// ---------------------------------------------------------------------------
// Weak maps.

fn map_obj(ix: V, bk: V) -> Obj {
    Obj { words: vec![hdr(CLS_MAP, 2), V::Smi(6), V::Smi(0), ix, bk], lo: 1, hi: 5 }
}

fn list_obj(a: V) -> Obj {
    Obj { words: vec![hdr(CLS_LIST, 2), a, V::Smi(6)], lo: 1, hi: 3 }
}

fn tomb_obj() -> Obj {
    Obj { words: vec![hdr(CLS_TOMB, 2), V::Smi(0)], lo: 1, hi: 2 }
}

#[test]
fn weak_maps() {
    let mut arena = Arena::new(64, PW * 2);
    let objs = vec![
        oddball(),                                                             // 0: program heap
        inst(vec![V::Ref(2), V::Ref(6)]),                                      // 1: root holder: map, value 1
        map_obj(V::Ref(3), V::Ref(4)),                                         // 2: live weak map
        arr(vec![V::Smi(0), V::Smi(2)]),                                       // 3: its index
        list_obj(V::Ref(5)),                                                   // 4: its backing list
        arr(vec![V::Ref(7), V::Ref(6), V::Ref(8), V::Ref(9), V::Ref(10), V::Ref(11)]), // 5: entries
        inst(vec![V::Smi(2)]),                                                 // 6: value 1 (alive)
        inst(vec![V::Smi(4)]),                                                 // 7: key 1
        inst(vec![V::Smi(6)]),                                                 // 8: key 2
        inst(vec![V::Smi(8)]),                                                 // 9: value 2 (dead: zapped)
        inst(vec![V::Smi(10)]),                                                // 10: key 3
        tomb_obj(),                                                            // 11: a tombstone value (kept)
        map_obj(V::Ref(13), V::Ref(14)),                                       // 12: dead weak map (reset)
        arr(vec![V::Smi(0)]),                                                  // 13
        list_obj(V::Ref(15)),                                                  // 14
        arr(vec![V::Ref(7), V::Ref(9)]),                                       // 15
        inst(vec![V::Smi(12)]),                                                // 16: the maps' lambda
    ];
    let mut h = heap(&mut arena, objs, 1, vec![V::Ref(1), V::Ref(0)]);
    let nodes = vec![
        (1, V::Ref(2), V::Ref(16)),   // QUEUE (zapped, key kept)
        (1, V::Ref(12), V::Ref(16)),  // DELETE (dead map reset)
    ];
    add_nodes(&mut arena, &mut h, nodes, &[true, true]);
    let (verdicts, objs, _) = expected(&h, false);
    assert_eq!(verdicts, vec![1, 2]);
    assert_eq!(objs[5].words[2 + 3], V::Raw(NULL));
    assert_eq!(objs[5].words[2 + 5], V::Ref(11));
    run(&mut arena, &h, 0, false).ok().unwrap();
}

#[test]
fn random_weak_maps() {
    for seed in 1..300u64 {
        let mut rng = Rng(seed * 0x6c62_272e_07bb_0142 + 3);
        let pw = [64, 128][rng.below(2)];
        let n0 = 3 + rng.below(40);
        let nprog = 1;
        let nr = rng.below(4);
        let (mut objs, mut roots) = random_heap(&mut rng, n0, nprog, nr, 6, SW);
        let nmaps = 1 + rng.below(4);
        let mut keys = vec![];
        for _ in 0..nmaps {
            let base = objs.len();
            let entries = 2 * (1 + rng.below(4));
            let mut elems = vec![];
            for e in 0..entries {
                let v = match rng.below(5) {
                    0 => V::Smi(2),
                    1 => V::Ref(base + 3),                       // the tombstone below
                    _ => V::Ref(rng.below(base + 4)),
                };
                elems.push(if e % 2 == 0 { V::Ref(rng.below(base)) } else { v });
            }
            objs.push(map_obj(if rng.below(2) == 0 { V::Ref(base + 2) } else { V::Smi(0) }, V::Ref(base + 1))); // base
            objs.push(list_obj(V::Ref(base + 2)));                                                          // base + 1
            objs.push(arr(elems));                                                                          // base + 2
            objs.push(tomb_obj());                                                                          // base + 3
            keys.push(base);
            if rng.below(2) == 0 { roots.push(V::Ref(base)); }
            if rng.below(3) == 0 { let r = nprog + rng.below(n0 - nprog); objs[r] = inst(vec![V::Ref(base), V::Smi(0)]); }
        }
        let mut arena = Arena::new(1200, pw);
        let mut h = build(&mut arena, objs, nprog, roots, SW, &mut rng, seed % 2 == 0);
        h.smin = [usize::MAX, 3][(seed % 2) as usize];
        let mut nodes = vec![];
        let mut active = vec![];
        for &k in &keys {
            nodes.push((if rng.below(3) == 0 { 3 } else { 1 }, V::Ref(k), V::Ref(rng.below(n0))));
            active.push(rng.below(6) != 0);
        }
        add_nodes(&mut arena, &mut h, nodes, &active);
        if std::env::var("WDBG").is_ok() { eprintln!("seed {} nodes {:?} objs {:?}", seed, h.nodes, h.objs.iter().enumerate().map(|(i, o)| (i, o.words.clone())).collect::<Vec<_>>()); }
        run(&mut arena, &h, 0, false).ok().unwrap();
    }
}

// ---------------------------------------------------------------------------
// The mark phase of the in-place collector (src/mark.rs).

/// Runs the mark phase on `h` and checks: the heap is not written, exactly
/// the reachable from-space objects have their start bit, no other bit is
/// set (the bitmap starts out all ones).
fn run_mark(arena: &mut Arena, h: &Heap) {
    use toit_gc::mark::{mark, MCtx};
    let pw = arena.pw;
    assert!(pw % 32 == 0);
    let nf = h.fpages.len();
    let mut cb = class_table();
    let mut ftab = h.fpages.clone();
    let mut rootw: Vec<usize> = h.roots.iter().map(|v| enc(h, v)).collect();
    let mut fused = vec![0usize; nf.max(1)];
    let mw = pw / 32;
    let mut bits = vec![0xffff_ffffu32; (nf * mw).max(1)];
    let base = bits.as_mut_ptr();
    let mut mtab: Vec<usize> = (0..nf).map(|i| base as usize + i * mw * 4).collect();
    let before = arena.words.clone();
    let roots_before = rootw.clone();
    let c = Ctx { base: arena.base(), ftab: ftab.as_mut_ptr(), nf, pw, ctab: cb.as_mut_ptr(), ncls: cb.len(), sw: h.sw,
                  null: NULL, nullid: Ghost::assume_new(), fused: fused.as_mut_ptr(), tail: false, smin: usize::MAX,
                  map_cid: CLS_MAP, list_cid: CLS_LIST, tomb_cid: CLS_TOMB, large_cid: CLS_LARGE_ARRAY, fss: Ghost::assume_new(), cbs: Ghost::assume_new() };
    let m = MCtx { mtab: mtab.as_mut_ptr(), mbase: base, mss: Ghost::assume_new() };
    let _ = mark(&c, &m, toit_gc::plk::make_lk(&c, Tracked::assume_new()), rootw.as_mut_ptr(), rootw.len(), Ghost::assume_new(), Ghost::assume_new(), Tracked::assume_new(),
                 Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new());
    assert!(arena.words == before, "the mark phase wrote the heap");
    assert_eq!(rootw, roots_before, "the mark phase wrote the roots");
    let want = reachable(h);
    for i in h.nprog..h.objs.len() {
        let a = h.addr[i] - 1;
        let p = h.fpages.iter().position(|s| a >= *s && a < *s + pw * W).unwrap();
        let k = (a - h.fpages[p]) / W;
        let set = (bits[p * mw + k / 32] >> (k % 32)) & 1 == 1;
        assert_eq!(set, want.contains(&i), "object {}", i);
    }
    let count: u32 = bits[..nf * mw].iter().map(|w| w.count_ones()).sum();
    assert_eq!(count as usize, want.len(), "stray mark bits");
}

#[test]
fn mark_random_graphs() {
    for seed in 1..600u64 {
        let mut rng = Rng(seed * 0x9e37_79b9_7f4a_7c15 + 11);
        let sw = if rng.below(2) == 0 { 10 } else { 14 };
        let pw = [32, 64, 128][rng.below(3)];
        let n = 1 + rng.below(150);
        let nprog = rng.below(n.min(8) + 1);
        let nroots = rng.below(12);
        let maxw = 3 + rng.below(pw - 4);
        let (objs, roots) = random_heap(&mut rng, n, nprog, nroots, maxw, sw);
        let mut arena = Arena::new(1200, pw);
        let h = build(&mut arena, objs, nprog, roots, sw, &mut rng, seed % 2 == 0);
        run_mark(&mut arena, &h);
    }
}

/// Wide objects overflow the mark stack (64 entries): the marked objects
/// are walked again until a walk ends without overflow.
#[test]
fn mark_stack_overflow() {
    for (width, depth) in [(70usize, 1usize), (200, 2), (300, 3), (65, 5)] {
        let mut objs = vec![oddball()];
        // A root array of `width` chains of `depth` instances, plus garbage.
        let first = 2;
        let mut elems = vec![];
        for w in 0..width { elems.push(V::Ref(first + w * depth)); }
        objs.push(arr(elems));
        for w in 0..width {
            for d in 0..depth {
                let i = first + w * depth + d;
                let next = if d + 1 < depth { V::Ref(i + 1) } else { V::Ref(1) };
                objs.push(inst(vec![next, V::Smi(2 * i)]));
            }
        }
        objs.push(arr(vec![V::Ref(1), V::Ref(2)]));
        let mut arena = Arena::new(400, 512);
        let mut rng = Rng(width as u64);
        let h = build(&mut arena, objs, 1, vec![V::Ref(1)], SW, &mut rng, true);
        run_mark(&mut arena, &h);
    }
}

// ---------------------------------------------------------------------------
// The update and the slide of the in-place collector (src/update.rs,
// src/slide.rs), with the placement computed here (the C++ prototype's
// rule: next fit in page order, a line's objects in one page).

/// Marks (proved), places (here), updates and slides; checks every
/// reachable object's words at its destination under the new addresses,
/// the roots, the tops and the sentinels.
use std::sync::atomic::{AtomicUsize, Ordering};
/// How often the reference placement met each case (see `inplace_rule_coverage`).
static COUNT_STRADDLE: AtomicUsize = AtomicUsize::new(0);
static COUNT_MULTI: AtomicUsize = AtomicUsize::new(0);
static COUNT_FULL: AtomicUsize = AtomicUsize::new(0);
static COUNT_BREAK: AtomicUsize = AtomicUsize::new(0);
static COUNT_LINE_MOVE: AtomicUsize = AtomicUsize::new(0);

fn run_inplace(arena: &mut Arena, h: &Heap) {
    use toit_gc::mark::{mark, MCtx};
    use toit_gc::dest::LCtx;
    use toit_gc::update::{update_heap, update_roots};
    use toit_gc::slide::slide;
    let pw = arena.pw;
    let nf = h.fpages.len();
    assert!(pw % 32 == 0 && nf >= 1);
    let mut cb = class_table();
    let mut ftab = h.fpages.clone();
    let mut rootw: Vec<usize> = h.roots.iter().map(|v| enc(h, v)).collect();
    let mut fused = vec![0usize; nf];
    let mw = pw / 32;
    let mut bits = vec![0u32; nf * mw];
    let mbase = bits.as_mut_ptr();
    let mut mtab: Vec<usize> = (0..nf).map(|i| mbase as usize + i * mw * 4).collect();
    let mut lines = vec![0usize; nf * mw];
    let lbase = lines.as_mut_ptr();
    let mut ltab: Vec<usize> = (0..nf).map(|i| lbase as usize + i * mw * W).collect();
    let mut tused = vec![0x55usize; nf];
    let c = Ctx { base: arena.base(), ftab: ftab.as_mut_ptr(), nf, pw, ctab: cb.as_mut_ptr(), ncls: cb.len(), sw: h.sw,
                  null: NULL, nullid: Ghost::assume_new(), fused: fused.as_mut_ptr(), tail: false, smin: usize::MAX,
                  map_cid: CLS_MAP, list_cid: CLS_LIST, tomb_cid: CLS_TOMB, large_cid: CLS_LARGE_ARRAY, fss: Ghost::assume_new(), cbs: Ghost::assume_new() };
    let m = MCtx { mtab: mtab.as_mut_ptr(), mbase, mss: Ghost::assume_new() };
    let _ = mark(&c, &m, toit_gc::plk::make_lk(&c, Tracked::assume_new()), rootw.as_mut_ptr(), rootw.len(), Ghost::assume_new(), Ghost::assume_new(), Tracked::assume_new(),
                 Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new());
    let l = LCtx { ltab: ltab.as_mut_ptr(), lbase, lss: Ghost::assume_new() };
    toit_gc::places::places(&c, &m, &l, Ghost::assume_new(), Ghost::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                            Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new());
    // The placement, computed here as the reference.
    let live = reachable(h);
    let loc = |i: usize| -> (usize, usize) {
        let a = h.addr[i] - 1;
        let p = h.fpages.iter().position(|s| a >= *s && a < *s + pw * W).unwrap();
        (p, (a - h.fpages[p]) / W)
    };
    let mut order: Vec<usize> = live.iter().copied().collect();
    order.sort_by_key(|i| loc(*i));
    let mut dest: HashMap<usize, (usize, usize)> = HashMap::new();
    let (mut cp, mut cur) = (0usize, 0usize);
    let mut line = (usize::MAX, usize::MAX);
    let mut line_start = (0usize, 0usize);
    let mut in_line: Vec<usize> = vec![];
    for &i in &order {
        let (p, k) = loc(i);
        let sz = h.objs[i].words.len();
        if (k % 32) + sz > 32 { COUNT_STRADDLE.fetch_add(1, Ordering::Relaxed); }
        if !in_line.is_empty() && (p, k / 32) == line { COUNT_MULTI.fetch_add(1, Ordering::Relaxed); }
        if cur + sz == pw - 1 { COUNT_FULL.fetch_add(1, Ordering::Relaxed); }
        if (p, k / 32) != line {
            line = (p, k / 32);
            line_start = (cp, cur);
            in_line.clear();
        }
        if cur + sz > pw - 1 {
            let moved = cur - line_start.1;
            if !in_line.is_empty() { COUNT_LINE_MOVE.fetch_add(1, Ordering::Relaxed); }
            COUNT_BREAK.fetch_add(1, Ordering::Relaxed);
            cp += 1;
            cur = moved;
            for &i2 in &in_line {
                let (_, o) = dest[&i2];
                dest.insert(i2, (cp, o - line_start.1));
            }
            line_start = (cp, 0);
        }
        assert!(cp < nf, "placement past the heap");
        dest.insert(i, (cp, cur));
        in_line.push(i);
        cur += sz;
    }
    // The proved placement phase agrees with the reference: the bits are
    // exactly the words of the live objects, and every live object's line
    // word plus the set bits below it give its reference destination.
    let mut want_bits = vec![0u32; nf * mw];
    for &i in &order {
        let (p, k) = loc(i);
        for t in 0..h.objs[i].words.len() {
            want_bits[p * mw + (k + t) / 32] |= 1 << ((k + t) % 32);
        }
    }
    assert_eq!(bits, want_bits, "mark bits after the placement");
    for &i in &order {
        let (p, k) = loc(i);
        let (dp, doff) = dest[&i];
        let below = (bits[p * mw + k / 32] & ((1u32 << (k % 32)) - 1)).count_ones() as usize;
        assert_eq!(lines[p * mw + k / 32] + below * W, h.fpages[dp] + doff * W, "line word of object {}", i);
    }
    let newaddr = |i: usize| -> usize {
        if let Some((dp, doff)) = dest.get(&i) { h.fpages[*dp] + doff * W + 1 } else { h.addr[i] }
    };
    update_heap(&c, &m, &l, toit_gc::plk::make_lk(&c, Tracked::assume_new()), Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(),
                Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                Tracked::assume_new());
    update_roots(&c, &m, &l, toit_gc::plk::make_lk(&c, Tracked::assume_new()), rootw.as_mut_ptr(), rootw.len(), Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(),
                 Ghost::assume_new(), Ghost::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                 Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new());
    let tn = slide(&c, &m, &l, tused.as_mut_ptr(), Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(),
                   Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                   Tracked::assume_new(), Tracked::assume_new());
    // The objects at their destinations.
    let want_tn = order.iter().map(|i| dest[i].0 + 1).max().unwrap_or(1);
    assert_eq!(tn, want_tn, "pages in use");
    for &i in &order {
        let (dp, doff) = dest[&i];
        let o = &h.objs[i];
        for (t, v) in o.words.iter().enumerate() {
            let want = match v { V::Ref(x) => newaddr(*x), V::Smi(w) | V::Raw(w) => *w };
            let got = arena.read(h.fpages[dp] + (doff + t) * W);
            assert_eq!(got, want, "object {} word {}", i, t);
        }
        assert!(doff + o.words.len() <= tused[dp], "top of page {}", dp);
    }
    for (r, v) in h.roots.iter().enumerate() {
        let want = match v { V::Ref(x) => newaddr(*x), V::Smi(w) | V::Raw(w) => *w };
        assert_eq!(rootw[r], want, "root {}", r);
    }
    for p in 0..tn {
        assert!(tused[p] <= pw - 1);
        assert_eq!(arena.read(h.fpages[p] + tused[p] * W), 0, "sentinel of page {}", p);
    }
}

#[test]
fn inplace_random_graphs() {
    for seed in 1..500u64 {
        let mut rng = Rng(seed * 0x2545_f491_4f6c_dd1d + 5);
        let sw = if rng.below(2) == 0 { 10 } else { 14 };
        let pw = [32, 64, 128][rng.below(3)];
        let n = 2 + rng.below(150);
        let nprog = 1 + rng.below(n.min(8) - 0).min(n - 1);
        let nroots = rng.below(12);
        let maxw = 3 + rng.below(pw - 4);
        let (objs, roots) = random_heap(&mut rng, n, nprog, nroots, maxw, sw);
        if objs.len() == nprog { continue; }
        let mut arena = Arena::new(1200, pw);
        let h = build(&mut arena, objs, nprog, roots, sw, &mut rng, seed % 2 == 0);
        if h.fpages.is_empty() { continue; }
        run_inplace(&mut arena, &h);
    }
}

#[test]
fn inplace_wide() {
    for (width, depth) in [(70usize, 1usize), (200, 2), (65, 5)] {
        let mut objs = vec![oddball()];
        let first = 2;
        let mut elems = vec![];
        for w in 0..width { elems.push(V::Ref(first + w * depth)); }
        objs.push(arr(elems));
        for w in 0..width {
            for d in 0..depth {
                let i = first + w * depth + d;
                let next = if d + 1 < depth { V::Ref(i + 1) } else { V::Ref(1) };
                objs.push(inst(vec![next, V::Smi(2 * i)]));
                if w % 3 == 0 { objs.push(arr(vec![V::Smi(4), V::Ref(i)])); }
            }
        }
        let mut arena = Arena::new(400, 512);
        let mut rng = Rng(width as u64 + 7);
        let h = build(&mut arena, objs, 1, vec![V::Ref(1)], SW, &mut rng, true);
        run_inplace(&mut arena, &h);
    }
}

/// Dense small heaps of 64-word pages (two lines per page): the placement
/// phase meets objects straddling a line boundary, lines with several
/// object starts, destination pages filled exactly, and the line rule
/// moving a line's objects to the next page (the reference counts each).
#[test]
fn inplace_rule_coverage() {
    for seed in 1..700u64 {
        let mut rng = Rng(seed * 0x9e37_79b9_7f4a_7c15 + 3);
        let sw = if rng.below(2) == 0 { 10 } else { 14 };
        let pw = 64;
        let n = 20 + rng.below(140);
        let nprog = 1;
        let nroots = 6 + rng.below(8);
        let maxw = 3 + rng.below(40);
        let (objs, roots) = random_heap(&mut rng, n, nprog, nroots, maxw, sw);
        if objs.len() == nprog { continue; }
        let mut arena = Arena::new(1200, pw);
        let h = build(&mut arena, objs, nprog, roots, sw, &mut rng, seed % 2 == 0);
        if h.fpages.is_empty() { continue; }
        run_inplace(&mut arena, &h);
    }
    for (name, count) in [("straddle", &COUNT_STRADDLE), ("several starts in a line", &COUNT_MULTI),
                          ("page filled exactly", &COUNT_FULL), ("page break", &COUNT_BREAK),
                          ("line moved to the next page", &COUNT_LINE_MOVE)] {
        assert!(count.load(Ordering::Relaxed) > 0, "the tests never met: {}", name);
    }
}

// ---------------------------------------------------------------------------
// The in-place collection with finalizer nodes and weak maps
// (src/icollect.rs, `collect_ip`).

/// Runs `collect_ip` on `h` and checks it against `expected(h, true)`: the
/// verdicts, and the graph reached from the roots and the kept nodes'
/// slots, read back from the pages at the new addresses. Returns the new
/// address of every surviving object (by index).
fn run_ip(arena: &mut Arena, h: &Heap) -> HashMap<usize, usize> {
    use toit_gc::mark::MCtx;
    use toit_gc::dest::LCtx;
    use toit_gc::icollect::collect_ip;
    let pw = arena.pw;
    let nf = h.fpages.len();
    assert!(pw % 32 == 0 && nf >= 1);
    let mut cb = class_table();
    let mut ftab = h.fpages.clone();
    let mut rootw: Vec<usize> = h.roots.iter().map(|v| enc(h, v)).collect();
    let ncb = h.nodes.iter().filter(|n| n.0 != 4).count();
    let mut nodew: Vec<usize> = vec![];
    for (kind, key, lam) in &h.nodes {
        nodew.extend([*kind, enc(h, key), enc(h, lam), 99, 0, 0]);
    }
    nodew.push(0);
    let mut fused = vec![0usize; nf];
    let mw = pw / 32;
    let mut bits = vec![0u32; nf * mw];
    let mbase = bits.as_mut_ptr();
    let mut mtab: Vec<usize> = (0..nf).map(|i| mbase as usize + i * mw * 4).collect();
    let mut lines = vec![0usize; nf * mw];
    let lbase = lines.as_mut_ptr();
    let mut ltab: Vec<usize> = (0..nf).map(|i| lbase as usize + i * mw * W).collect();
    let mut tused = vec![0x55usize; nf];
    let c = Ctx { base: arena.base(), ftab: ftab.as_mut_ptr(), nf, pw, ctab: cb.as_mut_ptr(), ncls: cb.len(), sw: h.sw,
                  null: NULL, nullid: Ghost::assume_new(), fused: fused.as_mut_ptr(), tail: false, smin: h.smin,
                  map_cid: CLS_MAP, list_cid: CLS_LIST, tomb_cid: CLS_TOMB, large_cid: CLS_LARGE_ARRAY,
                  fss: Ghost::assume_new(), cbs: Ghost::assume_new() };
    let m = MCtx { mtab: mtab.as_mut_ptr(), mbase, mss: Ghost::assume_new() };
    let l = LCtx { ltab: ltab.as_mut_ptr(), lbase, lss: Ghost::assume_new() };
    let r = collect_ip(&c, &m, &l, rootw.as_mut_ptr(), rootw.len(), nodew.as_mut_ptr(), ncb, h.nodes.len(), tused.as_mut_ptr(),
                       Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                       Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                       Tracked::assume_new());
    let Some((tn, _, _)) = r else { panic!("the in-place collection did not start") };
    assert!(tn >= 1 && tn <= nf);
    check_heap(arena, &cb, h, &rootw, &nodew, &tused, tn)
}

/// Checks the heap after an in-place collection (pages `0..np` of the
/// table in use with their tops in `tused`) against `expected(h, true)`:
/// the verdicts, and the graph reached from the roots and the kept nodes'
/// slots, read back from the pages at the new addresses. Returns the new
/// address of every surviving object (by index).
fn check_heap(arena: &Arena, cb: &[u16], h: &Heap, rootw: &[usize], nodew: &[usize], tused: &[usize], np: usize) -> HashMap<usize, usize> {
    let pw = arena.pw;
    // The object starts of the pages in use.
    let mut copies = HashSet::new();
    for p in 0..np {
        assert!(tused[p] <= pw - 1);
        assert_eq!(arena.read(h.fpages[p] + tused[p] * W), 0, "sentinel of page {}", p);
        let mut off = 0;
        while off < tused[p] {
            let a = h.fpages[p] + off * W;
            if arena.read(a) == FILLER { off += 1; continue; }
            copies.insert(a + 1);
            off += size_at(arena, &cb, h.sw, a);
        }
        assert_eq!(off, tused[p], "objects end at the top of page {}", p);
    }
    let (verdicts, objs, live) = expected(h, true);
    assert_eq!(copies.len(), live.len(), "survivors vs expected");
    let mut q = VecDeque::new();
    let start = |v: &V, word: usize, what: String, q: &mut VecDeque<(usize, usize)>| match v {
        V::Ref(j) if *j >= h.nprog => {
            assert!(copies.contains(&word), "{} not to a survivor", what);
            q.push_back((*j, word));
        }
        _ => assert_eq!(word, enc(h, v), "{} changed", what),
    };
    for (n, (kind, key, lam)) in h.nodes.iter().enumerate() {
        let d = nodew[6 * n + 3];
        assert_eq!(d, verdicts[n], "verdict of node {} (kind {})", n, kind);
        match d {
            0 => {
                start(key, nodew[6 * n + 1], format!("key of node {}", n), &mut q);
                if *kind != 4 { start(lam, nodew[6 * n + 2], format!("lambda of node {}", n), &mut q); }
            }
            1 if *kind == 1 => {
                start(key, nodew[6 * n + 1], format!("key of zapped map node {}", n), &mut q);
                start(lam, nodew[6 * n + 2], format!("lambda of node {}", n), &mut q);
            }
            1 => {
                assert_eq!(nodew[6 * n + 1], NULL, "key of queued node {}", n);
                start(lam, nodew[6 * n + 2], format!("lambda of node {}", n), &mut q);
            }
            _ => {}
        }
    }
    for (i, v) in h.roots.iter().enumerate() {
        start(v, rootw[i], format!("root {}", i), &mut q);
    }
    let mut map: HashMap<usize, usize> = HashMap::new();
    while let Some((j, na)) = q.pop_front() {
        if let Some(prev) = map.get(&j) {
            assert_eq!(*prev, na, "object {} at two addresses", j);
            continue;
        }
        map.insert(j, na);
        let o = &shrunk(&objs[j], h.smin);
        let a = na - 1;
        assert_eq!(size_at(arena, &cb, h.sw, a), o.words.len(), "size of {}", j);
        for (k, v) in o.words.iter().enumerate() {
            let word = arena.read(a + k * W);
            match v {
                V::Ref(t) if *t >= h.nprog && k >= o.lo && k < o.hi => {
                    assert!(copies.contains(&word), "word {} of {} not to a survivor", k, j);
                    q.push_back((*t, word));
                }
                _ => assert_eq!(word, enc(h, v), "word {} of {}", k, j),
            }
        }
    }
    assert_eq!(map.len(), live.len());
    let targets: HashSet<usize> = map.values().cloned().collect();
    assert_eq!(targets.len(), map.len(), "distinct addresses");
    map
}

fn large_obj(size: usize, vector: V) -> Obj {
    Obj { words: vec![hdr(CLS_LARGE_ARRAY, 2), V::Smi(2 * size), vector], lo: 1, hi: 3 }
}

/// A weak map whose backing list's array is a large array (lib/core/
/// collections.toit `LargeArray_`: a vector of arraylets): the dead values
/// of every arraylet are nulled, the live ones, tombstones, smis and the
/// keys stay; the map's node is queued (values were zapped).
#[test]
fn weak_map_large_backing() {
    let mut arena = Arena::new(64, PW * 2);
    let objs = vec![
        oddball(),                                                             // 0: program heap
        inst(vec![V::Ref(2), V::Ref(9)]),                                      // 1: root holder: map, value 9
        map_obj(V::Ref(3), V::Ref(4)),                                         // 2: live weak map
        arr(vec![V::Smi(0), V::Smi(2)]),                                       // 3: its index
        list_obj(V::Ref(5)),                                                   // 4: its backing list
        large_obj(10, V::Ref(6)),                                              // 5: the large array
        arr(vec![V::Ref(7), V::Ref(8)]),                                       // 6: its vector
        arr(vec![V::Ref(10), V::Ref(11), V::Ref(12), V::Ref(9)]),              // 7: arraylet 0: dead 11, live 9
        arr(vec![V::Ref(13), V::Ref(14), V::Ref(15), V::Ref(16), V::Ref(17), V::Smi(4)]), // 8: arraylet 1
        inst(vec![V::Smi(2)]),                                                 // 9: a value alive through the root
        inst(vec![V::Smi(4)]),                                                 // 10: key
        inst(vec![V::Smi(6)]),                                                 // 11: dead value
        inst(vec![V::Smi(8)]),                                                 // 12: key
        inst(vec![V::Smi(10)]),                                                // 13: key
        tomb_obj(),                                                            // 14: a tombstone value (kept)
        inst(vec![V::Smi(12)]),                                                // 15: key
        inst(vec![V::Ref(13)]),                                                // 16: dead value referring to a key
        inst(vec![V::Smi(14)]),                                                // 17: key
        inst(vec![V::Smi(16)]),                                                // 18: the map's lambda
    ];
    let mut h = heap(&mut arena, objs, 1, vec![V::Ref(1), V::Ref(18)]);
    add_nodes(&mut arena, &mut h, vec![(1, V::Ref(2), V::Ref(18))], &[true]);
    let (verdicts, objs, _) = expected(&h, true);
    assert_eq!(verdicts, vec![1]);
    assert_eq!(objs[7].words[2 + 1], V::Raw(NULL));
    assert_eq!(objs[7].words[2 + 3], V::Ref(9));
    assert_eq!(objs[8].words[2 + 1], V::Ref(14));
    assert_eq!(objs[8].words[2 + 3], V::Raw(NULL));
    assert_eq!(objs[8].words[2 + 5], V::Smi(4));
    let at = run_ip(&mut arena, &h);
    // Read back from the heap after the collection.
    assert_eq!(arena.read(at[&7] - 1 + 3 * W), NULL, "dead value of arraylet 0");
    assert_eq!(arena.read(at[&7] - 1 + 5 * W), at[&9], "live value of arraylet 0");
    assert_eq!(arena.read(at[&8] - 1 + 5 * W), NULL, "dead value of arraylet 1");
    assert_eq!(arena.read(at[&8] - 1 + 4 * W), at[&15], "key of arraylet 1");
    assert!(!at.contains_key(&11) && !at.contains_key(&16), "dead values collected");
    // The copying collector (not linked into the VM) still traces a large
    // backing strongly: nothing zapped, the node kept.
    let (verdicts, objs, _) = expected(&h, false);
    assert_eq!(verdicts, vec![0]);
    assert_eq!(objs[7].words[2 + 1], V::Ref(11));
}

/// A large weak map whose backing is also reachable otherwise (the list is
/// held by the root): its arraylets are marked, nothing is zapped, the node
/// is kept. And a dead large weak map: reset, its node deleted.
#[test]
fn weak_map_large_backing_kept_and_dead() {
    let mut arena = Arena::new(64, PW * 2);
    let objs = vec![
        oddball(),                                                             // 0
        inst(vec![V::Ref(2), V::Ref(4)]),                                      // 1: root holder: map and its list
        map_obj(V::Smi(0), V::Ref(4)),                                         // 2: live weak map
        inst(vec![V::Smi(2)]),                                                 // 3: a value only the map holds
        list_obj(V::Ref(5)),                                                   // 4
        large_obj(4, V::Ref(6)),                                               // 5
        arr(vec![V::Ref(7)]),                                                  // 6
        arr(vec![V::Ref(8), V::Ref(3)]),                                       // 7
        inst(vec![V::Smi(4)]),                                                 // 8: key
        map_obj(V::Smi(0), V::Ref(10)),                                        // 9: dead weak map
        list_obj(V::Ref(11)),                                                  // 10
        large_obj(4, V::Ref(12)),                                              // 11
        arr(vec![V::Ref(13)]),                                                 // 12
        arr(vec![V::Ref(8), V::Ref(3)]),                                       // 13
        inst(vec![V::Smi(6)]),                                                 // 14: the lambda
    ];
    let mut h = heap(&mut arena, objs, 1, vec![V::Ref(1), V::Ref(14)]);
    add_nodes(&mut arena, &mut h, vec![(1, V::Ref(2), V::Ref(14)), (1, V::Ref(9), V::Ref(14))], &[true, true]);
    let (verdicts, objs, live) = expected(&h, true);
    assert_eq!(verdicts, vec![0, 2]);
    assert_eq!(objs[7].words[2 + 1], V::Ref(3));
    assert!(!live.contains(&9) && !live.contains(&13));
    let at = run_ip(&mut arena, &h);
    assert_eq!(arena.read(at[&7] - 1 + 3 * W), at[&3]);
}

/// Cyclic backings (tests/weak-map-cyclic-backing-test.toit): a large
/// array whose vector holds the large array itself, the vector itself, an
/// arraylet twice and a smi; a map that is a value of its own backing. The
/// walk is one pass over the vector: it ends, and zaps as the C++ does
/// (the vector, an array element of the vector, is zapped as an arraylet).
#[test]
fn weak_map_large_backing_cyclic() {
    let mut arena = Arena::new(64, PW * 2);
    let objs = vec![
        oddball(),                                                             // 0
        inst(vec![V::Ref(2), V::Smi(0)]),                                      // 1: root holder
        map_obj(V::Smi(0), V::Ref(3)),                                         // 2: live weak map
        list_obj(V::Ref(4)),                                                   // 3
        large_obj(10, V::Ref(5)),                                              // 4: the large array
        arr(vec![V::Ref(4), V::Ref(5), V::Ref(6), V::Ref(6), V::Smi(2), V::Ref(4)]), // 5: its vector
        arr(vec![V::Ref(7), V::Ref(2), V::Ref(7), V::Ref(8), V::Ref(9), V::Ref(4)]), // 6: the map, a dead value, the large array
        inst(vec![V::Smi(4)]),                                                 // 7: key
        inst(vec![V::Smi(6)]),                                                 // 8: dead value
        inst(vec![V::Smi(8)]),                                                 // 9: key
        inst(vec![V::Smi(10)]),                                                // 10: the lambda
    ];
    let mut h = heap(&mut arena, objs, 1, vec![V::Ref(1), V::Ref(10)]);
    add_nodes(&mut arena, &mut h, vec![(1, V::Ref(2), V::Ref(10))], &[true]);
    let (verdicts, objs, _) = expected(&h, true);
    assert_eq!(verdicts, vec![1]);
    assert_eq!(objs[6].words[2 + 1], V::Ref(2), "the map, alive, stays");
    assert_eq!(objs[6].words[2 + 3], V::Raw(NULL), "dead value");
    assert_eq!(objs[6].words[2 + 5], V::Raw(NULL), "the large array, not marked yet, is a dead value");
    assert_eq!(objs[5].words[2 + 1], V::Raw(NULL), "the vector as its own arraylet");
    assert_eq!(objs[5].words[2 + 3], V::Raw(NULL), "the vector as its own arraylet");
    run_ip(&mut arena, &h);
    // The shape of the host test: the vector holds only the large array.
    let mut arena = Arena::new(64, PW * 2);
    let objs = vec![
        oddball(),
        inst(vec![V::Ref(2), V::Smi(0)]),
        map_obj(V::Smi(0), V::Ref(3)),
        list_obj(V::Ref(4)),
        large_obj(10, V::Ref(5)),
        arr(vec![V::Ref(4)]),
        inst(vec![V::Smi(10)]),
    ];
    let mut h = heap(&mut arena, objs, 1, vec![V::Ref(1), V::Ref(6)]);
    add_nodes(&mut arena, &mut h, vec![(1, V::Ref(2), V::Ref(6))], &[true]);
    assert_eq!(expected(&h, true).0, vec![0]);
    run_ip(&mut arena, &h);
}

/// Random heaps with weak maps, half of them with large-array backings of
/// one to three arraylets (some shared between maps, some reachable
/// otherwise, vectors holding themselves or their large array), collected
/// in place.
#[test]
fn random_weak_maps_ip() {
    for seed in 1..400u64 {
        let mut rng = Rng(seed * 0x2545_f491_4f6c_dd1d + 17);
        let pw = [64, 128][rng.below(2)];
        let n0 = 3 + rng.below(40);
        let nprog = 1;
        let nr = rng.below(4);
        let (mut objs, mut roots) = random_heap(&mut rng, n0, nprog, nr, 6, SW);
        let nmaps = 1 + rng.below(4);
        let mut keys = vec![];
        let mut arraylets: Vec<usize> = vec![];
        for _ in 0..nmaps {
            let base = objs.len();
            let large = rng.below(2) == 0;
            let nlets = if large { 1 + rng.below(3) } else { 1 };
            let mut elems_of = vec![];
            for _ in 0..nlets {
                let entries = 2 * (1 + rng.below(4));
                let mut elems = vec![];
                for e in 0..entries {
                    let v = match rng.below(6) {
                        0 => V::Smi(2),
                        1 => V::Ref(base + 3),                       // the tombstone below
                        2 => V::Ref(base),                           // the map itself
                        _ => V::Ref(rng.below(base + 4)),
                    };
                    elems.push(if e % 2 == 0 { V::Ref(rng.below(base)) } else { v });
                }
                elems_of.push(elems);
            }
            let ix = if rng.below(2) == 0 { V::Ref(base + 2) } else { V::Smi(0) };
            objs.push(map_obj(ix, V::Ref(base + 1)));                                    // base
            if large {
                objs.push(list_obj(V::Ref(base + 4)));                                   // base + 1
                objs.push(arr(vec![V::Smi(0), V::Smi(2)]));                              // base + 2: an index
                objs.push(tomb_obj());                                                   // base + 3
                objs.push(large_obj(4, V::Ref(base + 5)));                               // base + 4
                let mut vec_elems: Vec<V> = (0..nlets).map(|k| V::Ref(base + 6 + k)).collect();
                if !arraylets.is_empty() && rng.below(3) == 0 { vec_elems.push(V::Ref(arraylets[rng.below(arraylets.len())])); }
                if rng.below(4) == 0 { vec_elems.push(V::Ref(base + 4)); }
                if rng.below(4) == 0 { vec_elems.push(V::Ref(base + 5)); }
                if rng.below(4) == 0 { vec_elems.push(V::Smi(6)); }
                objs.push(arr(vec_elems));                                               // base + 5: the vector
                for (k, elems) in elems_of.into_iter().enumerate() {
                    arraylets.push(base + 6 + k);
                    objs.push(arr(elems));                                               // base + 6 + k
                }
                if rng.below(5) == 0 { roots.push(V::Ref(base + 6)); }
            } else {
                objs.push(list_obj(V::Ref(base + 2)));                                   // base + 1
                objs.push(arr(elems_of.pop().unwrap()));                                 // base + 2
                objs.push(tomb_obj());                                                   // base + 3
            }
            keys.push(base);
            if rng.below(2) == 0 { roots.push(V::Ref(base)); }
            if rng.below(3) == 0 { let r = nprog + rng.below(n0 - nprog); objs[r] = inst(vec![V::Ref(base), V::Smi(0)]); }
        }
        let mut arena = Arena::new(1200, pw);
        let mut h = build(&mut arena, objs, nprog, roots, SW, &mut rng, seed % 2 == 0);
        let mut nodes = vec![];
        let mut active = vec![];
        for &k in &keys {
            nodes.push((if rng.below(3) == 0 { 3 } else { 1 }, V::Ref(k), V::Ref(rng.below(n0))));
            active.push(rng.below(6) != 0);
        }
        add_nodes(&mut arena, &mut h, nodes, &active);
        if h.fpages.is_empty() { continue; }
        run_ip(&mut arena, &h);
    }
}

/// Random heaps without finalizer nodes (no weak maps), collected in place
/// with `collect_ip` (also the workload of the performance comparison in
/// opentoit-sandbox-artifacts/gc-weak-large/README.md).
#[test]
fn random_graphs_ip() {
    for seed in 1..300u64 {
        let mut rng = Rng(seed * 0x9e37_79b9_7f4a_7c15 + 29);
        let sw = if rng.below(2) == 0 { 10 } else { 14 };
        let pw = [64, 128][rng.below(2)];
        let n = 2 + rng.below(150);
        let nprog = 1;
        let nroots = rng.below(12);
        let maxw = 3 + rng.below(pw - 4);
        let (objs, roots) = random_heap(&mut rng, n, nprog, nroots, maxw, sw);
        let mut arena = Arena::new(1200, pw);
        let h = build(&mut arena, objs, nprog, roots, sw, &mut rng, seed % 2 == 0);
        if h.fpages.is_empty() { continue; }
        run_ip(&mut arena, &h);
    }
}

// ---------------------------------------------------------------------------
// The evacuating collection (src/evst.rs, `collect_ev`: trace, sweep, copy
// of the sparsest pages into pages of top 0, update, seal).

/// What an evacuating collection did.
struct EvResult {
    /// The new address of every survivor.
    at: HashMap<usize, usize>,
    /// Pages whose first line word is `TG_MARK` afterwards.
    targets: usize,
    /// Pages that held a survivor before and have top 0 afterwards.
    evacuated: usize,
    /// The words moved (`collect_ev`'s second result).
    moved: usize,
}

/// Runs `collect_ev` on `h` with `extra` pages of garbage added to the table
/// first (the targets the glue would add) and checks the result as
/// `run_ip`'s, every page of the table kept with its new top; the live words
/// are the survivors' sizes, the target pages' tops add up to the words
/// moved.
fn run_ev(arena: &mut Arena, h: &mut Heap, extra: usize, budget: usize, maxocc: usize) -> EvResult {
    use toit_gc::mark::MCtx;
    use toit_gc::dest::LCtx;
    use toit_gc::evst::collect_ev;
    use toit_gc::evshared::TG_MARK;
    assert!(h.smin == usize::MAX && !h.tail);
    for _ in 0..extra {
        let p = arena.alloc().expect("arena too small");
        h.fpages.push(p);
    }
    h.fpages.sort();
    let pw = arena.pw;
    let nf = h.fpages.len();
    assert!(pw % 32 == 0 && nf >= 1);
    let (_, objs, live) = expected(h, true);
    let page_of = |a: usize| h.fpages.iter().position(|s| a >= *s && a < *s + pw * W).unwrap();
    let held: HashSet<usize> = live.iter().map(|j| page_of(h.addr[*j] - 1)).collect();
    let live_words: usize = live.iter().map(|j| objs[*j].words.len()).sum();
    let mut cb = class_table();
    let mut ftab = h.fpages.clone();
    let mut rootw: Vec<usize> = h.roots.iter().map(|v| enc(h, v)).collect();
    let ncb = h.nodes.iter().filter(|n| n.0 != 4).count();
    let mut nodew: Vec<usize> = vec![];
    for (kind, key, lam) in &h.nodes {
        nodew.extend([*kind, enc(h, key), enc(h, lam), 99, 0, 0]);
    }
    nodew.push(0);
    let mut fused = vec![0usize; nf];
    let mw = pw / 32;
    let mut bits = vec![0x5a5a_5a5au32; nf * mw];
    let mbase = bits.as_mut_ptr();
    let mut mtab: Vec<usize> = (0..nf).map(|i| mbase as usize + i * mw * 4).collect();
    let mut lines = vec![0x5a5a_5a5ausize; nf * mw];
    let lbase = lines.as_mut_ptr();
    let mut ltab: Vec<usize> = (0..nf).map(|i| lbase as usize + i * mw * W).collect();
    let mut tused = vec![0x55usize; nf];
    let c = Ctx { base: arena.base(), ftab: ftab.as_mut_ptr(), nf, pw, ctab: cb.as_mut_ptr(), ncls: cb.len(), sw: h.sw,
                  null: NULL, nullid: Ghost::assume_new(), fused: fused.as_mut_ptr(), tail: false, smin: usize::MAX,
                  map_cid: CLS_MAP, list_cid: CLS_LIST, tomb_cid: CLS_TOMB, large_cid: CLS_LARGE_ARRAY,
                  fss: Ghost::assume_new(), cbs: Ghost::assume_new() };
    let m = MCtx { mtab: mtab.as_mut_ptr(), mbase, mss: Ghost::assume_new() };
    let l = LCtx { ltab: ltab.as_mut_ptr(), lbase, lss: Ghost::assume_new() };
    let r = collect_ev(&c, &m, &l, rootw.as_mut_ptr(), rootw.len(), nodew.as_mut_ptr(), ncb, h.nodes.len(), tused.as_mut_ptr(),
                       budget, maxocc, Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(), Tracked::assume_new(),
                       Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                       Tracked::assume_new(), Tracked::assume_new());
    let Some((lw, moved, _, _, _, _)) = r else { panic!("the evacuating collection did not start") };
    let at = check_heap(arena, &cb, h, &rootw, &nodew, &tused, nf);
    assert_eq!(lw, live_words, "live words");
    let tg: Vec<usize> = (0..nf).filter(|p| lines[p * mw] == TG_MARK).collect();
    assert_eq!(tg.iter().map(|p| tused[*p]).sum::<usize>(), moved, "target tops against the words moved");
    for p in &tg {
        assert!(tused[*p] >= 1 && !held.contains(p), "target page {}", p);
    }
    let evacuated = held.iter().filter(|p| tused[**p] == 0).count();
    if budget == 0 {
        assert!(tg.is_empty() && evacuated == 0 && moved == 0, "a budget of 0 is a sweep");
    }
    if evacuated == 0 {
        for (j, a) in &at {
            assert_eq!(*a, h.addr[*j], "object {} moved without an evacuation", j);
        }
    }
    EvResult { at, targets: tg.len(), evacuated, moved }
}

/// Three pages of four-word instances: the first full and live, the second
/// with one survivor (sparse), the third dead (top 0 after the sweep).
fn ev_heap(arena: &mut Arena) -> Heap {
    let mut objs = vec![oddball()];
    for i in 0..21 {
        objs.push(inst(vec![V::Smi(2 * i), V::Smi(4), V::Smi(6)]));
    }
    // A live reference into the sparse page from the full one.
    objs[1] = inst(vec![V::Ref(8), V::Smi(4), V::Smi(6)]);
    let roots = (1..8).map(V::Ref).chain([V::Ref(8)]).collect();
    heap(arena, objs, 1, roots)
}

/// The sparse page is evacuated into the first page of top 0; the
/// references to its survivor (a root and a heap slot) are updated.
#[test]
fn evacuate_sparse_page() {
    let mut arena = Arena::new(16, PW);
    let mut h = ev_heap(&mut arena);
    assert_eq!(h.fpages.len(), 3);
    let r = run_ev(&mut arena, &mut h, 2, 8, 90);
    assert_eq!((r.evacuated, r.targets, r.moved), (1, 1, 4));
    assert_ne!(r.at[&8], h.addr[8], "the survivor of the sparse page moved");
    assert_eq!(r.at[&1], h.addr[1], "the full page stayed");
}

/// A budget of 0: the sweep, nothing moves.
#[test]
fn evacuate_budget_zero() {
    let mut arena = Arena::new(16, PW);
    let mut h = ev_heap(&mut arena);
    let r = run_ev(&mut arena, &mut h, 2, 0, 90);
    assert_eq!((r.evacuated, r.targets, r.moved), (0, 0, 0));
}

/// No page of top 0 after the sweep: the sweep, nothing moves.
#[test]
fn evacuate_no_target() {
    let mut arena = Arena::new(16, PW);
    let mut objs = vec![oddball()];
    for i in 0..14 {
        objs.push(inst(vec![V::Smi(2 * i), V::Smi(4), V::Smi(6)]));
    }
    let roots = (1..8).map(V::Ref).chain([V::Ref(8)]).collect();
    let mut h = heap(&mut arena, objs, 1, roots);
    assert_eq!(h.fpages.len(), 2);
    let r = run_ev(&mut arena, &mut h, 0, 1 << 20, 90);
    assert_eq!((r.evacuated, r.targets, r.moved), (0, 0, 0));
}

/// One page of top 0 only: fewer targets than the pre-check asks for a
/// page (`2 * lv / pw + 2`), so nothing is evacuated.
#[test]
fn evacuate_targets_too_small() {
    let mut arena = Arena::new(16, PW);
    let mut h = ev_heap(&mut arena);
    let r = run_ev(&mut arena, &mut h, 0, 1 << 20, 90);
    assert_eq!((r.evacuated, r.targets, r.moved), (0, 0, 0));
}

/// Targets and budget enough for the sparse page, but an occupancy limit of
/// 1 % chooses no page: nothing moves, and the collection skips the update
/// pass and the seal (`collect_ev`'s second sweep path, 0 words moved).
#[test]
fn evacuate_nothing_chosen() {
    let mut arena = Arena::new(16, PW);
    let mut h = ev_heap(&mut arena);
    let r = run_ev(&mut arena, &mut h, 2, 8, 1);
    assert_eq!((r.evacuated, r.targets, r.moved), (0, 0, 0));
}

/// Random heaps with finalizer nodes and weak maps, some pages of garbage
/// added, random budgets and occupancy limits.
#[test]
fn random_evacuations() {
    let mut total = 0;
    for seed in 1..300u64 {
        let mut rng = Rng(seed * 0x2545_f491_4f6c_dd1d + 11);
        let pw = [32, 64, 128][rng.below(3)];
        let n = 2 + rng.below(160);
        let nprog = 1 + rng.below(4.min(n - 1));
        let nroots = rng.below(8);
        let maxw = 3 + rng.below(pw / 2);
        let (mut objs, roots) = random_heap(&mut rng, n, nprog, nroots, maxw, SW);
        for i in nprog..n {
            if rng.below(6) == 0 {
                let k = 4 + rng.below(3);
                objs[i] = inst((0..k).map(|_| value(&mut rng, n, n)).collect());
            }
        }
        let mut arena = Arena::new(1200, pw);
        let mut h = build(&mut arena, objs, nprog, roots, SW, &mut rng, seed % 2 == 0);
        if h.fpages.is_empty() { continue; }
        let mut nodes = vec![];
        let mut active = vec![];
        let mut keys = HashSet::new();
        for _ in 0..rng.below(10) {
            let k = nprog + rng.below(n - nprog);
            if !keys.insert(k) { continue; }
            let is_weak = h.objs[k].lo == 1 && h.objs[k].hi >= 5;
            let kind = if is_weak && rng.below(2) == 0 { 1 } else { [0, 0, 2, 3][rng.below(4)] };
            let kind = if kind == 3 && !is_weak { 0 } else { kind };
            let lam = value(&mut rng, n, n);
            nodes.push((kind, V::Ref(k), lam));
            active.push(rng.below(5) != 0);
        }
        for _ in 0..rng.below(4) {
            let k = nprog + rng.below(n - nprog);
            if !keys.insert(k) { continue; }
            nodes.push((4, V::Ref(k), V::Smi(0)));
            active.push(rng.below(5) != 0);
        }
        add_nodes(&mut arena, &mut h, nodes, &active);
        let extra = rng.below(5);
        let budget = [0, 16, 64, 1 << 20][rng.below(4)];
        let maxocc = [50, 90, 100, 1000][rng.below(4)];
        total += run_ev(&mut arena, &mut h, extra, budget, maxocc).evacuated;
    }
    assert!(total > 0, "no page was evacuated in any run");
}

// ---------------------------------------------------------------------------
// The minor collection (gmin::minor_collect: card scan, the in-place
// collection of the young pages with the gathered slots as extra roots,
// write-back) against a whole-heap collection of the same graph.

/// A generational heap: program objects in their own pages, old objects
/// `nprog .. nprog + nold` next-fit in old pages (tiled up to their used
/// words), young objects next-fit in young pages.
struct GenHeap {
    h: Heap,
    nold: usize,
    opages: Vec<usize>,
    oused: Vec<usize>,
}

fn build_gen(arena: &mut Arena, objs: Vec<Obj>, nprog: usize, nold: usize, roots: Vec<V>, sw: usize) -> GenHeap {
    let pw = arena.pw;
    let mut addr = vec![0; objs.len()];
    let mut ppages = vec![];
    let mut opages = vec![];
    let mut oused = vec![];
    let mut fpages = vec![];
    let (mut pcur, mut ocur, mut fcur): (Option<(usize, usize)>, Option<(usize, usize)>, Option<(usize, usize)>) = (None, None, None);
    for (i, o) in objs.iter().enumerate() {
        let words = o.words.len();
        assert!(words <= pw - 1);
        let (pages, cur) = if i < nprog { (&mut ppages, &mut pcur) } else if i < nprog + nold { (&mut opages, &mut ocur) } else { (&mut fpages, &mut fcur) };
        let a = match cur {
            Some((p, top)) if *top + words <= pw - 1 => {
                let a = *p + *top * W;
                *top += words;
                a
            }
            _ => {
                let p = arena.alloc().expect("arena too small");
                pages.push(p);
                *cur = Some((p, words));
                p
            }
        };
        addr[i] = a + 1;
    }
    // The used words of each old page (its objects end there).
    for &p in &opages {
        let mut top = 0;
        for i in nprog..nprog + nold {
            let a = addr[i] - 1;
            if a >= p && a < p + pw * W { top = top.max((a - p) / W + objs[i].words.len()); }
        }
        oused.push(top);
    }
    let h = Heap { objs, nprog, addr, fpages, roots, sw, nodes: vec![], tail: false, smin: usize::MAX };
    for (i, o) in h.objs.iter().enumerate() {
        let a = h.addr[i] - 1;
        for (k, v) in o.words.iter().enumerate() {
            arena.write(a + k * W, enc(&h, v));
        }
    }
    let mut h = h;
    h.fpages.sort();
    GenHeap { h, nold, opages, oused }
}

fn is_young(g: &GenHeap, j: usize) -> bool { j >= g.h.nprog + g.nold }

/// Runs `minor_collect`; `extra_dirty` dirties every card with probability
/// 1/extra_dirty in addition to the cards of old objects holding young
/// references (0: none). Returns the code, the root words and the young
/// pages kept (`tn`, `tused`).
fn run_minor(arena: &mut Arena, g: &GenHeap, cap: usize, rng: &mut Rng, extra_dirty: usize) -> (usize, Vec<usize>, usize, Vec<usize>) {
    use toit_gc::mark::MCtx;
    use toit_gc::dest::LCtx;
    use toit_gc::gscan::OCtx;
    use toit_gc::gmin::minor_collect;
    let h = &g.h;
    let pw = arena.pw;
    let nf = h.fpages.len();
    let cpp = pw / 32;
    let mut cb = class_table();
    let mut ftab = h.fpages.clone();
    let rlen = h.roots.len();
    let mut rootw: Vec<usize> = h.roots.iter().map(|v| enc(h, v)).collect();
    rootw.extend(std::iter::repeat(0x77).take(cap));
    let mut slots = vec![0x99usize; cap.max(1)];
    let mut nodew: Vec<usize> = vec![0];
    let mut fused = vec![0usize; nf.max(1)];
    let mw = pw / 32;
    let mut bits = vec![0u32; nf * mw];
    let mbase = bits.as_mut_ptr();
    let mut mtab: Vec<usize> = (0..nf).map(|i| mbase as usize + i * mw * 4).collect();
    let mut lines = vec![0usize; nf * mw];
    let lbase = lines.as_mut_ptr();
    let mut ltab: Vec<usize> = (0..nf).map(|i| lbase as usize + i * mw * W).collect();
    let mut tused = vec![0x55usize; nf];
    // The card bytes of the old pages.
    let no = g.opages.len();
    let mut cards = vec![0u8; (no * cpp).max(1)];
    for j in h.nprog..h.nprog + g.nold {
        let o = &h.objs[j];
        let young_ref = (o.lo..o.hi).any(|k| matches!(o.words[k], V::Ref(t) if is_young(g, t)));
        let a = h.addr[j] - 1;
        let p = g.opages.iter().position(|&s| a >= s && a < s + pw * W).unwrap();
        let q = (a - g.opages[p]) / W / 32;
        if young_ref || (extra_dirty > 0 && rng.below(extra_dirty) == 0) { cards[p * cpp + q] = 1; }
    }
    let cbase = cards.as_mut_ptr();
    let mut otab = g.opages.clone();
    let mut oused = g.oused.clone();
    let mut cdtab: Vec<usize> = (0..no).map(|p| cbase as usize + p * cpp).collect();
    otab.push(0); oused.push(0); cdtab.push(0);
    let c = Ctx { base: arena.base(), ftab: ftab.as_mut_ptr(), nf, pw, ctab: cb.as_mut_ptr(), ncls: cb.len(), sw: h.sw,
                  null: NULL, nullid: Ghost::assume_new(), fused: fused.as_mut_ptr(), tail: false, smin: h.smin,
                  map_cid: CLS_MAP, list_cid: CLS_LIST, tomb_cid: CLS_TOMB, large_cid: CLS_LARGE_ARRAY,
                  fss: Ghost::assume_new(), cbs: Ghost::assume_new() };
    let m = MCtx { mtab: mtab.as_mut_ptr(), mbase, mss: Ghost::assume_new() };
    let l = LCtx { ltab: ltab.as_mut_ptr(), lbase, lss: Ghost::assume_new() };
    let oc = OCtx { otab: otab.as_mut_ptr(), oused: oused.as_mut_ptr(), cdtab: cdtab.as_mut_ptr(), no, cbase,
                    oss: Ghost::assume_new(), ous: Ghost::assume_new(), cds: Ghost::assume_new() };
    let (code, tn, _, _, _) = minor_collect(&c, &m, &l, &oc, rootw.as_mut_ptr(), rlen, rlen + cap, slots.as_mut_ptr(),
        nodew.as_mut_ptr(), 0, 0, tused.as_mut_ptr(),
        Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(),
        Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
        Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
        Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new());
    rootw.truncate(rlen);
    (code, rootw, tn, tused)
}

/// Checks a minor collection: every object of `full` (the objects the
/// whole-heap collection kept, reached from the roots) survives the minor
/// one with the same words up to addresses; old objects stay where they
/// were, their references to young objects updated; the young survivors
/// are exactly the young objects reachable from the roots and the old
/// objects through young objects; the kept young pages hold exactly them.
fn check_minor(arena: &Arena, g: &GenHeap, rootw: &[usize], tn: usize, tused: &[usize], full: &HashMap<usize, usize>) {
    let h = &g.h;
    let pw = arena.pw;
    let cb = class_table();
    // Expected young survivors: closure over young objects from the roots
    // and every old object's slots.
    let mut exp: HashSet<usize> = HashSet::new();
    let mut q: VecDeque<usize> = VecDeque::new();
    let push = |v: &V, exp: &mut HashSet<usize>, q: &mut VecDeque<usize>| {
        if let V::Ref(t) = v { if is_young(g, *t) && exp.insert(*t) { q.push_back(*t); } }
    };
    for v in &h.roots { push(v, &mut exp, &mut q); }
    for j in h.nprog..h.nprog + g.nold {
        let o = &h.objs[j];
        for k in o.lo..o.hi { push(&o.words[k], &mut exp, &mut q); }
    }
    while let Some(j) = q.pop_front() {
        let o = h.objs[j].clone();
        for k in o.lo..o.hi { push(&o.words[k], &mut exp, &mut q); }
    }
    // The kept young pages: their objects.
    let mut copies = HashSet::new();
    for p in 0..tn {
        assert!(tused[p] <= pw - 1);
        assert_eq!(arena.read(h.fpages[p] + tused[p] * W), 0, "sentinel of young page {}", p);
        let mut off = 0;
        while off < tused[p] {
            let a = h.fpages[p] + off * W;
            if arena.read(a) == FILLER { off += 1; continue; }
            copies.insert(a + 1);
            off += size_at(arena, &cb, h.sw, a);
        }
        assert_eq!(off, tused[p]);
    }
    assert_eq!(copies.len(), exp.len(), "young survivors");
    // New addresses: old and program objects keep theirs; young ones are
    // found from the roots and the old objects.
    let mut map: HashMap<usize, usize> = HashMap::new();
    for j in 0..h.nprog + g.nold { map.insert(j, h.addr[j]); }
    let mut work: VecDeque<(usize, usize)> = VecDeque::new();
    let note = |v: &V, word: usize, what: String, map: &mut HashMap<usize, usize>, work: &mut VecDeque<(usize, usize)>| {
        match v {
            V::Ref(t) if is_young(g, *t) => {
                assert!(copies.contains(&word), "{}: not to a young survivor", what);
                match map.get(t) {
                    Some(&a) => assert_eq!(a, word, "{}: object {} at two addresses", what, t),
                    None => { map.insert(*t, word); work.push_back((*t, word)); }
                }
            }
            _ => assert_eq!(word, enc(h, v), "{} changed", what),
        }
    };
    for (i, v) in h.roots.iter().enumerate() { note(v, rootw[i], format!("root {}", i), &mut map, &mut work); }
    for j in h.nprog..h.nprog + g.nold {
        let o = &h.objs[j];
        let a = h.addr[j] - 1;
        for (k, v) in o.words.iter().enumerate() {
            let word = arena.read(a + k * W);
            if k >= o.lo && k < o.hi { note(v, word, format!("word {} of old {}", k, j), &mut map, &mut work); }
            else { assert_eq!(word, enc(h, v), "raw word {} of old {}", k, j); }
        }
    }
    while let Some((j, na)) = work.pop_front() {
        let o = &h.objs[j];
        let a = na - 1;
        assert_eq!(size_at(arena, &cb, h.sw, a), o.words.len(), "size of {}", j);
        for (k, v) in o.words.iter().enumerate() {
            let word = arena.read(a + k * W);
            if k >= o.lo && k < o.hi { note(v, word, format!("word {} of young {}", k, j), &mut map, &mut work); }
            else { assert_eq!(word, enc(h, v), "raw word {} of young {}", k, j); }
        }
    }
    let young: HashSet<usize> = map.keys().cloned().filter(|&j| is_young(g, j)).collect();
    assert_eq!(young, exp, "the young survivors are the expected ones");
    // Everything the whole-heap collection kept survives.
    for j in full.keys() { assert!(map.contains_key(j), "object {} kept by the whole-heap collection lost", j); }
    let targets: HashSet<usize> = map.iter().filter(|(j, _)| is_young(g, **j)).map(|(_, a)| *a).collect();
    assert_eq!(targets.len(), young.len(), "distinct addresses");
}

/// Random generational heaps: the minor collection against the whole-heap
/// collection of the same objects (laid out without generations).
#[test]
fn random_minor_vs_whole() {
    let mut ran = 0;
    for seed in 1..400u64 {
        let mut rng = Rng(seed * 0x9e37_79b9_7f4a_7c15 + 41);
        let sw = if rng.below(2) == 0 { 10 } else { 14 };
        let pw = [64, 128][rng.below(2)];
        let n = 3 + rng.below(160);
        let nprog = 1;
        let nold = rng.below(n - nprog);
        let nroots = rng.below(12);
        let maxw = 3 + rng.below(pw - 4);
        let (objs, roots) = random_heap(&mut rng, n, nprog, nroots, maxw, sw);
        // The reference: the whole heap from-space.
        let mut arena2 = Arena::new(1200, pw);
        let h2 = build(&mut arena2, objs.clone(), nprog, roots.clone(), sw, &mut rng, false);
        if h2.fpages.is_empty() { continue; }
        let full = run_ip(&mut arena2, &h2);
        // The minor collection.
        let mut arena = Arena::new(1200, pw);
        let g = build_gen(&mut arena, objs, nprog, nold, roots, sw);
        if g.h.fpages.is_empty() { continue; }
        let extra = [0, 2, 5][rng.below(3)];
        let (code, rootw, tn, tused) = run_minor(&mut arena, &g, 4096, &mut rng, extra);
        assert_eq!(code, 0, "seed {}: minor collection did not complete", seed);
        check_minor(&arena, &g, &rootw, tn, &tused, &full);
        ran += 1;
    }
    assert!(ran > 300);
}

/// A full root buffer: `MINOR_FULL`, and no heap word or root changed.
#[test]
fn minor_buffer_full_changes_nothing() {
    let mut done = 0;
    for seed in 1..200u64 {
        let mut rng = Rng(seed * 0x9e37_79b9_7f4a_7c15 + 7);
        let pw = 64;
        let n = 20 + rng.below(100);
        let nold = n / 2;
        let maxw = 3 + rng.below(40);
        let (objs, roots) = random_heap(&mut rng, n, 1, 6, maxw, 10);
        let mut arena = Arena::new(400, pw);
        let g = build_gen(&mut arena, objs, 1, nold, roots, 10);
        if g.h.fpages.is_empty() { continue; }
        // How many young slots the old objects hold.
        let need: usize = (1..1 + nold).map(|j| {
            let o = &g.h.objs[j];
            (o.lo..o.hi).filter(|&k| matches!(o.words[k], V::Ref(t) if is_young(&g, t))).count()
        }).sum();
        if need == 0 { continue; }
        let before = arena.words.clone();
        let (code, rootw, _, _) = run_minor(&mut arena, &g, need - 1, &mut rng, 0);
        assert_eq!(code, 1, "seed {}: expected a full buffer", seed);
        assert!(arena.words == before, "seed {}: heap changed", seed);
        let orig: Vec<usize> = g.h.roots.iter().map(|v| enc(&g.h, v)).collect();
        assert_eq!(rootw, orig);
        done += 1;
    }
    assert!(done > 100);
}

// ---------------------------------------------------------------------------
// T3.1 tests: O(1) FreeListRegion sweep (`freelist::collect_sw_fl`),
// O(1) biased `PageIndex` (`heap::PageIndex`), and object-granular minor
// scavenging (`scav_run::scavenge_minor` + `SlicePageSource` + native
// generational finalizers without KIND_TOIT_QUEUED spoofing).

#[test]
fn t31_page_index_contiguous_and_scattered() {
    use toit_gc::heap::{PageDesc, PageIndex, PageLoc, page_shift_of};
    let sh = page_shift_of(4096);
    assert_eq!(sh, 12);
    let mut idx = PageIndex::new(sh);
    let base = 0x1000_0000usize;
    let young = [
        PageDesc { base: base + 0 * 4096, used: 10, cards: 0, mbits: 0, sbits: 0, live: 0 },
        PageDesc { base: base + 3 * 4096, used: 20, cards: 0, mbits: 0, sbits: 0, live: 0 },
    ];
    let old = [
        PageDesc { base: base + 1 * 4096, used: 50, cards: 0, mbits: 0, sbits: 0, live: 0 },
        PageDesc { base: base + 2 * 4096, used: 60, cards: 0, mbits: 0, sbits: 0, live: 0 },
    ];
    idx.rebuild(&young, young.len(), &old, old.len());
    assert!(idx.lut_active);
    assert_eq!(idx.lookup(&young, 2, &old, 2, base + 17), PageLoc::Young(0));
    assert_eq!(idx.lookup(&young, 2, &old, 2, base + 3 * 4096 + 9), PageLoc::Young(1));
    assert_eq!(idx.lookup(&young, 2, &old, 2, base + 1 * 4096 + 5), PageLoc::Old(0));
    assert_eq!(idx.lookup(&young, 2, &old, 2, base + 2 * 4096 + 101), PageLoc::Old(1));
    assert_eq!(idx.lookup(&young, 2, &old, 2, base + 4 * 4096 + 1), PageLoc::External);
    assert_eq!(idx.lookup(&young, 2, &old, 2, base + 16), PageLoc::External); // even = smi

    // Scattered > LUT_SLOTS pages apart -> disables LUT and falls back cleanly.
    let scattered_old = [
        PageDesc { base: base + 500 * 4096, used: 12, cards: 0, mbits: 0, sbits: 0, live: 0 },
    ];
    idx.rebuild(&young, young.len(), &scattered_old, scattered_old.len());
    assert!(!idx.lut_active);
    assert_eq!(idx.lookup(&young, 2, &scattered_old, 1, base + 500 * 4096 + 33), PageLoc::Old(0));
    assert_eq!(idx.lookup(&young, 2, &scattered_old, 1, base + 3 * 4096 + 9), PageLoc::Young(1));
}

#[test]
fn t31_freelist_sweep_and_reuse_random() {
    use toit_gc::freelist::{
        collect_sw_fl, FreeRun, FREE_REGION_MIN_WORDS, MIN_REUSE_WORDS,
    };
    use toit_gc::layout::{ARRAY_TAG, STRING_TAG, INSTANCE_TAG, ODDBALL_TAG, DOUBLE_TAG, BYTE_ARRAY_TAG, LARGE_INTEGER_TAG, STACK_TAG, TASK_TAG};
    use toit_gc::mark::MCtx;

    let frw: usize = usize::MAX - 45;
    let mut total_regions = 0usize;
    let mut total_reusable = 0usize;
    for seed in 1..150u64 {
        let mut rng = Rng(seed * 0x517cc1b727220a95 + 11);
        let pw = [32, 64, 128][rng.below(3)];
        let n = 10 + rng.below(90);
        let maxw = 3 + rng.below(pw / 2);
        let (objs, roots) = random_heap(&mut rng, n, 1, 5, maxw, 10);
        let mut arena = Arena::new(200, pw);
        let h = build(&mut arena, objs, 1, roots, 10, &mut rng, false);
        let nf = h.fpages.len();
        if nf == 0 { continue; }
        let mut cb = class_table();
        let mut ftab = h.fpages.clone();
        let mut mbits = vec![0u32; nf * (pw / 32)];
        let mut mtab: Vec<usize> = (0..nf).map(|i| mbits.as_mut_ptr().wrapping_add(i * (pw / 32)) as usize).collect();
        let mut rootw: Vec<usize> = h.roots.iter().map(|v| enc(&h, v)).collect();
        let mut tused = vec![0usize; nf];
        let mut runs = [FreeRun { page: 0, off: 0, len: 0 }; 256];
        let mut run_cnt: usize = 0;

        let c = Ctx {
            base: arena.base(), ftab: ftab.as_mut_ptr(), nf, pw,
            ctab: cb.as_mut_ptr(), ncls: cb.len(), sw: h.sw, null: h.addr[0],
            nullid: Ghost::assume_new(), fused: core::ptr::null_mut(), tail: false,
            smin: usize::MAX, map_cid: CLS_MAP, list_cid: CLS_LIST, tomb_cid: CLS_TOMB, large_cid: CLS_LARGE_ARRAY,
            fss: Ghost::assume_new(), cbs: Ghost::assume_new(),
        };
        let m = MCtx { mtab: mtab.as_mut_ptr(), mbase: mbits.as_mut_ptr(), mss: Ghost::assume_new() };
        let res = collect_sw_fl(
            &c, &m, rootw.as_mut_ptr(), rootw.len(),
            core::ptr::null_mut(), 0, 0, tused.as_mut_ptr(),
            &mut runs, &mut run_cnt,
            Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(),
            Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
            Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
        );
        let (lw, _) = res.expect("collect_sw_fl must succeed");
        let sum_tops: usize = tused.iter().sum();
        assert!(lw <= sum_tops);
        // Verify every recorded FreeRun has a valid FreeListRegion header in memory.
        for r in &runs[..run_cnt] {
            assert!(r.page < nf);
            assert!(r.len >= MIN_REUSE_WORDS);
            assert!(r.off + r.len <= tused[r.page]);
            let paddr = ftab[r.page];
            assert_eq!(arena.read(paddr + r.off * W), frw);
            assert_eq!(arena.read(paddr + (r.off + 1) * W), r.len * W);
            assert_eq!(arena.read(paddr + (r.off + 2) * W), 0);
            total_reusable += 1;
        }
        // Walk every swept page with rtiled-style stepping (checking O(1) FreeListRegion jumps!).
        let fw = usize::MAX - 107;
        for p in 0..nf {
            let paddr = ftab[p];
            let top = tused[p];
            assert_eq!(arena.read(paddr + top * W), 0);
            let mut o = 0usize;
            while o < top {
                let w0 = arena.read(paddr + o * W);
                if w0 == fw {
                    o += 1;
                } else if w0 == frw {
                    let bsize = arena.read(paddr + (o + 1) * W);
                    assert_eq!(bsize % W, 0);
                    let len = bsize / W;
                    assert!(len >= FREE_REGION_MIN_WORDS);
                    assert_eq!(arena.read(paddr + (o + 2) * W), 0);
                    total_regions += 1;
                    o += len;
                } else {
                    let t = (w0 >> 1) & 15;
                    let sz = if t == INSTANCE_TAG || t == TASK_TAG || t == ODDBALL_TAG {
                        let cid = w0 >> 6;
                        ((cb[cid] >> 5) & 0x7ff) as usize
                    } else if t == DOUBLE_TAG || t == LARGE_INTEGER_TAG {
                        1 + VALUE_WORDS
                    } else if t == ARRAY_TAG {
                        2 + arena.read(paddr + (o + 1) * W)
                    } else if t == STRING_TAG {
                        let slen = arena.read(paddr + (o + 1) * W) >> SHIFT;
                        if slen == 0xffff { 4 } else { 2 + (slen + 1 + W - 1) / W }
                    } else if t == BYTE_ARRAY_TAG {
                        let raw = arena.read(paddr + (o + 1) * W);
                        if raw > usize::MAX / 2 { 4 } else { 2 + (raw + W - 1) / W }
                    } else if t == STACK_TAG {
                        h.sw + arena.read(paddr + (o + 2) * W)
                    } else {
                        panic!("unexpected header {:#x} (tag {}) at page {} off {}", w0, t, p, o);
                    };
                    assert!(sz >= 1 && o + sz <= top);
                    o += sz;
                }
            }
            assert_eq!(o, top);
        }
    }
    assert!(total_regions > 50, "expected multi-word FreeListRegions");
    assert!(total_reusable > 10, "expected reusable FreeRuns >= 8 words");
}

#[test]
fn t31_scavenge_minor_object_granular_and_freeruns() {
    use toit_gc::freelist::{FreeRun, FREE_REGION_MIN_WORDS};
    use toit_gc::layout::{ARRAY_TAG, STRING_TAG, INSTANCE_TAG, ODDBALL_TAG, DOUBLE_TAG, BYTE_ARRAY_TAG, LARGE_INTEGER_TAG, STACK_TAG, TASK_TAG};
    use toit_gc::scavenge::{SlicePageSource, find_old_page};
    use toit_gc::scav_run::{ScavOutcome, scavenge_minor};
    use toit_gc::fin::{KIND_TOIT, KIND_VM, KEEP, QUEUE, FREE};

    let frw: usize = usize::MAX - 45;

    let mut total_freerun_reuses = 0usize;
    let mut ran = 0usize;
    for seed in 1..200u64 {
        let mut rng = Rng(seed * 0x9e37_79b9_7f4a_7c15 + 33);
        let pw = 64usize;
        let n = 16 + rng.below(60);
        let nold = n / 2;
        let maxw = 3 + rng.below(20);
        let (objs, roots) = random_heap(&mut rng, n, 1, 5, maxw, 8);
        let mut arena = Arena::new(600, pw);
        let g = build_gen(&mut arena, objs, 1, nold, roots, 8);
        if g.h.fpages.is_empty() { continue; }
        let nf = g.h.fpages.len();
        let orig_no = g.opages.len();
        let mut cb = class_table();
        let mut ftab = g.h.fpages.clone();

        // Plant a reusable 16-word FreeListRegion hole at the end of old page 0 (if room).
        let mut runs = [FreeRun { page: 0, off: 0, len: 0 }; 64];
        let mut nruns: usize = 0;
        let mut oused = g.oused.clone();
        if orig_no > 0 && oused[0] + 16 <= pw - 1 {
            let paddr = g.opages[0];
            let hole_off = oused[0];
            arena.write(paddr + hole_off * W, frw);
            arena.write(paddr + (hole_off + 1) * W, 16 * W);
            arena.write(paddr + (hole_off + 2) * W, 0);
            oused[0] = hole_off + 16;
            arena.write(paddr + oused[0] * W, 0);
            runs[0] = FreeRun { page: 0, off: hole_off, len: 16 };
            nruns = 1;
        }
        // Write sentinel 0 at oused[p] for all old pages.
        for p in 0..orig_no {
            arena.write(g.opages[p] + oused[p] * W, 0);
        }
        let nruns_before = nruns;
        let run0_len_before = runs[0].len;

        // Allocate spare old pages from the same arena.
        let nspares = nf * 2 + 2;
        let mut sp_bases = Vec::with_capacity(nspares);
        for _ in 0..nspares {
            sp_bases.push(arena.alloc().expect("spare page"));
        }
        let nc = pw / 32;
        let mut cards = vec![0u8; (orig_no + nspares) * nc];
        let ocards: Vec<usize> = (0..orig_no).map(|p| cards.as_mut_ptr().wrapping_add(p * nc) as usize).collect();
        let sp_cards: Vec<usize> = (0..nspares).map(|k| cards.as_mut_ptr().wrapping_add((orig_no + k) * nc) as usize).collect();
        // Dirty all cards of old objects that refer to young objects.
        for j in g.h.nprog..g.h.nprog + g.nold {
            let o = &g.h.objs[j];
            if (o.lo..o.hi).any(|k| matches!(o.words[k], V::Ref(t) if is_young(&g, t))) {
                let a = g.h.addr[j] - 1;
                for (op, &paddr) in g.opages.iter().enumerate() {
                    if a >= paddr && a < paddr + pw * W {
                        let oo = (a - paddr) / W;
                        cards[op * nc + oo / 32] = 1;
                        break;
                    }
                }
            }
        }

        let ocap = orig_no + nspares;
        let mut ob = g.opages.clone();
        ob.resize(ocap, 0);
        let mut ou = oused.clone();
        ou.resize(ocap, 0);
        let mut oc = ocards.clone();
        oc.resize(ocap, 0);
        let orig_snap = ou.clone();
        let mut cur_no = orig_no;
        let mut tail_pg = 0usize;

        let mut rootw: Vec<usize> = g.h.roots.iter().map(|v| enc(&g.h, v)).collect();
        // Add 2 finalizer nodes with old keys (KIND_TOIT & KIND_VM -> both native KEEP, NO spoofing!).
        let old_key_addr = if g.nold > 0 { g.h.addr[g.h.nprog] } else { g.h.addr[0] };
        let mut nodes = vec![
            KIND_TOIT, old_key_addr, g.h.addr[0], 0, 0, 0,
            KIND_VM,   old_key_addr, 0,           0, 0, 0,
        ];

        let mut src = SlicePageSource {
            bases: &sp_bases,
            cards: &sp_cards,
            taken: 0,
            ops: Tracked::assume_new(),
            cps: Tracked::assume_new(),
        };
        let c = Ctx {
            base: arena.base(), ftab: ftab.as_mut_ptr(), nf, pw,
            ctab: cb.as_mut_ptr(), ncls: cb.len(), sw: g.h.sw, null: g.h.addr[0],
            nullid: Ghost::assume_new(), fused: core::ptr::null_mut(), tail: false,
            smin: usize::MAX, map_cid: CLS_MAP, list_cid: CLS_LIST, tomb_cid: CLS_TOMB, large_cid: CLS_LARGE_ARRAY,
            fss: Ghost::assume_new(), cbs: Ghost::assume_new(),
        };
        let out = scavenge_minor(
            &c, cards.as_mut_ptr(),
            rootw.as_mut_ptr(), rootw.len(),
            nodes.as_mut_ptr(), 1, 2,
            &mut ob, &mut ou, &mut oc, &mut cur_no,
            &orig_snap, &mut runs, &mut nruns, &mut tail_pg,
            &mut src, usize::MAX, 0,
            Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
            Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
        );
        assert_eq!(out, ScavOutcome::Done, "seed {}: scavenge_minor failed", seed);

        // 1. All old cards cleared!
        for p in 0..cur_no {
            for q in 0..nc {
                let b = unsafe { *(oc[p] as *const u8).add(q) };
                assert_eq!(b, 0, "seed {}: card ({},{}) not cleared", seed, p, q);
            }
        }
        // 2. Native generational finalizer verdicts (old keys of both KIND_TOIT & KIND_VM got KEEP!).
        if g.nold > 0 {
            assert_eq!(nodes[3], KEEP);
            assert_eq!(nodes[1], old_key_addr);
            assert_eq!(nodes[6 + 3], KEEP);
            assert_eq!(nodes[6 + 1], old_key_addr);
        }
        // 3. No root still points into any young page!
        for &rw in &rootw {
            if (rw & 1) == 1 {
                for &yb in &ftab {
                    assert!(!(rw > yb && rw < yb + pw * W), "seed {}: dangling young root {:#x}", seed, rw);
                }
            }
        }
        // 4. Every old page 0..cur_no is rtiled and has zero pointers into young pages!
        let fw = usize::MAX - 107;
        for p in 0..cur_no {
            let paddr = ob[p];
            let top = ou[p];
            assert!(top <= pw - 1);
            assert_eq!(arena.read(paddr + top * W), 0);
            let mut o = 0usize;
            while o < top {
                let w0 = arena.read(paddr + o * W);
                if w0 == fw {
                    o += 1;
                } else if w0 == frw {
                    let len = arena.read(paddr + (o + 1) * W) / W;
                    assert!(len >= FREE_REGION_MIN_WORDS);
                    o += len;
                } else {
                    let t = (w0 >> 1) & 15;
                    let (sz, lo, hi) = if t == INSTANCE_TAG || t == TASK_TAG || t == ODDBALL_TAG {
                        let cid = w0 >> 6;
                        let s = ((cb[cid] >> 5) & 0x7ff) as usize;
                        if t == ODDBALL_TAG { (s, s, s) } else { (s, 1, s) }
                    } else if t == DOUBLE_TAG || t == LARGE_INTEGER_TAG {
                        let s = 1 + VALUE_WORDS;
                        (s, s, s)
                    } else if t == ARRAY_TAG {
                        let l = arena.read(paddr + (o + 1) * W);
                        (2 + l, 2, 2 + l)
                    } else if t == STRING_TAG {
                        let slen = arena.read(paddr + (o + 1) * W) >> SHIFT;
                        let s = if slen == 0xffff { 4 } else { 2 + (slen + 1 + W - 1) / W };
                        (s, s, s)
                    } else if t == BYTE_ARRAY_TAG {
                        let raw = arena.read(paddr + (o + 1) * W);
                        let s = if raw > usize::MAX / 2 { 4 } else { 2 + (raw + W - 1) / W };
                        (s, s, s)
                    } else if t == STACK_TAG {
                        let l = arena.read(paddr + (o + 2) * W);
                        let tp = arena.read(paddr + (o + 3) * W);
                        (g.h.sw + l, g.h.sw + tp, g.h.sw + l)
                    } else {
                        panic!("seed {}: bad header {:#x} (tag {})", seed, w0, t);
                    };
                    for k in lo..hi {
                        let sw = arena.read(paddr + (o + k) * W);
                        if (sw & 1) == 1 {
                            for &yb in &ftab {
                                assert!(!(sw > yb && sw < yb + pw * W), "seed {}: dangling young ptr in old page {}", seed, p);
                            }
                            let op_hit = find_old_page(&ob, cur_no, pw, sw);
                            if op_hit < cur_no {
                                assert!(sw > ob[op_hit] && sw < ob[op_hit] + pw * W);
                            }
                        }
                    }
                    o += sz;
                }
            }
            assert_eq!(o, top);
        }
        if nruns_before == 1 && (nruns == 0 || runs[0].len < run0_len_before) {
            total_freerun_reuses += 1;
        }
        ran += 1;
    }
    assert!(ran > 100);
    assert!(total_freerun_reuses > 5, "expected FreeRun reuse across seeds (got {})", total_freerun_reuses);
    assert!(QUEUE != FREE);
}
