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

//! The program image, read in place (format note 24).
//!
//! The image is the program's memory as the VM installed it: a `Program`
//! object (src/program.h) whose allocation header comes first, its program
//! heap and its off-heap tables, every pointer an absolute address. The
//! reader gets the bytes after the allocation header, `s`, and the address
//! `start` of `s[0]`: one byte slice, derived once by the caller (vmverify
//! at install and launch, the core at every run). Everything else is
//! verified: the `Program` fields at their offsets (`layout_of`), every
//! table inside `s` and aligned, the method records found from the last
//! literal, the builtin class ids, roots, literals and initial globals as
//! values, and every object reachable from them decoded as the core's heap
//! model reads the same memory (`obj_at`).
//!
//! `image_rel` states what the bytes mean (a layout, an abstract program,
//! a program heap, initial globals and the objects' tagged addresses);
//! `image_ok` adds what the verifier establishes about them (the program
//! is accepted with a certificate for the policy's primitive table, the
//! heap satisfies `loaded_ok`, the builtin roots have their kinds, the
//! method headers lie in the bytecodes). `verify_image` decides it: it returns
//! `ACCEPTED` only if `image_ok` holds. The core reads the same bytes
//! (`verified/core/src/image.rs`) and takes its abstract program from
//! `image_ok` instead of assuming it.
//!
//! The method-table literal (the last literal, format note 21) is not a
//! literal of the abstract program: the compiler appends it after the code
//! and no instruction loads it; its content is the method records, a table
//! of the core, and not the content of a heap-model object.
//!
//! Trusted here: the four `cast_*` functions (a 2-, 4- or word-aligned
//! in-bounds part of a byte slice is the little-endian array of its
//! elements; every target is little endian).

use vstd::prelude::*;
use alloc::vec::Vec;
use crate::types::*;
use crate::v2::types::*;
use crate::v2::vprog::*;
use crate::xvec::*;
use crate::v2::walk::Progress;
use crate::v2::verifier::Cert;
#[cfg(verus_keep_ghost)]
use crate::v2::verifier::accepts;
#[cfg(verus_keep_ghost)]
use crate::v2::sound::{loaded_ok, loaded_obj_ok, good};
#[cfg(verus_keep_ghost)]
use crate::v2::cert::prim_view;
#[cfg(verus_keep_ghost)]
use crate::v2::exec::wf_program2;

