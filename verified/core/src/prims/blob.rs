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

//! Byte arrays, strings and blobs (src/primitive_core.cc): byte_array_*
//! (not the external ones), string_length/at/raw_at/compare/hash_code/
//! slice/add, concat_strings, blob_equals/hash_code/index_of,
//! string_rune_count, string_write_to_byte_array, the JSON helpers.
//!
//! A blob argument (`Object::byte_content`) is a string, a byte array with
//! raw bytes, or a slice or copy-on-write wrapper of one, nested at most
//! `MAX_BYTE_CONTENT_DEPTH` instances deep; `blob_arg` follows the
//! wrappers iteratively and returns a view of the bytes (`Blob`: content,
//! start, length) whose bounds are proven. A mutable blob
//! (`Object::mutable_byte_content`) is the same for byte arrays outside the
//! program heap; an immutable copy-on-write wrapper (which C++ copies,
//! allocating) is not ported.
//!
//! Functional specifications: lengths, indexing and bounds of plain strings
//! and byte arrays; the rest is at the contract level.

use vstd::prelude::*;
use crate::layout::*;
use crate::abs::*;
use crate::exec::*;
use crate::view::*;
use crate::prims::*;
use crate::prims::array::{array_arg, word_arg, int32_arg, is_ro};
#[cfg(verus_keep_ghost)]
use crate::prims::array::{lemma_element_good, lemma_field_good, lemma_post_set_field};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::sound::task_class;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::verifier::task_class_ok;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::types::p1;
#[cfg(verus_keep_ghost)]
use toit_spec::spec_common::class_tag;
use crate::prims::index as ix;
use crate::prims::fp;
use toit_spec::types::{Value, HeapObj, Body};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::sound::good;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim_core_format::{digits, digit_char, format_magnitude, format_text, decimal_digits, short_decimal};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim_core_blob::{blob_bytes, blob_bytes_at, blob_maybe_opaque};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim_core_read as rd;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim_core_misc::rune_utf8;
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim_core_string::{string_family_contract, utf8_decode, utf8_char_at, utf8_payload,
    utf8_sequence_length, hash_upto, string_hash, concat_prefix, string_part};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim_core_blob::{MutDest, mut_range, mut_dest, mut_dest_at, unshared, write_bytes};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim_core_bytes::{bytes_family_contract, dest_rest, mut_dest_outcome, byte_of, le_bytes, be_bytes, pow256, be_nat, msb_first, read_value};
#[cfg(verus_keep_ghost)]
use toit_spec::v2::prim_core_utf::*;

verus! {

pub const MAX_BYTE_CONTENT_DEPTH: usize = 8;

/// Which byte contents an argument may have.
pub const STRINGS_ONLY: u8 = 0;
pub const STRINGS_OR_BYTE_ARRAYS: u8 = 1;
/// A mutable blob (writable byte arrays).
pub const MUTABLE: u8 = 2;

/// The bytes `c[start..start+len]`.
pub struct Blob {
    pub c: Content,
    pub start: usize,
    pub len: usize,
}

pub open spec fn blob_ok(h: &Heap, b: &Blob) -> bool {
    &&& content_ok(h, &b.c)
    &&& b.start + b.len <= b.c.slen()
    &&& b.c.slen() <= usize::MAX
}

/// The result of decoding a blob argument.
pub enum BlobArg {
    Ok(Blob),
    /// Not a blob: fail with this root.
    Fail(usize),
    /// A case C++ handles: an immutable copy-on-write receiver of a mutable
    /// blob, or (as a mutable blob) a byte array a transferring send
    /// neutered.
    NotPorted,
    /// An empty blob outside the model: a byte array the model treats as
    /// opaque (TRUSTED.md V5) that is raw bytes of length 0 at a null
    /// address (a transferring send neutered it; the C++ decodes it to an
    /// empty blob), or an empty slice of one. Only for a mode other than
    /// MUTABLE.
    Empty,
}

/// The ids and class ids the blob decoding needs.
pub struct BlobClasses {
    pub cow: usize,
    pub ba_slice: usize,
    pub str_slice: usize,
    pub str_byte_slice: usize,
}

pub open spec fn classes_ok(p: &Program, k: &BlobClasses) -> bool {
    &&& k.cow == p.byte_array_cow_class_id
    &&& k.ba_slice == p.byte_array_slice_class_id
    &&& k.str_slice == p.ap@.builtin[BUILTIN_STRING_SLICE as int]
    &&& k.str_byte_slice == p.ap@.builtin[BUILTIN_STRING_BYTE_SLICE as int]
}

#[inline(always)]
pub fn blob_classes(p: &Program, h: &Heap) -> (r: BlobClasses)
    requires heap_inv(p, h),
    ensures classes_ok(p, &r),
{
    BlobClasses {
        cow: p.byte_array_cow_class_id,
        ba_slice: p.byte_array_slice_class_id,
        str_slice: builtin_class(p, h, BUILTIN_STRING_SLICE),
        str_byte_slice: builtin_class(p, h, BUILTIN_STRING_BYTE_SLICE),
    }
}

/// The bytes `b` views: `c[start..start+len]` of its object.
pub open spec fn blob_view(h: &Heap, b: &Blob) -> Seq<u8> {
    content(h.objs()[b.c.id()]).subrange(b.start as int, b.start + b.len)
}

/// One slice range of a wrapper applied to bytes (`apply_ranges`' step;
/// `prim_core_blob::blob_bytes_at` of a slice): whether the
/// wrapper is a slice (`slice`; else a copy-on-write wrapper, no range).
pub open spec fn range_step(s: Option<Seq<u8>>, slice: bool, f: i64, t: i64) -> Option<Seq<u8>> {
    match s {
        None => None,
        Some(x) => if !slice { Some(x) }
            else if 0 <= f <= t <= x.len() { Some(x.subrange(f as int, t as int)) }
            else { None },
    }
}

/// The ranges `lo..d` applied to `s`, `lo` outermost (the innermost range,
/// `d - 1`, first).
pub open spec fn wrap(s: Option<Seq<u8>>, froms: Seq<i64>, tos: Seq<i64>, has: Seq<bool>, lo: int, d: int) -> Option<Seq<u8>>
    decreases d - lo,
{
    if lo >= d { s } else { range_step(wrap(s, froms, tos, has, lo + 1, d), has[lo], froms[lo], tos[lo]) }
}

pub proof fn lemma_wrap_none(froms: Seq<i64>, tos: Seq<i64>, has: Seq<bool>, lo: int, k: int, d: int, s: Option<Seq<u8>>)
    requires lo <= k <= d, wrap(s, froms, tos, has, k, d) is None,
    ensures wrap(s, froms, tos, has, lo, d) is None,
    decreases k - lo,
{
    if lo < k { lemma_wrap_none(froms, tos, has, lo + 1, k, d, s); }
}

/// `wrap` reads only the entries `lo..d`.
pub proof fn lemma_wrap_frame(s: Option<Seq<u8>>, f1: Seq<i64>, t1: Seq<i64>, h1: Seq<bool>,
    f2: Seq<i64>, t2: Seq<i64>, h2: Seq<bool>, lo: int, d: int)
    requires forall|i: int| lo <= i < d ==> f1[i] == f2[i] && t1[i] == t2[i] && h1[i] == h2[i],
    ensures wrap(s, f1, t1, h1, lo, d) == wrap(s, f2, t2, h2, lo, d),
    decreases d - lo,
{
    if lo < d { lemma_wrap_frame(s, f1, t1, h1, f2, t2, h2, lo + 1, d); }
}

/// Applying range `d` first and then `lo..d` is applying `lo..d+1`.
pub proof fn lemma_wrap_extend(y: Option<Seq<u8>>, froms: Seq<i64>, tos: Seq<i64>, has: Seq<bool>, lo: int, d: int)
    requires 0 <= lo <= d,
    ensures wrap(range_step(y, has[d], froms[d], tos[d]), froms, tos, has, lo, d) == wrap(y, froms, tos, has, lo, d + 1),
    decreases d - lo,
{
    if lo < d { lemma_wrap_extend(y, froms, tos, has, lo + 1, d); }
    else { assert(wrap(y, froms, tos, has, d + 1, d + 1) == y); }
}

/// `range_step` on positions: the range `f..t` of the view `start..start+len`.
pub open spec fn pos_step(x: Option<(int, int)>, slice: bool, f: i64, t: i64) -> Option<(int, int)> {
    match x {
        None => None,
        Some((s, l)) => if !slice { x }
            else if 0 <= f <= t <= l { Some((s + f, (t - f) as int)) }
            else { None },
    }
}

/// `wrap` on positions.
pub open spec fn pos_wrap(x: Option<(int, int)>, froms: Seq<i64>, tos: Seq<i64>, has: Seq<bool>, lo: int, d: int) -> Option<(int, int)>
    decreases d - lo,
{
    if lo >= d { x } else { pos_step(pos_wrap(x, froms, tos, has, lo + 1, d), has[lo], froms[lo], tos[lo]) }
}

pub proof fn lemma_pos_wrap_none(froms: Seq<i64>, tos: Seq<i64>, has: Seq<bool>, lo: int, k: int, d: int, x: Option<(int, int)>)
    requires lo <= k <= d, pos_wrap(x, froms, tos, has, k, d) is None,
    ensures pos_wrap(x, froms, tos, has, lo, d) is None,
    decreases k - lo,
{
    if lo < k { lemma_pos_wrap_none(froms, tos, has, lo + 1, k, d, x); }
}

/// `wrap` on decoded destinations (`prim_core_blob::mut_range`).
pub open spec fn mut_step(x: MutDest, slice: bool, f: i64, t: i64) -> MutDest {
    if slice { mut_range(x, f, t) } else { x }
}

pub open spec fn mut_wrap(x: MutDest, froms: Seq<i64>, tos: Seq<i64>, has: Seq<bool>, lo: int, d: int) -> MutDest
    decreases d - lo,
{
    if lo >= d { x } else { mut_step(mut_wrap(x, froms, tos, has, lo + 1, d), has[lo], froms[lo], tos[lo]) }
}

/// Failures, opaque and unstated destinations stay what they are.
pub proof fn lemma_mut_wrap_fixed(x: MutDest, froms: Seq<i64>, tos: Seq<i64>, has: Seq<bool>, lo: int, d: int)
    requires x is Fail || x is Opaque || x is Other,
    ensures mut_wrap(x, froms, tos, has, lo, d) == x,
    decreases d - lo,
{
    if lo < d { lemma_mut_wrap_fixed(x, froms, tos, has, lo + 1, d); }
}

/// The ranges applied to a view are the positions `pos_wrap` computes.
pub proof fn lemma_mut_wrap_view(id: int, s0: int, l0: int, froms: Seq<i64>, tos: Seq<i64>, has: Seq<bool>, lo: int, d: int)
    ensures mut_wrap(MutDest::View(id, s0, l0), froms, tos, has, lo, d) == (match pos_wrap(Some((s0, l0)), froms, tos, has, lo, d) {
            Some((s, l)) => MutDest::View(id, s, l),
            None => MutDest::Fail(toit_spec::v2::prim_core::R_WRONG_OBJECT_TYPE),
        }),
    decreases d - lo,
{
    if lo < d { lemma_mut_wrap_view(id, s0, l0, froms, tos, has, lo + 1, d); }
}

/// The same for the view of an unshared copy-on-write wrapper.
pub proof fn lemma_mut_wrap_unshare(w: int, b: Seq<u8>, s0: int, l0: int, froms: Seq<i64>, tos: Seq<i64>, has: Seq<bool>, lo: int, d: int)
    ensures mut_wrap(MutDest::Unshare(w, b, true, s0, l0), froms, tos, has, lo, d) == (match pos_wrap(Some((s0, l0)), froms, tos, has, lo, d) {
            Some((s, l)) => MutDest::Unshare(w, b, true, s, l),
            None => MutDest::Unshare(w, b, false, 0, 0),
        }),
    decreases d - lo,
{
    if lo < d { lemma_mut_wrap_unshare(w, b, s0, l0, froms, tos, has, lo + 1, d); }
}

pub proof fn lemma_mut_wrap_frame(x: MutDest, f1: Seq<i64>, t1: Seq<i64>, h1: Seq<bool>,
    f2: Seq<i64>, t2: Seq<i64>, h2: Seq<bool>, lo: int, d: int)
    requires forall|i: int| lo <= i < d ==> f1[i] == f2[i] && t1[i] == t2[i] && h1[i] == h2[i],
    ensures mut_wrap(x, f1, t1, h1, lo, d) == mut_wrap(x, f2, t2, h2, lo, d),
    decreases d - lo,
{
    if lo < d { lemma_mut_wrap_frame(x, f1, t1, h1, f2, t2, h2, lo + 1, d); }
}

pub proof fn lemma_mut_wrap_extend(y: MutDest, froms: Seq<i64>, tos: Seq<i64>, has: Seq<bool>, lo: int, d: int)
    requires 0 <= lo <= d,
    ensures mut_wrap(mut_step(y, has[d], froms[d], tos[d]), froms, tos, has, lo, d) == mut_wrap(y, froms, tos, has, lo, d + 1),
    decreases d - lo,
{
    if lo < d { lemma_mut_wrap_extend(y, froms, tos, has, lo + 1, d); }
    else { assert(mut_wrap(y, froms, tos, has, d + 1, d + 1) == y); }
}

/// Applies the slice ranges `has/froms/tos[0..depth]`, innermost first,
/// to the bytes `base[0..base.len()]`.
fn apply_ranges(base: Content, froms: &[i64; 8], tos: &[i64; 8], has: &[bool; 8], depth: usize) -> (r: Option<Blob>)
    requires depth <= MAX_BYTE_CONTENT_DEPTH,
    ensures r is Some ==> r->Some_0.c == base && r->Some_0.start + r->Some_0.len <= base.slen()
        && base.slen() <= usize::MAX,
        forall|s: Seq<u8>| s.len() == base.slen() ==> #[trigger] wrap(Some(s), froms@, tos@, has@, 0, depth as int)
            == (match r { Some(b) => Some(s.subrange(b.start as int, b.start + b.len)), None => None }),
        pos_wrap(Some((0, base.slen() as int)), froms@, tos@, has@, 0, depth as int)
            == (match r { Some(b) => Some((b.start as int, b.len as int)), None => None }),
{
    let mut start: usize = 0;
    let mut len: usize = base.len();
    let mut d = depth;
    proof {
        assert forall|s: Seq<u8>| s.len() == base.slen() implies #[trigger] wrap(Some(s), froms@, tos@, has@, d as int, depth as int)
            == Some(s.subrange(start as int, start + len)) by {
            assert(s.subrange(0, s.len() as int) =~= s);
        }
    }
    while d > 0
        invariant
            d <= depth, depth <= MAX_BYTE_CONTENT_DEPTH,
            froms@.len() == 8, tos@.len() == 8, has@.len() == 8,
            start + len <= base.slen(), base.slen() <= usize::MAX,
            pos_wrap(Some((0, base.slen() as int)), froms@, tos@, has@, d as int, depth as int) == Some((start as int, len as int)),
            forall|s: Seq<u8>| s.len() == base.slen() ==> #[trigger] wrap(Some(s), froms@, tos@, has@, d as int, depth as int)
                == Some(s.subrange(start as int, start + len)),
        decreases d,
    {
        d -= 1;
        // `d & 7` is `d`: the mask lets LLVM drop the bounds checks at
        // opt-levels s and z too (no panic path, vmverify's nopanic_check.sh).
        let i = d & 7;
        assert(i == d) by (bit_vector) requires i == d & 7, d < 8;
        let ghost start0 = start;
        let ghost len0 = len;
        if has[i] {
            let f = froms[i];
            let t = tos[i];
            if !(0 <= f && f <= t && (t as u64) <= (len as u64)) {
                proof {
                    assert forall|s: Seq<u8>| s.len() == base.slen() implies #[trigger] wrap(Some(s), froms@, tos@, has@, 0, depth as int) is None by {
                        assert(wrap(Some(s), froms@, tos@, has@, d + 1, depth as int) == Some(s.subrange(start0 as int, start0 + len0)));
                        assert(wrap(Some(s), froms@, tos@, has@, d as int, depth as int) is None);
                        lemma_wrap_none(froms@, tos@, has@, 0, d as int, depth as int, Some(s));
                    }
                    lemma_pos_wrap_none(froms@, tos@, has@, 0, d as int, depth as int, Some((0, base.slen() as int)));
                }
                return None;
            }
            start = start + f as usize;
            len = (t - f) as usize;
            proof {
                assert forall|s: Seq<u8>| s.len() == base.slen() implies #[trigger] wrap(Some(s), froms@, tos@, has@, d as int, depth as int)
                    == Some(s.subrange(start as int, start + len)) by {
                    let x = s.subrange(start0 as int, start0 + len0);
                    assert(wrap(Some(s), froms@, tos@, has@, d + 1, depth as int) == Some(x));
                    assert(x.subrange(f as int, t as int) =~= s.subrange(start as int, start + len));
                }
            }
        } else {
            proof {
                assert forall|s: Seq<u8>| s.len() == base.slen() implies #[trigger] wrap(Some(s), froms@, tos@, has@, d as int, depth as int)
                    == Some(s.subrange(start as int, start + len)) by {
                    assert(wrap(Some(s), froms@, tos@, has@, d + 1, depth as int) == Some(s.subrange(start as int, start + len)));
                }
            }
        }
    }
    Some(Blob { c: base, start, len })
}

/// The slice ranges `has/froms/tos[lo..d]` are all `0..0`.
pub open spec fn ranges_empty(froms: Seq<i64>, tos: Seq<i64>, has: Seq<bool>, lo: int, d: int) -> bool {
    forall|i: int| lo <= i < d && #[trigger] has[i] ==> froms[i] == 0 && tos[i] == 0
}

/// One more wrapper (range `d`): empty ranges `0..d+1` are empty ranges
/// `0..d` before the step and an empty range `d`.
pub proof fn lemma_opaque_step(f0: Seq<i64>, t0: Seq<i64>, h0: Seq<bool>, f1: Seq<i64>, t1: Seq<i64>, h1: Seq<bool>, d: int)
    requires 0 <= d, forall|i: int| 0 <= i < d ==> f0[i] == f1[i] && t0[i] == t1[i] && h0[i] == h1[i],
    ensures ranges_empty(f1, t1, h1, 0, d + 1) ==> ranges_empty(f0, t0, h0, 0, d) && (h1[d] ==> f1[d] == 0 && t1[d] == 0),
{
    if ranges_empty(f1, t1, h1, 0, d + 1) {
        assert forall|i: int| 0 <= i < d && #[trigger] h0[i] implies f0[i] == 0 && t0[i] == 0 by {
            assert(h1[i]);
        }
        if h1[d] { assert(0 <= d < d + 1 && h1[d]); }
    }
}

/// The slice ranges `has/froms/tos[0..depth]` applied to an empty blob
/// (`apply_ranges` of a base of length 0): each must be `0..0`.
fn empty_ranges(froms: &[i64; 8], tos: &[i64; 8], has: &[bool; 8], depth: usize) -> (r: bool)
    requires depth <= MAX_BYTE_CONTENT_DEPTH,
    ensures r == ranges_empty(froms@, tos@, has@, 0, depth as int),
{
    let mut d = depth;
    while d > 0
        invariant
            d <= depth, depth <= MAX_BYTE_CONTENT_DEPTH,
            froms@.len() == 8, tos@.len() == 8, has@.len() == 8,
            ranges_empty(froms@, tos@, has@, d as int, depth as int),
        decreases d,
    {
        d -= 1;
        let i = d & 7;
        assert(i == d) by (bit_vector) requires i == d & 7, d < 8;
        if has[i] && !(froms[i] == 0 && tos[i] == 0) { return false; }
    }
    true
}

/// The bytes the result of decoding `v` stands for (`blob_bytes_at`): those
/// of an `Ok` blob, none otherwise.
pub open spec fn arg_bytes(h: &Heap, r: &BlobArg) -> Option<Seq<u8>> {
    match r { BlobArg::Ok(b) => Some(blob_view(h, b)), _ => None }
}

/// `Object::byte_content` (`mode` STRINGS_ONLY or STRINGS_OR_BYTE_ARRAYS)
/// and `Object::mutable_byte_content` (`mode` MUTABLE), starting at wrapper
/// depth `start_depth` (`<= MAX_BYTE_CONTENT_DEPTH`). For the first two
/// modes the bytes are the spec's `blob_bytes_at` (an `Ok` blob exactly when
/// that has bytes).
pub fn blob_arg_at(h: &Heap, p: &Program, k: &BlobClasses, w: usize, Ghost(v): Ghost<Value>, mode: u8,
    start_depth: usize) -> (r: BlobArg)
    requires
        heap_inv(p, h), mode <= MUTABLE, start_depth <= MAX_BYTE_CONTENT_DEPTH,
        w == enc(h.addrs(), v), good(h.objs(), v), encodable(h.addrs(), v),
        classes_ok(p, k),
    ensures
        r is Ok ==> blob_ok(h, &r->Ok_0) && (mode == MUTABLE ==> r->Ok_0.c.writable()),
        r is Fail ==> r->Fail_0 == ROOT_WRONG_OBJECT_TYPE || r->Fail_0 == ROOT_PERMISSION_DENIED,
        mode != MUTABLE && r is Fail ==> r->Fail_0 == ROOT_WRONG_OBJECT_TYPE,
        mode == STRINGS_ONLY ==> !(r is NotPorted),
        mode != MUTABLE ==> !(r is NotPorted),
        r is Empty ==> mode == STRINGS_OR_BYTE_ARRAYS,
        (start_depth == 0 && mode != MUTABLE && v is Obj && h.objs()[v->Obj_0 as int].body is Str) ==> r is Ok
            && r->Ok_0.c.id() == v->Obj_0 as int && r->Ok_0.start == 0
            && r->Ok_0.len == content(h.objs()[v->Obj_0 as int]).len(),
        mode != MUTABLE ==> blob_bytes_at(p.ap@, h.objs(), v, mode, (MAX_BYTE_CONTENT_DEPTH - start_depth) as nat)
            == arg_bytes(h, &r),
        r is Empty ==> blob_maybe_opaque(p.ap@, h.objs(), v, mode, (MAX_BYTE_CONTENT_DEPTH - start_depth) as nat),
{
    let ghost ap = p.ap@;
    let ghost fuel0 = (MAX_BYTE_CONTENT_DEPTH - start_depth) as int;
    proof {
        lemma_word(h, w, v);
        assert(prog_rel(p, h.objs(), h.addrs()));
        assert(h.class_bits() == ap.class_bits);
    }
    // A string (the common case).
    if mode != MUTABLE && w & 1 == 1 {
        let ghost id = v->Obj_0 as int;
        proof {
            assert(heap_model_ok(h.objs(), h.addrs(), h.class_bits()));
            assert(obj_model_ok(h.objs()[id], h.class_bits(), h.addrs()));
        }
        if h.class_tag(w, Ghost(id)) == STRING_TAG {
            let c = h.string_content(w, Ghost(id));
            let n = c.len();
            proof {
                let s = content(h.objs()[id]);
                assert(s.subrange(0, n as int) =~= s);
            }
            return BlobArg::Ok(Blob { c, start: 0, len: n });
        }
    }
    let mut cur = w;
    let ghost mut cv = v;
    let mut froms: [i64; 8] = [0i64; 8];
    let mut tos: [i64; 8] = [0i64; 8];
    let mut has: [bool; 8] = [false; 8];
    let mut depth: usize = 0;
    proof {
        if v is Obj {
            let id = v->Obj_0 as int;
            assert(heap_model_ok(h.objs(), h.addrs(), h.class_bits()));
            assert(obj_model_ok(h.objs()[id], h.class_bits(), h.addrs()));
        }
    }
    loop
        invariant
            !(mode != MUTABLE && v is Obj && h.objs()[v->Obj_0 as int].body is Str),
            heap_inv(p, h), mode <= MUTABLE,
            depth <= MAX_BYTE_CONTENT_DEPTH - start_depth,
            start_depth <= MAX_BYTE_CONTENT_DEPTH,
            cur == enc(h.addrs(), cv), good(h.objs(), cv), encodable(h.addrs(), cv),
            froms@.len() == 8, tos@.len() == 8, has@.len() == 8,
            classes_ok(p, k),
            k.cow as int == ap.builtin[toit_spec::spec_common::BYTE_ARRAY_COW_CLASS] as int,
            k.ba_slice as int == ap.builtin[toit_spec::spec_common::BYTE_ARRAY_SLICE_CLASS] as int,
            ap == p.ap@, fuel0 == MAX_BYTE_CONTENT_DEPTH - start_depth,
            h.class_bits() == ap.class_bits,
            mode != MUTABLE ==> blob_bytes_at(ap, h.objs(), v, mode, fuel0 as nat)
                == wrap(blob_bytes_at(ap, h.objs(), cv, mode, (fuel0 - depth) as nat), froms@, tos@, has@, 0, depth as int),
            mode != MUTABLE ==> (blob_maybe_opaque(ap, h.objs(), cv, mode, (fuel0 - depth) as nat)
                && ranges_empty(froms@, tos@, has@, 0, depth as int)
                ==> blob_maybe_opaque(ap, h.objs(), v, mode, fuel0 as nat)),
        decreases MAX_BYTE_CONTENT_DEPTH - start_depth + 1 - depth,
    {
        proof { lemma_word(h, cur, cv); }
        let ghost fuel = (fuel0 - depth) as nat;
        if cur & 1 == 0 {
            proof { lemma_wrap_none(froms@, tos@, has@, 0, depth as int, depth as int, None); }
            return BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE);
        }
        let ghost id = cv->Obj_0 as int;
        proof {
            assert(heap_model_ok(h.objs(), h.addrs(), h.class_bits()));
            assert(obj_model_ok(h.objs()[id], h.class_bits(), h.addrs()));
            assert(h.objs()[id].ro == in_ro(p, h.addrs()[id]));
        }
        if mode == MUTABLE && is_ro(p, cur) { return BlobArg::Fail(ROOT_PERMISSION_DENIED); }
        let tag = h.class_tag(cur, Ghost(id));
        if tag == STRING_TAG {
            if mode == MUTABLE { return BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE); }
            let base = h.string_content(cur, Ghost(id));
            let r = apply_ranges(base, &froms, &tos, &has, depth);
            proof {
                let s = content(h.objs()[id]);
                assert(blob_bytes_at(ap, h.objs(), cv, mode, fuel) == Some(s));
                assert(wrap(Some(s), froms@, tos@, has@, 0, depth as int) == (match r {
                    Some(b) => Some(s.subrange(b.start as int, b.start + b.len)), None => None }));
            }
            return match r {
                Some(b) => BlobArg::Ok(b),
                None => BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE),
            };
        }
        if tag == BYTE_ARRAY_TAG {
            if mode == STRINGS_ONLY {
                proof { lemma_wrap_none(froms@, tos@, has@, 0, depth as int, depth as int, None); }
                return BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE);
            }
            if h.bytes_len(cur, Ghost(id)).is_none() {
                proof { lemma_wrap_none(froms@, tos@, has@, 0, depth as int, depth as int, None); }
                let (etag, elen) = h.opaque_tag_len(cur, Ghost(id));
                if etag != RAW_BYTE_TAG || elen != 0 { return BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE); }
                if mode == MUTABLE { return BlobArg::NotPorted; }
                proof {
                    // An opaque byte array: no string, no instance (the tag), no
                    // byte array of the model.
                    assert(tag_bits(h.class_bits(), h.objs()[id].class_id as int) == BYTE_ARRAY_TAG as int);
                    assert(!(h.objs()[id].body is Str) && !(h.objs()[id].body is Instance));
                    assert(blob_maybe_opaque(ap, h.objs(), cv, mode, fuel));
                }
                return if empty_ranges(&froms, &tos, &has, depth) { BlobArg::Empty } else { BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE) };
            }
            let base = h.byte_array_content(cur, Ghost(id), mode == MUTABLE);
            let r = apply_ranges(base, &froms, &tos, &has, depth);
            proof {
                let s = content(h.objs()[id]);
                if mode != MUTABLE {
                    assert(blob_bytes_at(ap, h.objs(), cv, mode, fuel) == Some(s));
                    assert(wrap(Some(s), froms@, tos@, has@, 0, depth as int) == (match r {
                        Some(b) => Some(s.subrange(b.start as int, b.start + b.len)), None => None }));
                }
            }
            return match r {
                Some(b) => BlobArg::Ok(b),
                None => BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE),
            };
        }
        if tag != INSTANCE_TAG || depth >= MAX_BYTE_CONTENT_DEPTH || start_depth >= MAX_BYTE_CONTENT_DEPTH - depth {
            proof {
                assert(blob_bytes_at(ap, h.objs(), cv, mode, fuel) is None);
                lemma_wrap_none(froms@, tos@, has@, 0, depth as int, depth as int, None);
            }
            return BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE);
        }
        let cid = h.class_id(cur, Ghost(id));
        if cid >= p.class_bits.len() {
            proof { lemma_wrap_none(froms@, tos@, has@, 0, depth as int, depth as int, None); }
            return BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE);
        }
        let fields = (((p.class_bits.at(cid) >> 5u16) & 0x7ffu16) as usize);
        let c = cid;
        proof {
            assert(h.objs()[id].body is Instance);
            assert(h.objs()[id].body->Instance_0.len() == ifc_bits(h.class_bits(), cid as int));
            assert(p.class_bits@ == ap.class_bits);
        }
        if mode != STRINGS_ONLY && c == k.cow {
            if fields < 3 {
                proof { lemma_wrap_none(froms@, tos@, has@, 0, depth as int, depth as int, None); }
                return BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE);
            }
            proof {
                assert(h.class_bits() == p.class_bits@) by { assert(prog_rel(p, h.objs(), h.addrs())); }
                lemma_field_good(p, h, id, 0);
                lemma_field_good(p, h, id, 1);
            }
            if mode == MUTABLE {
                let is_mutable = h.field(cur, 1, Ghost(id));
                if is_mutable != p.true_ { return BlobArg::NotPorted; }
            }
            let next = h.field(cur, 0, Ghost(id));
            let ghost f0 = h.objs()[id].body->Instance_0[0];
            let ghost fr0 = froms@; let ghost to0 = tos@; let ghost has0 = has@;
            has[depth] = false;
            proof {
                if mode != MUTABLE {
                    let y = blob_bytes_at(ap, h.objs(), f0, mode, (fuel - 1) as nat);
                    assert(blob_bytes_at(ap, h.objs(), cv, mode, fuel) == y);
                    assert(range_step(y, has@[depth as int], froms@[depth as int], tos@[depth as int]) == y);
                    lemma_wrap_frame(y, fr0, to0, has0, froms@, tos@, has@, 0, depth as int);
                    lemma_wrap_extend(y, froms@, tos@, has@, 0, depth as int);
                    lemma_opaque_step(fr0, to0, has0, froms@, tos@, has@, depth as int);
                    assert(h.objs()[id].body->Instance_0.len() >= 2);
                    assert(blob_maybe_opaque(ap, h.objs(), f0, mode, (fuel - 1) as nat)
                        ==> blob_maybe_opaque(ap, h.objs(), cv, mode, fuel));
                }
                cv = f0;
            }
            cur = next;
        } else if (mode != STRINGS_ONLY && c == k.ba_slice) || c == k.str_slice || c == k.str_byte_slice {
            if mode == MUTABLE && c != k.ba_slice { return BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE); }
            if fields < 4 {
                proof { lemma_wrap_none(froms@, tos@, has@, 0, depth as int, depth as int, None); }
                return BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE);
            }
            proof {
                assert(h.class_bits() == p.class_bits@) by { assert(prog_rel(p, h.objs(), h.addrs())); }
                lemma_field_good(p, h, id, 0);
                lemma_field_good(p, h, id, 1);
                lemma_field_good(p, h, id, 2);
            }
            let wrapped = h.field(cur, 0, Ghost(id));
            let fw = h.field(cur, 1, Ghost(id));
            let tw = h.field(cur, 2, Ghost(id));
            let ghost fs = h.objs()[id].body->Instance_0;
            proof {
                lemma_word(h, wrapped, fs[0]);
                lemma_word(h, fw, fs[1]);
                lemma_word(h, tw, fs[2]);
            }
            if wrapped & 1 == 0 || fw & 1 != 0 || tw & 1 != 0 {
                proof {
                    if mode != MUTABLE {
                        assert(blob_bytes_at(ap, h.objs(), cv, mode, fuel) is None);
                        lemma_wrap_none(froms@, tos@, has@, 0, depth as int, depth as int, None);
                    }
                }
                return BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE);
            }
            let ghost fr0 = froms@; let ghost to0 = tos@; let ghost has0 = has@;
            froms[depth] = smi_of_word(fw);
            tos[depth] = smi_of_word(tw);
            has[depth] = true;
            proof {
                if mode != MUTABLE {
                    let y = blob_bytes_at(ap, h.objs(), fs[0], mode, (fuel - 1) as nat);
                    assert(blob_bytes_at(ap, h.objs(), cv, mode, fuel)
                        == range_step(y, has@[depth as int], froms@[depth as int], tos@[depth as int]));
                    lemma_wrap_frame(range_step(y, has@[depth as int], froms@[depth as int], tos@[depth as int]),
                        fr0, to0, has0, froms@, tos@, has@, 0, depth as int);
                    lemma_wrap_extend(y, froms@, tos@, has@, 0, depth as int);
                    lemma_opaque_step(fr0, to0, has0, froms@, tos@, has@, depth as int);
                    assert(fs.len() >= 3);
                    assert(fs[1] == Value::Smi(froms@[depth as int]) && fs[2] == Value::Smi(tos@[depth as int]));
                    assert(blob_maybe_opaque(ap, h.objs(), fs[0], mode, (fuel - 1) as nat)
                        && froms@[depth as int] == 0 && tos@[depth as int] == 0
                        ==> blob_maybe_opaque(ap, h.objs(), cv, mode, fuel));
                }
                cv = fs[0];
            }
            cur = wrapped;
        } else {
            proof {
                if mode != MUTABLE {
                    assert(blob_bytes_at(ap, h.objs(), cv, mode, fuel) is None);
                    lemma_wrap_none(froms@, tos@, has@, 0, depth as int, depth as int, None);
                }
            }
            return BlobArg::Fail(ROOT_WRONG_OBJECT_TYPE);
        }
        depth += 1;
    }
}

