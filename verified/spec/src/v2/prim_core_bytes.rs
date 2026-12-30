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

//! Contracts of the primitives that copy bytes into a mutable blob or read
//! and write integers and floats at a byte offset (src/primitive_core.cc):
//! `byte_array_replace`, `string_write_to_byte_array`,
//! `read_(u)int_big/little_endian`, `put_uint_big/little_endian`,
//! `put_float_64/32_little_endian`. Each states the error set in the order
//! in which `ARGS` decodes the arguments and, on success, every byte of
//! the destination afterwards (`write_bytes`: only the bytes written
//! change; a copy reads its source before writing, so overlapping source
//! and destination are a memmove) resp. the integer the bytes denote.
//! Destinations are mutable blobs (`prim_core_blob::mut_dest`, `mut_dest_outcome`).

use vstd::prelude::*;
use crate::types::*;
use crate::v2::types::*;
use crate::v2::prim::*;
use crate::v2::prim_core::*;
use crate::v2::prim_core_blob::*;

verus! {

pub spec const I_PUT_UINT_BIG_ENDIAN: int = 43;
pub spec const I_READ_INT_BIG_ENDIAN: int = 44;
pub spec const I_READ_UINT_BIG_ENDIAN: int = 45;
pub spec const I_PUT_UINT_LITTLE_ENDIAN: int = 46;
pub spec const I_READ_INT_LITTLE_ENDIAN: int = 47;
pub spec const I_READ_UINT_LITTLE_ENDIAN: int = 48;
pub spec const I_PUT_FLOAT_64_LITTLE_ENDIAN: int = 49;
pub spec const I_PUT_FLOAT_32_LITTLE_ENDIAN: int = 50;
pub spec const I_BYTE_ARRAY_REPLACE: int = 124;
pub spec const I_STRING_WRITE_TO_BYTE_ARRAY: int = 130;

pub spec const R_WRONG_BYTES_TYPE: int = 31;

// ---------------------------------------------------------------------------
// Bytes of integers.

/// Byte `k` (`k < 8`, 0 the least significant) of the 64-bit pattern `x`.
pub open spec fn byte_of(x: u64, k: int) -> u8 {
    ((x >> ((8 * k) as u64)) & 0xff) as u8
}

/// The `n` least significant bytes of `x`, least significant first.
pub open spec fn le_bytes(x: u64, n: nat) -> Seq<u8> {
    Seq::new(n, |k: int| byte_of(x, k))
}

/// The `n` least significant bytes of `x`, most significant first.
pub open spec fn be_bytes(x: u64, n: nat) -> Seq<u8> {
    Seq::new(n, |k: int| byte_of(x, n - 1 - k))
}

pub open spec fn pow256(n: nat) -> nat
    decreases n,
{
    if n == 0 { 1 } else { 256 * pow256((n - 1) as nat) }
}

/// The unsigned number the bytes `m` denote, most significant first.
pub open spec fn be_nat(m: Seq<u8>) -> nat
    decreases m.len(),
{
    if m.len() == 0 { 0 } else { be_nat(m.drop_last()) * 256 + m.last() as nat }
}

/// The bytes `b` most significant first: as they are for big endian,
/// reversed for little endian.
pub open spec fn msb_first(b: Seq<u8>, big: bool) -> Seq<u8> {
    if big { b } else { Seq::new(b.len(), |i: int| b[b.len() - 1 - i]) }
}

/// The integer `read_(u)int_*_endian` returns for the bytes `b` (at most
/// 8): signed, the two's complement of `8 * b.len()` bits; unsigned, the
/// number they denote, where an 8-byte number of 2^63 or more is the int64
/// with the same bits (C++ `Primitive::integer(uint64)`).
pub open spec fn read_value(b: Seq<u8>, signed: bool, big: bool) -> int {
    let m = msb_first(b, big);
    let u = be_nat(m) as int;
    if signed && m.len() > 0 && m[0] >= 0x80 { u - pow256(m.len()) }
    else if u >= 0x8000_0000_0000_0000 { u - 0x1_0000_0000_0000_0000 }
    else { u }
}

// ---------------------------------------------------------------------------
// Reading.

/// `read_(u)int_big/little_endian(unused, source, width, offset)` after
/// the source's bytes `s`: an `int` width (`int32_error`), a smi offset
/// (else WRONG_OBJECT_TYPE); `0 <= offset`, `0 <= width <= 8` (signed:
/// `1 <=`), `offset + width <= s.len()` (else OUT_OF_BOUNDS); the integer
/// the bytes `offset..offset+width` denote.
pub open spec fn read_tail(p: Program2, args: Seq<Value>, h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    s: Seq<u8>, signed: bool, big: bool) -> bool
{
    match int32_val(args[2]) {
        None => fails(p, h, h2, r, int32_error(h, args[2])),
        Some(width) => match smi_val(args[3]) {
            None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
            Some(offset) => if !(0 <= offset && 0 <= width <= 8 && offset + width <= s.len()) || (signed && width == 0) {
                fails(p, h, h2, r, R_OUT_OF_BOUNDS)
            } else {
                raw_integer_result(p, h, h2, r,
                    read_value(s.subrange(offset as int, offset + width), signed, big) as i64)
            },
        },
    }
}

/// The source is a blob (else WRONG_BYTES_TYPE); one outside the model
/// (`blob_bytes` is `None`: an opaque byte array, which may decode to the
/// empty blob) fails so or behaves as the empty blob.
pub open spec fn read_endian_contract(p: Program2, index: int, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    let signed = index == I_READ_INT_BIG_ENDIAN || index == I_READ_INT_LITTLE_ENDIAN;
    let big = index == I_READ_INT_BIG_ENDIAN || index == I_READ_UINT_BIG_ENDIAN;
    args.len() == 4 ==> match blob_bytes(p, h, args[1], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(s) => read_tail(p, args, h, h2, r, s, signed, big),
        None => fails(p, h, h2, r, R_WRONG_BYTES_TYPE)
            || (blob_maybe_opaque(p, h, args[1], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && read_tail(p, args, h, h2, r, Seq::empty(), signed, big)),
    }
}

// ---------------------------------------------------------------------------
// Writing integers and floats.

/// `put_uint_big/little_endian(unused, dest, width, offset, value)` after
/// decoding the destination (heap `h1`, the bytes `s..s+l` of the byte
/// array `id`): an `int` width (`int32_error`), a smi offset, an `int64`
/// value (else WRONG_OBJECT_TYPE); `0 <= offset`, `0 <= width <= 8`
/// (little endian: `1 <=`), `offset + width <= l` (else OUT_OF_BOUNDS);
/// the `width` least significant bytes of the value's two's complement at
/// `offset`, in the byte order; null.
pub open spec fn put_uint_rest(p: Program2, args: Seq<Value>, h1: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    id: int, s: int, l: int, big: bool) -> bool
{
    match int32_val(args[2]) {
        None => fails(p, h1, h2, r, int32_error(h1, args[2])),
        Some(width) => match smi_val(args[3]) {
            None => fails(p, h1, h2, r, R_WRONG_OBJECT_TYPE),
            Some(offset) => match int_val(h1, args[4]) {
                None => fails(p, h1, h2, r, R_WRONG_OBJECT_TYPE),
                Some(value) => if !(0 <= offset && 0 <= width <= 8 && offset + width <= l) || (!big && width == 0) {
                    fails(p, h1, h2, r, R_OUT_OF_BOUNDS)
                } else {
                    h2 == write_bytes(h1, id, s + offset,
                        if big { be_bytes(value as u64, width as nat) } else { le_bytes(value as u64, width as nat) })
                    && r == PrimRet::Success(p.roots[crate::spec_common::NULL_ROOT])
                },
            },
        },
    }
}

/// `put_float_64/32_little_endian(unused, dest, offset, value)` after
/// decoding the destination: a smi offset, a float value (else
/// WRONG_OBJECT_TYPE); `0 <= offset`, `offset + 8 (4) <= l` (else
/// OUT_OF_BOUNDS); the value's binary64 bits, resp. its rounding to
/// binary32 (`narrowing_result`: for a NaN some binary32 NaN), little
/// endian at `offset`; null.
pub open spec fn put_float_rest(p: Program2, args: Seq<Value>, h1: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    id: int, s: int, l: int, f64: bool) -> bool
{
    match smi_val(args[2]) {
        None => fails(p, h1, h2, r, R_WRONG_OBJECT_TYPE),
        Some(offset) => match double_val(h1, args[3]) {
            None => fails(p, h1, h2, r, R_WRONG_OBJECT_TYPE),
            Some(bits) => if !(0 <= offset && offset + (if f64 { 8int } else { 4int }) <= l) {
                fails(p, h1, h2, r, R_OUT_OF_BOUNDS)
            } else if f64 {
                h2 == write_bytes(h1, id, s + offset, le_bytes(bits, 8))
                && r == PrimRet::Success(p.roots[crate::spec_common::NULL_ROOT])
            } else {
                exists|raw: u32| #[trigger] narrowing_result(bits, raw)
                    && h2 == write_bytes(h1, id, s + offset, le_bytes(raw as u64, 4))
                    && r == PrimRet::Success(p.roots[crate::spec_common::NULL_ROOT])
            },
        },
    }
}

// ---------------------------------------------------------------------------
// Copying bytes.

/// `byte_array_replace` after the index and the source's bytes `src`:
/// `int` bounds `from`, `to` (`int32_error`); `0 <= index`, `0 <= from <=
/// to <= src.len()`, `index + (to - from) <= l` (else OUT_OF_BOUNDS); the
/// bytes `src[from..to]` at `index` (memmove: `src` is read before the
/// write); null.
pub open spec fn replace_tail(p: Program2, args: Seq<Value>, h1: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    id: int, s: int, l: int, index: i64, src: Seq<u8>) -> bool
{
    match int32_val(args[3]) {
        None => fails(p, h1, h2, r, int32_error(h1, args[3])),
        Some(from) => match int32_val(args[4]) {
            None => fails(p, h1, h2, r, int32_error(h1, args[4])),
            Some(to) => if index < 0 || from < 0 || to < 0 || to > src.len() || to < from || index + (to - from) > l {
                fails(p, h1, h2, r, R_OUT_OF_BOUNDS)
            } else {
                h2 == write_bytes(h1, id, s + index, src.subrange(from as int, to as int))
                && r == PrimRet::Success(p.roots[crate::spec_common::NULL_ROOT])
            },
        },
    }
}

/// `byte_array_replace(receiver, index, source, from, to)` after decoding
/// the receiver: an `int` index (`int32_error`); the source a blob (else
/// WRONG_BYTES_TYPE; one outside the model fails so or is the empty blob),
/// decoded after the receiver as `ARGS` does.
pub open spec fn replace_rest(p: Program2, args: Seq<Value>, h1: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    id: int, s: int, l: int) -> bool
{
    match int32_val(args[1]) {
        None => fails(p, h1, h2, r, int32_error(h1, args[1])),
        Some(index) => match blob_bytes(p, h1, args[2], BLOB_STRINGS_OR_BYTE_ARRAYS) {
            Some(src) => replace_tail(p, args, h1, h2, r, id, s, l, index, src),
            None => fails(p, h1, h2, r, R_WRONG_BYTES_TYPE)
                || (blob_maybe_opaque(p, h1, args[2], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                    && replace_tail(p, args, h1, h2, r, id, s, l, index, Seq::empty())),
        },
    }
}

/// `string_write_to_byte_array` after the source's bytes `src`: smi
/// `from`, `to`, `dest_index` (else WRONG_OBJECT_TYPE); `to == from`: the
/// destination, nothing written; else `0 <= from <= to <= src.len()`,
/// `0 <= dest_index`, `to - from <= l - dest_index` (else OUT_OF_BOUNDS);
/// the bytes `src[from..to]` at `dest_index` (memmove); the destination.
pub open spec fn string_write_tail(p: Program2, args: Seq<Value>, h1: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    id: int, s: int, l: int, src: Seq<u8>) -> bool
{
    match (smi_val(args[2]), smi_val(args[3]), smi_val(args[4])) {
        (Some(from), Some(to), Some(di)) =>
            if to == from { h2 == h1 && r == PrimRet::Success(args[1]) }
            else if from < 0 || to > src.len() || from > to || di < 0 || to - from > l - di {
                fails(p, h1, h2, r, R_OUT_OF_BOUNDS)
            } else {
                h2 == write_bytes(h1, id, s + di, src.subrange(from as int, to as int))
                && r == PrimRet::Success(args[1])
            },
        _ => fails(p, h1, h2, r, R_WRONG_OBJECT_TYPE),
    }
}

/// After decoding the destination: the source's bytes as decoded in the
/// heap `h1` after the destination's decoding. That is `h` for a
/// destination of the model; after an unsharing, C++ reads the source
/// before it (`ARGS` order), and the bytes are the same whenever the
/// source decodes in both heaps (not stated here).
pub open spec fn string_write_rest(p: Program2, args: Seq<Value>, h1: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    id: int, s: int, l: int) -> bool
{
    match blob_bytes(p, h1, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(src) => string_write_tail(p, args, h1, h2, r, id, s, l, src),
        None => fails(p, h1, h2, r, R_WRONG_BYTES_TYPE)
            || (blob_maybe_opaque(p, h1, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && string_write_tail(p, args, h1, h2, r, id, s, l, Seq::empty())),
    }
}

/// `string_write_to_byte_array(source, dest, from, to, dest_index)`: the
/// source a blob (decoded first: else WRONG_BYTES_TYPE, nothing changed;
/// one that may be a blob outside the model, `blob_maybe_opaque`: that, or
/// it decodes to the empty blob), then the destination, then the rest.
pub open spec fn string_write_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 5 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(_) => mut_dest_outcome(p, I_STRING_WRITE_TO_BYTE_ARRAY, args, h, h2, r, args[1], args[1]),
        None => fails(p, h, h2, r, R_WRONG_BYTES_TYPE)
            || (blob_maybe_opaque(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && mut_dest_outcome(p, I_STRING_WRITE_TO_BYTE_ARRAY, args, h, h2, r, args[1], args[1])),
    }
}

// ---------------------------------------------------------------------------
// Destinations.

/// What primitive `index` does after decoding its destination: on the heap
/// `h1` after the decoding, writing into the bytes `s..s+l` of the byte
/// array `id`.
pub open spec fn dest_rest(p: Program2, index: int, args: Seq<Value>, h1: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    id: int, s: int, l: int) -> bool
{
    if index == I_BYTE_ARRAY_REPLACE { replace_rest(p, args, h1, h2, r, id, s, l) }
    else if index == I_STRING_WRITE_TO_BYTE_ARRAY { string_write_rest(p, args, h1, h2, r, id, s, l) }
    else if index == I_PUT_UINT_BIG_ENDIAN || index == I_PUT_UINT_LITTLE_ENDIAN {
        put_uint_rest(p, args, h1, h2, r, id, s, l, index == I_PUT_UINT_BIG_ENDIAN)
    }
    else { put_float_rest(p, args, h1, h2, r, id, s, l, index == I_PUT_FLOAT_64_LITTLE_ENDIAN) }
}

/// The outcome of primitive `index`, which decodes the mutable blob `dest`
/// (`ARGS(.., MutableBlob, ..)`) and then behaves as `dest_rest` on the
/// heap after the decoding: exactly so for a destination of the model
/// (`MutDest::View`, the heap unchanged by the decoding) and after an
/// unsharing (`MutDest::Unshare`; or OutOfMemory with the heap unchanged);
/// a failed decoding changes nothing; for an opaque destination the heap is
/// unchanged and the result is a failure or `opaque_value` (what the
/// primitive returns for the empty blob). `MutDest::Other`: not stated.
pub open spec fn mut_dest_outcome(p: Program2, index: int, args: Seq<Value>, h: Seq<HeapObj>, h2: Seq<HeapObj>,
    r: PrimRet, dest: Value, opaque_value: Value) -> bool
{
    match mut_dest(p, h, dest) {
        MutDest::Fail(k) => fails(p, h, h2, r, k),
        MutDest::View(id, s, l) => dest_rest(p, index, args, h, h2, r, id, s, l),
        MutDest::Unshare(w, b, ok, s, l) =>
            (h2 == h && r == PrimRet::OutOfMemory(p.roots[ROOT_ALLOCATION_FAILED]))
            || exists|h1: Seq<HeapObj>| #[trigger] unshared(p, h, h1, w, b)
                && (if ok { dest_rest(p, index, args, h1, h2, r, h.len() as int, s, l) }
                    else { fails(p, h1, h2, r, R_WRONG_OBJECT_TYPE) }),
        MutDest::Opaque => h2 == h && (r is Failure || r == PrimRet::Success(opaque_value)),
        MutDest::Other => true,
    }
}

// ---------------------------------------------------------------------------
// The family.

pub open spec fn is_bytes_index(index: int) -> bool {
    (I_PUT_UINT_BIG_ENDIAN <= index <= I_PUT_FLOAT_32_LITTLE_ENDIAN)
        || index == I_BYTE_ARRAY_REPLACE || index == I_STRING_WRITE_TO_BYTE_ARRAY
}

/// Opaque: the dispatch tables need only its name (each primitive reveals it).
#[verifier::opaque]
pub open spec fn bytes_family_contract(p: Program2, index: int, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    if index == I_STRING_WRITE_TO_BYTE_ARRAY { string_write_contract(p, args, h, h2, r) }
    else if index == I_BYTE_ARRAY_REPLACE {
        args.len() == 5 ==> mut_dest_outcome(p, index, args, h, h2, r, args[0], p.roots[crate::spec_common::NULL_ROOT])
    }
    else if index == I_PUT_UINT_BIG_ENDIAN || index == I_PUT_UINT_LITTLE_ENDIAN {
        args.len() == 5 ==> mut_dest_outcome(p, index, args, h, h2, r, args[1], p.roots[crate::spec_common::NULL_ROOT])
    }
    else if index == I_PUT_FLOAT_64_LITTLE_ENDIAN || index == I_PUT_FLOAT_32_LITTLE_ENDIAN {
        args.len() == 4 ==> mut_dest_outcome(p, index, args, h, h2, r, args[1], p.roots[crate::spec_common::NULL_ROOT])
    }
    else { read_endian_contract(p, index, args, h, h2, r) }
}

} // verus!