verus! {

// ---------------------------------------------------------------------------
// Layout constants (verified/LAYOUT.toml checks them against the C++ on
// both word sizes; the object layout ones are the core's layout.rs values,
// which the core asserts equal).

#[cfg(target_pointer_width = "64")]
pub const WS: usize = 8;
#[cfg(target_pointer_width = "32")]
pub const WS: usize = 4;
#[cfg(target_pointer_width = "64")]
pub const WORD_BITS_I: u8 = 64;
#[cfg(target_pointer_width = "32")]
pub const WORD_BITS_I: u8 = 32;

/// `sizeof(FlashAllocation)`: the allocation header before the `Program`
/// fields; not part of `s` (written after the install-time verdict).
pub const IMAGE_HEADER: usize = 48;

// Offsets of the `Program` fields from the start of the `Program` object.
#[cfg(target_pointer_width = "64")]
pub const PROGRAM_SIZE: usize = 792;
#[cfg(target_pointer_width = "64")]
pub const P_GLOBALS_ARRAY: usize = 48;
#[cfg(target_pointer_width = "64")]
pub const P_GLOBALS_LENGTH: usize = 56;
#[cfg(target_pointer_width = "64")]
pub const P_LITERALS_ARRAY: usize = 64;
#[cfg(target_pointer_width = "64")]
pub const P_LITERALS_LENGTH: usize = 72;
#[cfg(target_pointer_width = "64")]
pub const P_DISPATCH: usize = 80;
#[cfg(target_pointer_width = "64")]
pub const P_CLASS_CHECK_IDS: usize = 96;
#[cfg(target_pointer_width = "64")]
pub const P_INTERFACE_CHECK_OFFSETS: usize = 112;
#[cfg(target_pointer_width = "64")]
pub const P_CLASS_BITS: usize = 128;
#[cfg(target_pointer_width = "64")]
pub const P_BYTECODES: usize = 144;
#[cfg(target_pointer_width = "64")]
pub const P_MAX_HEIGHT: usize = 176;
#[cfg(target_pointer_width = "64")]
pub const P_INVOKE: usize = 184;
#[cfg(target_pointer_width = "64")]
pub const P_ROOTS: usize = 288;
#[cfg(target_pointer_width = "64")]
pub const P_BUILTIN: usize = 568;
#[cfg(target_pointer_width = "64")]
pub const P_ENTRY: usize = 752;

#[cfg(target_pointer_width = "32")]
pub const PROGRAM_SIZE: usize = 480;
#[cfg(target_pointer_width = "32")]
pub const P_GLOBALS_ARRAY: usize = 48;
#[cfg(target_pointer_width = "32")]
pub const P_GLOBALS_LENGTH: usize = 52;
#[cfg(target_pointer_width = "32")]
pub const P_LITERALS_ARRAY: usize = 56;
#[cfg(target_pointer_width = "32")]
pub const P_LITERALS_LENGTH: usize = 60;
#[cfg(target_pointer_width = "32")]
pub const P_DISPATCH: usize = 64;
#[cfg(target_pointer_width = "32")]
pub const P_CLASS_CHECK_IDS: usize = 72;
#[cfg(target_pointer_width = "32")]
pub const P_INTERFACE_CHECK_OFFSETS: usize = 80;
#[cfg(target_pointer_width = "32")]
pub const P_CLASS_BITS: usize = 88;
#[cfg(target_pointer_width = "32")]
pub const P_BYTECODES: usize = 96;
#[cfg(target_pointer_width = "32")]
pub const P_MAX_HEIGHT: usize = 120;
#[cfg(target_pointer_width = "32")]
pub const P_INVOKE: usize = 124;
#[cfg(target_pointer_width = "32")]
pub const P_ROOTS: usize = 212;
#[cfg(target_pointer_width = "32")]
pub const P_BUILTIN: usize = 352;
#[cfg(target_pointer_width = "32")]
pub const P_ENTRY: usize = 444;

pub const ROOTS_N: usize = 35;
pub const BUILTIN_N: usize = 23;
pub const ENTRY_N: usize = 9;
pub const INVOKE_N: usize = 19;

// Object layout (the core's layout.rs).
pub const HEAP_TAG_I: usize = 1;
pub const TAG_MASK: usize = 15;
pub const FINALIZER_BIT: usize = 4;
pub const CID_SHIFT: usize = 5;
pub const ARRAY_T: usize = 0;
pub const STRING_T: usize = 1;
pub const INSTANCE_T: usize = 2;
pub const ODDBALL_T: usize = 3;
pub const DOUBLE_T: usize = 4;
pub const BYTE_ARRAY_T: usize = 5;
pub const LARGE_INTEGER_T: usize = 6;
pub const TASK_T: usize = 8;
#[cfg(target_pointer_width = "64")]
pub const BA_CONTENT: usize = 16;
#[cfg(target_pointer_width = "32")]
pub const BA_CONTENT: usize = 8;
pub const BA_EXT_ADDRESS_W: usize = 2;
pub const BA_EXT_TAG_W: usize = 3;
pub const RAW_TAG: usize = 0;
#[cfg(target_pointer_width = "64")]
pub const STR_LENGTH: usize = 12;
#[cfg(target_pointer_width = "64")]
pub const STR_CONTENT: usize = 16;
#[cfg(target_pointer_width = "32")]
pub const STR_LENGTH: usize = 6;
#[cfg(target_pointer_width = "32")]
pub const STR_CONTENT: usize = 8;
pub const STR_SENTINEL: usize = 65535;
pub const STR_EXT_LENGTH_W: usize = 2;
pub const STR_EXT_ADDRESS_W: usize = 3;

// The method-table literal (format note 21): "TMT2", the record count, the
// bytecodes' length, a reserved word, then the records.
pub const TABLE_MARKER: u32 = 0x32544d54;
pub const TABLE_HEADER: usize = 16;

// Roots and builtin class ids the checks name (program.h order).
pub const ROOT_NULL_I: usize = 0;
pub const ROOT_TRUE_I: usize = 1;
pub const ROOT_FALSE_I: usize = 2;
pub const ROOT_EMPTY_ARRAY_I: usize = 3;
pub const ROOT_OOM_I: usize = 4;
pub const ROOT_FIRST_STRING_I: usize = 5;
pub const BUILTIN_NULL_I: usize = 12;
pub const BUILTIN_TRUE_I: usize = 13;
pub const BUILTIN_FALSE_I: usize = 14;
pub const BUILTIN_EXCEPTION_I: usize = 22;

// ---------------------------------------------------------------------------
// Little-endian reads of the bytes (0 outside them).

pub open spec fn by(s: Seq<u8>, o: int) -> u8 {
    if 0 <= o < s.len() { s[o] } else { 0 }
}

pub open spec fn le16(s: Seq<u8>, o: int) -> u16 {
    (by(s, o) as u16) | ((by(s, o + 1) as u16) << 8u16)
}

pub open spec fn le32(s: Seq<u8>, o: int) -> u32 {
    (le16(s, o) as u32) | ((le16(s, o + 2) as u32) << 16u32)
}

pub open spec fn le64(s: Seq<u8>, o: int) -> u64 {
    (le32(s, o) as u64) | ((le32(s, o + 4) as u64) << 32u64)
}

#[cfg(target_pointer_width = "64")]
pub open spec fn lew(s: Seq<u8>, o: int) -> usize {
    le64(s, o) as usize
}

#[cfg(target_pointer_width = "32")]
pub open spec fn lew(s: Seq<u8>, o: int) -> usize {
    le32(s, o) as usize
}

pub open spec fn le16s(s: Seq<u8>, o: int, n: int) -> Seq<u16> {
    Seq::new(n as nat, |i: int| le16(s, o + 2 * i))
}

pub open spec fn le32s(s: Seq<u8>, o: int, n: int) -> Seq<u32> {
    Seq::new(n as nat, |i: int| le32(s, o + 4 * i))
}

pub open spec fn lei32s(s: Seq<u8>, o: int, n: int) -> Seq<i32> {
    Seq::new(n as nat, |i: int| le32(s, o + 4 * i) as i32)
}

pub open spec fn lews(s: Seq<u8>, o: int, n: int) -> Seq<usize> {
    Seq::new(n as nat, |i: int| lew(s, o + WS * i))
}

#[inline(always)]
pub fn x_le16(s: &[u8], o: usize) -> (r: u16)
    requires o + 2 <= s@.len(),
    ensures r == le16(s@, o as int),
{
    let _n = s.len();
    (ix(s, o) as u16) | ((ix(s, o + 1) as u16) << 8u16)
}

#[inline(always)]
pub fn x_le32(s: &[u8], o: usize) -> (r: u32)
    requires o + 4 <= s@.len(),
    ensures r == le32(s@, o as int),
{
    let _n = s.len();
    (x_le16(s, o) as u32) | ((x_le16(s, o + 2) as u32) << 16u32)
}

#[inline(always)]
pub fn x_le64(s: &[u8], o: usize) -> (r: u64)
    requires o + 8 <= s@.len(),
    ensures r == le64(s@, o as int),
{
    let _n = s.len();
    (x_le32(s, o) as u64) | ((x_le32(s, o + 4) as u64) << 32u64)
}

#[cfg(target_pointer_width = "64")]
#[inline(always)]
pub fn x_lew(s: &[u8], o: usize) -> (r: usize)
    requires o + WS <= s@.len(),
    ensures r == lew(s@, o as int),
{
    x_le64(s, o) as usize
}

#[cfg(target_pointer_width = "32")]
#[inline(always)]
pub fn x_lew(s: &[u8], o: usize) -> (r: usize)
    requires o + WS <= s@.len(),
    ensures r == lew(s@, o as int),
{
    x_le32(s, o) as usize
}

// ---------------------------------------------------------------------------
// Typed views (TRUSTED: the target is little endian, and a slice of bytes
// at an address aligned for `T` is an array of `T` with the little-endian
// values of its bytes). Each checks the alignment and the bounds itself.

#[verifier::external_body]
pub fn cast_u16<'a>(s: &'a [u8], off: usize, n: usize) -> (r: Option<&'a [u16]>)
    ensures r matches Some(t) ==> off + 2 * n <= s@.len() && t@ == le16s(s@, off as int, n as int),
{
    if n == 0 { return Some(&[]); }
    let size = match n.checked_mul(2) { Some(x) => x, None => return None };
    if off > s.len() || size > s.len() - off { return None; }
    let p = s.as_ptr().wrapping_add(off);
    if (p as usize) % 2 != 0 { return None; }
    // SAFETY: `p[0..2n)` lies in `s` and is 2-aligned; u16 has no invalid
    // values.
    Some(unsafe { core::slice::from_raw_parts(p as *const u16, n) })
}

#[verifier::external_body]
pub fn cast_u32<'a>(s: &'a [u8], off: usize, n: usize) -> (r: Option<&'a [u32]>)
    ensures r matches Some(t) ==> off + 4 * n <= s@.len() && t@ == le32s(s@, off as int, n as int),
{
    if n == 0 { return Some(&[]); }
    let size = match n.checked_mul(4) { Some(x) => x, None => return None };
    if off > s.len() || size > s.len() - off { return None; }
    let p = s.as_ptr().wrapping_add(off);
    if (p as usize) % 4 != 0 { return None; }
    // SAFETY: `p[0..4n)` lies in `s` and is 4-aligned.
    Some(unsafe { core::slice::from_raw_parts(p as *const u32, n) })
}

#[verifier::external_body]
pub fn cast_i32<'a>(s: &'a [u8], off: usize, n: usize) -> (r: Option<&'a [i32]>)
    ensures r matches Some(t) ==> off + 4 * n <= s@.len() && t@ == lei32s(s@, off as int, n as int),
{
    if n == 0 { return Some(&[]); }
    let size = match n.checked_mul(4) { Some(x) => x, None => return None };
    if off > s.len() || size > s.len() - off { return None; }
    let p = s.as_ptr().wrapping_add(off);
    if (p as usize) % 4 != 0 { return None; }
    // SAFETY: `p[0..4n)` lies in `s` and is 4-aligned.
    Some(unsafe { core::slice::from_raw_parts(p as *const i32, n) })
}

#[verifier::external_body]
pub fn cast_usize<'a>(s: &'a [u8], off: usize, n: usize) -> (r: Option<&'a [usize]>)
    ensures r matches Some(t) ==> off + WS * n <= s@.len() && t@ == lews(s@, off as int, n as int),
{
    if n == 0 { return Some(&[]); }
    let size = match n.checked_mul(core::mem::size_of::<usize>()) { Some(x) => x, None => return None };
    if off > s.len() || size > s.len() - off { return None; }
    let p = s.as_ptr().wrapping_add(off);
    if (p as usize) % core::mem::align_of::<usize>() != 0 { return None; }
    // SAFETY: `p[0..WS n)` lies in `s` and is aligned for usize.
    Some(unsafe { core::slice::from_raw_parts(p as *const usize, n) })
}

// ---------------------------------------------------------------------------
// The layout: where the tables are.

/// A table: its byte offset in `s` and its element count.
#[derive(Clone, Copy)]
pub struct Region {
    pub off: usize,
    pub n: usize,
}

#[derive(Clone, Copy)]
pub struct Layout {
    pub globals: Region,
    /// The literals of the abstract program: all but the last (the
    /// method-table literal).
    pub literals: Region,
    pub dispatch: Region,
    pub class_check_ids: Region,
    pub interface_check_offsets: Region,
    pub class_bits: Region,
    pub bytecodes: Region,
    /// The method records (in the method-table literal's content).
    pub records: Region,
    pub max_height: usize,
    /// The tagged address of the method-table literal.
    pub table_literal: usize,
}

/// Field `f` (an offset of the `Program` object) in `s`.
pub open spec fn fo(f: usize) -> int {
    f - IMAGE_HEADER
}

/// The table at address `p` of `n` elements of `size` bytes, `align`-aligned
/// (`start` is word-aligned): inside `s`, at offset `p - start`. An empty
/// table is never read: any address, offset 0.
pub open spec fn region_of(start: usize, len: int, p: usize, n: int, size: int, align: int) -> Option<Region> {
    if n == 0 {
        Some(Region { off: 0, n: 0 })
    } else if n < 0 || p < start || (p - start) % align != 0 || (p - start) + n * size > len {
        None
    } else {
        Some(Region { off: (p - start) as usize, n: n as usize })
    }
}

/// The largest non-negative signed word.
pub const SMAX: usize = usize::MAX / 2;

pub proof fn lemma_smax()
    ensures SMAX >= 0x7fff_ffff, SMAX < usize::MAX,
{
}

/// A word length (`word`): negative if the sign bit is set (`-1` stands
/// for every negative value: they are all rejected).
pub open spec fn slen(w: usize) -> int {
    if w <= SMAX { w as int } else { -1 }
}

/// An `int` length.
pub open spec fn slen32(v: u32) -> int {
    if v < 0x8000_0000 { v as int } else { -1 }
}

/// A `List<T>` field (data pointer, word length).
pub open spec fn list_of(start: usize, s: Seq<u8>, f: usize, size: int, align: int) -> Option<Region> {
    region_of(start, s.len() as int, lew(s, fo(f)), slen(lew(s, fo(f) + WS)), size, align)
}

/// A `Table<Object*>` field (array pointer, int length).
pub open spec fn otable_of(start: usize, s: Seq<u8>, f: usize, flen: usize) -> Option<Region> {
    region_of(start, s.len() as int, lew(s, fo(f)), slen32(le32(s, fo(flen))), WS as int, WS as int)
}

/// The content of the byte array at tagged address `w` (its offset in `s`
/// and length), if it is a byte array inside `s` whose content is inside
/// `s`: internal (a non-negative length word), or external raw bytes at a
/// nonzero address (length word `-1 - length`, i.e. `usize::MAX - length`).
pub open spec fn ba_content(start: usize, s: Seq<u8>, w: usize) -> Option<(int, int)> {
    let o = w - HEAP_TAG_I - start;
    let h = lew(s, o);
    let raw = lew(s, o + WS);
    if w & 3 != 1 || w < HEAP_TAG_I || w - HEAP_TAG_I < start || o % WS as int != 0 || o + 2 * WS > s.len()
        || h & 1 != 0 || (h >> 1usize) & TAG_MASK != BYTE_ARRAY_T {
        None
    } else if raw <= SMAX {
        if o + BA_CONTENT + raw > s.len() { None } else { Some((o + BA_CONTENT, raw as int)) }
    } else {
        let addr = lew(s, o + BA_EXT_ADDRESS_W * WS);
        let len = usize::MAX - raw;
        if o + 4 * WS > s.len() || lew(s, o + BA_EXT_TAG_W * WS) != RAW_TAG || addr == 0
            || addr < start || (addr - start) + len > s.len() {
            None
        } else {
            Some((addr - start, len))
        }
    }
}

/// The method records in the method-table literal `w`, for bytecodes of
/// length `code_n`.
pub open spec fn records_of(start: usize, s: Seq<u8>, w: usize, code_n: int) -> Option<Region> {
    match ba_content(start, s, w) {
        None => None,
        Some((co, cl)) => {
            let count = le32(s, co + 4) as int;
            if co % 4 != 0 || cl < TABLE_HEADER || le32(s, co) != TABLE_MARKER
                || le32(s, co + 8) as int != code_n || count < 1 || count >= 0x100_0000
                || cl != TABLE_HEADER + 4 * count {
                None
            } else {
                Some(Region { off: (co + TABLE_HEADER) as usize, n: count as usize })
            }
        }
    }
}

/// Where the tables of the image `s` at address `start` are, if they are
/// all inside it and aligned.
pub open spec fn layout_of(start: usize, s: Seq<u8>) -> Option<Layout> {
    if start % WS != 0 || start + s.len() > usize::MAX || s.len() < PROGRAM_SIZE - IMAGE_HEADER {
        None
    } else {
        let gv = otable_of(start, s, P_GLOBALS_ARRAY, P_GLOBALS_LENGTH);
        let lt = otable_of(start, s, P_LITERALS_ARRAY, P_LITERALS_LENGTH);
        let di = list_of(start, s, P_DISPATCH, 4, 4);
        let cc = list_of(start, s, P_CLASS_CHECK_IDS, 2, 2);
        let io = list_of(start, s, P_INTERFACE_CHECK_OFFSETS, 2, 2);
        let cb = list_of(start, s, P_CLASS_BITS, 2, 2);
        let bc = list_of(start, s, P_BYTECODES, 1, 2);
        let mh = lew(s, fo(P_MAX_HEIGHT));
        if gv is None || lt is None || di is None || cc is None || io is None || cb is None || bc is None
            || mh >= 0x1_0000 || lt->0.n < 1 || bc->0.n >= 0x1000_0000 {
            None
        } else {
            let tl = lew(s, lt->0.off + WS * (lt->0.n - 1));
            match records_of(start, s, tl, bc->0.n as int) {
                None => None,
                Some(recs) => Some(Layout {
                    globals: gv->0,
                    literals: Region { off: lt->0.off, n: (lt->0.n - 1) as usize },
                    dispatch: di->0,
                    class_check_ids: cc->0,
                    interface_check_offsets: io->0,
                    class_bits: cb->0,
                    bytecodes: bc->0,
                    records: recs,
                    max_height: mh,
                    table_literal: tl,
                }),
            }
        }
    }
}

/// `region_of`.
/// `region_of` for a non-negative length (`neg`: the length is negative).
fn x_region(start: usize, len: usize, p: usize, n: usize, neg: bool, size: usize, align: usize) -> (r: Option<Region>)
    requires 1 <= size <= 8, 1 <= align <= 8, n <= SMAX,
    ensures r == region_of(start, len as int, p, if neg { -1 } else { n as int }, size as int, align as int),
{
    if neg {
        return None;
    }
    if n == 0 {
        return Some(Region { off: 0, n: 0 });
    }
    if p < start {
        return None;
    }
    let off = p - start;
    if off % align != 0 || off > len {
        return None;
    }
    let room = (len - off) as u128;
    proof {
        assert((n as int) * (size as int) <= 8 * (usize::MAX as int)) by (nonlinear_arith)
            requires 1 <= size <= 8, n <= usize::MAX;
    }
    let need = (n as u128) * (size as u128);
    if need > room {
        return None;
    }
    Some(Region { off, n })
}

fn x_list(start: usize, s: &[u8], f: usize, size: usize, align: usize) -> (r: Option<Region>)
    requires
        1 <= size <= 8, 1 <= align <= 8,
        IMAGE_HEADER <= f, f - IMAGE_HEADER + 2 * WS <= s@.len(),
    ensures r == list_of(start, s@, f, size as int, align as int),
{
    let o = f - IMAGE_HEADER;
    let p = x_lew(s, o);
    let n = x_lew(s, o + WS);
    if n > SMAX {
        return None;
    }
    x_region(start, s.len(), p, n, false, size, align)
}

fn x_otable(start: usize, s: &[u8], f: usize, flen: usize) -> (r: Option<Region>)
    requires
        IMAGE_HEADER <= f, f - IMAGE_HEADER + WS <= s@.len(),
        IMAGE_HEADER <= flen, flen - IMAGE_HEADER + 4 <= s@.len(),
    ensures r == otable_of(start, s@, f, flen),
{
    let p = x_lew(s, f - IMAGE_HEADER);
    let n = x_le32(s, flen - IMAGE_HEADER);
    if n >= 0x8000_0000 {
        return None;
    }
    proof { lemma_smax(); }
    x_region(start, s.len(), p, n as usize, false, WS, WS)
}

/// `ba_content`.
pub fn x_ba_content(start: usize, s: &[u8], w: usize) -> (r: Option<(usize, usize)>)
    requires start + s@.len() <= usize::MAX,
    ensures
        r matches Some((o, l)) ==> ba_content(start, s@, w) == Some((o as int, l as int)) && o + l <= s@.len(),
        r is None ==> ba_content(start, s@, w) is None,
{
    if w & 3 != 1 || w < HEAP_TAG_I || w - HEAP_TAG_I < start {
        return None;
    }
    let o = w - HEAP_TAG_I - start;
    if o % WS != 0 || o > s.len() || s.len() - o < 2 * WS {
        return None;
    }
    let h = x_lew(s, o);
    if h & 1 != 0 || (h >> 1usize) & TAG_MASK != BYTE_ARRAY_T {
        return None;
    }
    let raw = x_lew(s, o + WS);
    if raw <= SMAX {
        if s.len() - o < BA_CONTENT || raw > s.len() - o - BA_CONTENT {
            return None;
        }
        Some((o + BA_CONTENT, raw))
    } else {
        if s.len() - o < 4 * WS {
            return None;
        }
        let addr = x_lew(s, o + BA_EXT_ADDRESS_W * WS);
        if x_lew(s, o + BA_EXT_TAG_W * WS) != RAW_TAG || addr == 0 || addr < start {
            return None;
        }
        let len = usize::MAX - raw;
        let co = addr - start;
        if co > s.len() || len > s.len() - co {
            return None;
        }
        Some((co, len))
    }
}

fn x_records(start: usize, s: &[u8], w: usize, code_n: usize) -> (r: Option<Region>)
    requires start + s@.len() <= usize::MAX,
    ensures r == records_of(start, s@, w, code_n as int),
{
    match x_ba_content(start, s, w) {
        None => None,
        Some((co, cl)) => {
            if co % 4 != 0 || cl < TABLE_HEADER {
                return None;
            }
            let count = x_le32(s, co + 4) as usize;
            if x_le32(s, co) != TABLE_MARKER || x_le32(s, co + 8) as usize != code_n
                || count < 1 || count >= 0x100_0000 || cl != TABLE_HEADER + 4 * count {
                return None;
            }
            Some(Region { off: co + TABLE_HEADER, n: count })
        }
    }
}

/// `layout_of`: the tables of the image.
pub fn x_layout(start: usize, s: &[u8]) -> (r: Option<Layout>)
    ensures r == layout_of(start, s@),
{
    if start % WS != 0 || s.len() > usize::MAX - start || s.len() < PROGRAM_SIZE - IMAGE_HEADER {
        return None;
    }
    let gv = x_otable(start, s, P_GLOBALS_ARRAY, P_GLOBALS_LENGTH);
    let lt = x_otable(start, s, P_LITERALS_ARRAY, P_LITERALS_LENGTH);
    let di = x_list(start, s, P_DISPATCH, 4, 4);
    let cc = x_list(start, s, P_CLASS_CHECK_IDS, 2, 2);
    let io = x_list(start, s, P_INTERFACE_CHECK_OFFSETS, 2, 2);
    let cb = x_list(start, s, P_CLASS_BITS, 2, 2);
    let bc = x_list(start, s, P_BYTECODES, 1, 2);
    let mh = x_lew(s, P_MAX_HEIGHT - IMAGE_HEADER);
    match (gv, lt, di, cc, io, cb, bc) {
        (Some(gv), Some(lt), Some(di), Some(cc), Some(io), Some(cb), Some(bc)) => {
            if mh >= 0x1_0000 || lt.n < 1 || bc.n >= 0x1000_0000 {
                return None;
            }
            proof {
                assert(lt.off + WS * lt.n <= s@.len()) by (nonlinear_arith)
                    requires lt.off + lt.n * WS <= s@.len();
                assert(lt.off + WS * (lt.n - 1) + WS <= s@.len()) by (nonlinear_arith)
                    requires lt.off + WS * lt.n <= s@.len(), lt.n >= 1;
            }
            let tl = x_lew(s, lt.off + WS * (lt.n - 1));
            match x_records(start, s, tl, bc.n) {
                None => None,
                Some(recs) => Some(Layout {
                    globals: gv,
                    literals: Region { off: lt.off, n: lt.n - 1 },
                    dispatch: di,
                    class_check_ids: cc,
                    interface_check_offsets: io,
                    class_bits: cb,
                    bytecodes: bc,
                    records: recs,
                    max_height: mh,
                    table_literal: tl,
                }),
            }
        }
        _ => None,
    }
}

/// The bytecodes alone lie inside the image (so that the VM can tell an
/// image of another format from a malformed one when `layout_of` fails).
pub open spec fn bytecodes_in(start: usize, s: Seq<u8>) -> bool {
    &&& start % WS == 0
    &&& start + s.len() <= usize::MAX
    &&& s.len() >= PROGRAM_SIZE - IMAGE_HEADER
    &&& list_of(start, s, P_BYTECODES, 1, 2) is Some
}

pub fn x_bytecodes_in(start: usize, s: &[u8]) -> (r: bool)
    ensures r == bytecodes_in(start, s@),
{
    if start % WS != 0 || s.len() > usize::MAX - start || s.len() < PROGRAM_SIZE - IMAGE_HEADER {
        return false;
    }
    x_list(start, s, P_BYTECODES, 1, 2).is_some()
}

/// What the tables' offsets of a layout guarantee.
pub open spec fn layout_bounds(start: usize, s: Seq<u8>, l: Layout) -> bool {
    &&& start % WS == 0
    &&& start + s.len() <= usize::MAX
    &&& s.len() >= PROGRAM_SIZE - IMAGE_HEADER
    &&& l.globals.off + WS * l.globals.n <= s.len()
    &&& l.literals.off + WS * l.literals.n <= s.len()
    &&& l.dispatch.off + 4 * l.dispatch.n <= s.len()
    &&& l.class_check_ids.off + 2 * l.class_check_ids.n <= s.len()
    &&& l.interface_check_offsets.off + 2 * l.interface_check_offsets.n <= s.len()
    &&& l.class_bits.off + 2 * l.class_bits.n <= s.len()
    &&& l.bytecodes.off + l.bytecodes.n <= s.len()
    &&& l.bytecodes.off % 2 == 0
    &&& l.bytecodes.n < 0x1000_0000
    &&& l.records.off + 4 * l.records.n <= s.len()
    &&& 1 <= l.records.n < 0x100_0000
    &&& l.max_height < 0x1_0000
}

pub proof fn lemma_region(start: usize, len: int, p: usize, n: int, size: int, align: int)
    requires region_of(start, len, p, n, size, align) is Some, size >= 1, align >= 1, n <= SMAX,
    ensures ({
        let r = region_of(start, len, p, n, size, align)->0;
        &&& r.off + size * r.n <= len || r.n == 0
        &&& (r.off as int) % align == 0
        &&& r.n == n
    }),
{
    let r = region_of(start, len, p, n, size, align)->0;
    lemma_smax();
    if n != 0 {
        assert(n > 0 && p >= start);
        assert(r.off == p - start);
        assert(r.n == n);
        assert(size * n == n * size) by (nonlinear_arith);
        assert(r.off + size * r.n <= len);
        assert((r.off as int) % align == 0);
    } else {
        assert(r.n == 0 && r.off == 0);
        assert((r.off as int) % align == 0) by (nonlinear_arith) requires r.off == 0, align >= 1;
    }
}

pub proof fn lemma_layout_bounds(start: usize, s: Seq<u8>)
    requires layout_of(start, s) is Some,
    ensures layout_bounds(start, s, layout_of(start, s)->0),
{
    let l = layout_of(start, s)->0;
    let len = s.len() as int;
    lemma_smax();
    lemma_region(start, len, lew(s, fo(P_GLOBALS_ARRAY)), slen32(le32(s, fo(P_GLOBALS_LENGTH))), WS as int, WS as int);
    lemma_region(start, len, lew(s, fo(P_LITERALS_ARRAY)), slen32(le32(s, fo(P_LITERALS_LENGTH))), WS as int, WS as int);
    lemma_region(start, len, lew(s, fo(P_DISPATCH)), slen(lew(s, fo(P_DISPATCH) + WS)), 4, 4);
    lemma_region(start, len, lew(s, fo(P_CLASS_CHECK_IDS)), slen(lew(s, fo(P_CLASS_CHECK_IDS) + WS)), 2, 2);
    lemma_region(start, len, lew(s, fo(P_INTERFACE_CHECK_OFFSETS)), slen(lew(s, fo(P_INTERFACE_CHECK_OFFSETS) + WS)), 2, 2);
    lemma_region(start, len, lew(s, fo(P_CLASS_BITS)), slen(lew(s, fo(P_CLASS_BITS) + WS)), 2, 2);
    lemma_region(start, len, lew(s, fo(P_BYTECODES)), slen(lew(s, fo(P_BYTECODES) + WS)), 1, 2);
    let lt = otable_of(start, s, P_LITERALS_ARRAY, P_LITERALS_LENGTH)->0;
    assert(l.literals.off + WS * l.literals.n <= s.len()) by (nonlinear_arith)
        requires lt.off + WS * lt.n <= s.len() || lt.n == 0, l.literals.n == lt.n - 1, l.literals.off == lt.off, lt.n >= 1;
    let tl = l.table_literal;
    let (co, cl) = ba_content(start, s, tl)->0;
    assert(l.records.off + 4 * l.records.n <= s.len());
}

// ---------------------------------------------------------------------------
// Values and objects.

/// The value of a smi word (an arithmetic shift).
pub open spec fn smi_of(w: usize) -> i64 {
    ((w as isize) >> 1usize) as i64
}

#[inline(always)]
pub fn x_smi_of(w: usize) -> (r: i64)
    ensures r == smi_of(w),
{
    ((w as isize) >> 1usize) as i64
}

/// Word `w` is the value `v` when the objects have the tagged addresses
/// `addrs`: a smi, or the reference to an object.
pub open spec fn val_of(addrs: Seq<usize>, w: usize, v: Value) -> bool {
    match v {
        Value::Smi(i) => w & 1 == 0 && i == smi_of(w),
        Value::Obj(j) => (j as int) < addrs.len() && addrs[j as int] == w,
        _ => false,
    }
}

/// The words `n` words from offset `o` are the values `vs`.
pub open spec fn vals_at(addrs: Seq<usize>, s: Seq<u8>, o: int, vs: Seq<Value>) -> bool {
    forall|i: int| 0 <= i < vs.len() ==> #[trigger] val_of(addrs, lew(s, o + WS * i), vs[i])
}

/// `q2` extends `q`.
pub open spec fn extends(q: Seq<usize>, q2: Seq<usize>) -> bool {
    q.len() <= q2.len() && q2.subrange(0, q.len() as int) == q
}

pub proof fn lemma_val_mono(q: Seq<usize>, q2: Seq<usize>, w: usize, v: Value)
    requires val_of(q, w, v), extends(q, q2),
    ensures val_of(q2, w, v),
{
    if let Value::Obj(j) = v {
        assert(q2.subrange(0, q.len() as int)[j as int] == q2[j as int]);
    }
}

pub proof fn lemma_vals_mono(q: Seq<usize>, q2: Seq<usize>, s: Seq<u8>, o: int, vs: Seq<Value>)
    requires vals_at(q, s, o, vs), extends(q, q2),
    ensures vals_at(q2, s, o, vs),
{
    assert forall|i: int| 0 <= i < vs.len() implies #[trigger] val_of(q2, lew(s, o + WS * i), vs[i]) by {
        lemma_val_mono(q, q2, lew(s, o + WS * i), vs[i]);
    }
}

