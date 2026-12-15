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

//! A C entry point around the collector (the shape of the M5 FFI; not
//! verified, not linked into the VM): the page source is three extern
//! functions, the ghost arguments are erased (`assume_new`, which is how
//! the trusted entry derivation of M5 will look). check.sh links this for
//! riscv32 and thumbv7m with --gc-sections and fails if any panic or
//! formatting machinery survives.

#![no_std]

use toit_gc::model::Ctx;
use toit_gc::space::PageSource;
use toit_gc::statement::collect;
use toit_gc::mark::{mark, MCtx};
use toit_gc::dest::LCtx;
use toit_gc::icollect::collect_ip;
use toit_gc::places::{check_pages_high, places};
use vstd::prelude::*;

extern "C" {
    fn toit_gc_page_reserve(n: usize) -> bool;
    fn toit_gc_page_take() -> usize;
    fn toit_gc_page_release();
    fn toit_gc_panic() -> !;
}

struct ExternPages;

impl PageSource for ExternPages {
    fn reserve(&mut self, n: usize) -> bool {
        unsafe { toit_gc_page_reserve(n) }
    }
    fn take(&mut self, _key: Ghost<int>) -> (usize, Tracked<Map<(int, int), vstd::raw_ptr::PointsTo<usize>>>) {
        (unsafe { toit_gc_page_take() }, Tracked::assume_new())
    }
    fn release(&mut self) {
        unsafe { toit_gc_page_release() }
    }
}

/// Collects; returns the number of pages (0 if the collection did not
/// start) and stores the used words of the last page in `*top`.
#[no_mangle]
pub extern "C" fn toit_gc_collect(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize,
                                  ctab: *mut u16, ncls: usize, sw: usize, null: usize,
                                  fused: *mut usize, tail: bool, smin: usize, map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                                  nodes: *mut usize, ncb: usize, nn: usize,
                                  roots: *mut usize, nroots: usize,
                                  ttab: *mut usize, tused: *mut usize, tcap: usize, top: *mut usize) -> usize {
    let c = Ctx { base, ftab, nf, pw, ctab, ncls, sw, null, nullid: Ghost::assume_new(), fused, tail, smin, map_cid, list_cid, tomb_cid, large_cid, fss: Ghost::assume_new(), cbs: Ghost::assume_new() };
    let mut src = ExternPages;
    match collect(&c, &mut src, roots, nroots, ttab, tused, tcap, nodes, ncb, nn,
                  Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                  Tracked::assume_new()) {
        Ok(w) => {
            unsafe { *top = w.top; }
            w.pages
        }
        Err(_) => 0,
    }
}

/// The mark phase of the in-place collector (src/mark.rs): the mark bits of
/// the reachable from-space objects. `mtab`: the address of each page's mark
/// bits; `mbase`: a pointer with the bitmap's provenance.
#[no_mangle]
pub extern "C" fn toit_gc_mark(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize,
                               ctab: *mut u16, ncls: usize, sw: usize, null: usize,
                               mtab: *mut usize, mbase: *mut u32,
                               roots: *mut usize, nroots: usize) {
    let c = Ctx { base, ftab, nf, pw, ctab, ncls, sw, null, nullid: Ghost::assume_new(), fused: core::ptr::null_mut(), tail: false,
                  smin: usize::MAX, map_cid: 0, list_cid: 0, tomb_cid: 0, large_cid: 0, fss: Ghost::assume_new(), cbs: Ghost::assume_new() };
    let m = MCtx { mtab, mbase, mss: Ghost::assume_new() };
    let _ = mark(&c, &m, toit_gc::plk::make_lk(&c, Tracked::assume_new()), roots, nroots, Ghost::assume_new(), Ghost::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                 Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new());
}

/// THE IN-PLACE COLLECTOR (src/icollect.rs): trace (weak maps, finalizer
/// nodes), places, update (heap, roots, node slots), slide; returns the
/// pages in use, or 0 if the page tables were refused.
#[no_mangle]
pub extern "C" fn toit_gc_inplace(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize,
                                  ctab: *mut u16, ncls: usize, sw: usize, null: usize, smin: usize,
                                  map_cid: usize, list_cid: usize, tomb_cid: usize, large_cid: usize,
                                  mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                                  roots: *mut usize, nroots: usize, nodes: *mut usize, ncb: usize, nn: usize,
                                  tused: *mut usize) -> usize {
    let c = Ctx { base, ftab, nf, pw, ctab, ncls, sw, null, nullid: Ghost::assume_new(), fused: core::ptr::null_mut(), tail: false,
                  smin, map_cid, list_cid, tomb_cid, large_cid, fss: Ghost::assume_new(), cbs: Ghost::assume_new() };
    let m = MCtx { mtab, mbase, mss: Ghost::assume_new() };
    let l = LCtx { ltab, lbase, lss: Ghost::assume_new() };
    match collect_ip(&c, &m, &l, roots, nroots, nodes, ncb, nn, tused, Ghost::assume_new(), Ghost::assume_new(), Ghost::assume_new(),
                     Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                     Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new()) {
        Some((tn, _, _)) => tn,
        None => 0,
    }
}

/// The placement phase of the in-place collector (src/places.rs) after the
/// mark phase: the bits of all the words of the live objects and the line
/// words. `ltab`: the address of each page's line words; `lbase`: a pointer
/// with their provenance. Returns whether the pages are high enough
/// (`places::pages_high`); nothing is placed otherwise.
#[no_mangle]
pub extern "C" fn toit_gc_places(base: *mut usize, ftab: *mut usize, nf: usize, pw: usize,
                                 ctab: *mut u16, ncls: usize, sw: usize, null: usize,
                                 mtab: *mut usize, mbase: *mut u32, ltab: *mut usize, lbase: *mut usize,
                                 roots: *mut usize, nroots: usize) -> bool {
    let c = Ctx { base, ftab, nf, pw, ctab, ncls, sw, null, nullid: Ghost::assume_new(), fused: core::ptr::null_mut(), tail: false,
                  smin: usize::MAX, map_cid: 0, list_cid: 0, tomb_cid: 0, large_cid: 0, fss: Ghost::assume_new(), cbs: Ghost::assume_new() };
    let m = MCtx { mtab, mbase, mss: Ghost::assume_new() };
    let l = LCtx { ltab, lbase, lss: Ghost::assume_new() };
    if !check_pages_high(&c, Tracked::assume_new()) {
        return false;
    }
    let _ = mark(&c, &m, toit_gc::plk::make_lk(&c, Tracked::assume_new()), roots, nroots, Ghost::assume_new(), Ghost::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                 Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new());
    let _ = places(&c, &m, &l, Ghost::assume_new(), Ghost::assume_new(), Tracked::assume_new(), Tracked::assume_new(),
                   Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new(), Tracked::assume_new());
    true
}

#[panic_handler]
fn panic(_: &core::panic::PanicInfo) -> ! {
    unsafe { toit_gc_panic() }
}