/// `Object::byte_content` (`mode` STRINGS_ONLY or STRINGS_OR_BYTE_ARRAYS)
/// and `Object::mutable_byte_content` (`mode` MUTABLE).
#[inline(always)]
pub fn blob_arg(h: &Heap, p: &Program, k: &BlobClasses, w: usize, Ghost(v): Ghost<Value>, mode: u8) -> (r: BlobArg)
    requires
        heap_inv(p, h), mode <= MUTABLE,
        classes_ok(p, k),
        w == enc(h.addrs(), v), good(h.objs(), v), encodable(h.addrs(), v),
    ensures
        r is Ok ==> blob_ok(h, &r->Ok_0) && (mode == MUTABLE ==> r->Ok_0.c.writable()),
        r is Fail ==> r->Fail_0 == ROOT_WRONG_OBJECT_TYPE || r->Fail_0 == ROOT_PERMISSION_DENIED,
        mode != MUTABLE && r is Fail ==> r->Fail_0 == ROOT_WRONG_OBJECT_TYPE,
        mode == STRINGS_ONLY ==> !(r is NotPorted),
        mode != MUTABLE ==> !(r is NotPorted),
        r is Empty ==> mode == STRINGS_OR_BYTE_ARRAYS,
        (mode != MUTABLE && v is Obj && h.objs()[v->Obj_0 as int].body is Str) ==> r is Ok
            && r->Ok_0.c.id() == v->Obj_0 as int && r->Ok_0.start == 0
            && r->Ok_0.len == content(h.objs()[v->Obj_0 as int]).len(),
        mode != MUTABLE ==> blob_bytes(p.ap@, h.objs(), v, mode) == arg_bytes(h, &r),
        r is Empty ==> blob_maybe_opaque(p.ap@, h.objs(), v, mode, toit_spec::v2::prim_core_blob::MAX_BYTE_CONTENT_DEPTH),
{
    blob_arg_at(h, p, k, w, Ghost(v), mode, 0)
}

/// Decoded mutable blob destination (`Object::mutable_byte_content`),
/// including 2-field `CowByteArray_` unsharing and neutered empty byte arrays.
pub enum MutBlob {
    Some(Blob),
    Empty,
    Fail(usize),
    NeedsGc,
}

/// How a decoded mutable blob `r` (heap `h0` before, `h1` after) relates
/// to the spec's decoding `md` (`prim_core_blob::mut_dest`).
pub open spec fn mut_arg_rel(ap: toit_spec::v2::types::Program2, h0: &Heap, h1: &Heap, md: MutDest, r: &MutBlob) -> bool {
    match md {
        MutDest::View(id, s, l) => *h1 == *h0 && r is Some
            && r->Some_0.c.id() == id && r->Some_0.start == s && r->Some_0.len == l,
        MutDest::Fail(k) => *h1 == *h0 && r is Fail && r->Fail_0 as int == k,
        MutDest::Opaque => *h1 == *h0 && (r is Empty || (r is Fail && r->Fail_0 == ROOT_WRONG_OBJECT_TYPE)),
        MutDest::Unshare(w, b, ok, s, l) => r is NeedsGc || (unshared(ap, h0.objs(), h1.objs(), w, b) && if ok {
                r is Some && r->Some_0.c.id() == h0.objs().len() && r->Some_0.start == s && r->Some_0.len == l
            } else { r is Fail && r->Fail_0 == ROOT_WRONG_OBJECT_TYPE }),
        MutDest::Other => true,
    }
}

/// The state after a destination decoded without failing (`d`: the blob,
/// `None` for the empty one outside the model).
pub open spec fn dest_state(ap: toit_spec::v2::types::Program2, h0: &Heap, h1: &Heap, md: MutDest, d: Option<Blob>) -> bool {
    &&& d is Some ==> h1.objs()[d->Some_0.c.id()].body is Bytes
    &&& match md {
        MutDest::View(id, s, l) => *h1 == *h0 && d is Some
            && d->Some_0.c.id() == id && d->Some_0.start == s && d->Some_0.len == l,
        MutDest::Unshare(w, b, ok, s, l) => ok && unshared(ap, h0.objs(), h1.objs(), w, b) && d is Some
            && d->Some_0.c.id() == h0.objs().len() && d->Some_0.start == s && d->Some_0.len == l,
        MutDest::Opaque => *h1 == *h0 && d is None,
        MutDest::Fail(_) => false,
        MutDest::Other => true,
    }
}

/// A primitive that decoded its destination (`dest_state`) and then did
/// `dest_rest` (or, for the empty destination, failed or returned `ov`
/// without writing) has the outcome `mut_dest_outcome`.
pub proof fn lemma_dest_outcome(ap: toit_spec::v2::types::Program2, index: int, args: Seq<Value>, h0: &Heap, h1: &Heap,
    d: Option<Blob>, dest: Value, ov: Value, h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet)
    requires
        dest_state(ap, h0, h1, mut_dest(ap, h0.objs(), dest), d),
        d is Some ==> dest_rest(ap, index, args, h1.objs(), h2, r,
            d->Some_0.c.id(), d->Some_0.start as int, d->Some_0.len as int),
        d is None ==> h2 == h1.objs() && (r is Failure || r == toit_spec::v2::prim::PrimRet::Success(ov)),
    ensures mut_dest_outcome(ap, index, args, h0.objs(), h2, r, dest, ov),
{
    match mut_dest(ap, h0.objs(), dest) {
        MutDest::Unshare(w, b, ok, s, l) => { assert(unshared(ap, h0.objs(), h1.objs(), w, b)); },
        _ => {},
    }
}

/// A failed decoding (or one that needs a GC) has the outcome
/// `mut_dest_outcome`.
pub proof fn lemma_dest_fail(ap: toit_spec::v2::types::Program2, index: int, args: Seq<Value>, h0: &Heap, h1: &Heap,
    mb: MutBlob, dest: Value, ov: Value, h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet)
    requires
        mut_arg_rel(ap, h0, h1, mut_dest(ap, h0.objs(), dest), &mb),
        mb is Fail || mb is NeedsGc,
        mb is Fail ==> h2 == h1.objs() && r == toit_spec::v2::prim::PrimRet::Failure(ap.roots[mb->Fail_0 as int]),
        mb is NeedsGc ==> h2 == h0.objs()
            && r == toit_spec::v2::prim::PrimRet::OutOfMemory(ap.roots[ROOT_ALLOCATION_FAILED as int]),
    ensures mut_dest_outcome(ap, index, args, h0.objs(), h2, r, dest, ov),
{
    match mut_dest(ap, h0.objs(), dest) {
        MutDest::Unshare(w, b, ok, s, l) => {
            if mb is Fail { assert(unshared(ap, h0.objs(), h1.objs(), w, b)); }
        },
        _ => {},
    }
}

/// Writing no bytes changes nothing.
pub proof fn lemma_write_empty(h: Seq<HeapObj>, id: int, at: int, b: Seq<u8>)
    requires 0 <= id < h.len(), h[id].body is Bytes, 0 <= at <= content(h[id]).len(), b.len() == 0,
    ensures write_bytes(h, id, at, b) == h,
{
    let old = content(h[id]);
    assert(old.subrange(0, at) + b + old.subrange(at, old.len() as int) =~= old);
    assert(h[id] == HeapObj { body: Body::Bytes(old), ..h[id] });
    assert(write_bytes(h, id, at, b) =~= h);
}

/// Bytes stored at `at..at+b.len()` of the byte array `id` (the others
/// kept) are `write_bytes`.
pub proof fn lemma_copy_write(h: Seq<HeapObj>, h2: Seq<HeapObj>, id: int, at: int, b: Seq<u8>)
    requires
        0 <= id < h.len(), h[id].body is Bytes, 0 <= at, at + b.len() <= content(h[id]).len(),
        h2 == h.update(id, with_content(h[id], content(h2[id]))),
        content(h2[id]).len() == content(h[id]).len(),
        forall|k: int| 0 <= k < content(h[id]).len() ==> #[trigger] content(h2[id])[k]
            == (if at <= k < at + b.len() { b[k - at] } else { content(h[id])[k] }),
    ensures h2 == write_bytes(h, id, at, b),
{
    let old = content(h[id]);
    let cur = content(h2[id]);
    assert(cur =~= old.subrange(0, at) + b + old.subrange(at + b.len(), old.len() as int));
    assert(h2 =~= write_bytes(h, id, at, b));
}

pub fn mutable_blob_arg(heap: &mut Heap, c: &Ctx, k: &BlobClasses, w: usize, Ghost(v): Ghost<Value>) -> (r: MutBlob)
    requires
        heap_inv(c.p, old(heap)),
        classes_ok(c.p, k),
        w == enc(old(heap).addrs(), v), good(old(heap).objs(), v), encodable(old(heap).addrs(), v),
    ensures
        r is NeedsGc ==> *final(heap) == *old(heap),
        !(r is NeedsGc) ==> heap_post(c.p, old(heap), final(heap)),
        r is Some ==> blob_ok(final(heap), &r->Some_0) && r->Some_0.c.writable(),
        r is Fail ==> r->Fail_0 < ROOT_COUNT,
        mut_arg_rel(c.p.ap@, old(heap), final(heap), mut_dest(c.p.ap@, old(heap).objs(), v), &r),
        r is Some ==> final(heap).objs()[r->Some_0.c.id()].body is Bytes,
{
    let p = c.p;
    let ghost h0 = *heap;
    let ghost ap = p.ap@;
    let ghost md0 = mut_dest(ap, h0.objs(), v);
    proof {
        lemma_post_refl(p, heap);
        assert(prog_rel(p, heap.objs(), heap.addrs()));
        assert(heap.class_bits() == ap.class_bits);
    }
    let mut cur = w;
    let ghost mut cv = v;
    let mut froms: [i64; 8] = [0i64; 8];
    let mut tos: [i64; 8] = [0i64; 8];
    let mut has: [bool; 8] = [false; 8];
    let mut depth: usize = 0;
    loop
        invariant
            h0 == *old(heap), *heap == h0, heap_post(p, old(heap), heap), heap_inv(p, heap), p == c.p,
            depth <= MAX_BYTE_CONTENT_DEPTH,
            classes_ok(p, k),
            cur == enc(heap.addrs(), cv), good(heap.objs(), cv), encodable(heap.addrs(), cv),
            froms@.len() == 8, tos@.len() == 8, has@.len() == 8,
            k.cow as int == ap.builtin[toit_spec::spec_common::BYTE_ARRAY_COW_CLASS] as int,
            k.ba_slice as int == ap.builtin[toit_spec::spec_common::BYTE_ARRAY_SLICE_CLASS] as int,
            ap == p.ap@, heap.class_bits() == ap.class_bits,
            md0 == mut_dest(ap, h0.objs(), v),
            md0 == mut_wrap(mut_dest_at(ap, h0.objs(), cv, (MAX_BYTE_CONTENT_DEPTH - depth) as nat),
                froms@, tos@, has@, 0, depth as int),
        decreases MAX_BYTE_CONTENT_DEPTH + 1 - depth,
    {
        proof { lemma_word(heap, cur, cv); }
        let ghost fuel = (MAX_BYTE_CONTENT_DEPTH - depth) as nat;
        if cur & 1 == 0 {
            proof { lemma_mut_wrap_fixed(MutDest::Fail(toit_spec::v2::prim_core::R_WRONG_OBJECT_TYPE), froms@, tos@, has@, 0, depth as int); }
            return MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE);
        }
        let ghost id = cv->Obj_0 as int;
        proof {
            assert(heap_model_ok(heap.objs(), heap.addrs(), heap.class_bits()));
            assert(obj_model_ok(heap.objs()[id], heap.class_bits(), heap.addrs()));
            assert(heap.objs()[id].ro == in_ro(p, heap.addrs()[id]));
        }
        if is_ro(p, cur) {
            proof { lemma_mut_wrap_fixed(MutDest::Fail(toit_spec::v2::prim_core::R_PERMISSION_DENIED), froms@, tos@, has@, 0, depth as int); }
            return MutBlob::Fail(ROOT_PERMISSION_DENIED);
        }
        let tag = heap.class_tag(cur, Ghost(id));
        if tag == BYTE_ARRAY_TAG {
            if heap.bytes_len(cur, Ghost(id)).is_none() {
                proof {
                    assert(mut_dest_at(ap, h0.objs(), cv, fuel) == MutDest::Opaque);
                    lemma_mut_wrap_fixed(MutDest::Opaque, froms@, tos@, has@, 0, depth as int);
                }
                let (etag, elen) = heap.opaque_tag_len(cur, Ghost(id));
                if etag != RAW_BYTE_TAG || elen != 0 { return MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE); }
                return if empty_ranges(&froms, &tos, &has, depth) { MutBlob::Empty } else { MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE) };
            }
            let base = heap.byte_array_content(cur, Ghost(id), true);
            let r = apply_ranges(base, &froms, &tos, &has, depth);
            proof {
                let n = content(heap.objs()[id]).len() as int;
                assert(mut_dest_at(ap, h0.objs(), cv, fuel) == MutDest::View(id, 0, n));
                lemma_mut_wrap_view(id, 0, n, froms@, tos@, has@, 0, depth as int);
            }
            return match r {
                Some(b) => MutBlob::Some(b),
                None => MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE),
            };
        }
        if tag != INSTANCE_TAG || depth >= MAX_BYTE_CONTENT_DEPTH {
            proof {
                assert(mut_dest_at(ap, h0.objs(), cv, fuel) == MutDest::Fail(toit_spec::v2::prim_core::R_WRONG_OBJECT_TYPE));
                lemma_mut_wrap_fixed(MutDest::Fail(toit_spec::v2::prim_core::R_WRONG_OBJECT_TYPE), froms@, tos@, has@, 0, depth as int);
            }
            return MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE);
        }
        let cid = heap.class_id(cur, Ghost(id));
        if cid >= p.class_bits.len() {
            proof { lemma_mut_wrap_fixed(MutDest::Fail(toit_spec::v2::prim_core::R_WRONG_OBJECT_TYPE), froms@, tos@, has@, 0, depth as int); }
            return MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE);
        }
        let fields = (((p.class_bits.at(cid) >> 5u16) & 0x7ffu16) as usize);
        proof {
            assert(heap.objs()[id].body is Instance);
            assert(heap.objs()[id].body->Instance_0.len() == ifc_bits(heap.class_bits(), cid as int));
            assert(p.class_bits@ == ap.class_bits);
        }
        if cid == k.cow {
            if fields < 3 {
                proof { lemma_mut_wrap_fixed(MutDest::Fail(toit_spec::v2::prim_core::R_WRONG_OBJECT_TYPE), froms@, tos@, has@, 0, depth as int); }
                return MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE);
            }
            proof {
                assert(heap.class_bits() == p.class_bits@) by { assert(prog_rel(p, heap.objs(), heap.addrs())); }
                assert(heap.objs()[id].body->Instance_0.len() == ifc_bits(heap.class_bits(), cid as int));
                lemma_field_good(p, heap, id, 0);
                lemma_field_good(p, heap, id, 1);
                assert(task_class_ok(p.ap@));
                assert(class_tag(p1(p.ap@), task_class(p.ap@)) == TASK_TAG);
                assert(class_tag(p1(p.ap@), cid as int) == heap.class_bits()[cid as int] & 0xf);
            }
            let backing = heap.field(cur, 0, Ghost(id));
            let is_mutable = heap.field(cur, 1, Ghost(id));
            let ghost bv = heap.objs()[id].body->Instance_0[0];
            let ghost mv = heap.objs()[id].body->Instance_0[1];
            proof {
                assert(prog_rel(p, heap.objs(), heap.addrs()));
                assert(p.true_ == enc(heap.addrs(), ap.roots[1]));
                assert(const_ok(heap.objs(), ap.roots[1]));
                lemma_enc_inj(heap.objs(), heap.addrs(), mv, ap.roots[1]);
            }
            if is_mutable == p.true_ {
                let ghost fr0 = froms@; let ghost to0 = tos@; let ghost has0 = has@;
                has[depth] = false;
                proof {
                    let y = mut_dest_at(ap, h0.objs(), bv, (fuel - 1) as nat);
                    assert(mv == ap.roots[toit_spec::spec_common::TRUE_ROOT]);
                    assert(mut_dest_at(ap, h0.objs(), cv, fuel) == y);
                    assert(mut_step(y, has@[depth as int], froms@[depth as int], tos@[depth as int]) == y);
                    lemma_mut_wrap_frame(y, fr0, to0, has0, froms@, tos@, has@, 0, depth as int);
                    lemma_mut_wrap_extend(y, froms@, tos@, has@, 0, depth as int);
                    cv = bv;
                }
                cur = backing;
            } else {
                let ghost md_here = mut_dest_at(ap, h0.objs(), cv, fuel);
                proof { assert(mv != ap.roots[toit_spec::spec_common::TRUE_ROOT]); }
                let src_opt = match blob_arg_at(heap, p, k, backing, Ghost(bv), STRINGS_OR_BYTE_ARRAYS, depth + 1) {
                    BlobArg::Ok(b) => Some(b),
                    BlobArg::Empty => None,
                    BlobArg::Fail(_) | BlobArg::NotPorted => {
                        proof {
                            assert(md_here == MutDest::Other);
                            lemma_mut_wrap_fixed(MutDest::Other, froms@, tos@, has@, 0, depth as int);
                        }
                        return MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE);
                    },
                };
                let ghost has_src = src_opt is Some;
                proof {
                    // An empty blob outside the model: `MutDest::Other`.
                    if !has_src {
                        assert(md_here == MutDest::Other);
                        lemma_mut_wrap_fixed(MutDest::Other, froms@, tos@, has@, 0, depth as int);
                    }
                }
                let ghost bytes = if has_src { blob_view(&h0, &src_opt->Some_0) } else { Seq::<u8>::empty() };
                proof {
                    if has_src {
                        assert(md_here == MutDest::Unshare(id, bytes, true, 0, bytes.len() as int));
                        lemma_mut_wrap_unshare(id, bytes, 0, bytes.len() as int, froms@, tos@, has@, 0, depth as int);
                    }
                }
                let immutable_len: usize = match &src_opt {
                    Some(b) => b.len,
                    None => 0,
                };
                match new_byte_array(heap, c, immutable_len) {
                    None => return MutBlob::NeedsGc,
                    Some((new_ba, new_id)) => {
                        let ghost ha = *heap;
                        if let Some(src) = src_opt {
                            proof { lemma_blob_mono(&h0, heap, &src); }
                            let dst_ct = heap.byte_array_content(new_ba, new_id, true);
                            copy_into(heap, c, &dst_ct, 0, &src, 0, immutable_len, Ghost(h0));
                            proof {
                                assert(content(heap.objs()[new_id@]) =~= bytes);
                            }
                        }
                        let ghost h1 = *heap;
                        let ghost new_val = Value::Obj(new_id@ as usize);
                        proof {
                            assert(h1.objs()[id] == h0.objs()[id]);
                            assert(h1.objs()[new_id@].body is Bytes);
                            assert(h1.addrs().len() == h1.objs().len()) by {
                                assert(heap_model_ok(h1.objs(), h1.addrs(), h1.class_bits()));
                            }
                            assert(cur == h1.addrs()[id]) by {
                                assert(h1.addrs().subrange(0, h0.addrs().len() as int)[id] == h0.addrs()[id]);
                            }
                            assert(new_ba == h1.addrs()[new_id@]);
                            assert(h1.objs().len() == h0.objs().len() + 1);
                            assert forall|j: int| 0 <= j < h0.objs().len() implies h1.objs()[j] == h0.objs()[j] by {
                                assert(ha.objs().subrange(0, h0.objs().len() as int)[j] == h0.objs()[j]);
                            }
                        }
                        heap.set_field(cur, 0, new_ba, Ghost(id), Ghost(new_val));
                        let ghost h2 = *heap;
                        proof {
                            lemma_post_set_field(p, &h1, &h2, id, 0, new_val);
                            lemma_post_trans(p, &h0, &h1, &h2);
                        }
                        let (true_w, Ghost(true_v)) = root(p, heap, ROOT_TRUE);
                        heap.set_field(cur, 1, true_w, Ghost(id), Ghost(true_v));
                        proof {
                            lemma_post_set_field(p, &h2, heap, id, 1, true_v);
                            lemma_post_trans(p, &h0, &h2, heap);
                            assert(id < new_id@);
                            assert(heap.objs()[new_id@] == h2.objs()[new_id@]);
                            assert(h2.objs()[new_id@] == h1.objs()[new_id@]);
                            assert(heap.objs()[new_id@].body is Bytes);
                            assert(!heap.objs()[new_id@].ro);
                            assert(heap.addrs()[new_id@] == new_ba);
                            assert(heap.addrs().len() == heap.objs().len()) by {
                                assert(heap_model_ok(heap.objs(), heap.addrs(), heap.class_bits()));
                            }
                            if has_src {
                                let f = h0.objs()[id].body->Instance_0;
                                let o2 = HeapObj {
                                    body: Body::Instance(f.update(0, new_val).update(1, ap.roots[toit_spec::spec_common::TRUE_ROOT])),
                                    ..h0.objs()[id] };
                                assert(heap.objs()[id] == o2);
                                assert(heap.objs().subrange(0, h0.objs().len() as int) =~= h0.objs().update(id, o2));
                                assert(heap.objs()[new_id@].body == Body::Bytes(bytes));
                                assert(unshared(ap, h0.objs(), heap.objs(), id, bytes));
                            }
                        }
                        let base = heap.byte_array_content(new_ba, new_id, true);
                        let r = apply_ranges(base, &froms, &tos, &has, depth);
                        proof {
                            if has_src {
                                lemma_mut_wrap_unshare(id, bytes, 0, bytes.len() as int, froms@, tos@, has@, 0, depth as int);
                            }
                        }
                        return match r {
                            Some(b) => MutBlob::Some(b),
                            None => MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE),
                        };
                    },
                }
            }
        } else if cid == k.ba_slice {
            if fields < 4 {
                proof { lemma_mut_wrap_fixed(MutDest::Fail(toit_spec::v2::prim_core::R_WRONG_OBJECT_TYPE), froms@, tos@, has@, 0, depth as int); }
                return MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE);
            }
            proof {
                assert(heap.class_bits() == p.class_bits@) by { assert(prog_rel(p, heap.objs(), heap.addrs())); }
                lemma_field_good(p, heap, id, 0);
                lemma_field_good(p, heap, id, 1);
                lemma_field_good(p, heap, id, 2);
            }
            let wrapped = heap.field(cur, 0, Ghost(id));
            let fw = heap.field(cur, 1, Ghost(id));
            let tw = heap.field(cur, 2, Ghost(id));
            let ghost fs = heap.objs()[id].body->Instance_0;
            proof {
                lemma_word(heap, wrapped, fs[0]);
                lemma_word(heap, fw, fs[1]);
                lemma_word(heap, tw, fs[2]);
            }
            if wrapped & 1 == 0 || fw & 1 != 0 || tw & 1 != 0 {
                proof {
                    assert(mut_dest_at(ap, h0.objs(), cv, fuel) == MutDest::Fail(toit_spec::v2::prim_core::R_WRONG_OBJECT_TYPE));
                    lemma_mut_wrap_fixed(MutDest::Fail(toit_spec::v2::prim_core::R_WRONG_OBJECT_TYPE), froms@, tos@, has@, 0, depth as int);
                }
                return MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE);
            }
            let ghost fr0 = froms@; let ghost to0 = tos@; let ghost has0 = has@;
            froms[depth] = smi_of_word(fw);
            tos[depth] = smi_of_word(tw);
            has[depth] = true;
            proof {
                let y = mut_dest_at(ap, h0.objs(), fs[0], (fuel - 1) as nat);
                assert(mut_dest_at(ap, h0.objs(), cv, fuel)
                    == mut_step(y, has@[depth as int], froms@[depth as int], tos@[depth as int]));
                lemma_mut_wrap_frame(mut_step(y, has@[depth as int], froms@[depth as int], tos@[depth as int]),
                    fr0, to0, has0, froms@, tos@, has@, 0, depth as int);
                lemma_mut_wrap_extend(y, froms@, tos@, has@, 0, depth as int);
                cv = fs[0];
            }
            cur = wrapped;
        } else {
            proof { lemma_mut_wrap_fixed(MutDest::Fail(toit_spec::v2::prim_core::R_WRONG_OBJECT_TYPE), froms@, tos@, has@, 0, depth as int); }
            return MutBlob::Fail(ROOT_WRONG_OBJECT_TYPE);
        }
        depth += 1;
    }
}

/// Byte `i` of a blob.
#[inline(always)]
pub fn blob_at(h: &Heap, b: &Blob, i: usize) -> (r: u8)
    requires blob_ok(h, b), i < b.len,
    ensures r == content(h.objs()[b.c.id()])[b.start + i],
{
    h.content_at(&b.c, b.start + i)
}

/// One step of `String::compute_hash_code_for` in `uint16` arithmetic.
proof fn lemma_hash_step(h0: u16, c: u8, h1: u16)
    requires h1 == (31u16.wrapping_mul(h0)).wrapping_add(c as u16),
    ensures h1 as int == (31 * h0 as int + c as int) % 0x1_0000,
{
    let m = 31u16.wrapping_mul(h0);
    assert(m as int == (31 * h0 as int) % 0x1_0000);
    assert(h1 as int == (m as int + c as int) % 0x1_0000);
    assert((31 * h0 as int) % 0x1_0000 + c as int == (31 * h0 as int + c as int) - 0x1_0000 * ((31 * h0 as int) / 0x1_0000))
        by (nonlinear_arith);
    vstd::arithmetic::div_mod::lemma_mod_sub_multiples_vanish((31 * h0 as int + c as int), 0x1_0000);
    assert(((31 * h0 as int) % 0x1_0000 + c as int) % 0x1_0000 == (31 * h0 as int + c as int) % 0x1_0000) by {
        vstd::arithmetic::div_mod::lemma_add_mod_noop(31 * h0 as int, c as int, 0x1_0000);
        vstd::arithmetic::div_mod::lemma_small_mod(c as nat, 0x1_0000);
    }
}

/// `String::compute_hash_code_for` of a blob.
pub fn hash_of(h: &Heap, b: &Blob, from: usize, n: usize) -> (r: u16)
    requires blob_ok(h, b), from + n <= b.len,
    ensures r as int == string_hash(blob_view(h, b).subrange(from as int, from + n)),
{
    let ghost t = blob_view(h, b).subrange(from as int, from + n);
    let mut hash: u16 = (n & 0xffff) as u16;
    proof {
        assert((n & 0xffff) as u16 as int == n as int % 0x1_0000) by (bit_vector);
        assert(hash as int == hash_upto(t, 0));
    }
    let mut i: usize = 0;
    while i < n
        invariant blob_ok(h, b), from + n <= b.len, i <= n,
            t == blob_view(h, b).subrange(from as int, from + n), t.len() == n,
            hash as int == hash_upto(t, i as int),
        decreases n - i,
    {
        let c = blob_at(h, b, from + i);
        proof { assert(c == t[i as int]); }
        let ghost h0 = hash;
        hash = (31u16.wrapping_mul(hash)).wrapping_add(c as u16);
        proof { lemma_hash_step(h0, c, hash); }
        i += 1;
    }
    proof { assert(t.subrange(0, n as int) =~= t); }
    if hash != STRING_NO_HASH_CODE { hash } else { 0 }
}

/// The bytes of two blobs are equal (`memcmp`).
pub fn blob_eq(h: &Heap, a: &Blob, af: usize, b: &Blob, bf: usize, n: usize) -> (r: bool)
    requires blob_ok(h, a), blob_ok(h, b), af + n <= a.len, bf + n <= b.len,
    ensures r == (blob_view(h, a).subrange(af as int, af + n) == blob_view(h, b).subrange(bf as int, bf + n)),
{
    let ghost x = blob_view(h, a).subrange(af as int, af + n);
    let ghost y = blob_view(h, b).subrange(bf as int, bf + n);
    let mut i: usize = 0;
    while i < n
        invariant blob_ok(h, a), blob_ok(h, b), af + n <= a.len, bf + n <= b.len, i <= n,
            x == blob_view(h, a).subrange(af as int, af + n),
            y == blob_view(h, b).subrange(bf as int, bf + n),
            forall|j: int| 0 <= j < i ==> x[j] == y[j],
        decreases n - i,
    {
        if blob_at(h, a, af + i) != blob_at(h, b, bf + i) {
            proof { assert(x[i as int] != y[i as int]); }
            return false;
        }
        i += 1;
    }
    proof { assert(x =~= y); }
    true
}