pub proof fn lemma_extends_trans(q: Seq<usize>, q2: Seq<usize>, q3: Seq<usize>)
    requires extends(q, q2), extends(q2, q3),
    ensures extends(q, q3),
{
    assert(q3.subrange(0, q.len() as int) =~= q3.subrange(0, q2.len() as int).subrange(0, q.len() as int));
}

/// The value of a header word: the smi of the class id, the finalizer bit
/// and the class tag.
pub open spec fn hval(h: usize) -> isize {
    (h as isize) >> 1usize
}

/// A string's length half word at byte `o` (32 bits on 64-bit targets, 16
/// on 32-bit ones).
#[cfg(target_pointer_width = "64")]
pub open spec fn half(s: Seq<u8>, o: int) -> int {
    le32(s, o) as int
}

#[cfg(target_pointer_width = "32")]
pub open spec fn half(s: Seq<u8>, o: int) -> int {
    le16(s, o) as int
}

#[cfg(target_pointer_width = "64")]
fn x_half(s: &[u8], o: usize) -> (r: usize)
    requires o + 4 <= s@.len(),
    ensures r as int == half(s@, o as int),
{
    x_le32(s, o) as usize
}

#[cfg(target_pointer_width = "32")]
fn x_half(s: &[u8], o: usize) -> (r: usize)
    requires o + 2 <= s@.len(),
    ensures r as int == half(s@, o as int),
{
    x_le16(s, o) as usize
}

#[cfg(target_pointer_width = "64")]
pub const HALF_SIZE: usize = 4;
#[cfg(target_pointer_width = "32")]
pub const HALF_SIZE: usize = 2;

/// The content of the string at offset `o` (offset and length in `s`),
/// whose terminating zero byte is inside `s`: internal, or external.
pub open spec fn str_content(start: usize, s: Seq<u8>, o: int) -> Option<(int, int)> {
    let lh = half(s, o + STR_LENGTH);
    if o + STR_LENGTH + HALF_SIZE > s.len() {
        None
    } else if lh != STR_SENTINEL {
        let co = o + STR_CONTENT;
        if co + lh + 1 > s.len() || by(s, co + lh) != 0 { None } else { Some((co, lh)) }
    } else {
        let len = lew(s, o + STR_EXT_LENGTH_W * WS) as int;
        let addr = lew(s, o + STR_EXT_ADDRESS_W * WS);
        if o + 4 * WS > s.len() || addr < start || (addr - start) + len + 1 > s.len()
            || by(s, (addr - start) + len) != 0 {
            None
        } else {
            Some((addr - start, len))
        }
    }
}

/// The body of an object with class bits `bits` and tag `tag` at offset
/// `o`.
pub open spec fn body_at(start: usize, s: Seq<u8>, bits: u16, addrs: Seq<usize>, o: int, tag: usize, b: Body) -> bool {
    if tag == INSTANCE_T || tag == TASK_T {
        let n = ((bits >> 5u16) & 0x7ffu16) as int;
        &&& n >= 1
        &&& o + WS * n <= s.len()
        &&& match b {
            Body::Instance(f) => f.len() == n - 1 && vals_at(addrs, s, o + WS, f),
            _ => false,
        }
    } else if tag == ARRAY_T {
        let n = lew(s, o + WS) as int;
        &&& o + WS * (2 + n) <= s.len()
        &&& match b {
            Body::Array(e) => e.len() == n && vals_at(addrs, s, o + 2 * WS, e),
            _ => false,
        }
    } else if tag == BYTE_ARRAY_T {
        match ba_content(start, s, (start + o + HEAP_TAG_I) as usize) {
            Some((co, cl)) => b == Body::Bytes(s.subrange(co, co + cl)),
            None => false,
        }
    } else if tag == STRING_T {
        match str_content(start, s, o) {
            Some((co, cl)) => b == Body::Str(s.subrange(co, co + cl)),
            None => false,
        }
    } else if tag == DOUBLE_T {
        o + WS + 8 <= s.len() && b == Body::Double(le64(s, o + WS))
    } else if tag == LARGE_INTEGER_T {
        o + WS + 8 <= s.len() && b == Body::LargeInt(le64(s, o + WS) as i64)
    } else if tag == ODDBALL_T {
        b == Body::Oddball
    } else {
        false
    }
}

/// The offset of the object at tagged address `a`, if it is a word of `s`.
pub open spec fn addr_ok(start: usize, n: int, a: usize) -> bool {
    &&& a & 3 == 1
    &&& a >= start + HEAP_TAG_I
    &&& (a - HEAP_TAG_I - start) % WS as int == 0
    &&& a - HEAP_TAG_I - start + WS <= n
}

pub open spec fn off_of(start: usize, a: usize) -> int {
    a - HEAP_TAG_I - start
}

/// The object at tagged address `a` of the image is `o` (read only), its
/// references under the addresses `addrs`: the header is a smi without the
/// finalizer bit, its class exists and has its tag, and the body is the
/// class's or the length's (as the core's heap model reads the same
/// memory: `view::word_val`, `str_ok`, `ba_ok`).
#[verifier::opaque]
pub open spec fn obj_at(start: usize, s: Seq<u8>, cb: Seq<u16>, addrs: Seq<usize>, a: usize, o: HeapObj) -> bool {
    let off = off_of(start, a);
    let h = lew(s, off);
    let cid = (hval(h) >> 5usize) as int;
    let tag = (hval(h) as usize) & TAG_MASK;
    &&& addr_ok(start, s.len() as int, a)
    &&& h & 1 == 0
    &&& (hval(h) >> 4usize) & 1 == 0
    &&& 0 <= cid < cb.len()
    &&& o.class_id as int == cid
    &&& (cb[cid] as usize) & TAG_MASK == tag
    &&& o.ro
    &&& body_at(start, s, cb[cid], addrs, off, tag, o.body)
}

pub proof fn lemma_obj_mono(start: usize, s: Seq<u8>, cb: Seq<u16>, q: Seq<usize>, q2: Seq<usize>, a: usize, o: HeapObj)
    requires obj_at(start, s, cb, q, a, o), extends(q, q2),
    ensures obj_at(start, s, cb, q2, a, o),
{
    reveal(obj_at);
    let off = off_of(start, a);
    match o.body {
        Body::Instance(f) => { lemma_vals_mono(q, q2, s, off + WS, f); },
        Body::Array(e) => { lemma_vals_mono(q, q2, s, off + 2 * WS, e); },
        _ => {},
    }
}

/// What the header says about an object (`obj_at`): its class id, and its
/// kind from the tag (an array with the length in its length word).
pub proof fn lemma_obj_header(start: usize, s: Seq<u8>, cb: Seq<u16>, q: Seq<usize>, a: usize, o: HeapObj)
    requires obj_at(start, s, cb, q, a, o),
    ensures ({
        let off = off_of(start, a);
        let h = lew(s, off);
        let cid = (hval(h) >> 5usize) as int;
        let tag = (hval(h) as usize) & TAG_MASK;
        &&& o.class_id as int == cid
        &&& 0 <= cid < cb.len()
        &&& (cb[cid] as usize) & TAG_MASK == tag
        &&& o.ro
        &&& addr_ok(start, s.len() as int, a)
        &&& tag == ODDBALL_T ==> o.body is Oddball
        &&& tag == STRING_T ==> o.body is Str
        &&& tag == INSTANCE_T ==> o.body is Instance
        &&& tag == ARRAY_T ==> off + 2 * WS <= s.len() && o.body is Array && o.body->Array_0.len() == lew(s, off + WS)
    }),
{
    reveal(obj_at);
    let off = off_of(start, a);
    let h = lew(s, off);
    let tag = (hval(h) as usize) & TAG_MASK;
    if tag == ARRAY_T {
        assert(off + WS * (2 + lew(s, off + WS)) <= s.len());
        assert(off + 2 * WS <= s.len()) by (nonlinear_arith)
            requires off + WS * (2 + lew(s, off + WS)) <= s.len(), WS >= 1, lew(s, off + WS) >= 0;
    }
    if tag == STRING_T {
        assert(str_content(start, s, off) is Some);
    }
}

// ---------------------------------------------------------------------------
// The conversion state: the objects found so far (tagged addresses, in id
// order, breadth first from the roots, globals and literals), a bitmap of
// their first words (an address is never queued twice), and a hash table
// from address to id for the first `MAX_PLACED` ids (used only to find ids;
// every hit is checked against the queue, so its correctness is not needed;
// a miss falls back to a scan of the ids the table does not hold).

pub struct Conv {
    pub queue: Vec<usize>,
    /// The coverage bitmap: one bit per word of the image, set for every
    /// word of a marked region (a table, an object, an external content).
    pub seen: Vec<u8>,
    /// The hash table: `id + 1` per used slot (open addressing), for the
    /// ids below `used`.
    pub slots: Vec<u16>,
    pub used: usize,
    /// The marked regions (word ranges), in order: the tables, then each
    /// object's own words and its external content.
    pub regs: Ghost<Seq<(int, int)>>,
}

/// Word `k` is in the word range `r`.
pub open spec fn in_reg(r: (int, int), k: int) -> bool {
    r.0 <= k < r.1
}

/// The word ranges `r1` and `r2` do not overlap (an empty one overlaps
/// nothing).
pub open spec fn disjoint(r1: (int, int), r2: (int, int)) -> bool {
    r1.1 <= r1.0 || r2.1 <= r2.0 || r1.1 <= r2.0 || r2.1 <= r1.0
}

/// The most objects a program heap may have (the heap check's bound).
pub const MAX_OBJECTS: usize = 0x1fff_ffff;

/// The hash table's largest size: 1,536 two-byte slots, 3 KB, so that it
/// fits one 4 KB heap page with the allocator's overhead (as one table of
/// 4-byte slots doubling with the objects, it was 4 KB from 385 objects
/// on: two adjacent pages on a device).
pub const MAX_SLOTS: usize = 1536;
/// The most ids the hash table holds (3/4 of `MAX_SLOTS`).
pub const MAX_PLACED: usize = 1152;

pub open spec fn bit(m: Seq<u8>, k: int) -> bool {
    (m[k / 8] >> ((k % 8) as u8)) & 1u8 == 1u8
}

pub open spec fn word_of(start: usize, a: usize) -> int {
    off_of(start, a) / WS as int
}

pub open spec fn conv_ok(start: usize, n: int, c: &Conv) -> bool {
    &&& c.seen@.len() * 8 > n / WS as int
    &&& c.queue@.len() <= MAX_OBJECTS
    &&& forall|i: int| 0 <= i < c.queue@.len() ==> #[trigger] addr_ok(start, n, c.queue@[i])
    &&& forall|i: int| 0 <= i < c.queue@.len() ==> #[trigger] bit(c.seen@, word_of(start, c.queue@[i]))
    &&& forall|i: int, j: int| 0 <= i < c.queue@.len() && 0 <= j < c.queue@.len() && i != j
            ==> #[trigger] c.queue@[i] != #[trigger] c.queue@[j]
    // Every word of a marked region is marked, and the marked regions do
    // not overlap.
    &&& forall|i: int, k: int| 0 <= i < c.regs@.len() && #[trigger] in_reg(c.regs@[i], k)
            ==> 0 <= k < c.seen@.len() * 8 && bit(c.seen@, k)
    &&& forall|i: int, j: int| 0 <= i < c.regs@.len() && 0 <= j < c.regs@.len() && i != j
            ==> #[trigger] disjoint(c.regs@[i], c.regs@[j])
}