/// `String::compare` of two blobs: -1, 0 or 1.
pub fn blob_compare(h: &Heap, a: &Blob, b: &Blob) -> (r: i64)
    requires blob_ok(h, a), blob_ok(h, b),
    ensures -1 <= r <= 1, r as int == rd::lex_compare(blob_view(h, a), blob_view(h, b)),
{
    let ghost sa = blob_view(h, a);
    let ghost sb = blob_view(h, b);
    let n = if a.len < b.len { a.len } else { b.len };
    let mut i: usize = 0;
    while i < n
        invariant blob_ok(h, a), blob_ok(h, b), n <= a.len, n <= b.len, i <= n,
            n == (if a.len < b.len { a.len } else { b.len }),
            sa == blob_view(h, a), sb == blob_view(h, b),
            rd::lex_compare(sa, sb) == rd::lex_compare_from(sa, sb, i as int),
        decreases n - i,
    {
        let x = blob_at(h, a, i);
        let y = blob_at(h, b, i);
        proof { assert(x == sa[i as int] && y == sb[i as int]); }
        if x < y { return -1; }
        if x > y { return 1; }
        i += 1;
    }
    if a.len == b.len { 0 } else if a.len < b.len { -1 } else { 1 }
}

// ---------------------------------------------------------------------------
// Helpers for results.

/// A new string of `n` bytes (uninitialized: the caller writes them).
pub fn new_string(heap: &mut Heap, c: &Ctx, n: usize) -> (r: Option<(usize, Ghost<int>)>)
    requires heap_inv(c.p, old(heap)),
    ensures
        r is None ==> *final(heap) == *old(heap),
        r is Some ==> ({
            let (w, id) = r->Some_0;
            &&& id@ == old(heap).objs().len()
            &&& heap_post(c.p, old(heap), final(heap))
            &&& final(heap).objs().len() == id@ + 1
            &&& final(heap).objs().subrange(0, id@) == old(heap).objs()
            &&& final(heap).addrs().subrange(0, id@) == old(heap).addrs()
            &&& final(heap).addrs().len() == id@ + 1
            &&& final(heap).cptrs().len() == id@ + 1
            &&& final(heap).cptrs().subrange(0, id@) == old(heap).cptrs()
            &&& w == final(heap).addrs()[id@]
            &&& final(heap).objs()[id@].body is Str
            &&& !final(heap).objs()[id@].ro
            &&& content(final(heap).objs()[id@]).len() == n
            &&& final(heap).objs()[id@].class_id == c.p.ap@.builtin[BUILTIN_STRING as int]
        }),
{
    if builtin_with_tag(c.p, heap, BUILTIN_STRING, STRING_TAG).is_none() { return None; }
    let ghost h0 = *heap;
    let w = c.al.string(heap, c.p, n);
    if w == 0 { return None; }
    proof {
        let id = h0.objs().len() as int;
        assert(heap.objs()[id] == heap.objs().last());
        lemma_post_append(c.p, &h0, heap, w);
    }
    Some((w, Ghost(h0.objs().len() as int)))
}

/// A new zero-initialized byte array of `n` bytes.
pub fn new_byte_array(heap: &mut Heap, c: &Ctx, n: usize) -> (r: Option<(usize, Ghost<int>)>)
    requires heap_inv(c.p, old(heap)),
    ensures
        r is None ==> *final(heap) == *old(heap),
        r is Some ==> ({
            let (w, id) = r->Some_0;
            &&& id@ == old(heap).objs().len()
            &&& heap_post(c.p, old(heap), final(heap))
            &&& final(heap).objs().len() == id@ + 1
            &&& final(heap).objs().subrange(0, id@) == old(heap).objs()
            &&& final(heap).addrs().subrange(0, id@) == old(heap).addrs()
            &&& final(heap).addrs().len() == id@ + 1
            &&& final(heap).cptrs().len() == id@ + 1
            &&& final(heap).cptrs().subrange(0, id@) == old(heap).cptrs()
            &&& w == final(heap).addrs()[id@]
            &&& final(heap).objs()[id@].body is Bytes
            &&& !final(heap).objs()[id@].ro
            &&& content(final(heap).objs()[id@]).len() == n
            &&& final(heap).objs()[id@] == (HeapObj { class_id: c.p.ap@.builtin[BUILTIN_BYTE_ARRAY as int],
                ro: false, body: Body::Bytes(Seq::new(n as nat, |i: int| 0u8)) })
        }),
{
    if n >= crate::abs::MAX_BLOB_LENGTH { return None; }
    if builtin_with_tag(c.p, heap, BUILTIN_BYTE_ARRAY, BYTE_ARRAY_TAG).is_none() { return None; }
    let ghost h0 = *heap;
    let w = c.al.byte_array(heap, c.p, n);
    if w == 0 { return None; }
    proof {
        let id = h0.objs().len() as int;
        assert(heap.objs()[id] == heap.objs().last());
        assert(content(heap.objs().last()).len() == n);
        lemma_post_append(c.p, &h0, heap, w);
    }
    Some((w, Ghost(h0.objs().len() as int)))
}

/// Content views stay valid when objects are appended.
pub proof fn lemma_blob_mono(h0: &Heap, h1: &Heap, b: &Blob)
    requires
        blob_ok(h0, b),
        h0.objs().len() <= h1.objs().len(),
        h1.objs().subrange(0, h0.objs().len() as int) == h0.objs(),
        h1.cptrs().len() == h1.objs().len(),
        h1.cptrs().subrange(0, h0.objs().len() as int) == h0.cptrs(),
    ensures blob_ok(h1, b), h1.objs()[b.c.id()] == h0.objs()[b.c.id()],
{
    assert(h1.objs().subrange(0, h0.objs().len() as int)[b.c.id()] == h0.objs()[b.c.id()]);
    assert(h1.cptrs().subrange(0, h0.objs().len() as int)[b.c.id()] == h0.cptrs()[b.c.id()]);
}

/// Content views of other objects stay valid when one object's bytes
/// change.
pub proof fn lemma_blob_update(h0: &Heap, h1: &Heap, b: &Blob, id: int, s: Seq<u8>)
    requires
        blob_ok(h0, b), 0 <= id < h0.objs().len(), is_blob(h0.objs()[id]),
        h1.objs() == h0.objs().update(id, with_content(h0.objs()[id], s)),
        b.c.id() != id || s.len() == content(h0.objs()[id]).len(),
        h1.cptrs() == h0.cptrs(),
    ensures blob_ok(h1, b),
{
}

/// Copies the blob `b[from..from+n]` into the fresh string `(w, id)` at
/// `at`.
fn copy_into(heap: &mut Heap, c: &Ctx, dst: &Content, at: usize, b: &Blob, from: usize, n: usize,
             Ghost(h0): Ghost<Heap>)
    requires
        heap_post(c.p, &h0, old(heap)),
        content_ok(old(heap), dst), dst.writable(),
        blob_ok(old(heap), b), from + n <= b.len, at + n <= dst.slen(),
    ensures
        heap_post(c.p, &h0, final(heap)),
        final(heap).objs().len() == old(heap).objs().len(),
        final(heap).addrs() == old(heap).addrs(),
        content_ok(final(heap), dst),
        (final(heap).objs()[dst.id()].body is Bytes) == (old(heap).objs()[dst.id()].body is Bytes),
        !old(heap).objs()[dst.id()].ro ==> !final(heap).objs()[dst.id()].ro,
        forall|x: &Blob| #[trigger] blob_ok(old(heap), x) ==> blob_ok(final(heap), x),
        forall|j: int| 0 <= j < old(heap).objs().len() && j != dst.id() ==>
            #[trigger] final(heap).objs()[j] == old(heap).objs()[j],
        final(heap).objs()[dst.id()] == with_content(old(heap).objs()[dst.id()], Seq::new(dst.slen(), |k: int|
            if at <= k < at + n { blob_view(old(heap), b)[k - at + from] } else { content(old(heap).objs()[dst.id()])[k] })),
{
    let ghost h1 = *heap;
    heap.content_copy(dst, at, &b.c, b.start + from, n);
    proof {
        let src = content(h1.objs()[b.c.id()]);
        assert(Seq::new(dst.slen(), |k: int|
            if at <= k < at + n { src[k - at + (b.start + from)] } else { content(h1.objs()[dst.id()])[k] })
            =~= Seq::new(dst.slen(), |k: int|
            if at <= k < at + n { blob_view(&h1, b)[k - at + from] } else { content(h1.objs()[dst.id()])[k] }));
    }
    proof {
        let id = dst.id();
        let o = h1.objs()[id];
        let s = content(heap.objs()[id]);
        assert(heap.objs()[id] == with_content(o, s));
        assert(heap.objs() == h1.objs().update(id, with_content(o, s)));
        lemma_post_content(c.p, &h1, heap, id, s);
        lemma_post_trans(c.p, &h0, &h1, heap);
        assert forall|x: &Blob| #[trigger] blob_ok(&h1, x) implies blob_ok(heap, x) by {
            lemma_blob_update(&h1, heap, x, id, s);
        }
    }
}

// ---------------------------------------------------------------------------
// Byte arrays.

/// A decoded `ByteArray` argument.
pub enum ByteArg {
    /// A byte array of the model (`Body::Bytes`): its id.
    Bytes(Ghost<int>),
    /// Not a byte array: the primitive fails with WRONG_OBJECT_TYPE.
    Not,
    /// A byte array the model treats as opaque (TRUSTED.md V5: a resource
    /// proxy, a byte array a transferring send neutered, a mapped file): its
    /// object id (`Heap::opaque_tag_len` reads its tag and length).
    Opaque(Ghost<int>),
}

/// A `ByteArray` argument.
#[inline(always)]
pub fn byte_array_arg(h: &Heap, w: usize, Ghost(v): Ghost<Value>) -> (r: ByteArg)
    requires
        heap_model_ok(h.objs(), h.addrs(), h.class_bits()),
        w == enc(h.addrs(), v), good(h.objs(), v), encodable(h.addrs(), v),
    ensures
        r is Bytes == (v is Obj && h.objs()[v->Obj_0 as int].body is Bytes),
        r is Bytes ==> r->Bytes_0@ == v->Obj_0 as int && 0 <= r->Bytes_0@ < h.objs().len()
            && w == h.addrs()[r->Bytes_0@] && h.addrs().len() == h.objs().len(),
        r is Opaque ==> ({
            let id = r->Opaque_0@;
            &&& v is Obj && id == v->Obj_0 as int && 0 <= id < h.objs().len()
            &&& w == h.addrs()[id] && h.addrs().len() == h.objs().len()
            &&& (h.objs()[id].class_id as int) < h.class_bits().len()
            &&& (h.class_bits()[h.objs()[id].class_id as int] & 0xf) as usize == BYTE_ARRAY_TAG
            &&& !(h.objs()[id].body is Bytes)
        }),
        r is Not ==> !(v is Obj && (h.objs()[v->Obj_0 as int].class_id as int) < h.class_bits().len()
            && (h.class_bits()[h.objs()[v->Obj_0 as int].class_id as int] & 0xf) as usize == BYTE_ARRAY_TAG),
{
    proof { lemma_word(h, w, v); }
    if w & 1 == 0 { return ByteArg::Not; }
    let ghost id = v->Obj_0 as int;
    proof {
        assert(obj_model_ok(h.objs()[id], h.class_bits(), h.addrs()));
    }
    if h.class_tag(w, Ghost(id)) != BYTE_ARRAY_TAG { return ByteArg::Not; }
    if h.bytes_len(w, Ghost(id)).is_none() { return ByteArg::Opaque(Ghost(id)); }
    ByteArg::Bytes(Ghost(id))
}

/// The outcome of a primitive C++ handles.
#[inline(always)]
pub fn not_ported() -> (r: (PrimOutcome, Ghost<Value>))
    ensures r.0 is NotPorted,
{
    (PrimOutcome::NotPorted, Ghost(Value::Smi(0)))
}

/// `byte_array_is_raw_bytes`, `byte_array_length`. Never falls back to
/// C++: an opaque byte array (external, not raw bytes at a non-null
/// address) is read as the C++ reads it, through its tag and length words.
pub fn byte_array_info(length: bool, a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 1,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        rd::read_family_contract(c.p.ap@, if length { ix::BYTE_ARRAY_LENGTH as int } else { ix::BYTE_ARRAY_IS_RAW_BYTES as int },
            a.vs@, old(heap).objs(), final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof {
        reveal(rd::read_family_contract);
        assert(prog_rel(c.p, heap.objs(), heap.addrs()));
        assert(heap.class_bits() == c.p.ap@.class_bits);
    }
    let w = a.w[0];
    let id = match byte_array_arg(heap, w, Ghost(a.vs@[0])) {
        ByteArg::Bytes(id) => id,
        ByteArg::Not => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
        ByteArg::Opaque(oid) => {
            let (tag, len) = heap.opaque_tag_len(w, oid);
            // `!has_external_address() || external_tag() == RawByteTag`.
            if !length { return ok_bool(c.p, heap, tag == RAW_BYTE_TAG); }
            // The C++ reads the length of a raw (here: neutered by a
            // transferring send, length 0) or mapped-file byte array; a
            // resource proxy fails.
            if tag != RAW_BYTE_TAG && tag != MAPPED_FILE_TAG { return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE); }
            // No byte array is longer than MAX_SMI (the C++ makes its length
            // a smi unchecked).
            if len > MAX_SMI as usize { return fail(c.p, heap, ROOT_OUT_OF_RANGE); }
            let (rw, rv) = smi_res(heap, len as i64);
            return ok(c.p, heap, rw, rv);
        },
    };
    // A byte array of the model has raw bytes (internal, or external with
    // the raw-bytes tag: V5).
    if !length {
        return ok_bool(c.p, heap, true);
    }
    let ct = heap.byte_array_content(w, id, false);
    let n = ct.len();
    // Not reached: the model's byte arrays are shorter than MAX_BLOB_LENGTH
    // (MAX_SMI + 1).
    if n > MAX_SMI as usize { return fail(c.p, heap, ROOT_OUT_OF_RANGE); }
    let (rw, rv) = smi_res(heap, n as i64);
    ok(c.p, heap, rw, rv)
}

/// `byte_array_at` and `byte_array_at_put` of an opaque byte array (`id`)
/// after the arguments were decoded: no byte to read or write. The C++
/// takes the bytes of a raw byte array (here: neutered by a transferring
/// send, length 0: every index is out of bounds) and reads those of a
/// mapped file; it fails for a resource proxy. Where it would touch bytes
/// the model does not have (a raw one with a null address and a non-zero
/// length, which nothing makes; a mapped file, which nothing makes and an
/// image may not contain: toit_spec::v2::image) the port fails with
/// WRONG_OBJECT_TYPE.
fn opaque_at(heap: &Heap, c: &Ctx, w: usize, Ghost(id): Ghost<int>, i: i64, put: bool) -> (r: (PrimOutcome, Ghost<Value>))
    requires
        heap_inv(c.p, heap),
        0 <= id < heap.objs().len(),
        w == heap.addrs()[id] && heap.addrs().len() == heap.objs().len(),
        (heap.objs()[id].class_id as int) < heap.class_bits().len(),
        (heap.class_bits()[heap.objs()[id].class_id as int] & 0xf) as usize == BYTE_ARRAY_TAG,
        !(heap.objs()[id].body is Bytes),
    ensures r.0 is Failure, prim_post(c.p, heap, heap, r.0, r.1@),
{
    let (tag, len) = heap.opaque_tag_len(w, Ghost(id));
    if tag != RAW_BYTE_TAG && (put || tag != MAPPED_FILE_TAG) { return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE); }
    if i < 0 || i as u64 >= len as u64 { return fail(c.p, heap, ROOT_OUT_OF_BOUNDS); }
    fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE)
}

/// `byte_array_at`.
pub fn byte_array_at(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures
        prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        !(r.0 is NotPorted) ==> toit_spec::v2::prim_core::byte_array_at_contract(c.p.ap@, a.vs@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@)),
{
    let w = a.w[0];
    let id = match byte_array_arg(heap, w, Ghost(a.vs@[0])) {
        ByteArg::Bytes(id) => id,
        ByteArg::Not => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
        ByteArg::Opaque(oid) => {
            return match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
                Ok(i) => opaque_at(heap, c, w, oid, i, false),
                Err(k) => fail(c.p, heap, k),
            };
        },
    };
    let i = match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Ok(i) => i,
        Err(k) => return fail(c.p, heap, k),
    };
    let ct = heap.byte_array_content(w, id, false);
    if i < 0 || i as usize >= ct.len() { return fail(c.p, heap, ROOT_OUT_OF_BOUNDS); }
    let b = heap.content_at(&ct, i as usize);
    let (rw, rv) = smi_res(heap, b as i64);
    ok(c.p, heap, rw, rv)
}

/// `byte_array_at_put`: stores the low byte of an integer.
pub fn byte_array_at_put(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 3,
    ensures
        prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        !(r.0 is NotPorted) ==> toit_spec::v2::prim_core::byte_array_at_put_contract(c.p.ap@, a.vs@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@)),
{
    let w = a.w[0];
    let id = match byte_array_arg(heap, w, Ghost(a.vs@[0])) {
        ByteArg::Bytes(id) => id,
        ByteArg::Not => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
        ByteArg::Opaque(oid) => {
            // The arguments in the C++ order, then the program-heap check.
            let i = match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
                Ok(i) => i,
                Err(k) => return fail(c.p, heap, k),
            };
            if ints::int_arg(heap, a.w[2], Ghost(a.vs@[2])).is_none() { return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE); }
            if is_ro(c.p, w) { return fail(c.p, heap, ROOT_PERMISSION_DENIED); }
            return opaque_at(heap, c, w, oid, i, true);
        },
    };
    let i = match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Ok(i) => i,
        Err(k) => return fail(c.p, heap, k),
    };
    let x = match ints::int_arg(heap, a.w[2], Ghost(a.vs@[2])) {
        Some(x) => x,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    if is_ro(c.p, w) { return fail(c.p, heap, ROOT_PERMISSION_DENIED); }
    proof { assert(heap.objs()[id@].ro == in_ro(c.p, heap.addrs()[id@])); }
    let ct = heap.byte_array_content(w, id, true);
    if i < 0 || i as usize >= ct.len() { return fail(c.p, heap, ROOT_OUT_OF_BOUNDS); }
    let ghost h0 = *heap;
    let b = x as u8;
    heap.content_set(&ct, i as usize, b);
    proof {
        lemma_post_content(c.p, &h0, heap, id@, content(h0.objs()[id@]).update(i as int, b));
    }
    let (rw, rv) = smi_res(heap, b as i64);
    (PrimOutcome::Success(rw), rv)
}