// ---------------------------------------------------------------------------
// Footprints: the words each table and each object occupies. The verifier
// accepts only an image whose footprints do not overlap (`regions_ok`), so
// that the permissions the core derives for the tables (`Table::from_slice`)
// and the heap model's permissions of the program-heap objects are of
// distinct memory.

/// The number of tables with a footprint (`table_fp`).
pub const NT: usize = 11;

/// The words of the bytes `[o, o + n)`.
pub open spec fn wr(o: int, n: int) -> (int, int) {
    if n <= 0 { (0, 0) } else { (o / WS as int, (o + n + WS - 1) / WS as int) }
}

/// The footprint of table `t`: the bytecodes, the method records, the
/// dispatch table, the class bits, class-check ids, interface-check
/// offsets, the literals, the invoke offsets, entry points, builtin ids and
/// roots (the last four inside the `Program` fields).
pub open spec fn table_fp(l: Layout, t: int) -> (int, int) {
    if t == 0 { wr(l.bytecodes.off as int, l.bytecodes.n as int) }
    else if t == 1 { wr(l.records.off as int, 4 * l.records.n) }
    else if t == 2 { wr(l.dispatch.off as int, 4 * l.dispatch.n) }
    else if t == 3 { wr(l.class_bits.off as int, 2 * l.class_bits.n) }
    else if t == 4 { wr(l.class_check_ids.off as int, 2 * l.class_check_ids.n) }
    else if t == 5 { wr(l.interface_check_offsets.off as int, 2 * l.interface_check_offsets.n) }
    else if t == 6 { wr(l.literals.off as int, WS * l.literals.n) }
    else if t == 7 { wr(fo(P_INVOKE), 4 * INVOKE_N) }
    else if t == 8 { wr(fo(P_ENTRY), 4 * ENTRY_N) }
    else if t == 9 { wr(fo(P_BUILTIN), WS * BUILTIN_N) }
    else { wr(fo(P_ROOTS), WS * ROOTS_N) }
}

/// The bytes of the object at `a` from its header on (its own words; an
/// external content is separate).
pub open spec fn main_bytes(start: usize, s: Seq<u8>, cb: Seq<u16>, a: usize) -> int {
    let o = off_of(start, a);
    let h = lew(s, o);
    let cid = (hval(h) >> 5usize) as int;
    let tag = (hval(h) as usize) & TAG_MASK;
    if tag == INSTANCE_T || tag == TASK_T {
        if 0 <= cid < cb.len() { (((cb[cid] >> 5u16) & 0x7ffu16) as int) * WS } else { WS as int }
    } else if tag == ARRAY_T {
        (2 + lew(s, o + WS) as int) * WS
    } else if tag == BYTE_ARRAY_T {
        if lew(s, o + WS) <= SMAX { BA_CONTENT + lew(s, o + WS) as int } else { 4 * WS as int }
    } else if tag == STRING_T {
        if half(s, o + STR_LENGTH) != STR_SENTINEL { STR_CONTENT + half(s, o + STR_LENGTH) + 1 } else { 4 * WS as int }
    } else if tag == DOUBLE_T || tag == LARGE_INTEGER_T {
        WS + 8
    } else {
        WS as int
    }
}

/// The external content of the object at `a` (offset and length; the
/// terminator of a string included), or nothing.
pub open spec fn ext_bytes(start: usize, s: Seq<u8>, a: usize) -> (int, int) {
    let o = off_of(start, a);
    let h = lew(s, o);
    let tag = (hval(h) as usize) & TAG_MASK;
    if tag == BYTE_ARRAY_T && lew(s, o + WS) > SMAX {
        (lew(s, o + BA_EXT_ADDRESS_W * WS) - start, usize::MAX - lew(s, o + WS))
    } else if tag == STRING_T && half(s, o + STR_LENGTH) == STR_SENTINEL {
        (lew(s, o + STR_EXT_ADDRESS_W * WS) - start, lew(s, o + STR_EXT_LENGTH_W * WS) + 1)
    } else {
        (0, 0)
    }
}

/// Footprint `i`: the tables, then for each object its own words and its
/// external content.
pub open spec fn fp_of(start: usize, s: Seq<u8>, cb: Seq<u16>, l: Layout, q: Seq<usize>, i: int) -> (int, int) {
    if i < NT {
        table_fp(l, i)
    } else if (i - NT) % 2 == 0 {
        wr(off_of(start, q[(i - NT) / 2]), main_bytes(start, s, cb, q[(i - NT) / 2]))
    } else {
        wr(ext_bytes(start, s, q[(i - NT) / 2]).0, ext_bytes(start, s, q[(i - NT) / 2]).1)
    }
}

/// The marked regions are the footprints of the tables and the queued
/// objects.
pub open spec fn fps_ok(start: usize, s: Seq<u8>, cb: Seq<u16>, l: Layout, c: &Conv) -> bool {
    &&& c.regs@.len() == NT + 2 * c.queue@.len()
    &&& forall|i: int| 0 <= i < c.regs@.len() ==> #[trigger] c.regs@[i] == fp_of(start, s, cb, l, c.queue@, i)
}

/// No two footprints of the image's tables and objects overlap.
pub open spec fn regions_ok(start: usize, s: Seq<u8>, w: Witness) -> bool {
    forall|i: int, j: int| 0 <= i < NT + 2 * w.addrs.len() && 0 <= j < NT + 2 * w.addrs.len() && i != j
        ==> #[trigger] disjoint(fp_of(start, s, w.ap.class_bits, w.l, w.addrs, i), fp_of(start, s, w.ap.class_bits, w.l, w.addrs, j))
}

/// `wr` in exec code, for a range inside the image.
fn x_wr(o: usize, n: usize, Ghost(len): Ghost<int>) -> (r: (usize, usize))
    requires o + n <= len, len + WS <= usize::MAX,
    ensures
        (r.0 as int, r.1 as int) == wr(o as int, n as int),
        r.0 <= r.1, r.1 <= len / WS as int + 1,
{
    if n == 0 {
        return (0, 0);
    }
    proof {
        assert((o + n + WS - 1) / (WS as int) <= len / (WS as int) + 1) by (nonlinear_arith)
            requires o + n <= len, WS >= 4;
        assert((o as int) / (WS as int) <= (o + n + WS - 1) / (WS as int)) by (nonlinear_arith)
            requires n >= 1, WS >= 4, o >= 0;
    }
    (o / WS, (o + n + WS - 1) / WS)
}

/// The footprints of the object at `a` (`fp_of`), if they lie inside the
/// image; `None` otherwise or if the object cannot be one (no class, an
/// instance class without a header word): the object is rejected.
fn x_extent(start: usize, s: &[u8], cb: &[u16], a: usize) -> (r: Result<((usize, usize), (usize, usize)), u32>)
    requires addr_ok(start, s@.len() as int, a), start + s@.len() <= usize::MAX,
    ensures
        r matches Ok((m, e)) ==> {
            &&& (m.0 as int, m.1 as int) == wr(off_of(start, a), main_bytes(start, s@, cb@, a))
            &&& (e.0 as int, e.1 as int) == wr(ext_bytes(start, s@, a).0, ext_bytes(start, s@, a).1)
            &&& m.0 <= m.1 && m.1 <= (s@.len() as int) / (WS as int) + 1
            &&& e.0 <= e.1 && e.1 <= (s@.len() as int) / (WS as int) + 1
            &&& m.0 as int == word_of(start, a) && m.0 < m.1
        },
{
    let len = s.len();
    if len > usize::MAX - WS {
        return Err(R_EXTENT);
    }
    let o = a - HEAP_TAG_I - start;
    let h = x_lew(s, o);
    let hv = (h as isize) >> 1usize;
    let cid = hv >> 5usize;
    let tag = (hv as usize) & TAG_MASK;
    let room = len - o;
    let mb: usize = if tag == INSTANCE_T || tag == TASK_T {
        if cid < 0 || cid as usize >= cb.len() {
            return Err(R_CLASS);
        }
        let n = ((ix(cb, cid as usize) >> 5u16) & 0x7ffu16) as usize;
        if n == 0 || n > room / WS {
            return Err(R_EXTENT);
        }
        proof { assert(n * WS <= room) by (nonlinear_arith) requires n <= (room as int) / (WS as int), WS >= 4; }
        n * WS
    } else if tag == ARRAY_T {
        if room < 2 * WS {
            return Err(R_EXTENT);
        }
        let n = x_lew(s, o + WS);
        if n > room / WS - 2 {
            return Err(R_EXTENT);
        }
        proof { assert((2 + n) * WS <= room) by (nonlinear_arith) requires n <= (room as int) / (WS as int) - 2, WS >= 4; }
        (2 + n) * WS
    } else if tag == BYTE_ARRAY_T {
        if room < 2 * WS {
            return Err(R_EXTENT);
        }
        let raw = x_lew(s, o + WS);
        if raw <= SMAX {
            if room < BA_CONTENT || raw > room - BA_CONTENT {
                return Err(R_EXTENT);
            }
            BA_CONTENT + raw
        } else {
            if room < 4 * WS {
                return Err(R_EXTENT);
            }
            4 * WS
        }
    } else if tag == STRING_T {
        if room < STR_CONTENT {
            return Err(R_EXTENT);
        }
        let lh = x_half(s, o + STR_LENGTH);
        if lh != STR_SENTINEL {
            if lh >= room - STR_CONTENT {
                return Err(R_EXTENT);
            }
            STR_CONTENT + lh + 1
        } else {
            if room < 4 * WS {
                return Err(R_EXTENT);
            }
            4 * WS
        }
    } else if tag == DOUBLE_T || tag == LARGE_INTEGER_T {
        if room < WS + 8 {
            return Err(R_EXTENT);
        }
        WS + 8
    } else {
        WS
    };
    let m = x_wr(o, mb, Ghost(len as int));
    proof {
        assert((o as int) % (WS as int) == 0);
        assert((o + mb + WS - 1) / (WS as int) > (o as int) / (WS as int)) by (nonlinear_arith)
            requires mb >= 1, (o as int) % (WS as int) == 0, WS >= 4, o >= 0;
    }
    // The external content.
    let (eo, el): (usize, usize) = if tag == BYTE_ARRAY_T && x_lew(s, o + WS) > SMAX {
        let addr = x_lew(s, o + BA_EXT_ADDRESS_W * WS);
        let cl = usize::MAX - x_lew(s, o + WS);
        if addr < start || addr - start > len || cl > len - (addr - start) {
            return Err(R_EXTENT);
        }
        (addr - start, cl)
    } else if tag == STRING_T && x_half(s, o + STR_LENGTH) == STR_SENTINEL {
        let addr = x_lew(s, o + STR_EXT_ADDRESS_W * WS);
        let cl = x_lew(s, o + STR_EXT_LENGTH_W * WS);
        if addr < start || addr - start > len || cl >= len - (addr - start) {
            return Err(R_EXTENT);
        }
        (addr - start, cl + 1)
    } else {
        (0, 0)
    };
    let e = x_wr(eo, el, Ghost(len as int));
    Ok((m, e))
}

/// Marks the word range `[a, b)`, if none of its words is marked yet
/// (else `false`: it overlaps a marked region).
fn x_mark(Ghost(start): Ghost<usize>, Ghost(n): Ghost<int>, c: &mut Conv, a: usize, b: usize) -> (r: bool)
    requires conv_ok(start, n, old(c)), a <= b, b <= old(c).seen@.len() * 8,
    ensures
        final(c).queue@ == old(c).queue@,
        r ==> conv_ok(start, n, final(c)) && final(c).regs@ == old(c).regs@.push((a as int, b as int)),
{
    let mut k = a;
    while k < b
        invariant
            a <= k <= b, b <= c.seen@.len() * 8, c.seen@ == old(c).seen@, c.queue@ == old(c).queue@,
            forall|j: int| a <= j < k ==> !bit(c.seen@, j),
        decreases b - k,
    {
        if x_bit(&c.seen, k) {
            return false;
        }
        k += 1;
    }
    let ghost m0 = c.seen@;
    let ghost r0 = c.regs@;
    proof {
        // The range is disjoint from every marked region: a common word
        // would be marked.
        assert forall|i: int| 0 <= i < r0.len() implies #[trigger] disjoint(r0[i], (a as int, b as int)) by {
            if !disjoint(r0[i], (a as int, b as int)) {
                let k0 = if r0[i].0 > a { r0[i].0 } else { a as int };
                assert(in_reg(r0[i], k0));
                assert(bit(m0, k0));
            }
        }
    }
    let mut k = a;
    while k < b
        invariant
            a <= k <= b, b <= c.seen@.len() * 8, c.seen@.len() == m0.len(), c.queue@ == old(c).queue@,
            c.regs@ == r0,
            forall|j: int| 0 <= j < m0.len() * 8 && !(a <= j < k) ==> #[trigger] bit(c.seen@, j) == bit(m0, j),
            forall|j: int| a <= j < k ==> #[trigger] bit(c.seen@, j),
        decreases b - k,
    {
        proof {
            assert(k / 8 < c.seen@.len()) by (nonlinear_arith) requires k < c.seen@.len() * 8;
        }
        let ghost before = c.seen@;
        x_set_bit(&mut c.seen, k);
        proof {
            assert forall|j: int| 0 <= j < m0.len() * 8 && !(a <= j < k + 1) implies #[trigger] bit(c.seen@, j) == bit(m0, j) by {
                assert(bit(c.seen@, j) == bit(before, j));
            }
            assert forall|j: int| a <= j < k + 1 implies #[trigger] bit(c.seen@, j) by {
                if j < k {
                    assert(bit(before, j));
                }
            }
        }
        k += 1;
    }
    c.regs = Ghost(r0.push((a as int, b as int)));
    proof {
        let r1 = c.regs@;
        assert forall|i: int, kk: int| 0 <= i < r1.len() && #[trigger] in_reg(r1[i], kk)
            implies 0 <= kk < c.seen@.len() * 8 && bit(c.seen@, kk) by {
            if i < r0.len() {
                assert(r1[i] == r0[i]);
                assert(bit(m0, kk));
            }
        }
        assert forall|i: int, j: int| 0 <= i < r1.len() && 0 <= j < r1.len() && i != j
            implies #[trigger] disjoint(r1[i], r1[j]) by {
            if i < r0.len() && j < r0.len() {
                assert(r1[i] == r0[i] && r1[j] == r0[j]);
            } else if i < r0.len() {
                assert(r1[i] == r0[i]);
                assert(disjoint(r0[i], (a as int, b as int)));
            } else {
                assert(r1[j] == r0[j]);
                assert(disjoint(r0[j], (a as int, b as int)));
            }
        }
        assert forall|i: int| 0 <= i < c.queue@.len() implies #[trigger] bit(c.seen@, word_of(start, c.queue@[i])) by {
            assert(bit(m0, word_of(start, c.queue@[i])));
            assert(addr_ok(start, n, c.queue@[i]));
            assert(word_of(start, c.queue@[i]) < m0.len() * 8) by (nonlinear_arith)
                requires word_of(start, c.queue@[i]) == off_of(start, c.queue@[i]) / WS as int,
                    off_of(start, c.queue@[i]) < n, m0.len() * 8 > n / WS as int, WS >= 4,
                    off_of(start, c.queue@[i]) >= 0;
        }
    }
    true
}

proof fn lemma_set_bit_u8(b: u8, j: u8, i: u8)
    requires j < 8, i < 8,
    ensures ((b | (1u8 << j)) >> i) & 1u8 == (if i == j { 1u8 } else { (b >> i) & 1u8 }),
{
    assert(((b | (1u8 << j)) >> i) & 1u8 == (if i == j { 1u8 } else { (b >> i) & 1u8 })) by (bit_vector)
        requires j < 8, i < 8;
}

/// Sets bit `k`; the other bits stay.
fn x_set_bit(m: &mut Vec<u8>, k: usize)
    requires k / 8 < old(m)@.len(),
    ensures
        final(m)@.len() == old(m)@.len(),
        bit(final(m)@, k as int),
        forall|j: int| 0 <= j < old(m)@.len() * 8 && j != k ==> #[trigger] bit(final(m)@, j) == bit(old(m)@, j),
{
    let b = vix(m, k / 8);
    let nb = b | (1u8 << ((k % 8) as u8));
    vput(m, k / 8, nb);
    proof {
        lemma_set_bit_u8(b, (k % 8) as u8, (k % 8) as u8);
        assert forall|j: int| 0 <= j < old(m)@.len() * 8 && j != k implies #[trigger] bit(final(m)@, j) == bit(old(m)@, j) by {
            if j / 8 == k / 8 {
                assert(j % 8 != k % 8);
                lemma_set_bit_u8(b, (k % 8) as u8, (j % 8) as u8);
            }
        }
    }
}

fn x_bit(m: &Vec<u8>, k: usize) -> (r: bool)
    requires k / 8 < m@.len(),
    ensures r == bit(m@, k as int),
{
    (vix(m, k / 8) >> ((k % 8) as u8)) & 1u8 == 1u8
}

impl Conv {
    /// An empty state for an image of `n` bytes.
    pub fn new(n: usize) -> (r: Result<Conv, Oom>)
        ensures r matches Ok(c) ==> c.queue@.len() == 0 && c.seen@.len() * 8 > (n as int) / (WS as int)
            && c.regs@.len() == 0 && c.seen@ == Seq::new(c.seen@.len(), |i: int| 0u8),
    {
        let seen = try_filled(0u8, n / WS / 8 + 1)?;
        Ok(Conv { queue: Vec::new(), seen, slots: Vec::new(), used: 0, regs: Ghost(Seq::empty()) })
    }

    /// The id of the object at `a` if the hash table knows it.
    fn get(&self, a: usize) -> (r: Option<usize>)
        ensures r matches Some(id) ==> id < self.queue@.len() && self.queue@[id as int] == a,
    {
        let len = self.slots.len();
        if len == 0 {
            return None;
        }
        let mut i = (a / WS) % len;
        let mut probes = 0;
        while probes < len
            invariant i < len, len == self.slots@.len(),
            decreases len - probes,
        {
            let slot = vix(&self.slots, i) as usize;
            if slot == 0 {
                return None;
            }
            let id = slot - 1;
            if id < self.queue.len() && vix(&self.queue, id) == a {
                return Some(id);
            }
            i = if i + 1 == len { 0 } else { i + 1 };
            probes += 1;
        }
        None
    }

    /// The id of the object at `a` if it is queued: from the hash table,
    /// else by a scan of the ids the table does not hold (beyond
    /// `MAX_PLACED` objects, which keeps the table in one heap page).
    fn find(&self, a: usize) -> (r: Option<usize>)
        ensures r matches Some(id) ==> id < self.queue@.len() && self.queue@[id as int] == a,
    {
        if let Some(id) = self.get(a) {
            return Some(id);
        }
        // The table holds the ids below `used`.
        let mut i = self.used;
        while i < self.queue.len()
            decreases self.queue@.len() - i,
        {
            if vix(&self.queue, i) == a {
                return Some(i);
            }
            i += 1;
        }
        None
    }

    /// Records `id + 1` at the first free slot from the address' start.
    fn place(slots: &mut Vec<u16>, a: usize, id: usize)
        requires id < MAX_PLACED,
        ensures final(slots)@.len() == old(slots)@.len(),
    {
        let len = slots.len();
        if len == 0 {
            return;
        }
        let mut i = (a / WS) % len;
        let mut probes = 0;
        while probes < len
            invariant i < len, len == slots@.len(), id < MAX_PLACED, slots@.len() == old(slots)@.len(),
            decreases len - probes,
        {
            if vix(slots, i) == 0 {
                vput(slots, i, (id + 1) as u16);
                return;
            }
            i = if i + 1 == len { 0 } else { i + 1 };
            probes += 1;
        }
    }

    /// Adds the id of the last queued object to the hash table, if the
    /// table holds every id before it and has room: at most 3/4 full;
    /// 64 slots at first, doubled (and refilled from the queue) when it
    /// would be fuller, up to `MAX_SLOTS`. The ids from `MAX_PLACED` on
    /// stay in the queue only (`find` scans them).
    fn insert_last(&mut self) -> (r: Result<(), Oom>)
        requires old(self).queue@.len() <= MAX_OBJECTS, old(self).queue@.len() >= 1,
        ensures final(self).queue@ == old(self).queue@, final(self).seen@ == old(self).seen@, final(self).regs@ == old(self).regs@,
    {
        let n = self.queue.len();
        if self.used != n - 1 || n > MAX_PLACED {
            return Ok(());
        }
        let len = self.slots.len();
        if len == 0 || (len < MAX_SLOTS && n * 4 > len * 3) {
            let size: usize = if len == 0 { 64 } else if len <= MAX_SLOTS / 2 { len * 2 } else { MAX_SLOTS };
            let mut slots = try_filled(0u16, size)?;
            let mut j = 0;
            while j < n
                invariant n == self.queue@.len(), n <= MAX_PLACED, slots@.len() == size,
                decreases n - j,
            {
                Conv::place(&mut slots, vix(&self.queue, j), j);
                j += 1;
            }
            self.slots = slots;
        } else {
            Conv::place(&mut self.slots, vix(&self.queue, n - 1), n - 1);
        }
        self.used = n;
        Ok(())
    }
}

/// Why the image was rejected (`Bad::reason`); `detail` is an offset in
/// the image or an index.
pub const R_LAYOUT: u32 = 1;
pub const R_TABLE: u32 = 2;
pub const R_BUILTIN: u32 = 3;
pub const R_REFERENCE: u32 = 4;
pub const R_TOO_MANY: u32 = 5;
pub const R_HEADER: u32 = 6;
pub const R_CLASS: u32 = 7;
pub const R_FINALIZER: u32 = 8;
pub const R_EXTENT: u32 = 9;
pub const R_BYTE_ARRAY: u32 = 10;
pub const R_STRING: u32 = 11;
pub const R_MACHINE: u32 = 12;
pub const R_OOM: u32 = 13;
pub const R_OVERLAP: u32 = 14;

#[derive(Clone, Copy)]
pub struct Bad {
    pub reason: u32,
    pub detail: usize,
}

impl Bad {
    pub fn oom() -> Bad {
        Bad { reason: R_OOM, detail: 0 }
    }
}

/// The footprints stay those of a prefix-extended queue.
proof fn lemma_fp_mono(start: usize, s: Seq<u8>, cb: Seq<u16>, l: Layout, q: Seq<usize>, q2: Seq<usize>, i: int)
    requires extends(q, q2), 0 <= i < NT + 2 * q.len(),
    ensures fp_of(start, s, cb, l, q2, i) == fp_of(start, s, cb, l, q, i),
{
    if i >= NT {
        let j = (i - NT) / 2;
        assert(0 <= j < q.len());
        assert(q2.subrange(0, q.len() as int)[j] == q2[j]);
    }
}

/// The value of word `w`: a smi, or a reference to an object of the image
/// (queued when first seen, with its footprints marked: a reference into a
/// marked region other than an object's first word is rejected).
fn x_val(start: usize, s: &[u8], cb: &[u16], Ghost(l): Ghost<Layout>, c: &mut Conv, w: usize) -> (r: Result<Value, Bad>)
    requires
        conv_ok(start, s@.len() as int, old(c)), start + s@.len() <= usize::MAX,
        fps_ok(start, s@, cb@, l, old(c)),
    ensures
        r matches Ok(v) ==> val_of(final(c).queue@, w, v),
        r is Ok ==> conv_ok(start, s@.len() as int, final(c)) && extends(old(c).queue@, final(c).queue@)
            && fps_ok(start, s@, cb@, l, final(c)),
{
    proof { assert(c.queue@.subrange(0, c.queue@.len() as int) =~= c.queue@); }
    if w & 1 == 0 {
        return Ok(Value::Smi(x_smi_of(w)));
    }
    if w & 3 != 1 || w < HEAP_TAG_I || w - HEAP_TAG_I < start {
        return Err(Bad { reason: R_REFERENCE, detail: w });
    }
    let o = w - HEAP_TAG_I - start;
    if o % WS != 0 || o >= s.len() || s.len() - o < WS {
        return Err(Bad { reason: R_REFERENCE, detail: w });
    }
    let k = o / WS;
    proof {
        assert(k / 8 < c.seen@.len()) by (nonlinear_arith)
            requires k == (o as int) / (WS as int), o < s@.len(), c.seen@.len() * 8 > (s@.len() as int) / (WS as int), WS >= 4;
    }
    if x_bit(&c.seen, k) {
        return match c.find(w) {
            Some(id) => Ok(Value::Obj(id)),
            None => Err(Bad { reason: R_REFERENCE, detail: w }),
        };
    }
    if c.queue.len() >= MAX_OBJECTS {
        return Err(Bad { reason: R_TOO_MANY, detail: c.queue.len() });
    }
    let ghost q0 = c.queue@;
    let ghost m0 = c.seen@;
    let ghost r0 = c.regs@;
    let n = s.len();
    proof { assert(addr_ok(start, n as int, w)); }
    let ((ma, mb), (ea, eb)) = match x_extent(start, s, cb, w) {
        Ok(x) => x,
        Err(reason) => return Err(Bad { reason, detail: o }),
    };
    proof {
        assert(mb <= c.seen@.len() * 8 && eb <= c.seen@.len() * 8) by (nonlinear_arith)
            requires mb <= (n as int) / (WS as int) + 1, eb <= (n as int) / (WS as int) + 1, c.seen@.len() * 8 > (n as int) / (WS as int);
    }
    if !x_mark(Ghost(start), Ghost(n as int), c, ma, mb) || !x_mark(Ghost(start), Ghost(n as int), c, ea, eb) {
        return Err(Bad { reason: R_OVERLAP, detail: o });
    }
    let ghost m1 = c.seen@;
    let id = c.queue.len();
    if try_push(&mut c.queue, w).is_err() {
        return Err(Bad::oom());
    }
    proof {
        let nn = n as int;
        assert(word_of(start, w) == k);
        // The new object's first word is in its own (marked) footprint.
        assert(c.regs@ == r0.push((ma as int, mb as int)).push((ea as int, eb as int)));
        assert(in_reg(c.regs@[r0.len() as int], k as int));
        assert(bit(m1, k as int));
        assert forall|i: int| 0 <= i < c.queue@.len() implies #[trigger] bit(c.seen@, word_of(start, c.queue@[i])) by {
            if i < id {
                assert(c.queue@[i] == q0[i]);
            }
        }
        assert forall|i: int, j: int| 0 <= i < c.queue@.len() && 0 <= j < c.queue@.len() && i != j
            implies #[trigger] c.queue@[i] != #[trigger] c.queue@[j] by {
            if i < id && j < id {
                assert(q0[i] != q0[j]);
            } else if i < id {
                assert(c.queue@[j] == w);
                if q0[i] == w {
                    assert(bit(m0, word_of(start, q0[i])));
                }
            } else if j < id {
                assert(c.queue@[i] == w);
                if q0[j] == w {
                    assert(bit(m0, word_of(start, q0[j])));
                }
            }
        }
        assert(c.queue@.subrange(0, q0.len() as int) =~= q0);
        assert forall|i: int| 0 <= i < c.regs@.len() implies #[trigger] c.regs@[i] == fp_of(start, s@, cb@, l, c.queue@, i) by {
            if i < r0.len() {
                assert(c.regs@[i] == r0[i]);
                lemma_fp_mono(start, s@, cb@, l, q0, c.queue@, i);
            } else if i == r0.len() {
                assert((i - NT) / 2 == q0.len() as int);
                assert((i - NT) % 2 == 0);
            } else {
                assert((i - NT) / 2 == q0.len() as int);
                assert((i - NT) % 2 == 1);
            }
        }
    }
    if c.insert_last().is_err() {
        return Err(Bad::oom());
    }
    Ok(Value::Obj(id))
}

/// `str_content`.
fn x_str_content(start: usize, s: &[u8], o: usize) -> (r: Option<(usize, usize)>)
    requires start + s@.len() <= usize::MAX, o <= s@.len(),
    ensures
        r matches Some((co, cl)) ==> str_content(start, s@, o as int) == Some((co as int, cl as int)) && co + cl < s@.len(),
        r is None ==> str_content(start, s@, o as int) is None,
{
    let len = s.len();
    if len - o < STR_LENGTH + HALF_SIZE {
        return None;
    }
    let lh = x_half(s, o + STR_LENGTH);
    if lh != STR_SENTINEL {
        if len - o < STR_CONTENT {
            return None;
        }
        let co = o + STR_CONTENT;
        if lh >= len - co {
            return None;
        }
        if ix(s, co + lh) != 0 {
            return None;
        }
        Some((co, lh))
    } else {
        if len - o < 4 * WS {
            return None;
        }
        let cl = x_lew(s, o + STR_EXT_LENGTH_W * WS);
        let addr = x_lew(s, o + STR_EXT_ADDRESS_W * WS);
        if addr < start {
            return None;
        }
        let co = addr - start;
        if co > len || cl >= len - co {
            return None;
        }
        if ix(s, co + cl) != 0 {
            return None;
        }
        Some((co, cl))
    }
}