/// `byte_array_new(length, filler)`.
pub fn byte_array_new(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes_in_rust(r.0),
        toit_spec::v2::prim_core_misc::misc_contract(c.p.ap@, ix::BYTE_ARRAY_NEW as int, a.vs@,
            old(heap).objs(), final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(toit_spec::v2::prim_core_misc::misc_contract); }
    let n = match int32_arg(heap, a.w[0], Ghost(a.vs@[0])) {
        Ok(n) => n,
        Err(k) => return fail(c.p, heap, k),
    };
    let filler = match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Ok(f) => f,
        Err(k) => return fail(c.p, heap, k),
    };
    if n < 0 { return fail(c.p, heap, ROOT_OUT_OF_BOUNDS); }
    let ghost h0 = *heap;
    let (w, id) = match new_byte_array(heap, c, n as usize) {
        Some(x) => x,
        None => {
            proof { lemma_post_refl(c.p, heap); }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    // The bytes of the result: `n` copies of the filler's low byte.
    let ghost bytes = Seq::new(n as nat, |i: int| filler as u8);
    let ghost obj = HeapObj { class_id: c.p.ap@.builtin[BUILTIN_BYTE_ARRAY as int], ro: false,
        body: Body::Bytes(bytes) };
    if filler != 0 {
        let ghost h1 = *heap;
        let ct = heap.byte_array_content(w, id, true);
        heap.content_fill(&ct, 0, n as usize, filler as u8);
        proof {
            let s = content(heap.objs()[id@]);
            assert(heap.objs() == h1.objs().update(id@, with_content(h1.objs()[id@], s)));
            lemma_post_content(c.p, &h1, heap, id@, s);
            lemma_post_trans(c.p, &h0, &h1, heap);
            assert(s =~= bytes);
            assert(heap.objs()[id@] == obj);
        }
    }
    proof {
        if filler == 0 { assert(bytes =~= Seq::new(n as nat, |i: int| 0u8)); }
        assert(heap.addrs()[id@] == w);
        assert(heap.objs() =~= h0.objs().push(obj));
    }
    (PrimOutcome::Success(w), Ghost(Value::Obj(id@ as usize)))
}

/// `byte_array_replace(receiver, index, source, from, to)`: memmove into a
/// mutable blob.
pub fn byte_array_replace(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 5,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes_in_rust(r.0),
        bytes_family_contract(c.p.ap@, ix::BYTE_ARRAY_REPLACE as int, a.vs@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(bytes_family_contract); }
    let p = c.p;
    let ghost h0 = *heap;
    let ghost ap = p.ap@;
    let ghost null = ap.roots[ROOT_NULL as int];
    let ghost idx = ix::BYTE_ARRAY_REPLACE as int;
    let k = blob_classes(p, heap);
    let dst_opt = match mutable_blob_arg(heap, c, &k, a.w[0], Ghost(a.vs@[0])) {
        MutBlob::Some(b) => Some(b),
        MutBlob::Empty => None,
        MutBlob::Fail(e) => {
            proof {
                lemma_dest_fail(ap, idx, a.vs@, &h0, heap, MutBlob::Fail(e), a.vs@[0], null,
                    heap.objs(), toit_spec::v2::prim::PrimRet::Failure(ap.roots[e as int]));
            }
            return fail_post(p, Ghost(h0), heap, e);
        },
        MutBlob::NeedsGc => {
            proof {
                lemma_dest_fail(ap, idx, a.vs@, &h0, heap, MutBlob::NeedsGc, a.vs@[0], null,
                    h0.objs(), toit_spec::v2::prim::PrimRet::OutOfMemory(ap.roots[ROOT_ALLOCATION_FAILED as int]));
            }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    let ghost h1 = *heap;
    let ghost d = dst_opt;
    proof {
        lemma_args_post(p, &h0, heap, a);
        assert(dest_state(ap, &h0, &h1, mut_dest(ap, h0.objs(), a.vs@[0]), d));
        assert forall|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet|
            (d is Some ==> dest_rest(ap, idx, a.vs@, h1.objs(), h2, r,
                d->Some_0.c.id(), d->Some_0.start as int, d->Some_0.len as int))
            && (d is None ==> h2 == h1.objs() && (r is Failure || r == toit_spec::v2::prim::PrimRet::Success(null)))
            implies #[trigger] mut_dest_outcome(ap, idx, a.vs@, h0.objs(), h2, r, a.vs@[0], null) by {
            lemma_dest_outcome(ap, idx, a.vs@, &h0, &h1, d, a.vs@[0], null, h2, r);
        }
    }
    let index = match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Ok(i) => i,
        Err(e) => return fail_post(p, Ghost(h0), heap, e),
    };
    let src_opt = match blob_or_empty(heap, c, &k, a.w[2], Ghost(a.vs@[2]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(_) => return fail_post(p, Ghost(h0), heap, ROOT_WRONG_BYTES_TYPE),
    };
    let ghost src_bytes = if src_opt is Some { blob_view(heap, &src_opt->Some_0) } else { Seq::<u8>::empty() };
    let from = match int32_arg(heap, a.w[3], Ghost(a.vs@[3])) {
        Ok(i) => i,
        Err(e) => return fail_post(p, Ghost(h0), heap, e),
    };
    let to = match int32_arg(heap, a.w[4], Ghost(a.vs@[4])) {
        Ok(i) => i,
        Err(e) => return fail_post(p, Ghost(h0), heap, e),
    };
    let src_len: usize = match &src_opt { Some(b) => b.len, None => 0 };
    let dst_len: usize = match &dst_opt { Some(b) => b.len, None => 0 };
    if index < 0 || from < 0 || to < 0 || to as usize > src_len { return fail_post(p, Ghost(h0), heap, ROOT_OUT_OF_BOUNDS); }
    let length = to - from;
    if length < 0 || index as usize > dst_len || length as usize > dst_len - index as usize {
        return fail_post(p, Ghost(h0), heap, ROOT_OUT_OF_BOUNDS);
    }
    let n = length as usize;
    let ghost written = src_bytes.subrange(from as int, to as int);
    proof {
        if d is Some {
            let b = d->Some_0;
            assert(blob_ok(&h1, &b));
            if n == 0 { lemma_write_empty(h1.objs(), b.c.id(), b.start + index, written); }
        }
    }
    if n > 0 {
        if let (Some(dst), Some(src)) = (dst_opt, src_opt) {
            let ghost hc = *heap;
            heap.content_copy(&dst.c, dst.start + index as usize, &src.c, src.start + from as usize, n);
            proof {
                let id = dst.c.id();
                let s = content(heap.objs()[id]);
                assert(heap.objs() == hc.objs().update(id, with_content(hc.objs()[id], s)));
                lemma_post_content(p, &hc, heap, id, s);
                lemma_post_trans(p, &h0, &hc, heap);
                let at = dst.start + index;
                assert forall|kk: int| 0 <= kk < content(hc.objs()[id]).len() implies #[trigger] s[kk]
                    == (if at <= kk < at + written.len() { written[kk - at] } else { content(hc.objs()[id])[kk] }) by {}
                lemma_copy_write(hc.objs(), heap.objs(), id, at, written);
            }
        }
    }
    let (rw, rv) = root(p, heap, ROOT_NULL);
    (PrimOutcome::Success(rw), rv)
}

// ---------------------------------------------------------------------------
// Strings.

/// A `String` argument: its id.
#[inline(always)]
pub fn string_arg(h: &Heap, w: usize, Ghost(v): Ghost<Value>) -> (r: Option<Ghost<int>>)
    requires
        heap_model_ok(h.objs(), h.addrs(), h.class_bits()),
        w == enc(h.addrs(), v), good(h.objs(), v), encodable(h.addrs(), v),
    ensures
        r is Some == (v is Obj && h.objs()[v->Obj_0 as int].body is Str),
        r is Some ==> r->Some_0@ == v->Obj_0 as int && 0 <= r->Some_0@ < h.objs().len()
            && w == h.addrs()[r->Some_0@] && h.addrs().len() == h.objs().len(),
{
    proof { lemma_word(h, w, v); }
    if w & 1 == 0 { return None; }
    let ghost id = v->Obj_0 as int;
    proof {
        assert(obj_model_ok(h.objs()[id], h.class_bits(), h.addrs()));
    }
    if h.class_tag(w, Ghost(id)) == STRING_TAG { Some(Ghost(id)) } else { None }
}

/// A blob argument as the `ARGS` macros decode it: failing with `err`.
#[inline(always)]
pub fn blob_or_fail(heap: &Heap, c: &Ctx, k: &BlobClasses, w: usize, Ghost(v): Ghost<Value>, mode: u8, err: usize)
    -> (r: Result<Blob, (PrimOutcome, Ghost<Value>)>)
    requires
        heap_inv(c.p, heap), mode < MUTABLE, err < ROOT_COUNT,
        classes_ok(c.p, k),
        w == enc(heap.addrs(), v), good(heap.objs(), v), encodable(heap.addrs(), v),
    ensures
        r is Ok ==> blob_ok(heap, &r->Ok_0),
        r is Err ==> prim_post(c.p, heap, heap, r->Err_0.0, r->Err_0.1@),
        mode == STRINGS_ONLY && r is Err ==> r->Err_0.0 is Failure,
        r is Ok ==> blob_bytes(c.p.ap@, heap.objs(), v, mode) == Some(blob_view(heap, &r->Ok_0)),
        r is Err ==> blob_bytes(c.p.ap@, heap.objs(), v, mode) is None,
        r is Err && r->Err_0.0 is Failure ==> r->Err_0.1@ == c.p.ap@.roots[err as int],
        (v is Obj && heap.objs()[v->Obj_0 as int].body is Str) ==> r is Ok
            && r->Ok_0.c.id() == v->Obj_0 as int && r->Ok_0.start == 0
            && r->Ok_0.len == content(heap.objs()[v->Obj_0 as int]).len(),
{
    match blob_arg(heap, c.p, k, w, Ghost(v), mode) {
        BlobArg::Ok(b) => Ok(b),
        BlobArg::Fail(_) => Err(fail(c.p, heap, err)),
        BlobArg::NotPorted | BlobArg::Empty => Err(not_ported()),
    }
}

/// A STRINGS_OR_BYTE_ARRAYS blob argument that may be the empty blob
/// outside the model (`BlobArg::Empty`: a byte array a transferring send
/// neutered, or an empty slice of one): `Some` blob of the model, `None`
/// for the empty one, or the failure with root `err`. Never C++.
pub fn blob_or_empty(heap: &Heap, c: &Ctx, k: &BlobClasses, w: usize, Ghost(v): Ghost<Value>, err: usize)
    -> (r: Result<Option<Blob>, (PrimOutcome, Ghost<Value>)>)
    requires
        heap_inv(c.p, heap), err < ROOT_COUNT,
        classes_ok(c.p, k),
        w == enc(heap.addrs(), v), good(heap.objs(), v), encodable(heap.addrs(), v),
    ensures
        r is Ok && r->Ok_0 is Some ==> blob_ok(heap, &r->Ok_0->Some_0),
        r is Err ==> prim_post(c.p, heap, heap, r->Err_0.0, r->Err_0.1@) && r->Err_0.0 is Failure,
        r is Ok && r->Ok_0 is Some ==> blob_bytes(c.p.ap@, heap.objs(), v, STRINGS_OR_BYTE_ARRAYS) == Some(blob_view(heap, &r->Ok_0->Some_0)),
        !(r is Ok && r->Ok_0 is Some) ==> blob_bytes(c.p.ap@, heap.objs(), v, STRINGS_OR_BYTE_ARRAYS) is None,
        r is Err ==> r->Err_0.1@ == c.p.ap@.roots[err as int],
        // No bytes in the model and no failure: the argument may be an opaque
        // byte array (every other non-blob fails with `err`).
        r is Ok && r->Ok_0 is None ==> blob_maybe_opaque(c.p.ap@, heap.objs(), v, STRINGS_OR_BYTE_ARRAYS,
            toit_spec::v2::prim_core_blob::MAX_BYTE_CONTENT_DEPTH),
{
    match blob_arg(heap, c.p, k, w, Ghost(v), STRINGS_OR_BYTE_ARRAYS) {
        BlobArg::Ok(b) => Ok(Some(b)),
        BlobArg::Empty => Ok(None),
        // `NotPorted` is only for a mutable blob (`blob_arg`).
        BlobArg::Fail(_) | BlobArg::NotPorted => Err(fail(c.p, heap, err)),
    }
}

/// `string_length`.
pub fn string_length(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 1,
    ensures
        prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        toit_spec::v2::prim_core::string_length_contract(c.p.ap@, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    let k = blob_classes(c.p, heap);
    let b = match blob_or_fail(heap, c, &k, a.w[0], Ghost(a.vs@[0]), STRINGS_ONLY, ROOT_WRONG_OBJECT_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    if b.len > MAX_SMI as usize { return fail(c.p, heap, ROOT_OUT_OF_RANGE); }
    let (rw, rv) = smi_res(heap, b.len as i64);
    ok(c.p, heap, rw, rv)
}

/// `string_at` (decodes the UTF-8 sequence at the index; null inside a
/// sequence) and `string_raw_at` (the byte).
pub fn string_at(raw: bool, a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures
        prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        ({
            let v = a.vs@[0];
            let i = a.vs@[1];
            (raw && r.0 is Success && v is Obj && old(heap).objs()[v->Obj_0 as int].body is Str) ==> i is Smi
                && r.1@ == Value::Smi(content(old(heap).objs()[v->Obj_0 as int])[i->Smi_0 as int] as i64)
        }),
        string_family_contract(c.p.ap@, (if raw { ix::STRING_RAW_AT } else { ix::STRING_AT }) as int, a.vs@,
            old(heap).objs(), final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(string_family_contract); }
    let k = blob_classes(c.p, heap);
    let b = match blob_or_fail(heap, c, &k, a.w[0], Ghost(a.vs@[0]), STRINGS_ONLY, ROOT_WRONG_OBJECT_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let ghost s = blob_view(heap, &b);
    let i = match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Ok(i) => i,
        Err(e) => return fail(c.p, heap, e),
    };
    if i < 0 || i as usize >= b.len { return fail(c.p, heap, ROOT_OUT_OF_BOUNDS); }
    let i = i as usize;
    let x = blob_at(heap, &b, i);
    proof { assert(x == s[i as int]); }
    if raw || x <= 0x7f {
        let (rw, rv) = smi_res(heap, x as i64);
        return ok(c.p, heap, rw, rv);
    }
    if x < 0xc0 {
        let (rw, rv) = root(c.p, heap, ROOT_NULL);
        return ok(c.p, heap, rw, rv);
    }
    // A prefix: the sequence has 2..4 bytes in a valid string.
    let n: usize = if x < 0xe0 { 2 } else if x < 0xf0 { 3 } else if x < 0xf8 { 4 } else { 0 };
    proof { assert(n == 0 <==> utf8_sequence_length(x) > 4); assert(n != 0 ==> n as int == utf8_sequence_length(x)); }
    if n == 0 || i + n > b.len {
        let (rw, rv) = root(c.p, heap, ROOT_NULL);
        return ok(c.p, heap, rw, rv);
    }
    let mask: u8 = if n == 2 { 0x1f } else if n == 3 { 0x0f } else { 0x07 };
    let mut cp: i64 = (x & mask) as i64;
    proof {
        assert((x & mask) <= mask) by (bit_vector);
        assert(cp as int == utf8_decode(s, i as int, n as int, 1));
    }
    let mut j: usize = 1;
    while j < n
        invariant
            heap_inv(c.p, heap), blob_ok(heap, &b), i + n <= b.len, 1 <= j <= n, n <= 4,
            0 <= cp < (if j == 1 { 64i64 } else if j == 2 { 4096 } else if j == 3 { 262144 } else { 16777216 }),
            s == blob_view(heap, &b), cp as int == utf8_decode(s, i as int, n as int, j as int),
        decreases n - j,
    {
        let y = blob_at(heap, &b, i + j);
        proof {
            assert((y & 0x3f) < 64) by (bit_vector);
            assert(y == s[(i + j) as int]);
        }
        cp = cp * 64 + (y & 0x3f) as i64;
        j += 1;
    }
    proof { assert(utf8_char_at(s, i as int) == Some(cp as int)); }
    let (rw, rv) = smi_res(heap, cp);
    ok(c.p, heap, rw, rv)
}

/// `string_hash_code`: the cached hash, computed and cached if missing.
pub fn string_hash_code(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 1,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        rd::read_family_contract(c.p.ap@, ix::STRING_HASH_CODE as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(rd::read_family_contract); }
    let w = a.w[0];
    let id = match string_arg(heap, w, Ghost(a.vs@[0])) {
        Some(id) => id,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let cached = heap.string_hash_field(w, id);
    let hash = if cached != STRING_NO_HASH_CODE {
        cached
    } else {
        let ct = heap.string_content(w, id);
        let n = ct.len();
        let b = Blob { c: ct, start: 0, len: n };
        let hash = hash_of(heap, &b, 0, b.len);
        proof { assert(heap.objs()[id@].ro == in_ro(c.p, heap.addrs()[id@])); }
        if !is_ro(c.p, w) { heap.set_string_hash_field(w, id, hash); }
        hash
    };
    let (rw, rv) = smi_res(heap, hash as i64);
    ok(c.p, heap, rw, rv)
}

/// `blob_hash_code`.
pub fn blob_hash_code(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 1,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        string_family_contract(c.p.ap@, ix::BLOB_HASH_CODE as int, a.vs@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(string_family_contract); }
    let k = blob_classes(c.p, heap);
    let b = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let hash: u16 = match b {
        Some(b) => {
            proof { assert(blob_view(heap, &b).subrange(0, b.len as int) =~= blob_view(heap, &b)); }
            hash_of(heap, &b, 0, b.len)
        },
        None => {
            proof { assert(string_hash(Seq::<u8>::empty()) == 0); }
            0
        },
    };
    let (rw, rv) = smi_res(heap, hash as i64);
    ok(c.p, heap, rw, rv)
}

/// `blob_equals` (also of two strings: `String::equals` compares the
/// bytes after the hash codes, which only depend on the bytes).
pub fn blob_equals(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        rd::read_family_contract(c.p.ap@, ix::BLOB_EQUALS as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof {
        reveal(rd::read_family_contract);
        lemma_same_word(heap, a);
    }
    if a.w[0] == a.w[1] {
        // `String::equals` of the same string; the same object is equal to
        // itself as a blob too, if it is one.
        let k = blob_classes(c.p, heap);
        return match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_OBJECT_TYPE) {
            Ok(_) => ok_bool(c.p, heap, true),
            Err(r) => r,
        };
    }
    let k = blob_classes(c.p, heap);
    let x = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_OBJECT_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let y = match blob_or_empty(heap, c, &k, a.w[1], Ghost(a.vs@[1]), ROOT_WRONG_OBJECT_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    // An empty blob outside the model (a neutered byte array) equals
    // exactly the empty blobs.
    match (x, y) {
        (Some(x), Some(y)) => {
            if x.len != y.len {
                proof { assert(blob_view(heap, &x).len() != blob_view(heap, &y).len()); }
                return ok_bool(c.p, heap, false);
            }
            let eq = blob_eq(heap, &x, 0, &y, 0, x.len);
            proof {
                assert(blob_view(heap, &x).subrange(0, x.len as int) =~= blob_view(heap, &x));
                assert(blob_view(heap, &y).subrange(0, y.len as int) =~= blob_view(heap, &y));
            }
            ok_bool(c.p, heap, eq)
        },
        (Some(x), None) => ok_bool(c.p, heap, x.len == 0),
        (None, Some(y)) => {
            proof { if y.len == 0 { assert(blob_view(heap, &y) =~= Seq::<u8>::empty()); } }
            ok_bool(c.p, heap, y.len == 0)
        },
        (None, None) => ok_bool(c.p, heap, true),
    }
}

/// Two arguments with the same word are the same value.
pub proof fn lemma_same_word(h: &Heap, a: &Args)
    requires heap_model_ok(h.objs(), h.addrs(), h.class_bits()), args_rel(a, h), a.n >= 2,
    ensures (a.w[0] == a.w[1]) == (a.vs@[0] == a.vs@[1]),
{
    let v0 = a.vs@[0];
    let v1 = a.vs@[1];
    assert(a.w@[0] == enc(h.addrs(), v0) && good(h.objs(), v0) && encodable(h.addrs(), v0));
    assert(a.w@[1] == enc(h.addrs(), v1) && good(h.objs(), v1) && encodable(h.addrs(), v1));
    lemma_word(h, a.w[0], v0);
    lemma_word(h, a.w[1], v1);
    lemma_enc_inj(h.objs(), h.addrs(), v0, v1);
}

/// `string_compare`.
pub fn string_compare(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        rd::read_family_contract(c.p.ap@, ix::STRING_COMPARE as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof {
        reveal(rd::read_family_contract);
        lemma_same_word(heap, a);
    }
    if a.w[0] == a.w[1] {
        let (rw, rv) = smi_res(heap, 0);
        return ok(c.p, heap, rw, rv);
    }
    let k = blob_classes(c.p, heap);
    let x = match blob_or_fail(heap, c, &k, a.w[0], Ghost(a.vs@[0]), STRINGS_ONLY, ROOT_WRONG_OBJECT_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let y = match blob_or_fail(heap, c, &k, a.w[1], Ghost(a.vs@[1]), STRINGS_ONLY, ROOT_WRONG_OBJECT_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let r = blob_compare(heap, &x, &y);
    let (rw, rv) = smi_res(heap, r);
    ok(c.p, heap, rw, rv)
}

/// `blob_index_of(bytes, byte, from, to)`: the first index of the low byte
/// of `byte` in `bytes[from..to]`, or -1.
pub fn blob_index_of(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 4,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        rd::read_family_contract(c.p.ap@, ix::BLOB_INDEX_OF as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(rd::read_family_contract); }
    let k = blob_classes(c.p, heap);
    let b = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let x = match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Ok(x) => x,
        Err(e) => return fail(c.p, heap, e),
    };
    let from = match word_arg(heap, a.w[2], Ghost(a.vs@[2])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let to = match word_arg(heap, a.w[3], Ghost(a.vs@[3])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let b = match b {
        Some(b) => b,
        // An empty blob (a neutered byte array): only `0..0`, without a match.
        None => {
            if !(from == 0 && to == 0) { return fail(c.p, heap, ROOT_OUT_OF_BOUNDS); }
            let (rw, rv) = smi_res(heap, -1);
            return ok(c.p, heap, rw, rv);
        },
    };
    if !(0 <= from && from <= to && to as usize <= b.len) { return fail(c.p, heap, ROOT_OUT_OF_BOUNDS); }
    let needle = (x & 0xff) as u8;
    let mut i = from as usize;
    let end = to as usize;
    let ghost s = blob_view(heap, &b);
    while i < end
        invariant heap_inv(c.p, heap), blob_ok(heap, &b), end <= b.len, i <= end, end <= MAX_SMI,
            *heap == *old(heap), a.vs@.len() == 4, s == blob_view(heap, &b), s.len() == b.len,
            blob_bytes(c.p.ap@, heap.objs(), a.vs@[0], STRINGS_OR_BYTE_ARRAYS) == Some(s),
            toit_spec::v2::prim_core::int32_val(a.vs@[1]) == Some(x), needle == (x & 0xff) as u8,
            a.vs@[2] == Value::Smi(from), a.vs@[3] == Value::Smi(to), 0 <= from <= to, end == to,
            from <= i,
            rd::first_index_of(s, needle, from as int, to as int) == rd::first_index_of(s, needle, i as int, to as int),
        decreases end - i,
    {
        proof { reveal(rd::read_family_contract); }
        if blob_at(heap, &b, i) == needle {
            let (rw, rv) = smi_res(heap, i as i64);
            return ok(c.p, heap, rw, rv);
        }
        i += 1;
    }
    let (rw, rv) = smi_res(heap, -1);
    ok(c.p, heap, rw, rv)
}

/// `string_rune_count`: the bytes that do not continue a UTF-8 sequence.
pub fn string_rune_count(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 1,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        rd::read_family_contract(c.p.ap@, ix::STRING_RUNE_COUNT as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(rd::read_family_contract); }
    let k = blob_classes(c.p, heap);
    let b = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let b = match b {
        Some(b) => b,
        // A neutered byte array: no runes.
        None => { let (rw, rv) = smi_res(heap, 0); return ok(c.p, heap, rw, rv); },
    };
    let ghost s = blob_view(heap, &b);
    let mut n: usize = 0;
    let mut i: usize = 0;
    while i < b.len
        invariant blob_ok(heap, &b), i <= b.len, n <= i,
            *heap == *old(heap), a.vs@.len() == 1,
            blob_bytes(c.p.ap@, heap.objs(), a.vs@[0], STRINGS_OR_BYTE_ARRAYS) == Some(s),
            s == blob_view(heap, &b), s.len() == b.len,
            n == rd::rune_count(s.subrange(0, i as int)),
        decreases b.len - i,
    {
        let ghost x = blob_view(heap, &b)[i as int];
        proof {
            assert(s.subrange(0, i + 1).drop_last() =~= s.subrange(0, i as int));
            assert(s.subrange(0, i + 1).last() == x);
            assert((x & 0xc0 != 0x80) == !(0x80 <= x <= 0xbf)) by (bit_vector);
        }
        if blob_at(heap, &b, i) & 0xc0 != 0x80 { n += 1; }
        i += 1;
    }
    proof { assert(s.subrange(0, b.len as int) =~= s); }
    // No blob is that long (the C++ makes the count a smi unchecked).
    if n > MAX_SMI as usize { return fail(c.p, heap, ROOT_OUT_OF_RANGE); }
    let (rw, rv) = smi_res(heap, n as i64);
    ok(c.p, heap, rw, rv)
}

/// `is_validated_string`: a string or a string slice (the only objects
/// known to hold valid UTF-8).
fn validated_string(heap: &Heap, p: &Program, k: &BlobClasses, w: usize, Ghost(v): Ghost<Value>) -> (r: bool)
    requires
        heap_inv(p, heap),
        classes_ok(p, k),
        w == enc(heap.addrs(), v), good(heap.objs(), v), encodable(heap.addrs(), v),
    ensures r == toit_spec::v2::prim_core_string::validated_string(p.ap@, heap.objs(), v),
{
    proof { lemma_word(heap, w, v); }
    if w & 1 == 0 { return false; }
    let ghost id = v->Obj_0 as int;
    proof {
        assert(obj_model_ok(heap.objs()[id], heap.class_bits(), heap.addrs()));
        assert(BUILTIN_STRING_SLICE as int == toit_spec::v2::prim_core_blob::STRING_SLICE_CLASS);
    }
    if heap.class_tag(w, Ghost(id)) == STRING_TAG { return true; }
    heap.class_id(w, Ghost(id)) == k.str_slice
}

/// `string_add`.
pub fn string_add(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes_in_rust(r.0),
        string_family_contract(c.p.ap@, ix::STRING_ADD as int, a.vs@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(string_family_contract); }
    let k = blob_classes(c.p, heap);
    if !validated_string(heap, c.p, &k, a.w[0], Ghost(a.vs@[0])) { return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE); }
    if !validated_string(heap, c.p, &k, a.w[1], Ghost(a.vs@[1])) { return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE); }
    let x = match blob_or_fail(heap, c, &k, a.w[0], Ghost(a.vs@[0]), STRINGS_ONLY, ROOT_WRONG_OBJECT_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let y = match blob_or_fail(heap, c, &k, a.w[1], Ghost(a.vs@[1]), STRINGS_ONLY, ROOT_WRONG_OBJECT_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    if x.len > MAX_SMI as usize || y.len > (MAX_SMI as usize) - x.len {
        return fail(c.p, heap, ROOT_OUT_OF_RANGE);
    }
    let n = x.len + y.len;
    let ghost h0 = *heap;
    let ghost xv = blob_view(&h0, &x);
    let ghost yv = blob_view(&h0, &y);
    let (w, id) = match new_string(heap, c, n) {
        Some(r) => r,
        None => {
            proof { lemma_post_refl(c.p, heap); }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    proof {
        lemma_blob_mono(&h0, heap, &x);
        lemma_blob_mono(&h0, heap, &y);
    }
    let ghost h1 = *heap;
    let dst = heap.string_content(w, id);
    copy_into(heap, c, &dst, 0, &x, 0, x.len, Ghost(h0));
    let ghost h2 = *heap;
    proof { assert(blob_view(&h2, &y) == yv) by { assert(h2.objs()[y.c.id()] == h1.objs()[y.c.id()]); } }
    copy_into(heap, c, &dst, x.len, &y, 0, y.len, Ghost(h0));
    proof {
        lemma_new_res(&h0, heap, w, id@);
        assert(content(heap.objs()[id@]) =~= xv + yv);
        assert(heap.objs().subrange(0, id@) =~= h0.objs()) by {
            assert forall|j: int| 0 <= j < id@ implies #[trigger] heap.objs()[j] == h0.objs()[j] by {
                assert(h1.objs().subrange(0, id@)[j] == h1.objs()[j]);
            }
        }
        lemma_string_result(c.p, &h0, heap, id@, xv + yv);
    }
    (PrimOutcome::Success(w), Ghost(Value::Obj(id@ as usize)))
}

/// The new object `id` is a result.
pub proof fn lemma_new_res(h0: &Heap, h: &Heap, w: usize, id: int)
    requires
        0 <= id < 0x4000_0000,
        id == h0.objs().len(), h.objs().len() == id + 1, h.addrs().len() == id + 1,
        w == h.addrs()[id],
    ensures res_ok(h, w, Value::Obj(id as usize)),
{
}

/// A new string `id` (appended to `h0`) holding exactly `text` is the
/// contracts' `string_result`.
pub proof fn lemma_string_result(p: &Program, h0: &Heap, h: &Heap, id: int, text: Seq<u8>)
    requires
        id == h0.objs().len(), h.objs().len() == id + 1,
        h.objs().subrange(0, id) == h0.objs(),
        h.objs()[id].class_id == p.ap@.builtin[BUILTIN_STRING as int],
        !h.objs()[id].ro,
        h.objs()[id].body is Str,
        content(h.objs()[id]) == text,
    ensures
        toit_spec::v2::prim_core_blob::string_result(p.ap@, h0.objs(), h.objs(),
            toit_spec::v2::prim::PrimRet::Success(Value::Obj(id as usize)), text),
{
    let o = HeapObj { class_id: p.ap@.builtin[BUILTIN_STRING as int], ro: false, body: Body::Str(text) };
    assert(h.objs()[id] == o);
    assert(h.objs() =~= h0.objs().push(o)) by {
        assert forall|i: int| 0 <= i < id implies h.objs()[i] == h0.objs()[i] by {
            assert(h.objs().subrange(0, id)[i] == h.objs()[i]);
        }
    }
}

/// `string_slice(receiver, from, to)`: the receiver itself for the whole
/// string, else a new string; the bounds must not cut a UTF-8 sequence.
pub fn string_slice(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 3,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes_in_rust(r.0),
        string_family_contract(c.p.ap@, ix::STRING_SLICE as int, a.vs@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(string_family_contract); }
    let w = a.w[0];
    let sid = match string_arg(heap, w, Ghost(a.vs@[0])) {
        Some(id) => id,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let from = match word_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let to = match word_arg(heap, a.w[2], Ghost(a.vs@[2])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let ct = heap.string_content(w, sid);
    let len = ct.len();
    let ghost sv = content(heap.objs()[sid@]);
    proof { assert(a.vs@[0] == Value::Obj(sid@ as usize)); }
    if from == 0 && to >= 0 && to as usize == len {
        return ok(c.p, heap, w, Ghost(a.vs@[0]));
    }
    if from < 0 || to < 0 || to as usize > len || from > to { return fail(c.p, heap, ROOT_OUT_OF_BOUNDS); }
    let s = Blob { c: ct, start: 0, len: len };
    let f = from as usize;
    let t = to as usize;
    proof { assert(blob_view(heap, &s) =~= sv); }
    if f != len && blob_at(heap, &s, f) & 0xc0 == 0x80 { return fail(c.p, heap, ROOT_ILLEGAL_UTF_8); }
    if t != f && t != len && blob_at(heap, &s, t) & 0xc0 == 0x80 { return fail(c.p, heap, ROOT_ILLEGAL_UTF_8); }
    let ghost h0 = *heap;
    let (nw, id) = match new_string(heap, c, t - f) {
        Some(r) => r,
        None => {
            proof { lemma_post_refl(c.p, heap); }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    proof { lemma_blob_mono(&h0, heap, &s); }
    let ghost h1 = *heap;
    let dst = heap.string_content(nw, id);
    copy_into(heap, c, &dst, 0, &s, f, t - f, Ghost(h0));
    proof {
        lemma_new_res(&h0, heap, nw, id@);
        let text = sv.subrange(f as int, t as int);
        assert(content(heap.objs()[id@]) =~= text);
        assert(heap.objs().subrange(0, id@) =~= h0.objs()) by {
            assert forall|j: int| 0 <= j < id@ implies #[trigger] heap.objs()[j] == h0.objs()[j] by {
                assert(h1.objs().subrange(0, id@)[j] == h1.objs()[j]);
            }
        }
        lemma_string_result(c.p, &h0, heap, id@, text);
    }
    (PrimOutcome::Success(nw), Ghost(Value::Obj(id@ as usize)))
}

/// The instance fields of `o` are values of `h`.
pub open spec fn inst_fields_good(h: Seq<HeapObj>, o: HeapObj) -> bool {
    match o.body {
        Body::Instance(f) => forall|i: int| 0 <= i < f.len() ==> good(h, #[trigger] f[i]),
        _ => true,
    }
}

/// Every instance field of `h` refers to an object of `h`.
pub open spec fn fields_closed(h: Seq<HeapObj>) -> bool {
    forall|j: int| 0 <= j < h.len() ==> #[trigger] inst_fields_good(h, h[j])
}

proof fn lemma_fields_closed(p: &Program, h: &Heap)
    requires heap_inv(p, h),
    ensures fields_closed(h.objs()),
{
    assert forall|j: int| 0 <= j < h.objs().len() implies #[trigger] inst_fields_good(h.objs(), h.objs()[j]) by {
        if h.objs()[j].body is Instance {
            assert forall|i: int| 0 <= i < h.objs()[j].body->Instance_0.len()
                implies good(h.objs(), #[trigger] h.objs()[j].body->Instance_0[i]) by {
                lemma_field_good(p, h, j, i);
            }
        }
    }
}

/// `blob_bytes_at` reads only the objects it reaches: a heap that keeps
/// the objects of `h` (whose fields refer only to each other) decodes the
/// same bytes.
pub proof fn lemma_blob_bytes_frame(ap: toit_spec::v2::types::Program2, h: Seq<HeapObj>, h2: Seq<HeapObj>,
    v: Value, mode: u8, fuel: nat)
    requires
        h.len() <= h2.len(), h2.subrange(0, h.len() as int) == h,
        fields_closed(h), good(h, v),
    ensures blob_bytes_at(ap, h2, v, mode, fuel) == blob_bytes_at(ap, h, v, mode, fuel),
    decreases fuel,
{
    match v {
        Value::Obj(id) => {
            assert(h2[id as int] == h2.subrange(0, h.len() as int)[id as int]);
            assert(inst_fields_good(h, h[id as int]));
            if fuel > 0 {
                match h[id as int].body {
                    Body::Instance(f) => {
                        if f.len() >= 1 {
                            lemma_blob_bytes_frame(ap, h, h2, f[0], mode, (fuel - 1) as nat);
                        }
                    },
                    _ => {},
                }
            }
        },
        _ => {},
    }
}

/// An error of the first `k` parts is the error of the first `k2`.
proof fn lemma_concat_err(ap: toit_spec::v2::types::Program2, h: Seq<HeapObj>, es: Seq<Value>, k: int, k2: int)
    requires 0 <= k <= k2, concat_prefix(ap, h, es, k) is Err,
    ensures concat_prefix(ap, h, es, k2) == concat_prefix(ap, h, es, k),
    decreases k2 - k,
{
    if k < k2 { lemma_concat_err(ap, h, es, k, k2 - 1); }
}

/// The first `k2` parts concatenate: so do the first `k <= k2`, to fewer bytes.
proof fn lemma_concat_ok(ap: toit_spec::v2::types::Program2, h: Seq<HeapObj>, es: Seq<Value>, k: int, k2: int)
    requires 0 <= k <= k2, concat_prefix(ap, h, es, k2) is Ok,
    ensures concat_prefix(ap, h, es, k) is Ok,
        concat_prefix(ap, h, es, k)->Ok_0.len() <= concat_prefix(ap, h, es, k2)->Ok_0.len(),
    decreases k2 - k,
{
    if k < k2 { lemma_concat_ok(ap, h, es, k, k2 - 1); }
}

/// `concat_strings(array)`: the concatenation of an array of strings and
/// string slices.
pub fn concat_strings(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 1,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes_in_rust(r.0),
        string_family_contract(c.p.ap@, ix::CONCAT_STRINGS as int, a.vs@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(string_family_contract); }
    let p = c.p;
    let ghost ap = p.ap@;
    let aw = a.w[0];
    let aid = match array_arg(heap, aw, Ghost(a.vs@[0])) {
        Some(id) => id,
        None => return fail(p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    proof { assert(obj_model_ok(heap.objs()[aid@], heap.class_bits(), heap.addrs())); }
    let k = blob_classes(p, heap);
    let n = heap.array_length(aw, aid);
    let ghost es = heap.objs()[aid@].body->Array_0;
    proof { assert(concat_prefix(ap, heap.objs(), es, 0) == Ok::<Seq<u8>, int>(Seq::empty())); }
    // First check that every element is a string (as the C++ does: a
    // non-string fails with WRONG_OBJECT_TYPE even after a long prefix).
    let mut j: usize = 0;
    while j < n
        invariant
            heap_inv(p, heap), p == c.p,
            0 <= aid@ < heap.objs().len(), heap.addrs().len() == heap.objs().len(),
            classes_ok(p, &k),
            aw == heap.addrs()[aid@], heap.objs()[aid@].body is Array,
            heap.objs()[aid@].body->Array_0.len() == n, j <= n,
            *heap == *old(heap), ap == p.ap@, a.vs@.len() == 1,
            es == heap.objs()[aid@].body->Array_0,
            toit_spec::v2::prim_core::array_val(heap.objs(), a.vs@[0]) == Some(es),
            forall|q: int| 0 <= q < j ==> #[trigger] toit_spec::v2::prim_core_string::validated_string(ap, heap.objs(), es[q]),
        decreases n - j,
    {
        proof { reveal(string_family_contract); lemma_element_good(p, heap, aid@, j as int); }
        let e = heap.element(aw, j, aid);
        let ghost ev = heap.objs()[aid@].body->Array_0[j as int];
        if !validated_string(heap, p, &k, e, Ghost(ev)) {
            proof { assert(!toit_spec::v2::prim_core_string::all_validated(ap, heap.objs(), es)); }
            return fail(p, heap, ROOT_WRONG_OBJECT_TYPE);
        }
        j += 1;
    }
    proof { assert(toit_spec::v2::prim_core_string::all_validated(ap, heap.objs(), es)); }
    // Sum their lengths.
    let mut total: usize = 0;
    let mut i: usize = 0;
    while i < n
        invariant
            heap_inv(p, heap), p == c.p,
            0 <= aid@ < heap.objs().len(), heap.addrs().len() == heap.objs().len(),
            classes_ok(p, &k),
            aw == heap.addrs()[aid@], heap.objs()[aid@].body is Array,
            heap.objs()[aid@].body->Array_0.len() == n, i <= n,
            total <= MAX_SMI as usize,
            *heap == *old(heap), ap == p.ap@, a.vs@.len() == 1,
            es == heap.objs()[aid@].body->Array_0,
            toit_spec::v2::prim_core::array_val(heap.objs(), a.vs@[0]) == Some(es),
            concat_prefix(ap, heap.objs(), es, i as int) is Ok,
            concat_prefix(ap, heap.objs(), es, i as int)->Ok_0.len() == total,
            toit_spec::v2::prim_core_string::all_validated(ap, heap.objs(), es),
        decreases n - i,
    {
        proof { reveal(string_family_contract); lemma_element_good(p, heap, aid@, i as int); }
        let e = heap.element(aw, i, aid);
        let ghost ev = heap.objs()[aid@].body->Array_0[i as int];
        let ghost t = concat_prefix(ap, heap.objs(), es, i as int)->Ok_0;
        if !validated_string(heap, p, &k, e, Ghost(ev)) {
            proof { lemma_concat_err(ap, heap.objs(), es, i + 1, n as int); }
            return fail(p, heap, ROOT_WRONG_OBJECT_TYPE);
        }
        let b = match blob_arg(heap, p, &k, e, Ghost(ev), STRINGS_ONLY) {
            BlobArg::Ok(b) => b,
            _ => {
                proof { lemma_concat_err(ap, heap.objs(), es, i + 1, n as int); }
                return fail(p, heap, ROOT_WRONG_OBJECT_TYPE);
            },
        };
        proof { assert(string_part(ap, heap.objs(), ev) == Some(blob_view(heap, &b))); }
        if b.len > (MAX_SMI as usize) - total {
            proof { lemma_concat_err(ap, heap.objs(), es, i + 1, n as int); }
            return fail(p, heap, ROOT_OUT_OF_RANGE);
        }
        proof { assert(concat_prefix(ap, heap.objs(), es, i + 1) == Ok::<Seq<u8>, int>(t + blob_view(heap, &b))); }
        total = total + b.len;
        i += 1;
    }
    let ghost h0 = *heap;
    let ghost text = concat_prefix(ap, h0.objs(), es, n as int)->Ok_0;
    let (w, id) = match new_string(heap, c, total) {
        Some(r) => r,
        None => {
            proof { lemma_post_refl(c.p, heap); }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    let dst = heap.string_content(w, id);
    proof {
        assert(heap.objs()[aid@] == h0.objs()[aid@]) by {
            assert(heap.objs().subrange(0, h0.objs().len() as int)[aid@] == h0.objs()[aid@]);
        }
        assert(heap.addrs()[aid@] == h0.addrs()[aid@]) by {
            assert(heap.addrs().subrange(0, h0.addrs().len() as int)[aid@] == h0.addrs()[aid@]);
        }
        assert(heap_inv(p, heap));
        lemma_fields_closed(p, &h0);
        assert(content(heap.objs()[id@]).subrange(0, 0) =~= concat_prefix(ap, h0.objs(), es, 0)->Ok_0);
    }
    let mut pos: usize = 0;
    let mut i: usize = 0;
    while i < n
        invariant
            heap_post(p, &h0, heap), heap_inv(p, heap), p == c.p, classes_ok(p, &k),
            h0 == *old(heap),
            0 <= aid@ < heap.objs().len(), heap.addrs().len() == heap.objs().len(),
            aw == heap.addrs()[aid@], heap.objs()[aid@].body is Array,
            heap.objs()[aid@].body->Array_0.len() == n, i <= n,
            id@ == h0.objs().len(), heap.objs().len() == id@ + 1, heap.addrs().len() == id@ + 1,
            w == heap.addrs()[id@],
            content_ok(heap, &dst), dst.writable(), dst.id() == id@, dst.slen() == total,
            pos <= total, aid@ < id@,
            ap == p.ap@, heap_inv(p, &h0),
            es == heap.objs()[aid@].body->Array_0, es == h0.objs()[aid@].body->Array_0,
            heap.objs().subrange(0, id@) == h0.objs(),
            fields_closed(h0.objs()),
            concat_prefix(ap, h0.objs(), es, n as int) == Ok::<Seq<u8>, int>(text), text.len() == total,
            concat_prefix(ap, h0.objs(), es, i as int) is Ok,
            concat_prefix(ap, h0.objs(), es, i as int)->Ok_0.len() == pos,
            content(heap.objs()[id@]).subrange(0, pos as int) == concat_prefix(ap, h0.objs(), es, i as int)->Ok_0,
            heap.objs()[id@].class_id == p.ap@.builtin[BUILTIN_STRING as int],
            !heap.objs()[id@].ro, heap.objs()[id@].body is Str,
        decreases n - i,
    {
        proof { lemma_element_good(p, heap, aid@, i as int); }
        let e = heap.element(aw, i, aid);
        let ghost ev = heap.objs()[aid@].body->Array_0[i as int];
        let ghost t = concat_prefix(ap, h0.objs(), es, i as int)->Ok_0;
        proof {
            lemma_element_good(p, &h0, aid@, i as int);
            lemma_concat_ok(ap, h0.objs(), es, i + 1, n as int);
            lemma_blob_bytes_frame(ap, h0.objs(), heap.objs(), ev, STRINGS_ONLY,
                toit_spec::v2::prim_core_blob::MAX_BYTE_CONTENT_DEPTH);
        }
        let ghost part = string_part(ap, h0.objs(), ev)->Some_0;
        // The elements were checked in the first pass and nothing ran in
        // between, so these failures cannot happen.
        let b = match blob_arg(heap, p, &k, e, Ghost(ev), STRINGS_ONLY) {
            BlobArg::Ok(b) => b,
            _ => return fail_post(p, Ghost(h0), heap, ROOT_WRONG_OBJECT_TYPE),
        };
        proof { assert(blob_view(heap, &b) == part); }
        if b.len > total - pos { return fail_post(p, Ghost(h0), heap, ROOT_WRONG_OBJECT_TYPE); }
        let ghost h1 = *heap;
        copy_into(heap, c, &dst, pos, &b, 0, b.len, Ghost(h0));
        proof {
            assert(heap.objs()[aid@] == h1.objs()[aid@]);
            assert(content(heap.objs()[id@]).subrange(0, pos + b.len) =~= t + part);
            assert(heap.objs().subrange(0, id@) =~= h0.objs()) by {
                assert forall|j: int| 0 <= j < id@ implies #[trigger] heap.objs()[j] == h0.objs()[j] by {
                    assert(h1.objs().subrange(0, id@)[j] == h1.objs()[j]);
                }
            }
        }
        pos = pos + b.len;
        i += 1;
    }
    proof {
        lemma_new_res(&h0, heap, w, id@);
        assert(content(heap.objs()[id@]) =~= text) by {
            assert(content(heap.objs()[id@]).subrange(0, total as int) =~= content(heap.objs()[id@]));
        }
        lemma_string_result(c.p, &h0, heap, id@, text);
    }
    (PrimOutcome::Success(w), Ghost(Value::Obj(id@ as usize)))
}

/// `string_write_to_byte_array(source, dest, from, to, dest_index)`.
pub fn string_write_to_byte_array(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 5,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes_in_rust(r.0),
        bytes_family_contract(c.p.ap@, ix::STRING_WRITE_TO_BYTE_ARRAY as int, a.vs@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(bytes_family_contract); }
    let p = c.p;
    let ghost ap = p.ap@;
    let ghost idx = ix::STRING_WRITE_TO_BYTE_ARRAY as int;
    let k = blob_classes(p, heap);
    if let Err(r) = blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        return r;
    }
    let ghost h0 = *heap;
    let ghost dv = a.vs@[1];
    let dst_opt = match mutable_blob_arg(heap, c, &k, a.w[1], Ghost(a.vs@[1])) {
        MutBlob::Some(b) => Some(b),
        MutBlob::Empty => None,
        MutBlob::Fail(e) => {
            proof {
                lemma_dest_fail(ap, idx, a.vs@, &h0, heap, MutBlob::Fail(e), dv, dv,
                    heap.objs(), toit_spec::v2::prim::PrimRet::Failure(ap.roots[e as int]));
            }
            return fail_post(p, Ghost(h0), heap, e);
        },
        MutBlob::NeedsGc => {
            proof {
                lemma_dest_fail(ap, idx, a.vs@, &h0, heap, MutBlob::NeedsGc, dv, dv,
                    h0.objs(), toit_spec::v2::prim::PrimRet::OutOfMemory(ap.roots[ROOT_ALLOCATION_FAILED as int]));
            }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    let ghost h1 = *heap;
    let ghost d = dst_opt;
    proof {
        lemma_args_post(p, &h0, heap, a);
        assert(dest_state(ap, &h0, &h1, mut_dest(ap, h0.objs(), dv), d));
        assert forall|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet|
            (d is Some ==> dest_rest(ap, idx, a.vs@, h1.objs(), h2, r,
                d->Some_0.c.id(), d->Some_0.start as int, d->Some_0.len as int))
            && (d is None ==> h2 == h1.objs() && (r is Failure || r == toit_spec::v2::prim::PrimRet::Success(dv)))
            implies #[trigger] mut_dest_outcome(ap, idx, a.vs@, h0.objs(), h2, r, dv, dv) by {
            lemma_dest_outcome(ap, idx, a.vs@, &h0, &h1, d, dv, dv, h2, r);
        }
    }
    let src_opt = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(_) => return fail_post(p, Ghost(h0), heap, ROOT_WRONG_BYTES_TYPE),
    };
    let ghost src_bytes = if src_opt is Some { blob_view(heap, &src_opt->Some_0) } else { Seq::<u8>::empty() };
    let from = match word_arg(heap, a.w[2], Ghost(a.vs@[2])) {
        Some(n) => n,
        None => return fail_post(p, Ghost(h0), heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let to = match word_arg(heap, a.w[3], Ghost(a.vs@[3])) {
        Some(n) => n,
        None => return fail_post(p, Ghost(h0), heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let di = match word_arg(heap, a.w[4], Ghost(a.vs@[4])) {
        Some(n) => n,
        None => return fail_post(p, Ghost(h0), heap, ROOT_WRONG_OBJECT_TYPE),
    };
    if to == from {
        return (PrimOutcome::Success(a.w[1]), Ghost(a.vs@[1]));
    }
    let src_len: usize = match &src_opt { Some(b) => b.len, None => 0 };
    let dst_len: usize = match &dst_opt { Some(b) => b.len, None => 0 };
    if from < 0 || to < 0 || to as usize > src_len || from > to { return fail_post(p, Ghost(h0), heap, ROOT_OUT_OF_BOUNDS); }
    let n = (to - from) as usize;
    if di < 0 || di as usize > dst_len || n > dst_len - di as usize { return fail_post(p, Ghost(h0), heap, ROOT_OUT_OF_BOUNDS); }
    let ghost written = src_bytes.subrange(from as int, to as int);
    if let (Some(dst), Some(src)) = (dst_opt, src_opt) {
        let ghost hc = *heap;
        heap.content_copy(&dst.c, dst.start + di as usize, &src.c, src.start + from as usize, n);
        proof {
            let id = dst.c.id();
            let s = content(heap.objs()[id]);
            assert(heap.objs() == hc.objs().update(id, with_content(hc.objs()[id], s)));
            lemma_post_content(p, &hc, heap, id, s);
            lemma_post_trans(p, &h0, &hc, heap);
            let at = dst.start + di;
            assert forall|kk: int| 0 <= kk < content(hc.objs()[id]).len() implies #[trigger] s[kk]
                == (if at <= kk < at + written.len() { written[kk - at] } else { content(hc.objs()[id])[kk] }) by {}
            lemma_copy_write(hc.objs(), heap.objs(), id, at, written);
        }
    }
    (PrimOutcome::Success(a.w[1]), Ghost(a.vs@[1]))
}

// ---------------------------------------------------------------------------
// JSON helpers (lib/encoding/json.toit).

/// `json_skip_whitespace(bytes, offset)`.
pub fn json_skip_whitespace(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        rd::read_family_contract(c.p.ap@, ix::JSON_SKIP_WHITESPACE as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(rd::read_family_contract); }
    let k = blob_classes(c.p, heap);
    let b = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let offset = match word_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    if offset < 0 { return fail(c.p, heap, ROOT_INVALID_ARGUMENT); }
    let mut i = offset as usize;
    // The bytes the contract reads: the blob's, or none.
    let ghost s: Seq<u8> = match &b { Some(bb) => blob_view(heap, bb), None => Seq::empty() };
    if let Some(b) = b {
        while i < b.len
            invariant heap_inv(c.p, heap), blob_ok(heap, &b),
                s == blob_view(heap, &b), s.len() == b.len, offset <= i,
                *heap == *old(heap), a.vs@.len() == 2, a.vs@[1] == Value::Smi(offset),
                blob_bytes(c.p.ap@, heap.objs(), a.vs@[0], STRINGS_OR_BYTE_ARRAYS) == Some(s),
                rd::json_skip_end(s, offset as int) == rd::json_skip_end(s, i as int),
            ensures rd::json_skip_end(s, offset as int) == i as int,
            decreases b.len - i,
        {
            let x = blob_at(heap, &b, i);
            proof { assert(x == s[i as int]); }
            if x != 0x20 && x != 0x0a && x != 0x09 && x != 0x0d { break; }
            i += 1;
        }
    }
    if i > MAX_SMI as usize { return fail(c.p, heap, ROOT_OUT_OF_RANGE); }
    let (rw, rv) = smi_res(heap, i as i64);
    ok(c.p, heap, rw, rv)
}

/// `hash_simple_json_string(bytes, offset)`: the hash of the string up to
/// the closing quote, -1 for an escape or no quote.
pub fn hash_simple_json_string(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        rd::read_family_contract(c.p.ap@, ix::HASH_SIMPLE_JSON_STRING as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(rd::read_family_contract); }
    let k = blob_classes(c.p, heap);
    let b = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let offset = match word_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    if offset < 0 { return fail(c.p, heap, ROOT_INVALID_ARGUMENT); }
    let ghost s: Seq<u8> = match &b { Some(bb) => blob_view(heap, bb), None => Seq::empty() };
    if let Some(b) = b {
        let start = offset as usize;
        let mut i = start;
        while i < b.len
            invariant heap_inv(c.p, heap), blob_ok(heap, &b), start <= i,
                s == blob_view(heap, &b), s.len() == b.len, start as int == offset,
                *heap == *old(heap), a.vs@.len() == 2, a.vs@[1] == Value::Smi(offset),
                blob_bytes(c.p.ap@, heap.objs(), a.vs@[0], STRINGS_OR_BYTE_ARRAYS) == Some(s),
                rd::json_string_end(s, offset as int) == rd::json_string_end(s, i as int),
            ensures rd::json_string_hash(s, offset as int) == -1,
            decreases b.len - i,
        {
            proof { reveal(rd::read_family_contract); }
            let x = blob_at(heap, &b, i);
            proof { assert(x == s[i as int]); }
            if x == 0x5c { break; }
            if x == 0x22 {
                let hash = hash_of(heap, &b, start, i - start);
                proof { assert(start + (i - start) == i); }
                let (rw, rv) = smi_res(heap, hash as i64);
                return ok(c.p, heap, rw, rv);
            }
            i += 1;
        }
    }
    let (rw, rv) = smi_res(heap, -1);
    ok(c.p, heap, rw, rv)
}

/// `compare_simple_json_string(bytes, offset, string)`: the bytes at
/// `offset` are the string followed by its closing quote.
pub fn compare_simple_json_string(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 3,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        rd::read_family_contract(c.p.ap@, ix::COMPARE_SIMPLE_JSON_STRING as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(rd::read_family_contract); }
    let k = blob_classes(c.p, heap);
    let b = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let offset = match word_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let s = match blob_or_fail(heap, c, &k, a.w[2], Ghost(a.vs@[2]), STRINGS_ONLY, ROOT_WRONG_OBJECT_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    if offset < 0 { return fail(c.p, heap, ROOT_INVALID_ARGUMENT); }
    let b = match b {
        Some(b) => b,
        // An empty blob (a neutered byte array): `string.length() >= -offset`.
        None => return ok_bool(c.p, heap, false),
    };
    // `string.length() >= bytes.length() - offset` (signed).
    let o = offset as usize;
    if o >= b.len || s.len >= b.len - o { return ok_bool(c.p, heap, false); }
    // The first quote at or after `offset` must be right after the string.
    let ghost bv = blob_view(heap, &b);
    let mut i = o;
    while i < b.len
        invariant blob_ok(heap, &b), o <= i, bv == blob_view(heap, &b), bv.len() == b.len,
            *heap == *old(heap), a.vs@.len() == 3, a.vs@[1] == Value::Smi(offset), o as int == offset,
            blob_bytes(c.p.ap@, heap.objs(), a.vs@[0], STRINGS_OR_BYTE_ARRAYS) == Some(bv),
            blob_bytes(c.p.ap@, heap.objs(), a.vs@[2], STRINGS_ONLY) == Some(blob_view(heap, &s)),
            blob_ok(heap, &s), o + s.len < b.len,
            rd::first_quote(bv, o as int) == rd::first_quote(bv, i as int),
        ensures rd::first_quote(bv, o as int) == i as int,
        decreases b.len - i,
    {
        proof { assert(blob_view(heap, &b)[i as int] == content(heap.objs()[b.c.id()])[b.start + i]); }
        if blob_at(heap, &b, i) == 0x22 { break; }
        i += 1;
    }
    if i != o + s.len { return ok_bool(c.p, heap, false); }
    let eq = blob_eq(heap, &s, 0, &b, o, s.len);
    proof { assert(blob_view(heap, &s).subrange(0, s.len as int) =~= blob_view(heap, &s)); }
    ok_bool(c.p, heap, eq)
}

/// `size_of_json_number(bytes, offset)`: the length of the number at
/// `offset`, negated for a float.
pub fn size_of_json_number(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        rd::read_family_contract(c.p.ap@, ix::SIZE_OF_JSON_NUMBER as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(rd::read_family_contract); }
    let k = blob_classes(c.p, heap);
    let b = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let offset = match word_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let b = match b {
        Some(b) => b,
        // An empty blob (a neutered byte array): `offset >= -1` always.
        None => return fail(c.p, heap, ROOT_INVALID_ARGUMENT),
    };
    // `offset >= bytes.length() - 1` (signed).
    if offset < 0 || b.len == 0 || offset as usize >= b.len - 1 { return fail(c.p, heap, ROOT_INVALID_ARGUMENT); }
    let ghost s = blob_view(heap, &b);
    let mut i = offset as usize;
    let mut is_float = false;
    while i < b.len
        invariant blob_ok(heap, &b), offset <= i, s == blob_view(heap, &b), s.len() == b.len,
            *heap == *old(heap), a.vs@.len() == 2, a.vs@[1] == Value::Smi(offset), 0 <= offset < b.len - 1,
            blob_bytes(c.p.ap@, heap.objs(), a.vs@[0], STRINGS_OR_BYTE_ARRAYS) == Some(s),
            rd::json_number_end(s, offset as int) == rd::json_number_end(s, i as int),
            is_float == rd::json_has_float_byte(s, offset as int, i as int),
        ensures rd::json_number_end(s, offset as int) == i as int,
            is_float == rd::json_has_float_byte(s, offset as int, i as int),
        decreases b.len - i,
    {
        let x = blob_at(heap, &b, i);
        proof { assert(x == s[i as int]); }
        let bit = (x & 0x1f) as u32;
        proof { assert((x & 0x1f) < 32) by (bit_vector); }
        if (0x3ff6820u32 >> bit) & 1 == 0 { break; }
        if x == 0x0d { break; }
        if (0x4020u32 >> bit) & 1 != 0 { is_float = true; }
        i += 1;
    }
    // No blob is that long (the C++ makes the length a smi unchecked).
    if i > MAX_SMI as usize { return fail(c.p, heap, ROOT_OUT_OF_RANGE); }
    let n = i as i64;
    let (rw, rv) = smi_res(heap, if is_float { -n } else { n });
    ok(c.p, heap, rw, rv)
}

// ---------------------------------------------------------------------------
// Byte order (lib/io/byte-order.toit; a failure runs the Toit fallback).

/// Byte `s / 8` of `x` (`s <= 56`) is the low byte of `x` shifted right
/// arithmetically by `s`; shifting by 8 more is shifting by `s + 8`.
proof fn lemma_shift_byte(x: i64, s: u64)
    requires s <= 56,
    ensures
        (((x >> s) & 0xff) as u8) == ((((x as u64) >> s) & 0xff) as u8),
        (x >> s) >> 8u64 == x >> ((s + 8) as u64),
{
    assert((((x >> s) & 0xff) as u8) == ((((x as u64) >> s) & 0xff) as u8)) by (bit_vector) requires s <= 56;
    assert((x >> s) >> 8u64 == x >> ((s + 8) as u64)) by (bit_vector) requires s <= 56;
}

/// The bytes `put_bytes` writes: the `n` low bytes of `value`, least
/// significant first or last.
pub open spec fn put_seq(value: i64, n: nat, big: bool) -> Seq<u8> {
    if big { be_bytes(value as u64, n) } else { le_bytes(value as u64, n) }
}

/// Writes `n` bytes of `value` to `b[offset..]`: least significant first
/// (`big == false`) or last; each next byte is the value shifted right
/// (arithmetically) by 8 more bits.
fn put_bytes(heap: &mut Heap, c: &Ctx, b: &Blob, offset: usize, n: usize, value: i64, big: bool,
             Ghost(h0): Ghost<Heap>)
    requires
        heap_post(c.p, &h0, old(heap)), blob_ok(old(heap), b), b.c.writable(),
        offset + n <= b.len, n <= 8,
        old(heap).objs()[b.c.id()].body is Bytes,
    ensures heap_post(c.p, &h0, final(heap)),
        final(heap).objs() == write_bytes(old(heap).objs(), b.c.id(), b.start + offset, put_seq(value, n as nat, big)),
{
    let ghost hin = old(heap).objs();
    let ghost id = b.c.id();
    let ghost old_c = content(hin[id]);
    let ghost at = b.start + offset;
    let ghost t = put_seq(value, n as nat, big);
    let mut v = value;
    let mut k: usize = 0;
    proof {
        assert(value >> 0u64 == value) by (bit_vector);
        assert(heap.objs() =~= hin.update(id, HeapObj { body: Body::Bytes(old_c), ..hin[id] }));
    }
    while k < n
        invariant
            heap_post(c.p, &h0, heap), blob_ok(heap, b), b.c.writable(),
            offset + n <= b.len, k <= n, n <= 8,
            hin == old(heap).objs(), id == b.c.id(), old_c == content(hin[id]), at == b.start + offset,
            t == put_seq(value, n as nat, big), hin[id].body is Bytes, 0 <= id < hin.len(),
            old_c.len() == b.c.slen(),
            heap.objs() == hin.update(id, HeapObj { body: Body::Bytes(content(heap.objs()[id])), ..hin[id] }),
            content(heap.objs()[id]).len() == old_c.len(),
            forall|j: int| 0 <= j < old_c.len() ==> #[trigger] content(heap.objs()[id])[j] ==
                (if at <= j < at + n && (if big { j >= at + n - k } else { j < at + k }) { t[j - at] } else { old_c[j] }),
            k < 8 ==> v == value >> ((8 * k) as u64),
        decreases n - k,
    {
        let i = if big { n - 1 - k } else { k };
        let ghost h1 = *heap;
        proof {
            lemma_shift_byte(value, (8 * k) as u64);
            assert(t[i as int] == byte_of(value as u64, k as int));
        }
        heap.content_set(&b.c, b.start + offset + i, (v & 0xff) as u8);
        proof {
            let s = content(h1.objs()[id]).update(b.start + offset + i, (v & 0xff) as u8);
            lemma_post_content(c.p, &h1, heap, id, s);
            lemma_post_trans(c.p, &h0, &h1, heap);
            lemma_blob_update(&h1, heap, b, id, s);
            assert(content(heap.objs()[id]) == s);
            assert(heap.objs() =~= hin.update(id, HeapObj { body: Body::Bytes(s), ..hin[id] }));
        }
        v = v >> 8u64;
        k += 1;
    }
    proof {
        let cur = content(heap.objs()[id]);
        assert(cur =~= old_c.subrange(0, at) + t + old_c.subrange(at + t.len(), old_c.len() as int));
    }
}

/// `read_*_endian`'s value after the first `k` bytes of `m` (most
/// significant first): their number, minus 256^k for a negative signed one.
pub open spec fn read_partial(m: Seq<u8>, k: int, signed: bool) -> int {
    be_nat(m.subrange(0, k)) as int - (if signed && k > 0 && m[0] >= 0x80 { pow256(k as nat) as int } else { 0 })
}

proof fn lemma_pow256_mono(a: nat, b: nat)
    requires a <= b,
    ensures pow256(a) <= pow256(b),
    decreases b - a,
{
    if a < b { lemma_pow256_mono(a, (b - 1) as nat); }
}

proof fn lemma_pow256_values()
    ensures pow256(6) == 0x1_0000_0000_0000nat, pow256(7) == 0x100_0000_0000_0000nat,
        pow256(8) == 0x1_0000_0000_0000_0000nat,
{
    reveal_with_fuel(pow256, 9);
}

/// One more byte (unsigned): no overflow below 2^56.
proof fn lemma_read_step_u(v: u64, x: u8)
    requires v < 0x100_0000_0000_0000,
    ensures ((v << 8u64) | (x as u64)) as int == v as int * 256 + x as int,
{
    assert(((v << 8u64) | (x as u64)) == v * 256 + (x as u64)) by (bit_vector)
        requires v < 0x100_0000_0000_0000;
}

/// One more byte (signed, two's complement in 64 bits).
proof fn lemma_read_step_s(v: u64, x: u8)
    requires -0x80_0000_0000_0000 <= (v as i64), (v as i64) < 0x80_0000_0000_0000,
    ensures (((v << 8u64) | (x as u64)) as i64) as int == (v as i64) as int * 256 + x as int,
{
    assert((((v << 8u64) | (x as u64)) as i64) == (v as i64) * 256 + (x as i64)) by (bit_vector)
        requires -0x80_0000_0000_0000 <= (v as i64), (v as i64) < 0x80_0000_0000_0000;
}

/// The sign-extended most significant byte.
proof fn lemma_read_first(x: u8)
    ensures (if x >= 0x80 { (x as u64) | 0xffff_ffff_ffff_ff00u64 } else { x as u64 }) as i64 as int
        == (if x >= 0x80 { x as int - 256 } else { x as int }),
{
    assert(x >= 0x80 ==> ((x as u64) | 0xffff_ffff_ffff_ff00u64) as i64 == (x as i64) - 256) by (bit_vector);
    assert(x < 0x80 ==> (x as u64) as i64 == x as i64) by (bit_vector);
}

/// A 64-bit pattern as an int64.
proof fn lemma_u64_as_i64(v: u64)
    ensures (v as i64) as int == (if v >= 0x8000_0000_0000_0000 { v as int - 0x1_0000_0000_0000_0000 } else { v as int }),
{
    assert(v >= 0x8000_0000_0000_0000 ==> (v as i64) == -((!v) as i64) - 1) by (bit_vector);
    assert(v < 0x8000_0000_0000_0000 ==> (v as i64) >= 0 && (v as i64) as u64 == v) by (bit_vector);
    if v >= 0x8000_0000_0000_0000 {
        assert(!v == 0xffff_ffff_ffff_ffffu64 - v) by (bit_vector);
    }
}

/// `be_nat` of one more byte.
proof fn lemma_be_nat_push(m: Seq<u8>, k: int)
    requires 0 <= k < m.len(),
    ensures be_nat(m.subrange(0, k + 1)) == be_nat(m.subrange(0, k)) * 256 + m[k] as nat,
{
    assert(m.subrange(0, k + 1).drop_last() =~= m.subrange(0, k));
}

/// The index of `read_(u)int_big/little_endian`.
pub open spec fn read_index(signed: bool, big: bool) -> int {
    if signed { if big { ix::READ_INT_BIG_ENDIAN as int } else { ix::READ_INT_LITTLE_ENDIAN as int } }
    else { if big { ix::READ_UINT_BIG_ENDIAN as int } else { ix::READ_UINT_LITTLE_ENDIAN as int } }
}

/// `read_int/uint_big/little_endian(unused, source, width, offset)`.
pub fn read_endian(signed: bool, big: bool, a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 4,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes_in_rust(r.0),
        bytes_family_contract(c.p.ap@, read_index(signed, big), a.vs@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(bytes_family_contract); }
    let k = blob_classes(c.p, heap);
    let b_opt = match blob_or_empty(heap, c, &k, a.w[1], Ghost(a.vs@[1]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let ghost s = match blob_bytes(c.p.ap@, heap.objs(), a.vs@[1], STRINGS_OR_BYTE_ARRAYS) { Some(s) => s, None => Seq::<u8>::empty() };
    proof {
        if b_opt is Some { assert(s == blob_view(heap, &b_opt->Some_0)); } else { assert(s.len() == 0); }
    }
    let width = match int32_arg(heap, a.w[2], Ghost(a.vs@[2])) {
        Ok(x) => x,
        Err(e) => return fail(c.p, heap, e),
    };
    let offset = match word_arg(heap, a.w[3], Ghost(a.vs@[3])) {
        Some(x) => x,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let b_len: usize = match &b_opt { Some(b) => b.len, None => 0 };
    // The C++ checks in unsigned arithmetic: a negative width or offset is
    // huge. The signed reads reject width 0 (width - 1 wraps).
    if offset < 0 || width < 0 || offset as usize > b_len { return fail(c.p, heap, ROOT_OUT_OF_BOUNDS); }
    let o = offset as usize;
    let w = width as usize;
    if signed {
        if w == 0 || w - 1 >= 8 || o + (w - 1) >= b_len { return fail(c.p, heap, ROOT_OUT_OF_BOUNDS); }
    } else {
        if w > 8 || o + w > b_len { return fail(c.p, heap, ROOT_OUT_OF_BOUNDS); }
    }
    let ghost bytes = s.subrange(o as int, o + w);
    let ghost m = msb_first(bytes, big);
    let mut value: u64 = 0;
    proof {
        lemma_pow256_values();
        assert(m.subrange(0, 0) =~= Seq::<u8>::empty());
        assert(read_partial(m, 0, signed) == 0);
    }
    if let Some(b) = b_opt {
        let mut k: usize = 0;
        while k < w
            invariant heap_inv(c.p, heap), blob_ok(heap, &b), o + w <= b.len, k <= w, w <= 8,
                s == blob_view(heap, &b), bytes == s.subrange(o as int, o + w), m == msb_first(bytes, big),
                m.len() == w,
                pow256(6) == 0x1_0000_0000_0000nat, pow256(7) == 0x100_0000_0000_0000nat,
                pow256(8) == 0x1_0000_0000_0000_0000nat,
                !signed ==> value as int == read_partial(m, k as int, false) && read_partial(m, k as int, false) < pow256(k as nat),
                signed && k > 0 ==> (value as i64) as int == read_partial(m, k as int, true)
                    && -128 * pow256((k - 1) as nat) <= read_partial(m, k as int, true) < 128 * pow256((k - 1) as nat),
                !signed && k == 0 ==> value == 0,
            decreases w - k,
        {
            // The most significant byte first.
            let i = if big { k } else { w - 1 - k };
            let x = blob_at(heap, &b, o + i);
            let ghost v0 = value;
            proof {
                assert(x == m[k as int]);
                lemma_be_nat_push(m, k as int);
                assert(pow256((k + 1) as nat) == 256 * pow256(k as nat));
                lemma_pow256_mono(k as nat, 7);
                if k > 0 { lemma_pow256_mono((k - 1) as nat, 6); assert(pow256(k as nat) == 256 * pow256((k - 1) as nat)); }
            }
            if signed && k == 0 {
                // Sign-extend the most significant byte.
                value = if x >= 0x80 { (x as u64) | 0xffff_ffff_ffff_ff00u64 } else { x as u64 };
                proof {
                    lemma_read_first(x);
                    assert(m.subrange(0, 1) =~= seq![x]);
                    assert(seq![x].drop_last() =~= Seq::<u8>::empty());
                    assert(be_nat(m.subrange(0, 1)) == x as nat);
                }
            } else {
                value = (value << 8u64) | (x as u64);
                proof {
                    if signed {
                        let pk = read_partial(m, k as int, true);
                        assert(-0x80_0000_0000_0000 <= pk < 0x80_0000_0000_0000) by (nonlinear_arith)
                            requires -128 * pow256((k - 1) as nat) <= pk < 128 * pow256((k - 1) as nat),
                                pow256((k - 1) as nat) <= 0x1_0000_0000_0000;
                        lemma_read_step_s(v0, x);
                        assert(read_partial(m, k + 1, true) == 256 * pk + x) by (nonlinear_arith)
                            requires
                                read_partial(m, k + 1, true) == be_nat(m.subrange(0, k + 1)) as int
                                    - (if m[0] >= 0x80 { pow256((k + 1) as nat) as int } else { 0 }),
                                pk == be_nat(m.subrange(0, k as int)) as int
                                    - (if m[0] >= 0x80 { pow256(k as nat) as int } else { 0 }),
                                be_nat(m.subrange(0, k + 1)) == be_nat(m.subrange(0, k as int)) * 256 + x as nat,
                                pow256((k + 1) as nat) == 256 * pow256(k as nat);
                        assert(-128 * pow256(k as nat) <= 256 * pk + x < 128 * pow256(k as nat)) by (nonlinear_arith)
                            requires -128 * pow256((k - 1) as nat) <= pk < 128 * pow256((k - 1) as nat),
                                pow256(k as nat) == 256 * pow256((k - 1) as nat), x < 256;
                    } else {
                        let pk = read_partial(m, k as int, false);
                        assert(pk < 0x100_0000_0000_0000);
                        lemma_read_step_u(v0, x);
                        assert(read_partial(m, k + 1, false) == 256 * pk + x);
                        assert(256 * pk + x < pow256((k + 1) as nat)) by (nonlinear_arith)
                            requires pk < pow256(k as nat), pow256((k + 1) as nat) == 256 * pow256(k as nat), x < 256;
                    }
                }
            }
            k += 1;
        }
        proof { assert(m.subrange(0, w as int) =~= m); }
    }
    proof {
        let rv = read_value(bytes, signed, big);
        if b_opt is None { assert(w == 0); assert(m.len() == 0); assert(be_nat(m) == 0); assert(m.subrange(0, 0) =~= m); }
        if signed {
            assert(w > 0);
            lemma_pow256_mono((w - 1) as nat, 7);
            assert(128 * pow256((w - 1) as nat) <= 0x8000_0000_0000_0000);
            assert((value as i64) as int == rv);
        } else {
            lemma_pow256_mono(w as nat, 8);
            lemma_u64_as_i64(value);
            assert((value as i64) as int == rv);
        }
    }
    ints::int_res(heap, c, value as i64)
}

/// The index of `put_uint_big/little_endian`.
pub open spec fn put_index(big: bool) -> int {
    if big { ix::PUT_UINT_BIG_ENDIAN as int } else { ix::PUT_UINT_LITTLE_ENDIAN as int }
}

/// The index of `put_float_64/32_little_endian`.
pub open spec fn put_float_index(f64: bool) -> int {
    if f64 { ix::PUT_FLOAT_64_LITTLE_ENDIAN as int } else { ix::PUT_FLOAT_32_LITTLE_ENDIAN as int }
}

/// A 64-bit pattern survives the round trip through `i64`.
proof fn lemma_u64_i64_u64(x: u64)
    ensures (x as i64) as u64 == x,
{
    assert((x as i64) as u64 == x) by (bit_vector);
}

/// `put_uint_big/little_endian(unused, dest, width, offset, value)`.
pub fn put_endian(big: bool, a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 5,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes_in_rust(r.0),
        bytes_family_contract(c.p.ap@, put_index(big), a.vs@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(bytes_family_contract); }
    let p = c.p;
    let ghost h0 = *heap;
    let ghost ap = p.ap@;
    let ghost null = ap.roots[ROOT_NULL as int];
    let k = blob_classes(p, heap);
    let dst_opt = match mutable_blob_arg(heap, c, &k, a.w[1], Ghost(a.vs@[1])) {
        MutBlob::Some(b) => Some(b),
        MutBlob::Empty => None,
        MutBlob::Fail(e) => {
            proof {
                lemma_dest_fail(ap, put_index(big), a.vs@, &h0, heap, MutBlob::Fail(e), a.vs@[1], null,
                    heap.objs(), toit_spec::v2::prim::PrimRet::Failure(ap.roots[e as int]));
            }
            return fail_post(p, Ghost(h0), heap, e);
        },
        MutBlob::NeedsGc => {
            proof {
                lemma_dest_fail(ap, put_index(big), a.vs@, &h0, heap, MutBlob::NeedsGc, a.vs@[1], null,
                    h0.objs(), toit_spec::v2::prim::PrimRet::OutOfMemory(ap.roots[ROOT_ALLOCATION_FAILED as int]));
            }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    let ghost h1 = *heap;
    let ghost d = dst_opt;
    proof {
        lemma_args_post(p, &h0, heap, a);
        assert(dest_state(ap, &h0, &h1, mut_dest(ap, h0.objs(), a.vs@[1]), d));
        assert forall|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet|
            (d is Some ==> dest_rest(ap, put_index(big), a.vs@, h1.objs(), h2, r,
                d->Some_0.c.id(), d->Some_0.start as int, d->Some_0.len as int))
            && (d is None ==> h2 == h1.objs() && (r is Failure || r == toit_spec::v2::prim::PrimRet::Success(null)))
            implies #[trigger] mut_dest_outcome(ap, put_index(big), a.vs@, h0.objs(), h2, r, a.vs@[1], null) by {
            lemma_dest_outcome(ap, put_index(big), a.vs@, &h0, &h1, d, a.vs@[1], null, h2, r);
        }
    }
    let width = match int32_arg(heap, a.w[2], Ghost(a.vs@[2])) {
        Ok(x) => x,
        Err(e) => return fail_post(p, Ghost(h0), heap, e),
    };
    let offset = match word_arg(heap, a.w[3], Ghost(a.vs@[3])) {
        Some(x) => x,
        None => return fail_post(p, Ghost(h0), heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let value = match ints::int_arg(heap, a.w[4], Ghost(a.vs@[4])) {
        Some(x) => x,
        None => return fail_post(p, Ghost(h0), heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let dst_len: usize = match &dst_opt { Some(b) => b.len, None => 0 };
    if offset < 0 || width < 0 || offset as usize > dst_len { return fail_post(p, Ghost(h0), heap, ROOT_OUT_OF_BOUNDS); }
    let o = offset as usize;
    let w = width as usize;
    if big {
        if w > 8 || w > dst_len - o { return fail_post(p, Ghost(h0), heap, ROOT_OUT_OF_BOUNDS); }
    } else {
        if w == 0 || w - 1 >= 8 || (w - 1) >= dst_len - o { return fail_post(p, Ghost(h0), heap, ROOT_OUT_OF_BOUNDS); }
    }
    proof {
        if d is Some {
            let b = d->Some_0;
            assert(blob_ok(&h1, &b));
            lemma_write_empty(h1.objs(), b.c.id(), b.start + o, put_seq(value, 0, big));
        }
    }
    if w > 0 {
        if let Some(dst) = dst_opt {
            put_bytes(heap, c, &dst, o, w, value, big, Ghost(h0));
        }
    }
    let (rw, rv) = root(p, heap, ROOT_NULL);
    (PrimOutcome::Success(rw), rv)
}

/// `put_float_64/32_little_endian(unused, dest, offset, value)`. As the
/// C++: an exact fit at the end (`offset + 8 == length`) is written.
pub fn put_float(f64: bool, a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 4,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes_in_rust(r.0),
        bytes_family_contract(c.p.ap@, put_float_index(f64), a.vs@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(bytes_family_contract); }
    let p = c.p;
    let ghost h0 = *heap;
    let ghost ap = p.ap@;
    let ghost null = ap.roots[ROOT_NULL as int];
    let k = blob_classes(p, heap);
    let dst_opt = match mutable_blob_arg(heap, c, &k, a.w[1], Ghost(a.vs@[1])) {
        MutBlob::Some(b) => Some(b),
        MutBlob::Empty => None,
        MutBlob::Fail(e) => {
            proof {
                lemma_dest_fail(ap, put_float_index(f64), a.vs@, &h0, heap, MutBlob::Fail(e), a.vs@[1], null,
                    heap.objs(), toit_spec::v2::prim::PrimRet::Failure(ap.roots[e as int]));
            }
            return fail_post(p, Ghost(h0), heap, e);
        },
        MutBlob::NeedsGc => {
            proof {
                lemma_dest_fail(ap, put_float_index(f64), a.vs@, &h0, heap, MutBlob::NeedsGc, a.vs@[1], null,
                    h0.objs(), toit_spec::v2::prim::PrimRet::OutOfMemory(ap.roots[ROOT_ALLOCATION_FAILED as int]));
            }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    let ghost h1 = *heap;
    let ghost d = dst_opt;
    proof {
        lemma_args_post(p, &h0, heap, a);
        assert(dest_state(ap, &h0, &h1, mut_dest(ap, h0.objs(), a.vs@[1]), d));
        assert forall|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet|
            (d is Some ==> dest_rest(ap, put_float_index(f64), a.vs@, h1.objs(), h2, r,
                d->Some_0.c.id(), d->Some_0.start as int, d->Some_0.len as int))
            && (d is None ==> h2 == h1.objs() && (r is Failure || r == toit_spec::v2::prim::PrimRet::Success(null)))
            implies #[trigger] mut_dest_outcome(ap, put_float_index(f64), a.vs@, h0.objs(), h2, r, a.vs@[1], null) by {
            lemma_dest_outcome(ap, put_float_index(f64), a.vs@, &h0, &h1, d, a.vs@[1], null, h2, r);
        }
    }
    let offset = match word_arg(heap, a.w[2], Ghost(a.vs@[2])) {
        Some(x) => x,
        None => return fail_post(p, Ghost(h0), heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let x = match crate::prims::float::double_arg(heap, a.w[3], Ghost(a.vs@[3])) {
        Some(x) => x,
        None => return fail_post(p, Ghost(h0), heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let n: usize = if f64 { 8 } else { 4 };
    let dst_len: usize = match &dst_opt { Some(b) => b.len, None => 0 };
    if offset < 0 || offset as usize > dst_len || n > dst_len - offset as usize {
        return fail_post(p, Ghost(h0), heap, ROOT_OUT_OF_BOUNDS);
    }
    let bits = if f64 { x } else { fp::to_raw32(x) as u64 };
    proof {
        lemma_u64_i64_u64(bits);
        if !f64 {
            let raw = bits as u32;
            assert(raw as u64 == bits);
            assert(toit_spec::v2::prim_core::narrowing_result(x, raw));
        }
    }
    if let Some(dst) = dst_opt {
        put_bytes(heap, c, &dst, offset as usize, n, bits as i64, false, Ghost(h0));
    }
    let (rw, rv) = root(p, heap, ROOT_NULL);
    (PrimOutcome::Success(rw), rv)
}

/// `int_vector_equals(x, y)`: bit `i` set if byte `i` of the two 64-bit
/// integers is equal.
pub fn int_vector_equals(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes(r.0),
        rd::read_family_contract(c.p.ap@, ix::INT_VECTOR_EQUALS as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(rd::read_family_contract); }
    let x = match ints::int_arg(heap, a.w[0], Ghost(a.vs@[0])) {
        Some(x) => x,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let y = match ints::int_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Some(y) => y,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let mut z = (x ^ y) as u64;
    let mut bits: u64 = 0;
    let mut i: u64 = 0;
    proof {
        lemma_xor_cast(x, y);
        assert(z >> 0u64 == z) by (bit_vector);
        assert(0u64 < (1u64 << 0u64)) by (bit_vector);
    }
    while i < 8
        invariant i <= 8,
            i < 8 ==> z == ((x as u64) ^ (y as u64)) >> ((8 * i) as u64),
            bits == rd::byte_eq_mask(x, y, i),
            bits < (1u64 << i),
            *heap == *old(heap), a.vs@.len() == 2,
            toit_spec::v2::prim_core::int_val(heap.objs(), a.vs@[0]) == Some(x),
            toit_spec::v2::prim_core::int_val(heap.objs(), a.vs@[1]) == Some(y),
        decreases 8 - i,
    {
        proof {
            lemma_xor_byte(x as u64, y as u64, (8 * i) as u64);
            lemma_mask_step(bits, i);
            if i < 7 { lemma_shr_step((x as u64) ^ (y as u64), (8 * i) as u64); }
        }
        if z & 0xff == 0 { bits = bits | (1u64 << i); }
        z = z >> 8u64;
        i += 1;
    }
    let result = bits & 0xff;
    proof {
        assert(bits & 0xff <= 255) by (bit_vector);
        assert(bits < (1u64 << 8u64) ==> bits & 0xff == bits) by (bit_vector);
    }
    let (rw, rv) = smi_res(heap, result as i64);
    ok(c.p, heap, rw, rv)
}

proof fn lemma_xor_cast(x: i64, y: i64)
    ensures ((x ^ y) as u64) == ((x as u64) ^ (y as u64)),
{
    assert(((x ^ y) as u64) == ((x as u64) ^ (y as u64))) by (bit_vector);
}

proof fn lemma_xor_byte(a: u64, b: u64, s: u64)
    requires s < 64,
    ensures ((((a ^ b) >> s) & 0xff) == 0) == (((a >> s) & 0xff) == ((b >> s) & 0xff)),
{
    assert(s < 64 ==> ((((a ^ b) >> s) & 0xff) == 0) == (((a >> s) & 0xff) == ((b >> s) & 0xff))) by (bit_vector);
}

proof fn lemma_shr_step(v: u64, s: u64)
    requires s + 8 < 64,
    ensures (v >> s) >> 8u64 == v >> ((s + 8) as u64),
{
    assert(s + 8 < 64 ==> (v >> s) >> 8u64 == v >> ((s + 8) as u64)) by (bit_vector);
}

proof fn lemma_mask_step(m: u64, i: u64)
    requires i < 8, m < (1u64 << i),
    ensures m | (1u64 << i) < (1u64 << ((i + 1) as u64)), m < (1u64 << ((i + 1) as u64)),
{
    assert(i < 8 && m < (1u64 << i) ==> m | (1u64 << i) < (1u64 << ((i + 1) as u64))
        && m < (1u64 << ((i + 1) as u64))) by (bit_vector);
}

/// `string_from_rune(rune)`: the UTF-8 encoding of a code point (no
/// surrogates).
pub fn string_from_rune(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 1,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes_in_rust(r.0),
        toit_spec::v2::prim_core_misc::misc_contract(c.p.ap@, ix::STRING_FROM_RUNE as int, a.vs@,
            old(heap).objs(), final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(toit_spec::v2::prim_core_misc::misc_contract); }
    let rune = match int32_arg(heap, a.w[0], Ghost(a.vs@[0])) {
        Ok(x) => x,
        Err(e) => return fail(c.p, heap, e),
    };
    if rune < 0 || rune > 0x10ffff || (0xd800 <= rune && rune <= 0xdfff) {
        return fail(c.p, heap, ROOT_INVALID_ARGUMENT);
    }
    let n: usize = if rune <= 0x7f { 1 } else if rune <= 0x7ff { 2 } else if rune <= 0xffff { 3 } else { 4 };
    let ghost h0 = *heap;
    let (w, id) = match new_string(heap, c, n) {
        Some(r) => r,
        None => {
            proof { lemma_post_refl(c.p, heap); }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    let dst = heap.string_content(w, id);
    let r = rune as u32;
    let mut k: usize = 0;
    while k < n
        invariant
            heap_post(c.p, &h0, heap), content_ok(heap, &dst), dst.writable(), dst.slen() == n,
            k <= n, n <= 4, dst.id() == id@,
            id@ == h0.objs().len(), heap.objs().len() == id@ + 1, heap.addrs().len() == id@ + 1,
            w == heap.addrs()[id@],
            // The bytes written so far are the rune's encoding.
            r <= 0x10ffff, n == rune_len(r), rune_utf8(r).len() == n,
            heap.objs().subrange(0, id@) == h0.objs(),
            heap.objs()[id@].class_id == c.p.ap@.builtin[BUILTIN_STRING as int],
            !heap.objs()[id@].ro, heap.objs()[id@].body is Str,
            content(heap.objs()[id@]).len() == n,
            forall|j: int| 0 <= j < k ==> content(heap.objs()[id@])[j] == rune_utf8(r)[j],
        decreases n - k,
    {
        // Byte k: the prefix (k == 0) or a continuation byte.
        let shift: u32 = 6 * ((n - 1 - k) as u32);
        let bits = (r >> shift) as u32;
        let byte: u8 = if k > 0 { (0x80 | (bits & 0x3f)) as u8 }
            else if n == 1 { (bits & 0x7f) as u8 }
            else if n == 2 { (0xc0 | (bits & 0x1f)) as u8 }
            else if n == 3 { (0xe0 | (bits & 0x0f)) as u8 }
            else { (0xf0 | (bits & 0x07)) as u8 };
        proof { lemma_rune_byte(r, n, k, shift, bits, byte); }
        let ghost h1 = *heap;
        heap.content_set(&dst, k, byte);
        proof {
            let s = content(h1.objs()[id@]).update(k as int, byte);
            lemma_post_content(c.p, &h1, heap, id@, s);
            lemma_post_trans(c.p, &h0, &h1, heap);
        }
        k += 1;
    }
    proof {
        reveal(toit_spec::v2::prim_core_misc::misc_contract);
        lemma_new_res(&h0, heap, w, id@);
        assert(content(heap.objs()[id@]) =~= rune_utf8(r));
        assert(heap.objs() =~= h0.objs().push(HeapObj { class_id: c.p.ap@.builtin[BUILTIN_STRING as int],
            ro: false, body: Body::Str(rune_utf8(r)) }));
    }
    (PrimOutcome::Success(w), Ghost(Value::Obj(id@ as usize)))
}

/// The length of the UTF-8 encoding of a code point.
spec fn rune_len(r: u32) -> usize {
    if r <= 0x7f { 1 } else if r <= 0x7ff { 2 } else if r <= 0xffff { 3 } else { 4 }
}

/// Byte `k` of `string_from_rune`'s loop is byte `k` of the encoding.
proof fn lemma_rune_byte(r: u32, n: usize, k: usize, shift: u32, bits: u32, byte: u8)
    requires
        r <= 0x10ffff, k < n, n == rune_len(r),
        shift as int == 6 * (n - 1 - k), bits == r >> shift,
        byte == (if k > 0 { (0x80 | (bits & 0x3f)) as u8 }
            else if n == 1 { (bits & 0x7f) as u8 }
            else if n == 2 { (0xc0 | (bits & 0x1f)) as u8 }
            else if n == 3 { (0xe0 | (bits & 0x0f)) as u8 }
            else { (0xf0 | (bits & 0x07)) as u8 }),
    ensures
        rune_utf8(r).len() == n,
        byte == rune_utf8(r)[k as int],
{
    if n == 1 {
        assert(byte == r as u8) by (bit_vector)
            requires r <= 0x7f, bits == r >> 0u32, byte == (bits & 0x7f) as u8;
    } else if n == 2 {
        if k == 0 {
            assert(byte == (0xc0 | (r >> 6)) as u8) by (bit_vector)
                requires r <= 0x7ff, bits == r >> 6u32, byte == (0xc0 | (bits & 0x1f)) as u8;
        } else {
            assert(byte == (0x80 | (r & 0x3f)) as u8) by (bit_vector)
                requires bits == r >> 0u32, byte == (0x80 | (bits & 0x3f)) as u8;
        }
    } else if n == 3 {
        if k == 0 {
            assert(byte == (0xe0 | (r >> 12)) as u8) by (bit_vector)
                requires r <= 0xffff, bits == r >> 12u32, byte == (0xe0 | (bits & 0x0f)) as u8;
        } else if k == 1 {
            assert(byte == (0x80 | ((r >> 6) & 0x3f)) as u8) by (bit_vector)
                requires bits == r >> 6u32, byte == (0x80 | (bits & 0x3f)) as u8;
        } else {
            assert(byte == (0x80 | (r & 0x3f)) as u8) by (bit_vector)
                requires bits == r >> 0u32, byte == (0x80 | (bits & 0x3f)) as u8;
        }
    } else {
        if k == 0 {
            assert(byte == (0xf0 | (r >> 18)) as u8) by (bit_vector)
                requires r <= 0x10ffff, bits == r >> 18u32, byte == (0xf0 | (bits & 0x07)) as u8;
        } else if k == 1 {
            assert(byte == (0x80 | ((r >> 12) & 0x3f)) as u8) by (bit_vector)
                requires bits == r >> 12u32, byte == (0x80 | (bits & 0x3f)) as u8;
        } else if k == 2 {
            assert(byte == (0x80 | ((r >> 6) & 0x3f)) as u8) by (bit_vector)
                requires bits == r >> 6u32, byte == (0x80 | (bits & 0x3f)) as u8;
        } else {
            assert(byte == (0x80 | (r & 0x3f)) as u8) by (bit_vector)
                requires bits == r >> 0u32, byte == (0x80 | (bits & 0x3f)) as u8;
        }
    }
}

// ---------------------------------------------------------------------------
// Integer formatting, short decimal parsing, CRC, and UTF-8/UTF-16 helpers.

spec fn pow2_int(k: nat) -> int
    decreases k,
{
    if k == 0 { 1 } else { 2 * pow2_int((k - 1) as nat) }
}

proof fn lemma_pow2_64()
    ensures pow2_int(64) == 0x1_0000_0000_0000_0000int,
{
    reveal_with_fuel(pow2_int, 65);
}

/// Shared implementation of `format_integer(process, value, base, unsigned)`:
/// a new string holding exactly `format_text(value, base, unsigned)`.
fn format_integer_impl(heap: &mut Heap, c: &Ctx, value: i64, base: u64, unsigned: bool) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), 2 <= base <= 36,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@),
        completes_in_rust(r.0),
        toit_spec::v2::prim_core_format::format_string_result(c.p.ap@, old(heap).objs(), final(heap).objs(),
            ret_of(c.p, r.0, r.1@), value, base as nat, unsigned),
{
    let negative = value < 0 && !unsigned;
    let mut remaining: u64 = if value < 0 {
        let complement: u64 = (-(value + 1)) as u64;
        if negative { complement + 1 } else { u64::MAX - complement }
    } else {
        value as u64
    };
    let ghost b = base as nat;
    let ghost m = format_magnitude(value, unsigned);
    proof { assert(remaining as nat == m); }
    let mut buf: [u8; 66] = [0u8; 66];
    let mut start: usize = 66;
    proof {
        lemma_pow2_64();
        assert(buf@.subrange(66, 66) =~= Seq::<u8>::empty());
        assert(digits(m, b) =~= digits(remaining as nat, b) + buf@.subrange(66, 66));
    }
    loop
        invariant_except_break
            2 <= start <= 66,
            (remaining as int) < pow2_int((start - 2) as nat),
            digits(m, b) == digits(remaining as nat, b) + buf@.subrange(start as int, 66),
        invariant
            2 <= base <= 36, b == base as nat,
            1 <= start <= 66,
            buf@.len() == 66,
        ensures
            1 <= start <= 65,
            digits(m, b) == buf@.subrange(start as int, 66),
        decreases start,
    {
        // `checked_div`/`checked_rem`: `base` is not a constant here, and
        // `/` and `%` by it would keep the division-by-zero panic path (no
        // panic path, vmverify's nopanic_check.sh); `base >= 2`, so the
        // `None` arms are unreachable.
        let quotient: u64 = match remaining.checked_div(base) { Some(q) => q, None => 0 };
        let digit: u64 = match remaining.checked_rem(base) { Some(d) => d, None => 0 };
        let ghost rem0 = remaining as nat;
        let ghost s0 = buf@.subrange(start as int, 66);
        proof {
            assert(remaining == quotient * base + digit) by (nonlinear_arith)
                requires 2 <= base <= 36, quotient == remaining / base, digit == remaining % base;
            assert((quotient as int) * 2 <= (quotient as int) * (base as int)) by (nonlinear_arith)
                requires 2 <= base <= 36;
            if start >= 3 {
                assert(pow2_int((start - 2) as nat) == 2 * pow2_int((start - 3) as nat));
                assert((quotient as int) < pow2_int((start - 3) as nat));
            } else {
                assert(start == 2);
                assert(pow2_int(0) == 1);
                assert(remaining == 0);
                assert(quotient == 0);
            }
        }
        remaining = quotient;
        start = start - 1;
        let ch: u8 = if digit < 10 { (b'0' as u64 + digit) as u8 } else { (b'a' as u64 + (digit - 10)) as u8 };
        // The invariant bounds `start`, but LLVM does not see it: the
        // explicit (always true) range checks let it drop the bounds checks
        // (no panic path).
        if start < 66 { buf[start] = ch; }
        proof {
            assert(ch == digit_char(digit as nat));
            assert(buf@.subrange(start as int, 66) =~= seq![ch] + s0);
            assert((rem0 / b) as int == quotient as int && (rem0 % b) as int == digit as int);
            if rem0 < b {
                assert(quotient == 0) by (nonlinear_arith) requires quotient == rem0 / b, rem0 < b, b >= 2;
                assert(digit as nat == rem0) by (nonlinear_arith) requires digit == rem0 % b, rem0 < b, b >= 2;
                assert(digits(rem0, b) =~= seq![ch]);
                assert(digits(m, b) =~= buf@.subrange(start as int, 66));
            } else {
                assert(quotient >= 1) by (nonlinear_arith) requires quotient == rem0 / b, rem0 >= b, b >= 2;
                assert(digits(rem0, b) == digits(quotient as nat, b).push(ch));
                assert(digits(m, b) =~= digits(quotient as nat, b) + buf@.subrange(start as int, 66));
            }
        }
        if remaining == 0 { break; }
    }
    let ghost ds = buf@.subrange(start as int, 66);
    if negative {
        start = start - 1;
        if start < 66 { buf[start] = b'-'; }
        proof { assert(buf@.subrange(start as int, 66) =~= seq![45u8] + ds); }
    }
    let ghost text = buf@.subrange(start as int, 66);
    proof { assert(text == format_text(value, b, unsigned)); }
    let n: usize = 66 - start;
    let ghost h0 = *heap;
    let (w, id) = match new_string(heap, c, n) {
        Some(r) => r,
        None => {
            proof { lemma_post_refl(c.p, heap); }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    let dst = heap.string_content(w, id);
    let mut k: usize = 0;
    while k < n
        invariant
            heap_post(c.p, &h0, heap), content_ok(heap, &dst), dst.writable(), dst.slen() == n,
            k <= n, start + n == 66, buf@.len() == 66, dst.id() == id@,
            id@ == h0.objs().len(), heap.objs().len() == id@ + 1, heap.addrs().len() == id@ + 1,
            w == heap.addrs()[id@],
            text == buf@.subrange(start as int, 66),
            heap.objs().subrange(0, id@) == h0.objs(),
            heap.objs()[id@].class_id == c.p.ap@.builtin[BUILTIN_STRING as int],
            !heap.objs()[id@].ro, heap.objs()[id@].body is Str,
            forall|j: int| 0 <= j < k ==> #[trigger] content(heap.objs()[id@])[j] == text[j],
        decreases n - k,
    {
        let i = start + k;
        let byte = if i < 66 { buf[i] } else { 0 };
        let ghost h1 = *heap;
        heap.content_set(&dst, k, byte);
        proof {
            let s = content(h1.objs()[id@]).update(k as int, byte);
            lemma_post_content(c.p, &h1, heap, id@, s);
            lemma_post_trans(c.p, &h0, &h1, heap);
            assert(heap.objs().subrange(0, id@) =~= h1.objs().subrange(0, id@));
            assert(content(heap.objs()[id@]) == s);
        }
        k += 1;
    }
    proof {
        lemma_new_res(&h0, heap, w, id@);
        assert(content(heap.objs()[id@]) =~= text);
        lemma_string_result(c.p, &h0, heap, id@, text);
    }
    (PrimOutcome::Success(w), Ghost(Value::Obj(id@ as usize)))
}

pub fn int64_to_string(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@), completes_in_rust(r.0),
        toit_spec::v2::prim_core_format::format_family_contract(c.p.ap@, ix::INT64_TO_STRING as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(toit_spec::v2::prim_core_format::format_family_contract); }
    let value = match ints::int_arg(heap, a.w[0], Ghost(a.vs@[0])) {
        Some(v) => v,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let base = match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Ok(b) => b,
        Err(e) => return fail(c.p, heap, e),
    };
    if base < 2 || base > 36 { return fail(c.p, heap, ROOT_OUT_OF_RANGE); }
    format_integer_impl(heap, c, value, base as u64, false)
}

pub fn uint64_to_string(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 1,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@), completes_in_rust(r.0),
        toit_spec::v2::prim_core_format::format_family_contract(c.p.ap@, ix::UINT64_TO_STRING as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(toit_spec::v2::prim_core_format::format_family_contract); }
    let value = match ints::int_arg(heap, a.w[0], Ghost(a.vs@[0])) {
        Some(v) => v,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    format_integer_impl(heap, c, value, 10, true)
}

pub fn smi_to_string_base_10(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 1,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@), completes_in_rust(r.0),
        toit_spec::v2::prim_core_format::format_family_contract(c.p.ap@, ix::SMI_TO_STRING_BASE_10 as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(toit_spec::v2::prim_core_format::format_family_contract); }
    let value = match word_arg(heap, a.w[0], Ghost(a.vs@[0])) {
        Some(v) => v,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    format_integer_impl(heap, c, value, 10, false)
}

pub fn printf_style_int64_to_string(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 2,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@), completes_in_rust(r.0),
        toit_spec::v2::prim_core_format::format_family_contract(c.p.ap@, ix::PRINTF_STYLE_INT64_TO_STRING as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(toit_spec::v2::prim_core_format::format_family_contract); }
    let value = match ints::int_arg(heap, a.w[0], Ghost(a.vs@[0])) {
        Some(v) => v,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let base = match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Ok(b) => b,
        Err(e) => return fail(c.p, heap, e),
    };
    if base != 2 && base != 8 && base != 16 { return fail(c.p, heap, ROOT_INVALID_ARGUMENT); }
    format_integer_impl(heap, c, value, base as u64, true)
}

/// 10^k.
pub open spec fn pow10(k: nat) -> nat
    decreases k,
{
    if k == 0 { 1 } else { 10 * pow10((k - 1) as nat) }
}

proof fn lemma_pow10_mono(a: nat, b: nat)
    requires a <= b,
    ensures pow10(a) <= pow10(b),
    decreases b - a,
{
    if a < b { lemma_pow10_mono(a, (b - 1) as nat); }
}

proof fn lemma_pow10_17_18()
    ensures pow10(17) == 100_000_000_000_000_000nat, pow10(18) == 1_000_000_000_000_000_000nat,
{
    reveal_with_fuel(pow10, 19);
}

/// `int_parse(input, from, to, block_arg)`: short (<= 18 byte) signed decimal parser.
pub fn int_parse(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 4,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@), completes_in_rust(r.0),
        toit_spec::v2::prim_core_format::format_family_contract(c.p.ap@, ix::INT_PARSE as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(toit_spec::v2::prim_core_format::format_family_contract); }
    let k = blob_classes(c.p, heap);
    let b_opt = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let from = match word_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let to = match word_arg(heap, a.w[2], Ghost(a.vs@[2])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    if let Err(e) = int32_arg(heap, a.w[3], Ghost(a.vs@[3])) {
        return fail(c.p, heap, e);
    }
    let len: usize = match &b_opt { Some(b) => b.len, None => 0 };
    if from < 0 || from >= to || to as usize > len {
        return fail(c.p, heap, ROOT_OUT_OF_RANGE);
    }
    let slice_len: usize = (to - from) as usize;
    if slice_len > 18 {
        return fail(c.p, heap, ROOT_OUT_OF_RANGE);
    }
    let b = match b_opt {
        Some(b) => b,
        None => return fail(c.p, heap, ROOT_OUT_OF_RANGE),
    };
    let ghost t = blob_view(heap, &b).subrange(from as int, to as int);
    let base_off: usize = from as usize;
    let negative = blob_at(heap, &b, base_off) == b'-';
    let first: usize = if negative { 1 } else { 0 };
    proof {
        assert(t.len() == slice_len);
        assert(t[0] == blob_view(heap, &b)[base_off as int]);
    }
    if first == slice_len {
        return fail(c.p, heap, ROOT_INVALID_ARGUMENT);
    }
    let mut magnitude: i64 = 0;
    let mut idx: usize = first;
    let ghost u = t.subrange(first as int, slice_len as int);
    proof {
        lemma_pow10_17_18();
        assert(t.subrange(first as int, slice_len as int) == u);
        if !negative { assert(u =~= t); }
        assert(negative == (t[0] == 45u8));
        assert(short_decimal(t) == (match decimal_digits(u, 0, true) {
            Some(x) => Some(if negative { -x } else { x }), None => None }));
    }
    while idx < slice_len
        invariant
            heap_inv(c.p, heap), blob_ok(heap, &b),
            base_off + slice_len <= b.len, slice_len <= 18,
            first <= idx <= slice_len, first <= 1, first < slice_len,
            0 <= magnitude < 1_000_000_000_000_000_000i64,
            t == blob_view(heap, &b).subrange(base_off as int, base_off + slice_len),
            magnitude < pow10((idx - first) as nat),
            pow10(17) == 100_000_000_000_000_000nat, pow10(18) == 1_000_000_000_000_000_000nat,
            decimal_digits(u, 0, true) == decimal_digits(t.subrange(idx as int, slice_len as int), magnitude as int, idx == first),
            short_decimal(t) == (match decimal_digits(u, 0, true) {
                Some(x) => Some(if negative { -x } else { x }), None => None }),
            negative == (t[0] == 45u8), first == (if negative { 1usize } else { 0usize }),
            *heap == *old(heap), a.vs@.len() == 4,
            blob_bytes(c.p.ap@, heap.objs(), a.vs@[0], STRINGS_OR_BYTE_ARRAYS) == Some(blob_view(heap, &b)),
            a.vs@[1] == Value::Smi(from), a.vs@[2] == Value::Smi(to),
            toit_spec::v2::prim_core::int32_val(a.vs@[3]) is Some,
            base_off as int == from, to - from == slice_len as int, 0 <= from,
        decreases slice_len - idx,
    {
        let ch = blob_at(heap, &b, base_off + idx);
        let ghost rest = t.subrange(idx as int, slice_len as int);
        proof {
            assert(ch == t[idx as int]);
            assert(rest[0] == ch);
            assert(rest.subrange(1, rest.len() as int) =~= t.subrange(idx + 1, slice_len as int));
            lemma_pow10_mono((idx - first) as nat, 17);
        }
        if b'0' <= ch && ch <= b'9' {
            if magnitude >= 100_000_000_000_000_000i64 {
                return fail(c.p, heap, ROOT_OUT_OF_RANGE);
            }
            magnitude = magnitude * 10 + (ch - b'0') as i64;
            proof {
                assert(pow10((idx + 1 - first) as nat) == 10 * pow10((idx - first) as nat));
            }
        } else if ch == b'_' {
            if idx == first || idx == slice_len - 1 {
                proof {
                assert(decimal_digits(rest, magnitude as int, idx == first) is None);
                assert(short_decimal(t) is None);
                reveal(toit_spec::v2::prim_core_format::format_family_contract);
            }
                return fail(c.p, heap, ROOT_INVALID_ARGUMENT);
            }
            proof { lemma_pow10_mono((idx - first) as nat, (idx + 1 - first) as nat); }
        } else {
            proof {
                assert(decimal_digits(rest, magnitude as int, idx == first) is None);
                assert(short_decimal(t) is None);
                reveal(toit_spec::v2::prim_core_format::format_family_contract);
            }
            return fail(c.p, heap, ROOT_INVALID_ARGUMENT);
        }
        idx += 1;
    }
    proof {
        assert(t.subrange(slice_len as int, slice_len as int) =~= Seq::<u8>::empty());
        lemma_pow10_mono((slice_len - first) as nat, 18);
    }
    let value: i64 = if negative { -magnitude } else { magnitude };
    ints::int_res(heap, c, value)
}

/// Extracts the backing `Array` from a `List` instance, if `w` is one.
fn list_backing_array(p: &Program, h: &Heap, w: usize, Ghost(v): Ghost<Value>) -> (r: Option<(usize, Ghost<int>)>)
    requires
        heap_inv(p, h),
        w == enc(h.addrs(), v), good(h.objs(), v), encodable(h.addrs(), v),
    ensures
        r is Some ==> ({
            let (aw, aid) = r->Some_0;
            0 <= aid@ < h.objs().len() && aw == h.addrs()[aid@] && h.objs()[aid@].body is Array
                && list_array(p.ap@, h.objs(), v) == Some(h.objs()[aid@].body->Array_0)
        }),
        r is None ==> list_array(p.ap@, h.objs(), v) is None,
{
    proof { lemma_word(h, w, v); }
    if w & 1 == 0 { return None; }
    let ghost id = v->Obj_0 as int;
    proof {
        assert(heap_model_ok(h.objs(), h.addrs(), h.class_bits()));
        assert(obj_model_ok(h.objs()[id], h.class_bits(), h.addrs()));
        assert(prog_rel(p, h.objs(), h.addrs()));
        assert(h.class_bits() == p.ap@.class_bits);
    }
    if h.class_tag(w, Ghost(id)) != INSTANCE_TAG { return None; }
    let cid = h.class_id(w, Ghost(id));
    if cid != p.list_class_id { return None; }
    if cid >= p.class_bits.len() { return None; }
    let fields = ((p.class_bits.at(cid) >> 5u16) & 0x7ffu16) as usize;
    if fields < 2 { return None; }
    proof {
        assert(h.class_bits() == p.class_bits@) by { assert(prog_rel(p, h.objs(), h.addrs())); }
        assert(h.objs()[id].body->Instance_0.len() == ifc_bits(h.class_bits(), cid as int));
        lemma_field_good(p, h, id, 0);
    }
    let aw = h.field(w, 0, Ghost(id));
    let ghost av = h.objs()[id].body->Instance_0[0];
    match array_arg(h, aw, Ghost(av)) {
        Some(aid) => Some((aw, aid)),
        None => None,
    }
}

/// `crc(accumulator, width, data, from, to, table_object)`.
pub fn crc(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 6,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@), completes_in_rust(r.0),
        utf_family_contract(c.p.ap@, ix::CRC as int, a.vs@, old(heap).objs(), final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(utf_family_contract); }
    let ghost ap = c.p.ap@;
    let ghost h0 = old(heap).objs();
    let acc = match ints::int_arg(heap, a.w[0], Ghost(a.vs@[0])) {
        Some(v) => v,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let width = match word_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Some(w) => w,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let k = blob_classes(c.p, heap);
    let data_opt = match blob_or_empty(heap, c, &k, a.w[2], Ghost(a.vs@[2]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let ghost s: Seq<u8> = if data_opt is Some { blob_view(heap, &data_opt->Some_0) } else { Seq::empty() };
    proof {
        assert forall|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet|
            s.len() > 0x7fff_ffff_ffff_ffff || crc_on(ap, a.vs@, h0, h2, r, acc, width, s)
                implies #[trigger] crc_contract(ap, a.vs@, h0, h2, r) by {}
    }
    let from = match word_arg(heap, a.w[3], Ghost(a.vs@[3])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    let to = match word_arg(heap, a.w[4], Ghost(a.vs@[4])) {
        Some(n) => n,
        None => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
    };
    if (width != 0 && width < 8) || width > 64 {
        return fail(c.p, heap, ROOT_INVALID_ARGUMENT);
    }
    let big_endian = width != 0;
    if to == from {
        return ok(c.p, heap, a.w[0], Ghost(a.vs@[0]));
    }
    let data_len: usize = match &data_opt { Some(b) => b.len, None => 0 };
    if from < 0 || to > data_len as i64 || from > to {
        return fail(c.p, heap, ROOT_OUT_OF_BOUNDS);
    }
    let data = match data_opt {
        Some(b) => b,
        None => return fail(c.p, heap, ROOT_OUT_OF_BOUNDS),
    };
    let list_arr = list_backing_array(c.p, heap, a.w[5], Ghost(a.vs@[5]));
    let mut byte_table: Option<Blob> = None;
    if let Some((aw, aid)) = list_arr {
        if heap.array_length(aw, aid) != 256 {
            return fail(c.p, heap, ROOT_INVALID_ARGUMENT);
        }
    } else {
        match blob_arg(heap, c.p, &k, a.w[5], Ghost(a.vs@[5]), STRINGS_OR_BYTE_ARRAYS) {
            BlobArg::Ok(tb) => {
                if tb.len != 256 { return fail(c.p, heap, ROOT_INVALID_ARGUMENT); }
                byte_table = Some(tb);
            },
            BlobArg::Empty => return fail(c.p, heap, ROOT_INVALID_ARGUMENT),
            BlobArg::Fail(_) | BlobArg::NotPorted => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
        }
    }
    let ghost table: Seq<Option<i64>> = if list_arr is Some {
        let e = heap.objs()[list_arr->Some_0.1@].body->Array_0;
        Seq::new(256, |j: int| toit_spec::v2::prim_core::int_val(h0, e[j]))
    } else {
        let tbv = blob_view(heap, &byte_table->Some_0);
        Seq::new(256, |j: int| Some(tbv[j] as i64))
    };
    let ghost d = s.subrange(from as int, to as int);
    proof {
        assert forall|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet|
            crc_result(ap, h0, h2, r, acc, width, d, table) implies #[trigger] crc_contract(ap, a.vs@, h0, h2, r) by {
            if s.len() <= 0x7fff_ffff_ffff_ffff { assert(crc_on(ap, a.vs@, h0, h2, r, acc, width, s)); }
        }
        assert(blob_view(heap, &data).subrange(from as int, from as int + (to - from)) == d);
    }
    let mut checksum: u64 = acc as u64;
    let mut i: usize = from as usize;
    let end: usize = to as usize;
    let shift: u64 = if big_endian { (width - 8) as u64 } else { 0 };
    while i < end
        invariant
            heap_inv(c.p, heap),
            blob_ok(heap, &data),
            i <= end <= data.len,
            big_endian ==> shift == (width - 8) as u64 && 8 <= width <= 64,
            big_endian == (width != 0),
            list_arr is Some ==> ({
                let (aw, aid) = list_arr->Some_0;
                0 <= aid@ < heap.objs().len() && aw == heap.addrs()[aid@]
                    && heap.objs()[aid@].body is Array
                    && heap.objs()[aid@].body->Array_0.len() == 256
                    && table == Seq::new(256, |j: int| toit_spec::v2::prim_core::int_val(h0, heap.objs()[aid@].body->Array_0[j]))
            }),
            list_arr is None ==> byte_table is Some && blob_ok(heap, &byte_table->Some_0) && byte_table->Some_0.len == 256
                && table == Seq::new(256, |j: int| Some(blob_view(heap, &byte_table->Some_0)[j] as i64)),
            *heap == *old(heap), h0 == old(heap).objs(), ap == c.p.ap@,
            forall|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet|
                crc_result(ap, h0, h2, r, acc, width, d, table) ==> #[trigger] crc_contract(ap, a.vs@, h0, h2, r),
            crc_bytes(acc as u64, width, d, table)
                == crc_bytes(checksum, width, blob_view(heap, &data).subrange(i as int, end as int), table),
        decreases end - i,
    {
        let byte = blob_at(heap, &data, i);
        let shifted = if big_endian { checksum >> shift } else { checksum };
        let idx: usize = (((byte as u64) ^ shifted) & 0xff) as usize;
        proof { assert(((((byte as u64) ^ shifted) & 0xff) as usize) < 256) by (bit_vector); }
        let ghost rest = blob_view(heap, &data).subrange(i as int, end as int);
        proof {
            assert(rest[0] == byte);
            assert((((byte as u64) ^ shifted) & 0xffu64) <= 0xffu64) by (bit_vector);
            assert(crc_index(checksum, byte, width) == idx as int);
        }
        let entry: i64 = match list_arr {
            Some((aw, aid)) => {
                proof { lemma_element_good(c.p, heap, aid@, idx as int); }
                let ew = heap.element(aw, idx, aid);
                let ghost ev = heap.objs()[aid@].body->Array_0[idx as int];
                match ints::int_arg(heap, ew, Ghost(ev)) {
                    Some(v) => v,
                    None => {
                        proof {
                            reveal(utf_family_contract);
                            assert(table[idx as int] is None);
                            assert(crc_bytes(checksum, width, rest, table) is None);
                            assert(crc_result(ap, h0, h0, toit_spec::v2::prim::PrimRet::Failure(ap.roots[ROOT_WRONG_OBJECT_TYPE as int]),
                                acc, width, d, table));
                        }
                        return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE);
                    },
                }
            },
            None => {
                let tb = match &byte_table {
                    Some(tb) => tb,
                    None => return fail(c.p, heap, ROOT_INVALID_ARGUMENT),
                };
                blob_at(heap, tb, idx) as i64
            },
        };
        let ghost old_checksum = checksum;
        checksum = (if big_endian { checksum << 8u64 } else { checksum >> 8u64 }) ^ (entry as u64);
        proof {
            assert(table[idx as int] == Some(entry));
            assert(checksum == crc_next(old_checksum, width, entry));
            assert(rest.drop_first() =~= blob_view(heap, &data).subrange(i + 1, end as int));
        }
        i += 1;
    }
    let ghost raw = checksum;
    proof {
        assert(blob_view(heap, &data).subrange(end as int, end as int) =~= Seq::<u8>::empty());
        assert(crc_bytes(acc as u64, width, d, table) == Some(raw));
    }
    let rem_bits: i64 = width & 63;
    proof {
        assert((width & 63) >= 0 && (width & 63) <= 63) by (bit_vector);
        assert(0u64 <= (rem_bits as u64) && (rem_bits as u64) <= 63u64
            ==> (1u64 << (rem_bits as u64)) >= 1u64) by (bit_vector);
    }
    if rem_bits != 0 {
        let mask: u64 = (1u64 << (rem_bits as u64)) - 1;
        checksum = checksum & mask;
    }
    proof { assert(checksum == crc_mask(raw, width)); }
    ints::int_res(heap, c, checksum as i64)
}

/// Exact RFC 3629 UTF-8 validation of `b[start..start+len]`.
fn is_valid_utf8_blob(h: &Heap, b: &Blob, start: usize, len: usize) -> (r: bool)
    requires blob_ok(h, b), start + len <= b.len,
    ensures r == toit_spec::v2::sound::utf8_from(blob_view(h, b).subrange(start as int, start + len), 0),
{
    let ghost t = blob_view(h, b).subrange(start as int, start + len);
    let mut i: usize = 0;
    while i < len
        invariant blob_ok(h, b), start + len <= b.len, i <= len,
            t == blob_view(h, b).subrange(start as int, start + len),
            toit_spec::v2::sound::utf8_from(t, 0) == toit_spec::v2::sound::utf8_from(t, i as int),
        decreases len - i,
    {
        let b0 = blob_at(h, b, start + i);
        if b0 <= 0x7f {
            i += 1;
        } else if 0xc2 <= b0 && b0 <= 0xdf {
            if len - i < 2 { return false; }
            let b1 = blob_at(h, b, start + i + 1);
            if b1 < 0x80 || b1 > 0xbf { return false; }
            i += 2;
        } else if b0 == 0xe0 {
            if len - i < 3 { return false; }
            let b1 = blob_at(h, b, start + i + 1);
            let b2 = blob_at(h, b, start + i + 2);
            if b1 < 0xa0 || b1 > 0xbf || b2 < 0x80 || b2 > 0xbf { return false; }
            i += 3;
        } else if (0xe1 <= b0 && b0 <= 0xec) || b0 == 0xee || b0 == 0xef {
            if len - i < 3 { return false; }
            let b1 = blob_at(h, b, start + i + 1);
            let b2 = blob_at(h, b, start + i + 2);
            if b1 < 0x80 || b1 > 0xbf || b2 < 0x80 || b2 > 0xbf { return false; }
            i += 3;
        } else if b0 == 0xed {
            if len - i < 3 { return false; }
            let b1 = blob_at(h, b, start + i + 1);
            let b2 = blob_at(h, b, start + i + 2);
            if b1 < 0x80 || b1 > 0x9f || b2 < 0x80 || b2 > 0xbf { return false; }
            i += 3;
        } else if b0 == 0xf0 {
            if len - i < 4 { return false; }
            let b1 = blob_at(h, b, start + i + 1);
            let b2 = blob_at(h, b, start + i + 2);
            let b3 = blob_at(h, b, start + i + 3);
            if b1 < 0x90 || b1 > 0xbf || b2 < 0x80 || b2 > 0xbf || b3 < 0x80 || b3 > 0xbf { return false; }
            i += 4;
        } else if 0xf1 <= b0 && b0 <= 0xf3 {
            if len - i < 4 { return false; }
            let b1 = blob_at(h, b, start + i + 1);
            let b2 = blob_at(h, b, start + i + 2);
            let b3 = blob_at(h, b, start + i + 3);
            if b1 < 0x80 || b1 > 0xbf || b2 < 0x80 || b2 > 0xbf || b3 < 0x80 || b3 > 0xbf { return false; }
            i += 4;
        } else if b0 == 0xf4 {
            if len - i < 4 { return false; }
            let b1 = blob_at(h, b, start + i + 1);
            let b2 = blob_at(h, b, start + i + 2);
            let b3 = blob_at(h, b, start + i + 3);
            if b1 < 0x80 || b1 > 0x8f || b2 < 0x80 || b2 > 0xbf || b3 < 0x80 || b3 > 0xbf { return false; }
            i += 4;
        } else {
            return false;
        }
    }
    true
}

/// `byte_array_is_valid_string_content(bytes, start, end)`.
pub fn byte_array_is_valid_string_content(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 3,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@), completes(r.0),
        utf_family_contract(c.p.ap@, ix::BYTE_ARRAY_IS_VALID_STRING_CONTENT as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(utf_family_contract); reveal(toit_spec::v2::sound::utf8_ok); }
    let ghost ap = c.p.ap@;
    let ghost h0 = old(heap).objs();
    let k = blob_classes(c.p, heap);
    let b_opt = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let ghost s: Seq<u8> = if b_opt is Some { blob_view(heap, &b_opt->Some_0) } else { Seq::empty() };
    proof {
        assert forall|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet|
            utf8_check_on(ap, false, a.vs@, h0, h2, r, s) implies #[trigger] utf8_check_contract(ap, false, a.vs@, h0, h2, r) by {}
    }
    let start = match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Ok(n) => n,
        Err(e) => return fail(c.p, heap, e),
    };
    let end = match int32_arg(heap, a.w[2], Ghost(a.vs@[2])) {
        Ok(n) => n,
        Err(e) => return fail(c.p, heap, e),
    };
    let len: usize = match &b_opt { Some(b) => b.len, None => 0 };
    if start < 0 || start > end || end as usize > len {
        return fail(c.p, heap, ROOT_OUT_OF_BOUNDS);
    }
    let ghost t = s.subrange(start as int, end as int);
    let valid = match b_opt {
        Some(b) => is_valid_utf8_blob(heap, &b, start as usize, (end - start) as usize),
        None => true,
    };
    proof {
        if b_opt is Some {
            assert(blob_view(heap, &b_opt->Some_0).subrange(start as int, start + (end - start)) == t);
        } else {
            assert(t =~= Seq::<u8>::empty());
        }
        assert(valid == toit_spec::v2::sound::utf8_ok(t));
    }
    ok_bool(c.p, heap, valid)
}

/// `byte_array_convert_to_string(bytes, start, end)`.
pub fn byte_array_convert_to_string(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 3,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@), completes_in_rust(r.0),
        utf_family_contract(c.p.ap@, ix::BYTE_ARRAY_CONVERT_TO_STRING as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(utf_family_contract); reveal(toit_spec::v2::sound::utf8_ok); }
    let ghost ap = c.p.ap@;
    let ghost hs = old(heap).objs();
    let k = blob_classes(c.p, heap);
    let b_opt = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let ghost s: Seq<u8> = if b_opt is Some { blob_view(heap, &b_opt->Some_0) } else { Seq::empty() };
    proof {
        assert forall|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet|
            utf8_check_on(ap, true, a.vs@, hs, h2, r, s) implies #[trigger] utf8_check_contract(ap, true, a.vs@, hs, h2, r) by {}
    }
    let start = match int32_arg(heap, a.w[1], Ghost(a.vs@[1])) {
        Ok(n) => n,
        Err(e) => return fail(c.p, heap, e),
    };
    let end = match int32_arg(heap, a.w[2], Ghost(a.vs@[2])) {
        Ok(n) => n,
        Err(e) => return fail(c.p, heap, e),
    };
    let len: usize = match &b_opt { Some(b) => b.len, None => 0 };
    if start < 0 || start > end || end as usize > len {
        return fail(c.p, heap, ROOT_OUT_OF_BOUNDS);
    }
    let n: usize = (end - start) as usize;
    let ghost t = s.subrange(start as int, end as int);
    proof {
        if b_opt is Some {
            assert(blob_view(heap, &b_opt->Some_0).subrange(start as int, start + n) == t);
        } else {
            assert(t =~= Seq::<u8>::empty());
        }
    }
    if let Some(b) = &b_opt {
        if !is_valid_utf8_blob(heap, b, start as usize, n) {
            return fail(c.p, heap, ROOT_ILLEGAL_UTF_8);
        }
    }
    proof { assert(toit_spec::v2::sound::utf8_ok(t)); }
    let ghost h0 = *heap;
    let (w, id) = match new_string(heap, c, n) {
        Some(r) => r,
        None => {
            proof { lemma_post_refl(c.p, heap); }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    if let Some(b) = b_opt {
        let dst = heap.string_content(w, id);
        let ghost h1 = *heap;
        proof { assert(content_ok(&h1, &b.c)); }
        heap.content_copy(&dst, 0, &b.c, b.start + start as usize, n);
        proof {
            let s = content(heap.objs()[id@]);
            assert(heap.objs() == h1.objs().update(id@, with_content(h1.objs()[id@], s)));
            lemma_post_content(c.p, &h1, heap, id@, s);
            lemma_post_trans(c.p, &h0, &h1, heap);
            lemma_blob_mono(&h0, &h1, &b);
            assert(s =~= t);
            assert(heap.objs().subrange(0, id@) =~= h1.objs().subrange(0, id@));
        }
    }
    proof {
        assert(content(heap.objs()[id@]) =~= t);
        lemma_new_res(&h0, heap, w, id@);
        lemma_string_result(c.p, &h0, heap, id@, t);
    }
    (PrimOutcome::Success(w), Ghost(Value::Obj(id@ as usize)))
}

/// `Utils::bytes_in_utf_8_sequence` + `Utils::payload_from_prefix` for `string_to_utf_16`.
#[inline(always)]
fn utf8_seq_len(prefix: u8) -> (r: usize)
    ensures 1 <= r <= 4,
        prefix > 0x7f ==> ((r < 2) == (utf8_lead_count(prefix) < 2 || utf8_lead_count(prefix) > 4)),
        prefix > 0x7f && r >= 2 ==> r as int == utf8_lead_count(prefix),
{
    proof {
        assert(((prefix & 0xe0u8) == 0xc0u8) == (0xc0u8 <= prefix && prefix < 0xe0u8)) by (bit_vector);
        assert(((prefix & 0xf0u8) == 0xe0u8) == (0xe0u8 <= prefix && prefix < 0xf0u8)) by (bit_vector);
        assert(((prefix & 0xf8u8) == 0xf0u8) == (0xf0u8 <= prefix && prefix < 0xf8u8)) by (bit_vector);
    }
    if prefix <= 0x7f { 1 }
    else if (prefix & 0xe0) == 0xc0 { 2 }
    else if (prefix & 0xf0) == 0xe0 { 3 }
    else if (prefix & 0xf8) == 0xf0 { 4 }
    else { 1 }
}

#[inline(always)]
fn utf8_prefix_payload(prefix: u8, count: usize) -> (r: u32)
    requires 2 <= count <= 4,
    ensures r <= 0x1f, r as int == utf8_lead_payload(prefix, count as int),
{
    let mask: u8 = if count == 2 { 0x1f } else if count == 3 { 0x0f } else { 0x07 };
    let res: u32 = (prefix & mask) as u32;
    proof {
        assert(mask <= 0x1fu8 ==> ((prefix & mask) as u32) <= 0x1fu32) by (bit_vector);
    }
    res
}

/// The UTF-16 units of the code points from byte `i` on: those of the code
/// point at `i`, then those of the rest; and whether they are all at most
/// U+10FFFF.
pub proof fn lemma_utf8_to_16_step(t: Seq<u8>, i: int)
    requires 0 <= i < t.len(),
    ensures
        utf16_encode(utf8_decode_from(t, i)) == utf16_units(utf8_to_16_cp_at(t, i))
            + utf16_encode(utf8_decode_from(t, i + utf8_char_len(t, i))),
        cps_in_unicode(utf8_decode_from(t, i)) == (utf8_to_16_cp_at(t, i) <= 0x10ffff
            && cps_in_unicode(utf8_decode_from(t, i + utf8_char_len(t, i)))),
{
    let x = utf8_decode_from(t, i);
    assert(x == seq![utf8_to_16_cp_at(t, i)] + utf8_decode_from(t, i + utf8_char_len(t, i)));
    assert(x[0] == utf8_to_16_cp_at(t, i));
    assert(x.drop_first() =~= utf8_decode_from(t, i + utf8_char_len(t, i)));
}

/// One more continuation byte: `(cp << 6) | (raw & 0x3f)`.
pub proof fn lemma_utf8_shift_in(cp: u32, raw: u8)
    requires cp <= 0x1_ffff,
    ensures ((cp << 6u32) | ((raw & 0x3f) as u32)) as int == cp * 64 + (raw & 0x3fu8) as int,
{
    let cb = (raw & 0x3f) as u32;
    assert(cb as int == (raw & 0x3fu8) as int);
    assert(cb <= 0x3fu32) by (bit_vector) requires cb == (raw & 0x3f) as u32;
    assert(((cp << 6u32) | cb) == cp * 64u32 + cb) by (bit_vector) requires cp <= 0x1_ffffu32, cb <= 0x3fu32;
}

/// The bytes of a UTF-16 unit, little-endian.
pub proof fn lemma_unit_bytes(u: u32)
    requires u <= 0xffff,
    ensures (u & 0xff) as u8 == ((u as u16) % 256) as u8, ((u >> 8u32) & 0xff) as u8 == ((u as u16) / 256) as u8,
{
    assert((u & 0xff) == u % 256) by (bit_vector);
    assert(((u >> 8u32) & 0xff) == u / 256) by (bit_vector) requires u <= 0xffffu32;
}

/// A new byte array `id` (appended to `h0`) holding exactly `b` is the
/// contracts' `byte_array_result`.
pub proof fn lemma_byte_array_result(p: &Program, h0: &Heap, h: &Heap, id: int, b: Seq<u8>)
    requires
        id == h0.objs().len(), h.objs().len() == id + 1,
        h.objs().subrange(0, id) == h0.objs(),
        h.objs()[id].class_id == p.ap@.builtin[BUILTIN_BYTE_ARRAY as int],
        !h.objs()[id].ro,
        h.objs()[id].body is Bytes,
        content(h.objs()[id]) == b,
    ensures
        toit_spec::v2::prim_core_blob::byte_array_result(p.ap@, h0.objs(), h.objs(),
            toit_spec::v2::prim::PrimRet::Success(Value::Obj(id as usize)), b),
{
    let o = HeapObj { class_id: p.ap@.builtin[BUILTIN_BYTE_ARRAY as int], ro: false, body: Body::Bytes(b) };
    assert(h.objs()[id] == o);
    assert(h.objs() =~= h0.objs().push(o)) by {
        assert forall|i: int| 0 <= i < id implies h.objs()[i] == h0.objs()[i] by {
            assert(h.objs().subrange(0, id)[i] == h.objs()[i]);
        }
    }
}

/// `string_to_utf_16(utf_8)`: UTF-8 string to native-endian (LE) UTF-16 byte array.
pub fn string_to_utf_16(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 1,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@), completes_in_rust(r.0),
        utf_family_contract(c.p.ap@, ix::STRING_TO_UTF_16 as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(utf_family_contract); }
    let ghost ap = c.p.ap@;
    let ghost hs = old(heap).objs();
    let ghost h0 = *heap;
    let k = blob_classes(c.p, heap);
    let b = match blob_arg(heap, c.p, &k, a.w[0], Ghost(a.vs@[0]), STRINGS_ONLY) {
        BlobArg::Ok(b) => b,
        BlobArg::Empty | BlobArg::NotPorted => return fail(c.p, heap, ROOT_WRONG_OBJECT_TYPE),
        BlobArg::Fail(e) => return fail(c.p, heap, e),
    };
    if b.len > 0x0fff_ffff {
        return fail(c.p, heap, ROOT_OUT_OF_BOUNDS);
    }
    let ghost t = blob_view(heap, &b);
    let ghost d0 = utf8_decode_from(t, 0);
    let ghost uu = utf16_encode(d0);
    let ghost ll = utf16le_bytes(uu);
    // Pass 1: count UTF-16 code units.
    let mut u16_len: usize = 0;
    let mut i: usize = 0;
    while i < b.len
        invariant
            *heap == h0,
            blob_ok(heap, &b), b.len <= 0x0fff_ffff,
            i <= b.len, u16_len <= i,
            t == blob_view(heap, &b),
            u16_len + utf16_encode(utf8_decode_from(t, i as int)).len() == uu.len(),
        decreases b.len - i,
    {
        let prefix = blob_at(heap, &b, i);
        let mut count = utf8_seq_len(prefix);
        let mut cp: u32 = 0;
        if prefix > 0x7f && (count < 2 || count > 4 || count > b.len - i) {
            cp = 0xfffd;
            count = 1;
        } else if prefix > 0x7f {
            cp = utf8_prefix_payload(prefix, count);
            let mut j: usize = 1;
            while j < count
                invariant
                    *heap == h0,
                    blob_ok(heap, &b), 2 <= count <= 4, i + count <= b.len,
                    1 <= j <= count,
                    j == 1 ==> cp <= 0x1f,
                    j == 2 ==> cp <= 0x7ff,
                    j == 3 ==> cp <= 0x1_ffff,
                    j == 4 ==> cp <= 0x7f_ffff,
                    t == blob_view(heap, &b),
                    cp as int == utf8_bits(t, i as int, count as int, j as int),
                decreases count - j,
            {
                let raw = blob_at(heap, &b, i + j);
                let cb = (raw & 0x3f) as u32;
                proof {
                    assert(((raw & 0x3fu8) as u32) <= 0x3fu32) by (bit_vector);
                    assert(cp <= 0x1fu32 && cb <= 0x3fu32 ==> ((cp << 6u32) | cb) <= 0x7ffu32) by (bit_vector);
                    assert(cp <= 0x7ffu32 && cb <= 0x3fu32 ==> ((cp << 6u32) | cb) <= 0x1_ffffu32) by (bit_vector);
                    assert(cp <= 0x1_ffffu32 && cb <= 0x3fu32 ==> ((cp << 6u32) | cb) <= 0x7f_ffffu32) by (bit_vector);
                    lemma_utf8_shift_in(cp, raw);
                    assert(raw == t[i + j]);
                }
                cp = (cp << 6u32) | cb;
                j += 1;
            }
        } else {
            cp = prefix as u32;
            count = 1;
        }
        proof {
            assert(prefix == t[i as int]);
            assert(cp as int == utf8_to_16_cp_at(t, i as int));
            assert(count as int == utf8_char_len(t, i as int));
            lemma_utf8_to_16_step(t, i as int);
        }
        if cp < 0x10000 {
            u16_len += 1;
        } else {
            if count < 2 {
                u16_len += 1;
            } else {
                u16_len += 2;
            }
        }
        i += count;
    }
    proof {
        assert(utf8_decode_from(t, i as int) =~= Seq::<int>::empty());
        assert(u16_len == uu.len());
    }
    let byte_len: usize = u16_len * 2;
    let (w, id) = match new_byte_array(heap, c, byte_len) {
        Some(r) => r,
        None => {
            proof { lemma_post_refl(c.p, heap);
                assert(toit_spec::v2::prim_core_blob::byte_array_result(ap, hs, heap.objs(),
                    toit_spec::v2::prim::PrimRet::OutOfMemory(ap.roots[toit_spec::v2::prim::ROOT_ALLOCATION_FAILED]),
                    Seq::new(byte_len as nat, |j: int| 0u8)));
            }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    let dst = heap.byte_array_content(w, id, true);
    proof {
        lemma_blob_mono(&h0, heap, &b);
        assert(uu.subrange(0, uu.len() as int) =~= uu);
    }
    // Pass 2: write little-endian UTF-16 code units.
    let mut out_units: usize = 0;
    let mut p_idx: usize = 0;
    let ghost mut good_so_far: bool = true;
    while p_idx < b.len
        invariant
            h0 == *old(heap),
            heap_post(c.p, &h0, heap),
            blob_ok(heap, &b), b.len <= 0x0fff_ffff, b.c.id() < id@,
            content_ok(heap, &dst), dst.writable(), dst.slen() == byte_len, dst.id() == id@,
            byte_len == u16_len * 2, u16_len <= b.len,
            p_idx <= b.len, out_units <= u16_len,
            id@ == h0.objs().len(), heap.objs().len() == id@ + 1, heap.addrs().len() == id@ + 1,
            w == heap.addrs()[id@],
            t == blob_view(heap, &b), u16_len == uu.len(), ll == utf16le_bytes(uu),
            uu.subrange(out_units as int, uu.len() as int) == utf16_encode(utf8_decode_from(t, p_idx as int)),
            cps_in_unicode(d0) == (good_so_far && cps_in_unicode(utf8_decode_from(t, p_idx as int))),
            good_so_far ==> forall|j: int| 0 <= j < 2 * out_units ==> #[trigger] content(heap.objs()[id@])[j] == ll[j],
            heap.objs().subrange(0, id@) == h0.objs(),
            heap.objs()[id@].class_id == c.p.ap@.builtin[BUILTIN_BYTE_ARRAY as int],
            !heap.objs()[id@].ro, heap.objs()[id@].body is Bytes,
            content(heap.objs()[id@]).len() == byte_len,
        decreases b.len - p_idx,
    {
        let prefix = blob_at(heap, &b, p_idx);
        let mut count = utf8_seq_len(prefix);
        let mut cp: u32 = 0;
        if prefix > 0x7f && (count < 2 || count > 4 || count > b.len - p_idx) {
            cp = 0xfffd;
            count = 1;
        } else if prefix > 0x7f {
            cp = utf8_prefix_payload(prefix, count);
            let mut j: usize = 1;
            while j < count
                invariant
                    h0 == *old(heap),
                    heap_post(c.p, &h0, heap),
                    blob_ok(heap, &b), 2 <= count <= 4, p_idx + count <= b.len, b.c.id() < id@,
                    1 <= j <= count,
                    j == 1 ==> cp <= 0x1f,
                    j == 2 ==> cp <= 0x7ff,
                    j == 3 ==> cp <= 0x1_ffff,
                    j == 4 ==> cp <= 0x7f_ffff,
                    t == blob_view(heap, &b),
                    cp as int == utf8_bits(t, p_idx as int, count as int, j as int),
                decreases count - j,
            {
                let raw = blob_at(heap, &b, p_idx + j);
                let cb = (raw & 0x3f) as u32;
                proof {
                    assert(((raw & 0x3fu8) as u32) <= 0x3fu32) by (bit_vector);
                    assert(cp <= 0x1fu32 && cb <= 0x3fu32 ==> ((cp << 6u32) | cb) <= 0x7ffu32) by (bit_vector);
                    assert(cp <= 0x7ffu32 && cb <= 0x3fu32 ==> ((cp << 6u32) | cb) <= 0x1_ffffu32) by (bit_vector);
                    assert(cp <= 0x1_ffffu32 && cb <= 0x3fu32 ==> ((cp << 6u32) | cb) <= 0x7f_ffffu32) by (bit_vector);
                    lemma_utf8_shift_in(cp, raw);
                    assert(raw == t[p_idx + j]);
                }
                cp = (cp << 6u32) | cb;
                j += 1;
            }
        } else {
            cp = prefix as u32;
            count = 1;
        }
        let ghost cu = utf16_units(cp as int);
        let ghost rest = utf16_encode(utf8_decode_from(t, p_idx + count));
        proof {
            assert(prefix == t[p_idx as int]);
            assert(cp as int == utf8_to_16_cp_at(t, p_idx as int));
            assert(count as int == utf8_char_len(t, p_idx as int));
            lemma_utf8_to_16_step(t, p_idx as int);
            assert(uu.subrange(out_units as int, uu.len() as int) == cu + rest);
            assert(uu[out_units as int] == cu[0]) by {
                assert(uu.subrange(out_units as int, uu.len() as int)[0] == uu[out_units as int]);
            }
        }
        let ghost good_before = good_so_far;
        proof { good_so_far = good_so_far && cp <= 0x10ffff; }
        if cp < 0x10000 {
            if out_units >= u16_len { return fail_post(c.p, Ghost(h0), heap, ROOT_INVALID_ARGUMENT); }
            let lo: u8 = (cp & 0xff) as u8;
            let hi: u8 = ((cp >> 8u32) & 0xff) as u8;
            let pos = out_units * 2;
            proof {
                lemma_unit_bytes(cp);
                assert(cu[0] == cp as u16);
                assert(ll[pos as int] == lo);
                assert(ll[pos + 1] == hi);
            }
            let ghost h1 = *heap;
            heap.content_set(&dst, pos, lo);
            proof {
                let s = content(h1.objs()[id@]).update(pos as int, lo);
                lemma_post_content(c.p, &h1, heap, id@, s);
                lemma_post_trans(c.p, &h0, &h1, heap);
                assert(heap.objs().subrange(0, id@) =~= h1.objs().subrange(0, id@));
                assert(heap.objs()[b.c.id()] == h1.objs()[b.c.id()]);
            }
            let ghost h2 = *heap;
            heap.content_set(&dst, pos + 1, hi);
            proof {
                let s = content(h2.objs()[id@]).update((pos + 1) as int, hi);
                lemma_post_content(c.p, &h2, heap, id@, s);
                lemma_post_trans(c.p, &h0, &h2, heap);
                assert(heap.objs().subrange(0, id@) =~= h2.objs().subrange(0, id@));
                assert(heap.objs()[b.c.id()] == h2.objs()[b.c.id()]);
                assert(cu.len() == 1);
                assert(uu.subrange(out_units + 1, uu.len() as int) =~= (cu + rest).subrange(1, (cu + rest).len() as int));
                assert((cu + rest).subrange(1, (cu + rest).len() as int) =~= rest);
            }
            out_units += 1;
        } else {
            if out_units + 1 >= u16_len { return fail_post(c.p, Ghost(h0), heap, ROOT_INVALID_ARGUMENT); }
            let adj: u32 = cp - 0x10000;
            proof {
                assert(((adj >> 10u32) & 0x3ffu32) <= 0x3ffu32) by (bit_vector);
                assert((adj & 0x3ffu32) <= 0x3ffu32) by (bit_vector);
            }
            let u0: u32 = 0xd800u32 + ((adj >> 10u32) & 0x3ffu32);
            let u1: u32 = 0xdc00u32 + (adj & 0x3ffu32);
            let pos = out_units * 2;
            let bytes4: [u8; 4] = [
                (u0 & 0xff) as u8, ((u0 >> 8u32) & 0xff) as u8,
                (u1 & 0xff) as u8, ((u1 >> 8u32) & 0xff) as u8,
            ];
            proof {
                assert(cu.len() == 2);
                assert(uu[out_units + 1] == cu[1]) by {
                    assert(uu.subrange(out_units as int, uu.len() as int)[1] == uu[out_units + 1]);
                }
                lemma_unit_bytes(u0);
                lemma_unit_bytes(u1);
                assert((adj & 0x3ffu32) == adj % 1024) by (bit_vector);
                if cp <= 0x10ffff {
                    assert(((adj >> 10u32) & 0x3ffu32) == adj / 1024) by (bit_vector) requires adj < 0x10_0000u32;
                    assert(cu[0] == u0 as u16);
                    assert(cu[1] == u1 as u16);
                    assert(ll[pos as int] == bytes4@[0]);
                    assert(ll[pos + 1] == bytes4@[1]);
                    assert(ll[pos + 2] == bytes4@[2]);
                    assert(ll[pos + 3] == bytes4@[3]);
                }
            }
            let mut k2: usize = 0;
            while k2 < 4
                invariant
                    h0 == *old(heap),
                    heap_post(c.p, &h0, heap),
                    blob_ok(heap, &b), b.c.id() < id@,
                    content_ok(heap, &dst), dst.writable(),
                    dst.slen() == byte_len, dst.id() == id@,
                    pos + 4 <= byte_len, k2 <= 4, bytes4@.len() == 4,
                    id@ == h0.objs().len(), heap.objs().len() == id@ + 1, heap.addrs().len() == id@ + 1,
                    w == heap.addrs()[id@],
                    t == blob_view(heap, &b), pos == 2 * out_units,
                    good_so_far ==> forall|m: int| 0 <= m < 4 ==> #[trigger] ll[pos + m] == bytes4@[m],
                    good_so_far ==> forall|j: int| 0 <= j < pos + k2 ==> #[trigger] content(heap.objs()[id@])[j] == ll[j],
                    heap.objs().subrange(0, id@) == h0.objs(),
                    heap.objs()[id@].class_id == c.p.ap@.builtin[BUILTIN_BYTE_ARRAY as int],
                    !heap.objs()[id@].ro, heap.objs()[id@].body is Bytes,
                    content(heap.objs()[id@]).len() == byte_len,
                decreases 4 - k2,
            {
                let ghost hs2 = *heap;
                let byte = bytes4[k2];
                heap.content_set(&dst, pos + k2, byte);
                proof {
                    let s = content(hs2.objs()[id@]).update((pos + k2) as int, byte);
                    lemma_post_content(c.p, &hs2, heap, id@, s);
                    lemma_post_trans(c.p, &h0, &hs2, heap);
                    assert(heap.objs().subrange(0, id@) =~= hs2.objs().subrange(0, id@));
                    assert(heap.objs()[b.c.id()] == hs2.objs()[b.c.id()]);
                    if good_so_far { assert(ll[pos + k2] == bytes4@[k2 as int]); }
                }
                k2 += 1;
            }
            proof {
                assert(uu.subrange(out_units + 2, uu.len() as int) =~= (cu + rest).subrange(2, (cu + rest).len() as int));
                assert((cu + rest).subrange(2, (cu + rest).len() as int) =~= rest);
            }
            out_units += 2;
        }
        p_idx += count;
    }
    proof {
        assert(utf8_decode_from(t, p_idx as int) =~= Seq::<int>::empty());
    }
    if out_units != u16_len {
        return fail_post(c.p, Ghost(h0), heap, ROOT_INVALID_ARGUMENT);
    }
    proof {
        lemma_new_res(&h0, heap, w, id@);
        if cps_in_unicode(d0) {
            assert(content(heap.objs()[id@]) =~= ll);
            lemma_byte_array_result(c.p, &h0, heap, id@, ll);
        } else {
            let bb = content(heap.objs()[id@]);
            lemma_byte_array_result(c.p, &h0, heap, id@, bb);
            assert(toit_spec::v2::prim_core_blob::byte_array_result(ap, hs, heap.objs(),
                toit_spec::v2::prim::PrimRet::Success(Value::Obj(id@ as usize)), bb));
        }
    }
    (PrimOutcome::Success(w), Ghost(Value::Obj(id@ as usize)))
}

/// Code unit `i` of little-endian bytes as `utf_16_to_string` reads it.
pub proof fn lemma_utf16_unit(s: Seq<u8>, i: int, lo: u32, hi: u32)
    requires 0 <= i, 2 * i + 1 < s.len(), lo == s[2 * i] as u32, hi == s[2 * i + 1] as u32,
    ensures (lo | (hi << 8u32)) as int == utf16le_unit(s, i),
{
    assert((lo | (hi << 8u32)) == lo + hi * 256u32) by (bit_vector) requires lo <= 0xffu32, hi <= 0xffu32;
}

/// The code point of a surrogate pair as `utf_16_to_string` computes it.
pub proof fn lemma_surrogate_pair(cp: u32, p2: u32)
    requires 0xd800 <= cp <= 0xdbff, 0xdc00 <= p2 <= 0xdfff,
    ensures
        ((cp & 0x3ffu32) << 10u32) as int == (cp - 0xd800) * 0x400,
        (p2 & 0x3ffu32) as int == p2 - 0xdc00,
{
    assert(((cp & 0x3ffu32) << 10u32) == (cp - 0xd800u32) * 0x400u32) by (bit_vector)
        requires 0xd800u32 <= cp <= 0xdbffu32;
    assert((p2 & 0x3ffu32) == p2 - 0xdc00u32) by (bit_vector) requires 0xdc00u32 <= p2 <= 0xdfffu32;
}

/// The UTF-8 bytes of the code points from unit `i` on: those of unit
/// `i`'s code point, then those of the rest.
pub proof fn lemma_utf16_to_8_step(s: Seq<u8>, i: int)
    requires 0 <= i < s.len() / 2,
    ensures
        utf8_encode(utf16_decode_from(s, i)) == utf8_char_bytes(utf16_char_at(s, i))
            + utf8_encode(utf16_decode_from(s, i + utf16_char_len(s, i))),
{
    let x = utf16_decode_from(s, i);
    assert(x == seq![utf16_char_at(s, i)] + utf16_decode_from(s, i + utf16_char_len(s, i)));
    assert(x[0] == utf16_char_at(s, i));
    assert(x.drop_first() =~= utf16_decode_from(s, i + utf16_char_len(s, i)));
}

/// The bytes `utf_16_to_string` writes for the code point `cp` are its
/// UTF-8 encoding.
pub proof fn lemma_utf8_char_bytes(cp: u32, enc_len: usize, bytes: Seq<u8>)
    requires
        cp <= 0x10ffff, bytes.len() == 4,
        enc_len == (if cp <= 0x7f { 1usize } else if cp <= 0x7ff { 2usize } else if cp <= 0xffff { 3usize } else { 4usize }),
        enc_len == 1 ==> bytes[0] == cp as u8,
        enc_len == 2 ==> bytes[0] == (0xc0u32 | (cp >> 6u32)) as u8 && bytes[1] == (0x80u32 | (cp & 0x3fu32)) as u8,
        enc_len == 3 ==> bytes[0] == (0xe0u32 | (cp >> 12u32)) as u8
            && bytes[1] == (0x80u32 | ((cp >> 6u32) & 0x3fu32)) as u8
            && bytes[2] == (0x80u32 | (cp & 0x3fu32)) as u8,
        enc_len == 4 ==> bytes[0] == (0xf0u32 | (cp >> 18u32)) as u8
            && bytes[1] == (0x80u32 | ((cp >> 12u32) & 0x3fu32)) as u8
            && bytes[2] == (0x80u32 | ((cp >> 6u32) & 0x3fu32)) as u8
            && bytes[3] == (0x80u32 | (cp & 0x3fu32)) as u8,
    ensures
        utf8_char_bytes(cp as int).len() == enc_len,
        forall|m: int| 0 <= m < enc_len ==> bytes[m] == #[trigger] utf8_char_bytes(cp as int)[m],
{
    let c = cp as int;
    assert((0x80u32 | (cp & 0x3fu32)) == 0x80u32 + cp % 64u32) by (bit_vector);
    assert((0x80u32 | ((cp >> 6u32) & 0x3fu32)) == 0x80u32 + (cp / 64u32) % 64u32) by (bit_vector);
    assert((0x80u32 | ((cp >> 12u32) & 0x3fu32)) == 0x80u32 + (cp / 4096u32) % 64u32) by (bit_vector);
    if enc_len == 2 {
        assert((0xc0u32 | (cp >> 6u32)) == 0xc0u32 + cp / 64u32) by (bit_vector) requires cp <= 0x7ff;
    } else if enc_len == 3 {
        assert((0xe0u32 | (cp >> 12u32)) == 0xe0u32 + cp / 4096u32) by (bit_vector) requires cp <= 0xffff;
    } else if enc_len == 4 {
        assert((0xf0u32 | (cp >> 18u32)) == 0xf0u32 + cp / 262144u32) by (bit_vector) requires cp <= 0x10ffff;
    }
}

/// `utf_16_to_string(utf_16)`: little-endian UTF-16 byte array to UTF-8 string.
pub fn utf_16_to_string(a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)), a.n == 1,
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@), completes_in_rust(r.0),
        utf_family_contract(c.p.ap@, ix::UTF_16_TO_STRING as int, a.vs@, old(heap).objs(),
            final(heap).objs(), ret_of(c.p, r.0, r.1@)),
{
    proof { reveal(utf_family_contract); }
    let ghost ap = c.p.ap@;
    let ghost hs = old(heap).objs();
    let ghost h0 = *heap;
    let k = blob_classes(c.p, heap);
    let b_opt = match blob_or_empty(heap, c, &k, a.w[0], Ghost(a.vs@[0]), ROOT_WRONG_BYTES_TYPE) {
        Ok(b) => b,
        Err(r) => return r,
    };
    let ghost s: Seq<u8> = if b_opt is Some { blob_view(heap, &b_opt->Some_0) } else { Seq::empty() };
    let ghost tt = utf8_encode(utf16_decode_from(s, 0));
    proof {
        assert forall|h2: Seq<HeapObj>, r: toit_spec::v2::prim::PrimRet|
            utf_16_to_string_on(ap, hs, h2, r, s) implies #[trigger] utf_16_to_string_contract(ap, a.vs@, hs, h2, r) by {}
    }
    let byte_len: usize = match &b_opt { Some(b) => b.len, None => 0 };
    if byte_len % 2 != 0 {
        return fail(c.p, heap, ROOT_INVALID_ARGUMENT);
    }
    if byte_len > 0x3fff_ffff {
        return fail(c.p, heap, ROOT_OUT_OF_BOUNDS);
    }
    let units: usize = byte_len / 2;
    // Pass 1: compute UTF-8 byte length (at most 3 * units).
    let mut u8_len: usize = 0;
    if let Some(b) = &b_opt {
        let mut i: usize = 0;
        while i < units
            invariant
                *heap == h0,
                blob_ok(heap, b), b.len == byte_len, byte_len == units * 2, units <= 0x1fff_ffff,
                i <= units, u8_len <= 3 * i,
                s == blob_view(heap, b), units == s.len() / 2,
                u8_len + utf8_encode(utf16_decode_from(s, i as int)).len() == tt.len(),
            decreases units - i,
        {
            let lo = blob_at(heap, b, i * 2) as u32;
            let hi = blob_at(heap, b, i * 2 + 1) as u32;
            let mut cp: u32 = lo | (hi << 8u32);
            proof { assert(lo <= 0xffu32 && hi <= 0xffu32 ==> (lo | (hi << 8u32)) <= 0xffffu32) by (bit_vector); }
            proof { lemma_utf16_unit(s, i as int, lo, hi); }
            let mut step: usize = 1;
            if 0xd800 <= cp && cp <= 0xdfff {
                let mut decoded: u32 = 0xfffd;
                if i + 1 < units {
                    let lo2 = blob_at(heap, b, (i + 1) * 2) as u32;
                    let hi2 = blob_at(heap, b, (i + 1) * 2 + 1) as u32;
                    let p2: u32 = lo2 | (hi2 << 8u32);
                    proof { lemma_utf16_unit(s, i + 1, lo2, hi2); }
                    if 0xd800 <= cp && cp <= 0xdbff && 0xdc00 <= p2 && p2 <= 0xdfff {
                        proof {
                            assert(((cp & 0x3ffu32) << 10u32) <= 0xf_fc00u32) by (bit_vector);
                            assert((p2 & 0x3ffu32) <= 0x3ffu32) by (bit_vector);
                            lemma_surrogate_pair(cp, p2);
                        }
                        decoded = 0x10000u32 + ((cp & 0x3ffu32) << 10u32) + (p2 & 0x3ffu32);
                        step = 2;
                    }
                }
                cp = decoded;
            }
            proof {
                assert(cp as int == utf16_char_at(s, i as int));
                assert(step as int == utf16_char_len(s, i as int));
                lemma_utf16_to_8_step(s, i as int);
            }
            if cp <= 0x7f { u8_len += 1; }
            else if cp <= 0x7ff { u8_len += 2; }
            else if cp <= 0xffff { u8_len += 3; }
            else { u8_len += 4; }
            i += step;
        }
        proof { assert(utf8_encode(utf16_decode_from(s, i as int)).len() == 0); }
    }
    proof {
        if !(b_opt is Some) {
            assert(utf16_decode_from(s, 0) =~= Seq::<int>::empty());
            assert(tt.len() == 0);
        }
        assert(u8_len == tt.len());
    }
    if (u8_len as i64) > MAX_SMI {
        return fail(c.p, heap, ROOT_OUT_OF_BOUNDS);
    }
    let (w, id) = match new_string(heap, c, u8_len) {
        Some(r) => r,
        None => {
            proof { lemma_post_refl(c.p, heap); }
            return (PrimOutcome::NeedsGc, Ghost(Value::Smi(0)));
        },
    };
    if let Some(b) = b_opt {
        let dst = heap.string_content(w, id);
        let mut out_pos: usize = 0;
        let mut i: usize = 0;
        proof {
            assert(tt.subrange(0, tt.len() as int) =~= tt);
            lemma_blob_mono(&h0, heap, &b);
        }
        while i < units
            invariant
                h0 == *old(heap),
                heap_post(c.p, &h0, heap),
                blob_ok(heap, &b), b.len == byte_len, byte_len == units * 2, units <= 0x1fff_ffff,
                b.c.id() < id@,
                content_ok(heap, &dst), dst.writable(), dst.slen() == u8_len, dst.id() == id@,
                i <= units, out_pos <= u8_len,
                id@ == h0.objs().len(), heap.objs().len() == id@ + 1, heap.addrs().len() == id@ + 1,
                w == heap.addrs()[id@],
                s == blob_view(heap, &b), units == s.len() / 2, u8_len == tt.len(),
                tt.subrange(out_pos as int, tt.len() as int) == utf8_encode(utf16_decode_from(s, i as int)),
                forall|j: int| 0 <= j < out_pos ==> #[trigger] content(heap.objs()[id@])[j] == tt[j],
                heap.objs().subrange(0, id@) == h0.objs(),
                heap.objs()[id@].class_id == c.p.ap@.builtin[BUILTIN_STRING as int],
                !heap.objs()[id@].ro, heap.objs()[id@].body is Str,
                content(heap.objs()[id@]).len() == u8_len,
            decreases units - i,
        {
            let lo = blob_at(heap, &b, i * 2) as u32;
            let hi = blob_at(heap, &b, i * 2 + 1) as u32;
            let mut cp: u32 = lo | (hi << 8u32);
            proof { assert(lo <= 0xffu32 && hi <= 0xffu32 ==> (lo | (hi << 8u32)) <= 0xffffu32) by (bit_vector); }
            proof { lemma_utf16_unit(s, i as int, lo, hi); }
            let mut step: usize = 1;
            if 0xd800 <= cp && cp <= 0xdfff {
                let mut decoded: u32 = 0xfffd;
                if i + 1 < units {
                    let lo2 = blob_at(heap, &b, (i + 1) * 2) as u32;
                    let hi2 = blob_at(heap, &b, (i + 1) * 2 + 1) as u32;
                    let p2: u32 = lo2 | (hi2 << 8u32);
                    proof { lemma_utf16_unit(s, i + 1, lo2, hi2); }
                    if 0xd800 <= cp && cp <= 0xdbff && 0xdc00 <= p2 && p2 <= 0xdfff {
                        proof {
                            assert(((cp & 0x3ffu32) << 10u32) <= 0xf_fc00u32) by (bit_vector);
                            assert((p2 & 0x3ffu32) <= 0x3ffu32) by (bit_vector);
                            lemma_surrogate_pair(cp, p2);
                        }
                        decoded = 0x10000u32 + ((cp & 0x3ffu32) << 10u32) + (p2 & 0x3ffu32);
                        step = 2;
                    }
                }
                cp = decoded;
            }
            let ghost cb = utf8_char_bytes(cp as int);
            let ghost rest = utf8_encode(utf16_decode_from(s, i + step));
            proof {
                assert(cp as int == utf16_char_at(s, i as int));
                assert(step as int == utf16_char_len(s, i as int));
                assert(cp <= 0x10ffff);
                lemma_utf16_to_8_step(s, i as int);
            }
            let enc_len: usize = if cp <= 0x7f { 1 } else if cp <= 0x7ff { 2 } else if cp <= 0xffff { 3 } else { 4 };
            proof {
                assert(cb.len() == enc_len);
                assert(tt.subrange(out_pos as int, tt.len() as int) == cb + rest);
                assert((cb + rest).len() == cb.len() + rest.len());
                assert(tt.len() - out_pos == cb.len() + rest.len());
                assert(enc_len <= u8_len - out_pos);
            }
            if enc_len > u8_len - out_pos {
                return fail_post(c.p, Ghost(h0), heap, ROOT_INVALID_ARGUMENT);
            }
            let bytes: [u8; 4] = if enc_len == 1 {
                [cp as u8, 0, 0, 0]
            } else if enc_len == 2 {
                [(0xc0u32 | (cp >> 6u32)) as u8, (0x80u32 | (cp & 0x3fu32)) as u8, 0, 0]
            } else if enc_len == 3 {
                [
                    (0xe0u32 | (cp >> 12u32)) as u8,
                    (0x80u32 | ((cp >> 6u32) & 0x3fu32)) as u8,
                    (0x80u32 | (cp & 0x3fu32)) as u8,
                    0,
                ]
            } else {
                [
                    (0xf0u32 | (cp >> 18u32)) as u8,
                    (0x80u32 | ((cp >> 12u32) & 0x3fu32)) as u8,
                    (0x80u32 | ((cp >> 6u32) & 0x3fu32)) as u8,
                    (0x80u32 | (cp & 0x3fu32)) as u8,
                ]
            };
            proof {
                lemma_utf8_char_bytes(cp, enc_len, bytes@);
                assert forall|m: int| 0 <= m < enc_len implies #[trigger] tt[out_pos + m] == bytes@[m] by {
                    assert(tt.subrange(out_pos as int, tt.len() as int)[m] == tt[out_pos + m]);
                    assert((cb + rest)[m] == cb[m]);
                }
            }
            let mut k2: usize = 0;
            while k2 < enc_len
                invariant
                    h0 == *old(heap),
                    heap_post(c.p, &h0, heap),
                    blob_ok(heap, &b), b.c.id() < id@,
                    content_ok(heap, &dst), dst.writable(),
                    dst.slen() == u8_len, dst.id() == id@,
                    out_pos + enc_len <= u8_len, k2 <= enc_len <= 4, bytes@.len() == 4,
                    id@ == h0.objs().len(), heap.objs().len() == id@ + 1, heap.addrs().len() == id@ + 1,
                    w == heap.addrs()[id@],
                    s == blob_view(heap, &b),
                    forall|m: int| 0 <= m < enc_len ==> #[trigger] tt[out_pos + m] == bytes@[m],
                    forall|j: int| 0 <= j < out_pos + k2 ==> #[trigger] content(heap.objs()[id@])[j] == tt[j],
                    heap.objs().subrange(0, id@) == h0.objs(),
                    heap.objs()[id@].class_id == c.p.ap@.builtin[BUILTIN_STRING as int],
                    !heap.objs()[id@].ro, heap.objs()[id@].body is Str,
                    content(heap.objs()[id@]).len() == u8_len,
                decreases enc_len - k2,
            {
                let ghost hs2 = *heap;
                let byte = bytes[k2];
                heap.content_set(&dst, out_pos + k2, byte);
                proof {
                    let s2 = content(hs2.objs()[id@]).update((out_pos + k2) as int, byte);
                    lemma_post_content(c.p, &hs2, heap, id@, s2);
                    lemma_post_trans(c.p, &h0, &hs2, heap);
                    assert(heap.objs().subrange(0, id@) =~= hs2.objs().subrange(0, id@));
                    assert(heap.objs()[b.c.id()] == hs2.objs()[b.c.id()]);
                    assert(tt[out_pos + k2] == bytes@[k2 as int]);
                }
                k2 += 1;
            }
            proof {
                assert(tt.subrange(out_pos + enc_len, tt.len() as int) =~= (cb + rest).subrange(enc_len as int, (cb + rest).len() as int));
                assert((cb + rest).subrange(enc_len as int, (cb + rest).len() as int) =~= rest);
            }
            out_pos += enc_len;
            i += step;
        }
        proof { assert(utf16_decode_from(s, i as int) =~= Seq::<int>::empty()); }
        if out_pos != u8_len {
            return fail_post(c.p, Ghost(h0), heap, ROOT_INVALID_ARGUMENT);
        }
    }
    proof {
        assert(content(heap.objs()[id@]) =~= tt);
        lemma_new_res(&h0, heap, w, id@);
        lemma_string_result(c.p, &h0, heap, id@, tt);
    }
    (PrimOutcome::Success(w), Ghost(Value::Obj(id@ as usize)))
}

/// The blob family of the dispatch table.
#[inline(always)]
pub fn dispatch(i: usize, a: &Args, heap: &mut Heap, c: &Ctx) -> (r: (PrimOutcome, Ghost<Value>))
    requires heap_inv(c.p, old(heap)), args_rel(a, old(heap)),
    ensures prim_post(c.p, old(heap), final(heap), r.0, r.1@), contract(c.p, i as int, a, old(heap), final(heap), r.0, r.1@),
        never_falls_back_blobs(i as int, a.n as int) <==> completes_in_rust(r.0),
{
    let n = a.n;
    match i {
        ix::BYTE_ARRAY_IS_RAW_BYTES if n == 1 => byte_array_info(false, a, heap, c),
        ix::BYTE_ARRAY_LENGTH if n == 1 => byte_array_info(true, a, heap, c),
        ix::STRING_LENGTH if n == 1 => string_length(a, heap, c),
        ix::STRING_HASH_CODE if n == 1 => string_hash_code(a, heap, c),
        ix::BLOB_HASH_CODE if n == 1 => blob_hash_code(a, heap, c),
        ix::STRING_RUNE_COUNT if n == 1 => string_rune_count(a, heap, c),
        ix::CONCAT_STRINGS if n == 1 => concat_strings(a, heap, c),
        ix::BYTE_ARRAY_AT if n == 2 => byte_array_at(a, heap, c),
        ix::BYTE_ARRAY_NEW if n == 2 => byte_array_new(a, heap, c),
        ix::STRING_AT if n == 2 => string_at(false, a, heap, c),
        ix::STRING_RAW_AT if n == 2 => string_at(true, a, heap, c),
        ix::BLOB_EQUALS if n == 2 => blob_equals(a, heap, c),
        ix::STRING_COMPARE if n == 2 => string_compare(a, heap, c),
        ix::STRING_ADD if n == 2 => string_add(a, heap, c),
        ix::JSON_SKIP_WHITESPACE if n == 2 => json_skip_whitespace(a, heap, c),
        ix::HASH_SIMPLE_JSON_STRING if n == 2 => hash_simple_json_string(a, heap, c),
        ix::SIZE_OF_JSON_NUMBER if n == 2 => size_of_json_number(a, heap, c),
        ix::BYTE_ARRAY_AT_PUT if n == 3 => byte_array_at_put(a, heap, c),
        ix::STRING_SLICE if n == 3 => string_slice(a, heap, c),
        ix::COMPARE_SIMPLE_JSON_STRING if n == 3 => compare_simple_json_string(a, heap, c),
        ix::BLOB_INDEX_OF if n == 4 => blob_index_of(a, heap, c),
        ix::BYTE_ARRAY_REPLACE if n == 5 => byte_array_replace(a, heap, c),
        ix::STRING_WRITE_TO_BYTE_ARRAY if n == 5 => string_write_to_byte_array(a, heap, c),
        ix::READ_INT_BIG_ENDIAN if n == 4 => read_endian(true, true, a, heap, c),
        ix::READ_UINT_BIG_ENDIAN if n == 4 => read_endian(false, true, a, heap, c),
        ix::READ_INT_LITTLE_ENDIAN if n == 4 => read_endian(true, false, a, heap, c),
        ix::READ_UINT_LITTLE_ENDIAN if n == 4 => read_endian(false, false, a, heap, c),
        ix::PUT_UINT_BIG_ENDIAN if n == 5 => put_endian(true, a, heap, c),
        ix::PUT_UINT_LITTLE_ENDIAN if n == 5 => put_endian(false, a, heap, c),
        ix::PUT_FLOAT_64_LITTLE_ENDIAN if n == 4 => put_float(true, a, heap, c),
        ix::PUT_FLOAT_32_LITTLE_ENDIAN if n == 4 => put_float(false, a, heap, c),
        ix::INT_VECTOR_EQUALS if n == 2 => int_vector_equals(a, heap, c),
        ix::STRING_FROM_RUNE if n == 1 => string_from_rune(a, heap, c),
        ix::INT64_TO_STRING if n == 2 => int64_to_string(a, heap, c),
        ix::UINT64_TO_STRING if n == 1 => uint64_to_string(a, heap, c),
        ix::PRINTF_STYLE_INT64_TO_STRING if n == 2 => printf_style_int64_to_string(a, heap, c),
        ix::SMI_TO_STRING_BASE_10 if n == 1 => smi_to_string_base_10(a, heap, c),
        ix::INT_PARSE if n == 4 => int_parse(a, heap, c),
        ix::CRC if n == 6 => crc(a, heap, c),
        ix::BYTE_ARRAY_IS_VALID_STRING_CONTENT if n == 3 => byte_array_is_valid_string_content(a, heap, c),
        ix::BYTE_ARRAY_CONVERT_TO_STRING if n == 3 => byte_array_convert_to_string(a, heap, c),
        ix::STRING_TO_UTF_16 if n == 1 => string_to_utf_16(a, heap, c),
        ix::UTF_16_TO_STRING if n == 1 => utf_16_to_string(a, heap, c),
        _ => (PrimOutcome::NotPorted, Ghost(Value::Smi(0))),
    }
}

} // verus!