/// The values of the `n` words from offset `o` (queuing the objects they
/// reach): their number and, as ghost, the values (`r.1`), and with `keep`
/// the values themselves (`r.0`; without it nothing is allocated: the
/// literals and the initial globals, of which the verifier reads only the
/// number).
fn x_vals(start: usize, s: &[u8], cb: &[u16], Ghost(l): Ghost<Layout>, c: &mut Conv, o: usize, n: usize, keep: bool)
    -> (r: Result<(Vec<Value>, GhostVals), Bad>)
    requires
        conv_ok(start, s@.len() as int, old(c)), start + s@.len() <= usize::MAX, fps_ok(start, s@, cb@, l, old(c)),
        o + WS * n <= s@.len(),
    ensures
        r is Ok ==> conv_ok(start, s@.len() as int, final(c)) && extends(old(c).queue@, final(c).queue@) && fps_ok(start, s@, cb@, l, final(c)),
        r matches Ok((vs, g)) ==> g@.len() == n && vals_at(final(c).queue@, s@, o as int, g@) && (keep ==> vs@ == g@),
{
    let mut vs: Vec<Value> = match try_with_capacity(if keep { n } else { 0 }) { Ok(v) => v, Err(_) => return Err(Bad::oom()) };
    let ghost mut gs: Seq<Value> = Seq::empty();
    let mut k = 0;
    proof { assert(c.queue@.subrange(0, c.queue@.len() as int) =~= c.queue@); }
    while k < n
        invariant
            k <= n, o + WS * n <= s@.len(), start + s@.len() <= usize::MAX,
            conv_ok(start, s@.len() as int, c), extends(old(c).queue@, c.queue@), fps_ok(start, s@, cb@, l, c),
            gs.len() == k, vals_at(c.queue@, s@, o as int, gs), keep ==> vs@ == gs,
        decreases n - k,
    {
        proof {
            assert(o + WS * k + WS <= s@.len()) by (nonlinear_arith) requires k < n, o + WS * n <= s@.len();
        }
        let w = x_lew(s, o + WS * k);
        let ghost q = c.queue@;
        let v = x_val(start, s, cb, Ghost(l), c, w)?;
        if keep && try_push(&mut vs, v).is_err() {
            return Err(Bad::oom());
        }
        proof {
            lemma_extends_trans(old(c).queue@, q, c.queue@);
            let gs0 = gs;
            gs = gs.push(v);
            assert forall|i: int| 0 <= i < gs.len() implies #[trigger] val_of(c.queue@, lew(s@, o + WS * i), gs[i]) by {
                if i < k {
                    assert(gs[i] == gs0[i]);
                    assert(val_of(q, lew(s@, o + WS * i), gs0[i]));
                    lemma_val_mono(q, c.queue@, lew(s@, o + WS * i), gs[i]);
                }
            }
        }
        k += 1;
    }
    let g = GhostVals { n, vals: Ghost(gs) };
    proof {
        reveal(gvals_seq);
        assert(g@ =~= gs);
    }
    Ok((vs, g))
}

/// Every value of `vs` (decoded under the addresses `q`) is a value of a
/// heap with as many objects as `q` has addresses.
pub proof fn lemma_vals_good(q: Seq<usize>, s: Seq<u8>, o: int, vs: Seq<Value>, h: Seq<HeapObj>)
    requires vals_at(q, s, o, vs), h.len() == q.len(),
    ensures forall|i: int| 0 <= i < vs.len() ==> good(h, #[trigger] vs[i]),
{
    assert forall|i: int| 0 <= i < vs.len() implies good(h, #[trigger] vs[i]) by {
        assert(val_of(q, lew(s, o + WS * i), vs[i]));
    }
}

/// The values of the `n` words from offset `o` of an image already read
/// (`x_read`, `x_next`): each reference is looked up, nothing is queued.
/// For the host tools that print a program (vmverify's canonical form);
/// the verifier keeps the literals and globals as ghost (`x_vals` without `keep`).
pub fn x_values(s: &[u8], c: &Conv, o: usize, n: usize) -> (r: Result<Vec<Value>, Bad>)
    requires o + WS * n <= s@.len(),
    ensures r matches Ok(vs) ==> vs@.len() == n && vals_at(c.queue@, s@, o as int, vs@),
{
    let _s_len = s.len();
    let mut vs: Vec<Value> = match try_with_capacity(n) { Ok(v) => v, Err(_) => return Err(Bad::oom()) };
    let mut k = 0;
    while k < n
        invariant k <= n, o + WS * n <= s@.len(), vs@.len() == k, vals_at(c.queue@, s@, o as int, vs@), _s_len == s@.len(),
        decreases n - k,
    {
        proof {
            assert(o + WS * k + WS <= s@.len()) by (nonlinear_arith) requires k < n, o + WS * n <= s@.len();
        }
        let w = x_lew(s, o + WS * k);
        let v = if w & 1 == 0 {
            Value::Smi(x_smi_of(w))
        } else {
            match c.find(w) {
                Some(id) => Value::Obj(id),
                None => return Err(Bad { reason: R_REFERENCE, detail: w }),
            }
        };
        if try_push(&mut vs, v).is_err() {
            return Err(Bad::oom());
        }
        proof {
            assert forall|i: int| 0 <= i < vs@.len() implies #[trigger] val_of(c.queue@, lew(s@, o + WS * i), vs@[i]) by {
                if i < k {
                    assert(vs@[i] == vs@.drop_last()[i]);
                }
            }
        }
        k += 1;
    }
    Ok(vs)
}

/// The object at tagged address `a` (queued, so `addr_ok`).
fn x_obj(start: usize, s: &[u8], cb: &[u16], Ghost(l): Ghost<Layout>, c: &mut Conv, a: usize) -> (r: Result<ExecObj, Bad>)
    requires
        conv_ok(start, s@.len() as int, old(c)), start + s@.len() <= usize::MAX, fps_ok(start, s@, cb@, l, old(c)),
        addr_ok(start, s@.len() as int, a),
    ensures
        r is Ok ==> conv_ok(start, s@.len() as int, final(c)) && extends(old(c).queue@, final(c).queue@) && fps_ok(start, s@, cb@, l, final(c)),
        r matches Ok(o) ==> obj_at(start, s@, cb@, final(c).queue@, a, o@),
{
    let len = s.len();
    let off = a - HEAP_TAG_I - start;
    let h = x_lew(s, off);
    if h & 1 != 0 {
        return Err(Bad { reason: R_HEADER, detail: off });
    }
    let hv = (h as isize) >> 1usize;
    if (hv >> 4usize) & 1 != 0 {
        return Err(Bad { reason: R_FINALIZER, detail: off });
    }
    let cid = hv >> 5usize;
    if cid < 0 || cid >= 0x1_0000 || cid as usize >= cb.len() {
        return Err(Bad { reason: R_CLASS, detail: off });
    }
    let cid = cid as usize;
    let bits = ix(cb, cid);
    let tag = (hv as usize) & TAG_MASK;
    if (bits as usize) & TAG_MASK != tag {
        return Err(Bad { reason: R_CLASS, detail: off });
    }
    proof { assert(c.queue@.subrange(0, c.queue@.len() as int) =~= c.queue@); }
    let body = if tag == INSTANCE_T || tag == TASK_T {
        let n = ((bits >> 5u16) & 0x7ffu16) as usize;
        if n == 0 || (len - off) / WS < n {
            return Err(Bad { reason: R_EXTENT, detail: off });
        }
        proof {
            assert(off + WS * n <= len) by (nonlinear_arith) requires (len - off) / (WS as int) >= n, off <= len, WS >= 4;
            assert(off + WS + WS * (n - 1) == off + WS * n) by (nonlinear_arith) requires n >= 1;
        }
        let (f, _) = x_vals(start, s, cb, Ghost(l), c, off + WS, n - 1, true)?;
        ExecBody::Instance(f)
    } else if tag == ARRAY_T {
        if len - off < 2 * WS {
            return Err(Bad { reason: R_EXTENT, detail: off });
        }
        let n = x_lew(s, off + WS);
        if (len - off) / WS - 2 < n {
            return Err(Bad { reason: R_EXTENT, detail: off });
        }
        proof {
            assert(off + WS * (2 + n) <= len) by (nonlinear_arith)
                requires (len - off) / (WS as int) - 2 >= n, off <= len, WS >= 4;
            assert(off + 2 * WS + WS * n == off + WS * (2 + n)) by (nonlinear_arith);
        }
        let (e, _) = x_vals(start, s, cb, Ghost(l), c, off + 2 * WS, n, true)?;
        ExecBody::Array(e)
    } else if tag == BYTE_ARRAY_T {
        proof { assert((start + off + HEAP_TAG_I) as usize == a); }
        match x_ba_content(start, s, a) {
            None => return Err(Bad { reason: R_BYTE_ARRAY, detail: off }),
            Some((co, cl)) => match try_copy(subslice(s, co, co + cl)) {
                Ok(b) => ExecBody::Bytes(b),
                Err(_) => return Err(Bad::oom()),
            },
        }
    } else if tag == STRING_T {
        match x_str_content(start, s, off) {
            None => return Err(Bad { reason: R_STRING, detail: off }),
            Some((co, cl)) => match try_copy(subslice(s, co, co + cl)) {
                Ok(b) => ExecBody::Str(b),
                Err(_) => return Err(Bad::oom()),
            },
        }
    } else if tag == DOUBLE_T || tag == LARGE_INTEGER_T {
        if len - off < WS + 8 {
            return Err(Bad { reason: R_EXTENT, detail: off });
        }
        let bits64 = x_le64(s, off + WS);
        if tag == DOUBLE_T { ExecBody::Double(bits64) } else { ExecBody::LargeInt(bits64 as i64) }
    } else if tag == ODDBALL_T {
        ExecBody::Oddball
    } else {
        return Err(Bad { reason: R_MACHINE, detail: off });
    };
    let o = ExecObj { class_id: cid as u16, ro: true, body };
    proof {
        reveal(obj_at);
        if tag == BYTE_ARRAY_T {
            assert((start + off + HEAP_TAG_I) as usize == a);
        }
    }
    Ok(o)
}

// ---------------------------------------------------------------------------
// The reader: the tables, the builtin class ids and the values of the
// roots, literals and globals (the objects follow, one at a time, from
// `x_next`).

pub struct Tables<'a> {
    pub l: Layout,
    pub code: &'a [u8],
    pub recs: &'a [u32],
    pub dispatch: &'a [i32],
    pub class_bits: &'a [u16],
    pub class_check_ids: &'a [u16],
    pub interface_check_offsets: &'a [u16],
    pub invoke: &'a [i32],
    pub entry: &'a [i32],
    pub builtin: Vec<u16>,
    pub roots: Vec<Value>,
    /// The literals and the initial globals: their number, the values ghost
    /// (`GhostVals`; the verifier reads only the number).
    pub literals: GhostVals,
    pub globals: GhostVals,
}

/// The builtin class ids `b` are the smis of the image's table.
pub open spec fn builtin_rel(s: Seq<u8>, b: Seq<u16>) -> bool {
    &&& b.len() == BUILTIN_N
    &&& forall|k: int| 0 <= k < BUILTIN_N ==> {
            let w = #[trigger] lew(s, fo(P_BUILTIN) + WS * k);
            w & 1 == 0 && smi_of(w) == b[k] as i64
        }
}

/// The tables `t` are the image's, its values under the addresses `q`.
pub open spec fn tables_ok(start: usize, s: Seq<u8>, t: &Tables, q: Seq<usize>) -> bool {
    let l = t.l;
    &&& layout_of(start, s) == Some(l)
    &&& t.code@ == s.subrange(l.bytecodes.off as int, l.bytecodes.off + l.bytecodes.n)
    &&& t.recs@ == le32s(s, l.records.off as int, l.records.n as int)
    &&& t.dispatch@ == lei32s(s, l.dispatch.off as int, l.dispatch.n as int)
    &&& t.class_bits@ == le16s(s, l.class_bits.off as int, l.class_bits.n as int)
    &&& t.class_check_ids@ == le16s(s, l.class_check_ids.off as int, l.class_check_ids.n as int)
    &&& t.interface_check_offsets@ == le16s(s, l.interface_check_offsets.off as int, l.interface_check_offsets.n as int)
    &&& t.invoke@ == lei32s(s, fo(P_INVOKE), INVOKE_N as int)
    &&& t.entry@ == lei32s(s, fo(P_ENTRY), ENTRY_N as int)
    &&& builtin_rel(s, t.builtin@)
    &&& t.roots@.len() == ROOTS_N && vals_at(q, s, fo(P_ROOTS), t.roots@)
    &&& t.literals@.len() == l.literals.n && vals_at(q, s, l.literals.off as int, t.literals@)
    &&& t.globals@.len() == l.globals.n && vals_at(q, s, l.globals.off as int, t.globals@)
}

pub proof fn lemma_tables_mono(start: usize, s: Seq<u8>, t: &Tables, q: Seq<usize>, q2: Seq<usize>)
    requires tables_ok(start, s, t, q), extends(q, q2),
    ensures tables_ok(start, s, t, q2),
{
    lemma_vals_mono(q, q2, s, fo(P_ROOTS), t.roots@);
    lemma_vals_mono(q, q2, s, t.l.literals.off as int, t.literals@);
    lemma_vals_mono(q, q2, s, t.l.globals.off as int, t.globals@);
}

/// The abstract program of the tables `t` (`vview` of `t.program`).
pub open spec fn tview(t: &Tables, unchecked: bool) -> Program2 {
    Program2 {
        word_bits: WORD_BITS_I,
        bytecodes: t.code@,
        methods: Seq::new(t.recs@.len(), |i: int| minfo(vdecode(t.code@, t.recs@, i), t.l.max_height as u16)),
        dispatch: t.dispatch@,
        class_bits: t.class_bits@,
        class_check_ids: t.class_check_ids@,
        interface_check_offsets: t.interface_check_offsets@,
        invoke_offsets: t.invoke@,
        entry_points: t.entry@,
        builtin: t.builtin@,
        roots: t.roots@,
        literals: t.literals@,
        unchecked,
    }
}

/// Frees the work list.
fn release(_c: Conv) {
}

impl<'a> Tables<'a> {
    /// The program as the checker reads it.
    pub fn program(&self, unchecked: bool) -> (p: VProgram<'_>)
        requires self.l.max_height < 0x1_0000,
        ensures
            vview(&p) == tview(self, unchecked),
            p.word_bits == WORD_BITS_I, p.max_height == self.l.max_height as u16,
            p.bytecodes == self.code, p.methods.code == self.code, p.methods.recs == self.recs,
            p.dispatch == self.dispatch, p.class_bits == self.class_bits,
            p.class_check_ids == self.class_check_ids,
            p.interface_check_offsets == self.interface_check_offsets,
            p.invoke_offsets == self.invoke, p.entry_points == self.entry,
            p.builtin@ == self.builtin@, p.roots@ == self.roots@, p.literals@ == self.literals@,
            p.unchecked == unchecked,
    {
        let p = VProgram {
            word_bits: WORD_BITS_I,
            max_height: self.l.max_height as u16,
            bytecodes: self.code,
            methods: MTable { code: self.code, recs: self.recs },
            dispatch: self.dispatch,
            class_bits: self.class_bits,
            class_check_ids: self.class_check_ids,
            interface_check_offsets: self.interface_check_offsets,
            invoke_offsets: self.invoke,
            entry_points: self.entry,
            builtin: self.builtin.as_slice(),
            roots: self.roots.as_slice(),
            literals: self.literals,
            unchecked,
        };
        proof {
            assert(vview(&p).methods =~= tview(self, unchecked).methods);
        }
        p
    }
}

fn layout_err() -> (r: Bad) {
    Bad { reason: R_LAYOUT, detail: 0 }
}

/// Marks the footprints of the tables (the first `NT` regions): `false` if
/// two of them overlap.
fn x_mark_tables(start: usize, s: &[u8], l: &Layout, c: &mut Conv) -> (r: bool)
    requires
        conv_ok(start, s@.len() as int, old(c)), old(c).regs@.len() == 0, old(c).queue@.len() == 0,
        layout_bounds(start, s@, *l),
    ensures
        final(c).queue@.len() == 0,
        r ==> conv_ok(start, s@.len() as int, final(c)) && final(c).regs@.len() == NT
            && forall|t: int| 0 <= t < NT ==> #[trigger] final(c).regs@[t] == table_fp(*l, t),
{
    let len = s.len();
    if len > usize::MAX - WS {
        return false;
    }
    let ghost n = len as int;
    proof {
        assert(c.seen@.len() * 8 >= n / (WS as int) + 1);
    }
    let mut t: usize = 0;
    while t < NT
        invariant
            t <= NT, len == s@.len(), n == len as int, len + WS <= usize::MAX, layout_bounds(start, s@, *l),
            conv_ok(start, n, c), c.queue@.len() == 0, c.regs@.len() == t,
            c.seen@.len() * 8 >= n / (WS as int) + 1,
            forall|u: int| 0 <= u < t ==> #[trigger] c.regs@[u] == table_fp(*l, u),
        decreases NT - t,
    {
        let (o, bytes): (usize, usize) =
            if t == 0 { (l.bytecodes.off, l.bytecodes.n) }
            else if t == 1 { (l.records.off, 4 * l.records.n) }
            else if t == 2 { (l.dispatch.off, 4 * l.dispatch.n) }
            else if t == 3 { (l.class_bits.off, 2 * l.class_bits.n) }
            else if t == 4 { (l.class_check_ids.off, 2 * l.class_check_ids.n) }
            else if t == 5 { (l.interface_check_offsets.off, 2 * l.interface_check_offsets.n) }
            else if t == 6 { (l.literals.off, WS * l.literals.n) }
            else if t == 7 { (P_INVOKE - IMAGE_HEADER, 4 * INVOKE_N) }
            else if t == 8 { (P_ENTRY - IMAGE_HEADER, 4 * ENTRY_N) }
            else if t == 9 { (P_BUILTIN - IMAGE_HEADER, WS * BUILTIN_N) }
            else { (P_ROOTS - IMAGE_HEADER, WS * ROOTS_N) };
        proof {
            if t == 0 { assert(o + bytes <= len); } else if t == 1 { assert(o + bytes <= len); }
            else if t == 2 { assert(o + bytes <= len); } else if t == 3 { assert(o + bytes <= len); }
            else if t == 4 { assert(o + bytes <= len); } else if t == 5 { assert(o + bytes <= len); }
            else if t == 6 { assert(o + bytes <= len); } else if t == 7 { assert(o + bytes <= len); }
            else if t == 8 { assert(o + bytes <= len); } else if t == 9 { assert(o + bytes <= len); }
            else { assert(o + bytes <= len); }
        }
        let (a, b) = x_wr(o, bytes, Ghost(n));
        let ghost r0 = c.regs@;
        if !x_mark(Ghost(start), Ghost(n), c, a, b) {
            return false;
        }
        proof {
            assert(c.regs@[t as int] == table_fp(*l, t as int));
            assert forall|u: int| 0 <= u < t + 1 implies #[trigger] c.regs@[u] == table_fp(*l, u) by {
                if u < t {
                    assert(c.regs@[u] == r0[u]);
                }
            }
        }
        t += 1;
    }
    true
}

/// Reads the image's tables and values: `Err` if it is malformed.
pub fn x_read<'a>(start: usize, s: &'a [u8]) -> (r: Result<(Tables<'a>, Conv), Bad>)
    ensures
        r matches Ok((t, c)) ==> tables_ok(start, s@, &t, c.queue@) && conv_ok(start, s@.len() as int, &c) && fps_ok(start, s@, t.class_bits@, t.l, &c)
            && layout_bounds(start, s@, t.l),
{
    let l = match x_layout(start, s) { Some(l) => l, None => return Err(layout_err()) };
    proof { lemma_layout_bounds(start, s@); }
    let code = subslice(s, l.bytecodes.off, l.bytecodes.off + l.bytecodes.n);
    let recs = match cast_u32(s, l.records.off, l.records.n) { Some(t) => t, None => return Err(Bad { reason: R_TABLE, detail: 1 }) };
    let dispatch = match cast_i32(s, l.dispatch.off, l.dispatch.n) { Some(t) => t, None => return Err(Bad { reason: R_TABLE, detail: 2 }) };
    let class_bits = match cast_u16(s, l.class_bits.off, l.class_bits.n) { Some(t) => t, None => return Err(Bad { reason: R_TABLE, detail: 3 }) };
    let class_check_ids = match cast_u16(s, l.class_check_ids.off, l.class_check_ids.n) { Some(t) => t, None => return Err(Bad { reason: R_TABLE, detail: 4 }) };
    let interface_check_offsets = match cast_u16(s, l.interface_check_offsets.off, l.interface_check_offsets.n) { Some(t) => t, None => return Err(Bad { reason: R_TABLE, detail: 5 }) };
    let invoke = match cast_i32(s, P_INVOKE - IMAGE_HEADER, INVOKE_N) { Some(t) => t, None => return Err(Bad { reason: R_TABLE, detail: 6 }) };
    let entry = match cast_i32(s, P_ENTRY - IMAGE_HEADER, ENTRY_N) { Some(t) => t, None => return Err(Bad { reason: R_TABLE, detail: 7 }) };
    let mut builtin: Vec<u16> = match try_with_capacity(BUILTIN_N) { Ok(v) => v, Err(_) => return Err(Bad::oom()) };
    let mut k = 0;
    while k < BUILTIN_N
        invariant
            k <= BUILTIN_N, s@.len() >= PROGRAM_SIZE - IMAGE_HEADER, builtin@.len() == k,
            forall|j: int| 0 <= j < k ==> {
                let w = #[trigger] lew(s@, fo(P_BUILTIN) + WS * j);
                w & 1 == 0 && smi_of(w) == builtin@[j] as i64
            },
        decreases BUILTIN_N - k,
    {
        let w = x_lew(s, P_BUILTIN - IMAGE_HEADER + WS * k);
        let v = x_smi_of(w);
        if w & 1 != 0 || v < 0 || v > 0xffff {
            return Err(Bad { reason: R_BUILTIN, detail: k });
        }
        if try_push(&mut builtin, v as u16).is_err() {
            return Err(Bad::oom());
        }
        k += 1;
    }
    let mut c = match Conv::new(s.len()) { Ok(c) => c, Err(_) => return Err(Bad::oom()) };
    if !x_mark_tables(start, s, &l, &mut c) {
        return Err(Bad { reason: R_OVERLAP, detail: 0 });
    }
    proof {
        assert forall|i: int| 0 <= i < c.regs@.len() implies #[trigger] c.regs@[i] == fp_of(start, s@, class_bits@, l, c.queue@, i) by {}
    }
    // The order of the dump (and of the former conversion): roots,
    // globals, literals.
    let (roots, _) = x_vals(start, s, class_bits, Ghost(l), &mut c, P_ROOTS - IMAGE_HEADER, ROOTS_N, true)?;
    let ghost q1 = c.queue@;
    proof {
        assert(l.globals.off + WS * l.globals.n <= s@.len());
    }
    let (_, globals) = x_vals(start, s, class_bits, Ghost(l), &mut c, l.globals.off, l.globals.n, false)?;
    let ghost q2 = c.queue@;
    let (_, literals) = x_vals(start, s, class_bits, Ghost(l), &mut c, l.literals.off, l.literals.n, false)?;
    proof {
        lemma_vals_mono(q1, q2, s@, fo(P_ROOTS), roots@);
        lemma_vals_mono(q2, c.queue@, s@, fo(P_ROOTS), roots@);
        lemma_vals_mono(q2, c.queue@, s@, l.globals.off as int, globals@);
    }
    let t = Tables {
        l, code, recs, dispatch, class_bits, class_check_ids, interface_check_offsets, invoke, entry,
        builtin, roots, literals, globals,
    };
    Ok((t, c))
}

/// Object `i` of the queue.
pub fn x_next(start: usize, s: &[u8], t: &Tables, c: &mut Conv, i: usize) -> (r: Result<ExecObj, Bad>)
    requires
        tables_ok(start, s@, t, old(c).queue@), conv_ok(start, s@.len() as int, old(c)), fps_ok(start, s@, t.class_bits@, t.l, old(c)),
        layout_bounds(start, s@, t.l), i < old(c).queue@.len(),
    ensures
        r is Ok ==> conv_ok(start, s@.len() as int, final(c)) && extends(old(c).queue@, final(c).queue@)
            && tables_ok(start, s@, t, final(c).queue@) && fps_ok(start, s@, t.class_bits@, t.l, final(c)),
        r matches Ok(o) ==> obj_at(start, s@, t.class_bits@, final(c).queue@, old(c).queue@[i as int], o@),
{
    let a = vix(&c.queue, i);
    proof { assert(addr_ok(start, s@.len() as int, c.queue@[i as int])); }
    let ghost q = c.queue@;
    let o = x_obj(start, s, t.class_bits, Ghost(t.l), c, a)?;
    proof { lemma_tables_mono(start, s@, t, q, c.queue@); }
    Ok(o)
}

// ---------------------------------------------------------------------------
// What the image means, and what the verifier accepts.

/// The meaning of an image: its layout, the abstract program, the program
/// heap, the initial globals, the objects' tagged addresses, and the
/// certificate the verifier accepted it with.
pub ghost struct Witness {
    pub l: Layout,
    pub ap: Program2,
    pub heap0: Seq<HeapObj>,
    pub globals0: Seq<Value>,
    pub addrs: Seq<usize>,
    pub c: Cert,
}

/// The abstract program's tables are the image's (the method table is
/// decoded from the records and the headers in the bytecodes).
pub open spec fn tables_rel(s: Seq<u8>, l: Layout, ap: Program2) -> bool {
    let code = s.subrange(l.bytecodes.off as int, l.bytecodes.off + l.bytecodes.n);
    let recs = le32s(s, l.records.off as int, l.records.n as int);
    &&& ap.word_bits == WORD_BITS_I
    &&& ap.bytecodes == code
    &&& ap.methods == Seq::new(recs.len(), |i: int| minfo(vdecode(code, recs, i), l.max_height as u16))
    &&& ap.dispatch == lei32s(s, l.dispatch.off as int, l.dispatch.n as int)
    &&& ap.class_bits == le16s(s, l.class_bits.off as int, l.class_bits.n as int)
    &&& ap.class_check_ids == le16s(s, l.class_check_ids.off as int, l.class_check_ids.n as int)
    &&& ap.interface_check_offsets == le16s(s, l.interface_check_offsets.off as int, l.interface_check_offsets.n as int)
    &&& ap.invoke_offsets == lei32s(s, fo(P_INVOKE), INVOKE_N as int)
    &&& ap.entry_points == lei32s(s, fo(P_ENTRY), ENTRY_N as int)
    &&& builtin_rel(s, ap.builtin)
}

/// The image at `start` with bytes `s` means `w` (with the verifier mode
/// `unchecked`).
pub open spec fn image_rel(start: usize, s: Seq<u8>, unchecked: bool, w: Witness) -> bool {
    &&& layout_of(start, s) == Some(w.l)
    &&& tables_rel(s, w.l, w.ap)
    &&& w.ap.unchecked == unchecked
    &&& w.ap.roots.len() == ROOTS_N && vals_at(w.addrs, s, fo(P_ROOTS), w.ap.roots)
    &&& w.ap.literals.len() == w.l.literals.n && vals_at(w.addrs, s, w.l.literals.off as int, w.ap.literals)
    &&& w.globals0.len() == w.l.globals.n && vals_at(w.addrs, s, w.l.globals.off as int, w.globals0)
    &&& w.addrs.len() == w.heap0.len()
    &&& forall|i: int, j: int| 0 <= i < w.addrs.len() && 0 <= j < w.addrs.len() && i != j
            ==> #[trigger] w.addrs[i] != #[trigger] w.addrs[j]
    &&& forall|i: int| 0 <= i < w.heap0.len() ==> #[trigger] obj_at(start, s, w.ap.class_bits, w.addrs, w.addrs[i], w.heap0[i])
}

/// Root `i` as an object of `heap0`.
pub open spec fn root_obj(p: Program2, heap0: Seq<HeapObj>, i: int) -> Option<HeapObj> {
    match p.roots[i] {
        Value::Obj(id) => if (id as int) < heap0.len() { Some(heap0[id as int]) } else { None },
        _ => None,
    }
}

pub open spec fn oddball_root(p: Program2, heap0: Seq<HeapObj>, i: int, b: int) -> bool {
    match root_obj(p, heap0, i) {
        Some(o) => o.body is Oddball && o.class_id == p.builtin[b],
        None => false,
    }
}

pub open spec fn string_root(p: Program2, heap0: Seq<HeapObj>, i: int) -> bool {
    match root_obj(p, heap0, i) {
        Some(o) => o.body is Str,
        None => false,
    }
}

/// The builtin roots the C++ VM uses without checks have their kinds (what
/// `V2Verifier::builtin_roots_error` checked): null, true and false are
/// the oddballs of their classes, the empty array is an array of length 0,
/// the out-of-memory error an instance of the exception class (with the
/// instance tag), and the other roots are strings.
pub open spec fn roots_ok(p: Program2, heap0: Seq<HeapObj>) -> bool {
    &&& forall|k: int| 0 <= k < 3 ==> #[trigger] oddball_root(p, heap0, k, BUILTIN_NULL_I + k)
    &&& match root_obj(p, heap0, ROOT_EMPTY_ARRAY_I as int) {
        Some(o) => o.body == Body::Array(Seq::empty()),
        None => false,
    }
    &&& match root_obj(p, heap0, ROOT_OOM_I as int) {
        Some(o) => o.body is Instance && o.class_id == p.builtin[BUILTIN_EXCEPTION_I as int]
            && (o.class_id as int) < p.class_bits.len()
            && (p.class_bits[o.class_id as int] as usize) & TAG_MASK == INSTANCE_T,
        None => false,
    }
    &&& forall|i: int| ROOT_FIRST_STRING_I <= i < ROOTS_N ==> #[trigger] string_root(p, heap0, i)
}

/// The marked regions are the footprints, which do not overlap.
proof fn lemma_regions(start: usize, s: Seq<u8>, cb: Seq<u16>, l: Layout, c: &Conv)
    requires conv_ok(start, s.len() as int, c), fps_ok(start, s, cb, l, c),
    ensures
        forall|i: int, j: int| 0 <= i < NT + 2 * c.queue@.len() && 0 <= j < NT + 2 * c.queue@.len() && i != j
            ==> #[trigger] disjoint(fp_of(start, s, cb, l, c.queue@, i), fp_of(start, s, cb, l, c.queue@, j)),
{
    assert forall|i: int, j: int| 0 <= i < NT + 2 * c.queue@.len() && 0 <= j < NT + 2 * c.queue@.len() && i != j
        implies #[trigger] disjoint(fp_of(start, s, cb, l, c.queue@, i), fp_of(start, s, cb, l, c.queue@, j)) by {
        assert(c.regs@[i] == fp_of(start, s, cb, l, c.queue@, i));
        assert(c.regs@[j] == fp_of(start, s, cb, l, c.queue@, j));
        assert(disjoint(c.regs@[i], c.regs@[j]));
    }
}

/// The verifier accepted the image with `w`: `w` is its meaning, the
/// abstract program is accepted with `w.c`, a certificate for the primitive
/// table `pa`, its heap and globals satisfy the loader's contract, the
/// method headers lie in the bytecodes, and the builtin roots have their
/// kinds.
pub open spec fn witness_ok(start: usize, s: Seq<u8>, trusted: bool, pa: Seq<Seq<int>>, w: Witness) -> bool {
    &&& image_rel(start, s, trusted, w)
    &&& accepts(w.ap, w.c, trusted)
    &&& w.c.prim_arity == pa
    &&& loaded_ok(w.ap, w.c, w.heap0, w.globals0)
    &&& table_ok(w.ap.bytecodes, le32s(s, w.l.records.off as int, w.l.records.n as int))
    &&& roots_ok(w.ap, w.heap0)
    &&& regions_ok(start, s, w)
}

/// The image at `start` with bytes `s` is accepted under the rules
/// `trusted` for the primitive table `pa` (what `check` decides).
pub open spec fn image_ok(start: usize, s: Seq<u8>, trusted: bool, pa: Seq<Seq<int>>) -> bool {
    exists|w: Witness| #[trigger] witness_ok(start, s, trusted, pa, w)
}

/// The header of the object at `a`: its class id and tag (what `obj_at`
/// says of the object).
fn x_header(start: usize, s: &[u8], a: usize) -> (r: (i64, usize, usize))
    requires addr_ok(start, s@.len() as int, a), start + s@.len() <= usize::MAX,
    ensures ({
        let off = off_of(start, a);
        let h = lew(s@, off);
        &&& r.0 == (hval(h) >> 5usize) as int
        &&& r.1 == (hval(h) as usize) & TAG_MASK
        &&& (off + 2 * WS <= s@.len() ==> r.2 == lew(s@, off + WS))
    }),
{
    let off = a - HEAP_TAG_I - start;
    let h = x_lew(s, off);
    let hv = (h as isize) >> 1usize;
    let length = if s.len() - off >= 2 * WS { x_lew(s, off + WS) } else { 0 };
    ((hv >> 5usize) as i64, (hv as usize) & TAG_MASK, length)
}

/// The objects of the queue are described by `h` (after the stream).
#[verifier::opaque]
pub open spec fn read_all(start: usize, s: Seq<u8>, t: &Tables, c: &Conv, h: Seq<HeapObj>) -> bool {
    &&& tables_ok(start, s, t, c.queue@)
    &&& conv_ok(start, s.len() as int, c)
    &&& layout_bounds(start, s, t.l)
    &&& h.len() == c.queue@.len()
    &&& forall|i: int| 0 <= i < h.len() ==> #[trigger] obj_at(start, s, t.class_bits@, c.queue@, c.queue@[i], h[i])
}

pub proof fn lemma_read_all(start: usize, s: Seq<u8>, t: &Tables, c: &Conv, h: Seq<HeapObj>)
    requires
        tables_ok(start, s, t, c.queue@),
        conv_ok(start, s.len() as int, c),
        layout_bounds(start, s, t.l),
        h.len() == c.queue@.len(),
        forall|i: int| 0 <= i < h.len() ==> #[trigger] obj_at(start, s, t.class_bits@, c.queue@, c.queue@[i], h[i]),
    ensures read_all(start, s, t, c, h),
{
    reveal(read_all);
}

/// Root `i`'s object, from its header in the image: its class id, tag and
/// (for an array) length (`None` if the root is no object).
fn x_root_kind(start: usize, s: &[u8], t: &Tables, c: &Conv, Ghost(h): Ghost<Seq<HeapObj>>, i: usize, Ghost(unchecked): Ghost<bool>)
    -> (r: Option<(i64, usize, usize)>)
    requires read_all(start, s@, t, c, h), i < ROOTS_N,
    ensures
        r matches Some((cid, tag, length)) ==> (root_obj(tview(t, unchecked), h, i as int) matches Some(o) && {
            &&& o.class_id as int == cid
            &&& 0 <= cid < t.class_bits@.len()
            &&& (t.class_bits@[cid as int] as usize) & TAG_MASK == tag
            &&& tag == ODDBALL_T ==> o.body is Oddball
            &&& tag == STRING_T ==> o.body is Str
            &&& tag == INSTANCE_T ==> o.body is Instance
            &&& tag == ARRAY_T ==> o.body is Array && o.body->Array_0.len() == length
        }),
{
    proof { reveal(read_all); }
    match vix(&t.roots, i) {
        Value::Obj(id) => {
            proof { assert(val_of(c.queue@, lew(s@, fo(P_ROOTS) + WS * i), t.roots@[i as int])); }
            let a = vix(&c.queue, id);
            proof {
                assert(addr_ok(start, s@.len() as int, c.queue@[id as int]));
                lemma_obj_header(start, s@, t.class_bits@, c.queue@, c.queue@[id as int], h[id as int]);
            }
            let (cid, tag, length) = x_header(start, s, a);
            Some((cid, tag, length))
        }
        _ => None,
    }
}

/// `roots_ok`, from the objects' headers in the image: every object of
/// the queue is described by `h` (`obj_at`).
fn x_roots_ok(start: usize, s: &[u8], t: &Tables, c: &Conv, Ghost(h): Ghost<Seq<HeapObj>>, Ghost(unchecked): Ghost<bool>) -> (r: bool)
    requires read_all(start, s@, t, c, h), t.builtin@.len() == BUILTIN_N,
    ensures r ==> roots_ok(tview(t, unchecked), h),
{
    let ghost p = tview(t, unchecked);
    let mut k = 0;
    while k < 3
        invariant
            k <= 3, read_all(start, s@, t, c, h), p == tview(t, unchecked), t.builtin@.len() == BUILTIN_N,
            forall|j: int| 0 <= j < k ==> #[trigger] oddball_root(p, h, j, BUILTIN_NULL_I + j),
        decreases 3 - k,
    {
        match x_root_kind(start, s, t, c, Ghost(h), k, Ghost(unchecked)) {
            Some((cid, tag, _)) => {
                if tag != ODDBALL_T || cid != vix(&t.builtin, BUILTIN_NULL_I + k) as i64 {
                    return false;
                }
                proof { assert(oddball_root(p, h, k as int, BUILTIN_NULL_I + k)); }
            }
            None => return false,
        }
        k += 1;
    }
    match x_root_kind(start, s, t, c, Ghost(h), ROOT_EMPTY_ARRAY_I, Ghost(unchecked)) {
        Some((_, tag, length)) => {
            if tag != ARRAY_T || length != 0 {
                return false;
            }
            proof {
                let o = root_obj(p, h, ROOT_EMPTY_ARRAY_I as int)->0;
                assert(o.body->Array_0 =~= Seq::<Value>::empty());
            }
        }
        None => return false,
    }
    match x_root_kind(start, s, t, c, Ghost(h), ROOT_OOM_I, Ghost(unchecked)) {
        Some((cid, tag, _)) => {
            if tag != INSTANCE_T || cid != vix(&t.builtin, BUILTIN_EXCEPTION_I) as i64 {
                return false;
            }
        }
        None => return false,
    }
    let mut k = ROOT_FIRST_STRING_I;
    while k < ROOTS_N
        invariant
            ROOT_FIRST_STRING_I <= k <= ROOTS_N, read_all(start, s@, t, c, h), p == tview(t, unchecked),
            forall|j: int| 0 <= j < 3 ==> #[trigger] oddball_root(p, h, j, BUILTIN_NULL_I + j),
            forall|j: int| ROOT_FIRST_STRING_I <= j < k ==> #[trigger] string_root(p, h, j),
        decreases ROOTS_N - k,
    {
        match x_root_kind(start, s, t, c, Ghost(h), k, Ghost(unchecked)) {
            Some((_, tag, _)) => {
                if tag != STRING_T {
                    return false;
                }
                proof { assert(string_root(p, h, k as int)); }
            }
            None => return false,
        }
        k += 1;
    }
    proof {
    }
    true
}

// ---------------------------------------------------------------------------
// The verdict.

pub const V_ACCEPTED: usize = 0;
/// The image is malformed (`Verdict::reason`, `detail`).
pub const V_MALFORMED: usize = 1;
/// The program heap violates the loader contract (`loaded_ok`).
pub const V_HEAP: usize = 2;
/// The tables are rejected (`wf_program2`, `table_ok`).
pub const V_TABLES: usize = 3;
/// The builtin roots do not have their kinds (`roots_ok`).
pub const V_ROOTS: usize = 9;
/// The shipped certificate is malformed or rejected (`method`, `offset`).
pub const V_CERTIFICATE: usize = 6;
/// An allocation failed.
pub const V_OOM: usize = 8;

pub struct Verdict {
    pub code: usize,
    pub reason: u32,
    pub detail: usize,
    pub method: usize,
    pub offset: usize,
    pub objects: usize,
    pub bad_string: bool,
}

fn verdict(code: usize) -> (v: Verdict)
    ensures v.code == code,
{
    Verdict { code, reason: 0, detail: 0, method: 0, offset: 0, objects: 0, bad_string: false }
}

fn malformed(b: Bad) -> (v: Verdict)
    ensures v.code != V_ACCEPTED,
{
    if b.reason == R_OOM {
        return verdict(V_OOM);
    }
    Verdict { code: V_MALFORMED, reason: b.reason, detail: b.detail, method: 0, offset: 0, objects: 0, bad_string: false }
}

/// The verdict on the image at `start` with bytes `s` (after the
/// allocation header) under the rules `trusted`, with the shipped
/// certificate `cert` and the primitive table `prim_arity` of the policy:
/// `ACCEPTED` only if `image_ok`. The objects are checked one at a time as
/// they are read (none is kept); the work list is freed before the
/// certificate is checked.
#[verifier::rlimit(40)]
pub fn verify_image<P: Progress>(start: usize, s: &[u8], trusted: bool, cert: &[u8], prim_arity: &[Vec<u8>], progress: P) -> (v: Verdict)
    ensures v.code == V_ACCEPTED ==> image_ok(start, s@, trusted, prim_view(prim_arity@)),
{
    let (t, mut c) = match x_read(start, s) { Ok(x) => x, Err(b) => return malformed(b) };
    let global_count = t.globals.len() as u64;
    let ghost pv = tview(&t, trusted);
    {
        let p = t.program(trusted);
        if !crate::v2::check::x_wf_program2(&p) {
            return verdict(V_TABLES);
        }
    }
    if !x_table_ok(t.code, t.recs) {
        return verdict(V_TABLES);
    }
    // The heap: `heap_check::x_loaded_ok_stream`, with the objects read
    // from the image.
    let ghost mut h: Seq<HeapObj> = Seq::empty();
    let mut count: usize = 0;
    let mut bound: usize = 0;
    while count < c.queue.len()
        invariant
            tables_ok(start, s@, &t, c.queue@), conv_ok(start, s@.len() as int, &c), fps_ok(start, s@, t.class_bits@, t.l, &c),
            layout_bounds(start, s@, t.l),
            wf_program2(pv), pv == tview(&t, trusted),
            h.len() == count, count <= c.queue@.len(),
            forall|i: int| 0 <= i < count ==> #[trigger] obj_at(start, s@, t.class_bits@, c.queue@, c.queue@[i], h[i]),
            forall|i: int| 0 <= i < count ==> loaded_obj_ok(pv, Seq::new(bound as nat, |j: int| h[i]), #[trigger] h[i]),
        decreases MAX_OBJECTS + 1 - count,
    {
        let ghost q = c.queue@;
        let o = match x_next(start, s, &t, &mut c, count) { Ok(o) => o, Err(b) => return malformed(b) };
        let n = c.queue.len();
        let ghost hn = Seq::new(n as nat, |j: int| o@);
        let ok = {
            let p = t.program(trusted);
            crate::v2::heap_check::x_loaded_obj_ok(&p, Ghost(hn), n, &o)
        };
        if !ok {
            let mut v = verdict(V_HEAP);
            v.bad_string = crate::v2::heap_check::is_bad_string(&o);
            v.objects = count;
            return v;
        }
        let new_bound = if n > bound { n } else { bound };
        proof {
            assert forall|i: int| 0 <= i < count implies
                loaded_obj_ok(pv, Seq::new(new_bound as nat, |j: int| h[i]), #[trigger] h[i]) by {
                crate::v2::heap_check::lemma_loaded_obj_mono(pv, Seq::new(bound as nat, |j: int| h[i]), Seq::new(new_bound as nat, |j: int| h[i]), h[i]);
            }
            crate::v2::heap_check::lemma_loaded_obj_mono(pv, hn, Seq::new(new_bound as nat, |j: int| o@), o@);
            assert forall|i: int| 0 <= i < count implies #[trigger] obj_at(start, s@, t.class_bits@, c.queue@, c.queue@[i], h[i]) by {
                assert(obj_at(start, s@, t.class_bits@, q, q[i], h[i]));
                assert(c.queue@.subrange(0, q.len() as int)[i] == c.queue@[i]);
                lemma_obj_mono(start, s@, t.class_bits@, q, c.queue@, q[i], h[i]);
            }
            h = h.push(o@);
            assert forall|i: int| 0 <= i < count + 1 implies
                loaded_obj_ok(pv, Seq::new(new_bound as nat, |j: int| h[i]), #[trigger] h[i]) by {
                if i < count {
                    assert(h[i] == h.drop_last()[i]);
                }
            }
            assert forall|i: int| 0 <= i < count + 1 implies #[trigger] obj_at(start, s@, t.class_bits@, c.queue@, c.queue@[i], h[i]) by {
                if i < count {
                    assert(h[i] == h.drop_last()[i]);
                } else {
                    assert(c.queue@.subrange(0, q.len() as int)[i] == c.queue@[i]);
                }
            }
        }
        bound = new_bound;
        count += 1;
    }
    let objects = count;
    if bound > count {
        let mut v = verdict(V_HEAP);
        v.objects = objects;
        return v;
    }
    proof {
        assert forall|i: int| 0 <= i < h.len() implies loaded_obj_ok(pv, h, #[trigger] h[i]) by {
            crate::v2::heap_check::lemma_loaded_obj_mono(pv, Seq::new(bound as nat, |j: int| h[i]), h, h[i]);
        }
    }
    if !crate::v2::heap_check::x_all_good(Ghost(h), count, t.roots.as_slice()) {
        let mut v = verdict(V_HEAP);
        v.objects = objects;
        return v;
    }
    proof {
        // The literals and globals were decoded under the queue, whose
        // every address is an object of `h`: values of the heap (nothing
        // to check at run time; their values are ghost).
        lemma_vals_good(c.queue@, s@, t.l.literals.off as int, t.literals@, h);
        lemma_vals_good(c.queue@, s@, t.l.globals.off as int, t.globals@, h);
    }
    proof { lemma_read_all(start, s@, &t, &c, h); }
    if !x_roots_ok(start, s, &t, &c, Ghost(h), Ghost(trusted)) {
        let mut v = verdict(V_ROOTS);
        v.objects = objects;
        return v;
    }
    let ghost addrs = c.queue@;
    proof { lemma_regions(start, s@, t.class_bits@, t.l, &c); }
    // The work list is not needed any more (the checker's peak memory).
    release(c);
    let res = {
        let p = t.program(trusted);
        crate::progress::verify_shipped_progress(&p, cert, global_count, prim_arity, trusted, progress)
    };
    let mut v = match res {
        Ok((true, _, _)) => verdict(V_ACCEPTED),
        Ok((false, at, off)) => {
            let mut v = verdict(V_CERTIFICATE);
            v.method = at;
            v.offset = off;
            v
        }
        Err(_) => verdict(V_OOM),
    };
    v.objects = objects;
    proof {
        if v.code == V_ACCEPTED {
            let c = choose|c: Cert| accepts(pv, c, trusted) && #[trigger] c.global_count == global_count as int
                && c.prim_arity == prim_view(prim_arity@);
            let w = Witness { l: t.l, ap: pv, heap0: h, globals0: t.globals@, addrs, c };
            let code = s@.subrange(t.l.bytecodes.off as int, t.l.bytecodes.off + t.l.bytecodes.n);
            let recs = le32s(s@, t.l.records.off as int, t.l.records.n as int);
            assert(pv.methods =~= Seq::new(recs.len(), |i: int| minfo(vdecode(code, recs, i), t.l.max_height as u16)));
            assert(tables_rel(s@, t.l, pv));
            assert(image_rel(start, s@, trusted, w));
            assert(loaded_ok(pv, c, h, t.globals@));
            assert(witness_ok(start, s@, trusted, prim_view(prim_arity@), w));
        }
    }
    v
}

} // verus!
