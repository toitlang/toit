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

//! Contracts of core primitives that read their arguments and answer a
//! smi or a boolean without allocating (src/primitive_core.cc):
//! `byte_array_length`, `byte_array_is_raw_bytes`, `blob_equals`,
//! `string_compare`, `blob_index_of`, `string_rune_count`,
//! `string_hash_code`, `int_vector_equals` and the JSON helpers
//! `size_of_json_number`, `compare_simple_json_string`,
//! `json_skip_whitespace`, `hash_simple_json_string`; and of the two list
//! primitives `list_add` and `rebuild_hash_index`. Each states the exact
//! result, the error set in the order in which `ARGS` decodes the
//! arguments, and which objects change (none, for the readers).
//!
//! A `Blob` argument (`_A_T_Blob`) that the model has no bytes for
//! (`blob_bytes` is `None`) is either no blob (the primitive fails with
//! WRONG_BYTES_TYPE) or the empty blob of a byte array outside the model (a
//! byte array a transferring send neutered): then the primitive answers as
//! for no bytes. The contracts state exactly this disjunction; the second
//! alternative only where the argument may be such a byte array
//! (`blob_maybe_opaque`).

use vstd::prelude::*;
use crate::types::*;
use crate::v2::types::*;
use crate::v2::prim::*;
use crate::v2::prim_core::*;
use crate::v2::prim_core_blob::*;

verus! {

pub spec const I_LIST_ADD: int = 19;
pub spec const I_BLOB_EQUALS: int = 33;
pub spec const I_STRING_COMPARE: int = 34;
pub spec const I_STRING_RUNE_COUNT: int = 35;
pub spec const I_INT_VECTOR_EQUALS: int = 41;
pub spec const I_STRING_HASH_CODE: int = 76;
pub spec const I_HASH_SIMPLE_JSON_STRING: int = 78;
pub spec const I_COMPARE_SIMPLE_JSON_STRING: int = 79;
pub spec const I_SIZE_OF_JSON_NUMBER: int = 80;
pub spec const I_JSON_SKIP_WHITESPACE: int = 81;
pub spec const I_BYTE_ARRAY_IS_RAW_BYTES: int = 118;
pub spec const I_READ_BYTE_ARRAY_LENGTH: int = 119;
pub spec const I_BLOB_INDEX_OF: int = 127;
pub spec const I_REBUILD_HASH_INDEX: int = 161;

/// WRONG_BYTES_TYPE, the error of a `Blob` argument that is none.
pub spec const R_NOT_BLOB: int = 31;

/// The class tag of byte arrays (`TypeTag::BYTE_ARRAY_TAG`).
pub spec const BYTE_ARRAY_CLASS_TAG: u16 = 5;

/// The heap is unchanged and the primitive answers `v`.
pub open spec fn answers(h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet, v: Value) -> bool {
    h2 == h && r == PrimRet::Success(v)
}

/// A smi answer `n`, or OUT_OF_RANGE where `n` is no smi (the C++ makes it
/// one unchecked; no blob is that long).
pub open spec fn answers_smi(p: Program2, h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet, n: int) -> bool {
    if i64::MIN <= n <= i64::MAX && smi_in(n as i64) { answers(h, h2, r, Value::Smi(n as i64)) }
    else { fails(p, h, h2, r, R_OUT_OF_RANGE) }
}

// ---------------------------------------------------------------------------
// Byte arrays.

/// The bytes of a byte array of the model (`Body::Bytes`).
pub open spec fn model_bytes(h: Seq<HeapObj>, v: Value) -> Option<Seq<u8>> {
    match v {
        Value::Obj(id) => if (id as int) < h.len() && h[id as int].body is Bytes {
            Some(h[id as int].body->Bytes_0)
        } else { None },
        _ => None,
    }
}

/// `v` is an object of a class with the byte-array tag (`is_byte_array`):
/// a byte array of the model, or one the model treats as opaque (TRUSTED.md
/// V5: a resource proxy, a neutered or a mapped-file byte array).
pub open spec fn byte_array_tagged(p: Program2, h: Seq<HeapObj>, v: Value) -> bool {
    match v {
        Value::Obj(id) => (id as int) < h.len() && (h[id as int].class_id as int) < p.class_bits.len()
            && p.class_bits[h[id as int].class_id as int] & 0xf == BYTE_ARRAY_CLASS_TAG,
        _ => false,
    }
}

/// `byte_array_length`: the byte count of a byte array of the model; for an
/// opaque byte array (whose tag and length words the model does not have)
/// a non-negative smi, OUT_OF_RANGE or WRONG_OBJECT_TYPE (a resource
/// proxy); anything else fails with WRONG_OBJECT_TYPE. No slices: the
/// argument is a `ByteArray`.
pub open spec fn byte_array_length_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 1 ==> match model_bytes(h, args[0]) {
        Some(b) => answers_smi(p, h, h2, r, b.len() as int),
        None => if byte_array_tagged(p, h, args[0]) {
            h2 == h && match r {
                PrimRet::Success(Value::Smi(n)) => 0 <= n,
                PrimRet::Failure(e) => e == p.roots[R_OUT_OF_RANGE] || e == p.roots[R_WRONG_OBJECT_TYPE],
                _ => false,
            }
        } else { fails(p, h, h2, r, R_WRONG_OBJECT_TYPE) },
    }
}

/// `byte_array_is_raw_bytes`: true for a byte array of the model (internal,
/// or external with the raw-bytes tag); a boolean for an opaque one;
/// anything else fails with WRONG_OBJECT_TYPE.
pub open spec fn byte_array_is_raw_bytes_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 1 ==> if model_bytes(h, args[0]) is Some {
        answers(h, h2, r, bool_val(p, true))
    } else if byte_array_tagged(p, h, args[0]) {
        answers(h, h2, r, bool_val(p, true)) || answers(h, h2, r, bool_val(p, false))
    } else { fails(p, h, h2, r, R_WRONG_OBJECT_TYPE) }
}

// ---------------------------------------------------------------------------
// Comparisons.

/// `blob_equals` once the receiver's bytes are `x`.
pub open spec fn blob_equals_with(p: Program2, args: Seq<Value>, h: Seq<HeapObj>, h2: Seq<HeapObj>,
    r: PrimRet, x: Seq<u8>) -> bool
{
    match blob_bytes(p, h, args[1], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(y) => answers(h, h2, r, bool_val(p, x == y)),
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE)
            || (blob_maybe_opaque(p, h, args[1], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && answers(h, h2, r, bool_val(p, x.len() == 0))),
    }
}

/// `blob_equals(receiver, other)`: whether the bytes of the two blobs
/// (strings, byte arrays, slices) are equal; WRONG_OBJECT_TYPE for one that
/// is no blob (the receiver first).
pub open spec fn blob_equals_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(x) => blob_equals_with(p, args, h, h2, r, x),
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE)
            || (blob_maybe_opaque(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && blob_equals_with(p, args, h, h2, r, Seq::empty())),
    }
}

/// The lexicographic comparison of `a` and `b` from index `i` on (both
/// equal before it): -1, 0 or 1 (`String::compare`: `memcmp` of the common
/// length, then the shorter is smaller).
pub open spec fn lex_compare_from(a: Seq<u8>, b: Seq<u8>, i: int) -> int
    decreases a.len() - i,
{
    if i < 0 || i >= a.len() || i >= b.len() {
        if a.len() == b.len() { 0 } else if a.len() < b.len() { -1 } else { 1 }
    } else if a[i] < b[i] { -1 }
    else if a[i] > b[i] { 1 }
    else { lex_compare_from(a, b, i + 1) }
}

pub open spec fn lex_compare(a: Seq<u8>, b: Seq<u8>) -> int {
    lex_compare_from(a, b, 0)
}

/// `string_compare(receiver, other)`: 0 for the same object (whatever it
/// is), else the lexicographic comparison of the bytes of two strings or
/// string slices; WRONG_OBJECT_TYPE for any other argument.
pub open spec fn string_compare_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> if args[0] == args[1] { answers(h, h2, r, Value::Smi(0)) }
    else { match (blob_bytes(p, h, args[0], BLOB_STRINGS_ONLY), blob_bytes(p, h, args[1], BLOB_STRINGS_ONLY)) {
        (Some(x), Some(y)) => answers(h, h2, r, Value::Smi(lex_compare(x, y) as i64)),
        _ => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
    } }
}

// ---------------------------------------------------------------------------
// Searching and counting.

/// The first index in `[i, to)` holding `x`, or -1.
pub open spec fn first_index_of(s: Seq<u8>, x: u8, i: int, to: int) -> int
    decreases to - i,
{
    if i >= to { -1 } else if s[i] == x { i } else { first_index_of(s, x, i + 1, to) }
}

/// `blob_index_of` once the blob's bytes are `s`.
pub open spec fn blob_index_of_with(p: Program2, args: Seq<Value>, h: Seq<HeapObj>, h2: Seq<HeapObj>,
    r: PrimRet, s: Seq<u8>) -> bool
{
    match int32_val(args[1]) {
        None => fails(p, h, h2, r, int32_error(h, args[1])),
        Some(x) => match (smi_val(args[2]), smi_val(args[3])) {
            (Some(from), Some(to)) => if !(0 <= from <= to <= s.len()) { fails(p, h, h2, r, R_OUT_OF_BOUNDS) }
                else { answers(h, h2, r, Value::Smi(first_index_of(s, (x & 0xff) as u8, from as int, to as int) as i64)) },
            _ => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
        },
    }
}

/// `blob_index_of(bytes, byte, from, to)`: the first index in `[from, to)`
/// whose byte is the low byte of `byte`, or -1; OUT_OF_BOUNDS unless
/// `0 <= from <= to <= length`.
pub open spec fn blob_index_of_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 4 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(s) => blob_index_of_with(p, args, h, h2, r, s),
        None => fails(p, h, h2, r, R_NOT_BLOB)
            || (blob_maybe_opaque(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && blob_index_of_with(p, args, h, h2, r, Seq::empty())),
    }
}

/// A UTF-8 continuation byte (0x80..0xbf).
pub open spec fn is_continuation(c: u8) -> bool {
    0x80 <= c <= 0xbf
}

/// The bytes of `s` that are not UTF-8 continuation bytes: the runes of
/// valid UTF-8.
pub open spec fn rune_count(s: Seq<u8>) -> nat
    decreases s.len(),
{
    if s.len() == 0 { 0 }
    else { rune_count(s.drop_last()) + if is_continuation(s.last()) { 0nat } else { 1nat } }
}

/// `string_rune_count(bytes)`: `rune_count` of the blob's bytes.
pub open spec fn string_rune_count_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 1 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(s) => answers_smi(p, h, h2, r, rune_count(s) as int),
        None => fails(p, h, h2, r, R_NOT_BLOB)
            || (blob_maybe_opaque(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && answers(h, h2, r, Value::Smi(0))),
    }
}

// ---------------------------------------------------------------------------
// Hashes.

/// `string_hash_code(receiver)` of a string: a 16-bit hash code other than
/// NO_HASH_CODE. The string's cached hash code (`String::_raw_hash_code`,
/// which the port returns when set and otherwise computes as
/// `prim_core_string::string_hash` of the bytes and caches) is not in the model, so which
/// one is not stated. WRONG_OBJECT_TYPE for anything but a string (no
/// slices). The heap of the model does not change.
pub open spec fn string_hash_code_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 1 ==> match args[0] {
        Value::Obj(id) => if (id as int) < h.len() && h[id as int].body is Str {
            h2 == h && match r {
                PrimRet::Success(Value::Smi(n)) => 0 <= n < 0xffff,
                _ => false,
            }
        } else { fails(p, h, h2, r, R_WRONG_OBJECT_TYPE) },
        _ => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
    }
}

// ---------------------------------------------------------------------------
// int_vector_equals.

/// Byte `i` (0 least significant) of `x`.
pub open spec fn byte_at(x: i64, i: u64) -> u64 {
    ((x as u64) >> ((8 * i) as u64)) & 0xff
}

/// Bit `i` (`i < k`) set iff byte `i` of `x` and `y` are equal.
pub open spec fn byte_eq_mask(x: i64, y: i64, k: u64) -> u64
    decreases k,
{
    if k == 0 { 0 } else {
        let m = byte_eq_mask(x, y, (k - 1) as u64);
        if byte_at(x, (k - 1) as u64) == byte_at(y, (k - 1) as u64) { m | (1u64 << ((k - 1) as u64)) } else { m }
    }
}

/// `int_vector_equals(x, y)` of two integers: `byte_eq_mask` of their
/// eight bytes; WRONG_OBJECT_TYPE for another argument.
pub open spec fn int_vector_equals_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> match (int_val(h, args[0]), int_val(h, args[1])) {
        (Some(x), Some(y)) => answers(h, h2, r, Value::Smi(byte_eq_mask(x, y, 8) as i64)),
        _ => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
    }
}

// ---------------------------------------------------------------------------
// The JSON helpers (lib/encoding/json.toit).

/// A byte `size_of_json_number` takes as part of a number: its low five
/// bits in NUMBER_TABLE (0x3ff6820: the low bits of `+-.0-9Ee`, so also
/// other bytes with those low bits), and not '\r'.
pub open spec fn json_number_byte(c: u8) -> bool {
    (0x3ff6820u32 >> ((c & 0x1f) as u32)) & 1 != 0 && c != 0x0d
}

/// A byte that makes a number a float: its low five bits in FLOAT_TABLE
/// (0x4020: those of `.Ee`).
pub open spec fn json_float_byte(c: u8) -> bool {
    (0x4020u32 >> ((c & 0x1f) as u32)) & 1 != 0
}

/// The end of the number that starts at `i`: the first index `>= i` whose
/// byte is no `json_number_byte` (or the length).
pub open spec fn json_number_end(s: Seq<u8>, i: int) -> int
    decreases s.len() - i,
{
    if i < 0 || i >= s.len() || !json_number_byte(s[i]) { i } else { json_number_end(s, i + 1) }
}

/// Some byte in `[i, e)` is a `json_float_byte`.
pub open spec fn json_has_float_byte(s: Seq<u8>, i: int, e: int) -> bool
    decreases e - i,
{
    if e <= i { false } else { json_has_float_byte(s, i, e - 1) || json_float_byte(s[e - 1]) }
}

/// `size_of_json_number` once the blob's bytes are `s`.
pub open spec fn size_of_json_number_with(p: Program2, args: Seq<Value>, h: Seq<HeapObj>, h2: Seq<HeapObj>,
    r: PrimRet, s: Seq<u8>) -> bool
{
    match smi_val(args[1]) {
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
        Some(off) => if off < 0 || off >= s.len() - 1 { fails(p, h, h2, r, R_INVALID_ARGUMENT) } else {
            let e = json_number_end(s, off as int);
            if smi_in(e as i64) && e <= i64::MAX {
                answers(h, h2, r, Value::Smi(if json_has_float_byte(s, off as int, e) { -e } else { e } as i64))
            } else { fails(p, h, h2, r, R_OUT_OF_RANGE) }
        },
    }
}

/// `size_of_json_number(bytes, offset)`: the index at which the number at
/// `offset` ends (its length when `offset` is 0), negated for a float;
/// INVALID_ARGUMENT unless `0 <= offset < length - 1`.
pub open spec fn size_of_json_number_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(s) => size_of_json_number_with(p, args, h, h2, r, s),
        None => fails(p, h, h2, r, R_NOT_BLOB)
            || (blob_maybe_opaque(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && size_of_json_number_with(p, args, h, h2, r, Seq::empty())),
    }
}

/// The first index `>= i` holding a double quote, or the length.
pub open spec fn first_quote(s: Seq<u8>, i: int) -> int
    decreases s.len() - i,
{
    if i < 0 || i >= s.len() || s[i] == 0x22 { i } else { first_quote(s, i + 1) }
}

/// The bytes at `off` (`>= 0`) are exactly `t` followed by the first double
/// quote at or after `off`.
pub open spec fn json_string_matches(b: Seq<u8>, off: int, t: Seq<u8>) -> bool {
    &&& t.len() < b.len() - off
    &&& first_quote(b, off) == off + t.len()
    &&& b.subrange(off, off + t.len()) == t
}

/// `compare_simple_json_string` once the blob's bytes are `b`.
pub open spec fn compare_simple_json_string_with(p: Program2, args: Seq<Value>, h: Seq<HeapObj>,
    h2: Seq<HeapObj>, r: PrimRet, b: Seq<u8>) -> bool
{
    match smi_val(args[1]) {
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
        Some(off) => match blob_bytes(p, h, args[2], BLOB_STRINGS_ONLY) {
            None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
            Some(t) => if off < 0 { fails(p, h, h2, r, R_INVALID_ARGUMENT) }
                else { answers(h, h2, r, bool_val(p, json_string_matches(b, off as int, t))) },
        },
    }
}

/// `compare_simple_json_string(bytes, offset, string)`: whether the bytes at
/// `offset` are the string (or string slice) and then a closing quote, the
/// first quote at or after `offset`; INVALID_ARGUMENT for a negative offset
/// (after the arguments decode).
pub open spec fn compare_simple_json_string_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 3 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(b) => compare_simple_json_string_with(p, args, h, h2, r, b),
        None => fails(p, h, h2, r, R_NOT_BLOB)
            || (blob_maybe_opaque(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && compare_simple_json_string_with(p, args, h, h2, r, Seq::empty())),
    }
}

/// JSON whitespace: space, '\n', '\t', '\r'.
pub open spec fn json_whitespace(c: u8) -> bool {
    c == 0x20 || c == 0x0a || c == 0x09 || c == 0x0d
}

/// The first index `>= i` whose byte is no whitespace, or `max(i, length)`.
pub open spec fn json_skip_end(s: Seq<u8>, i: int) -> int
    decreases s.len() - i,
{
    if i < 0 || i >= s.len() || !json_whitespace(s[i]) { i } else { json_skip_end(s, i + 1) }
}

/// `json_skip_whitespace` once the blob's bytes are `s`.
pub open spec fn json_skip_whitespace_with(p: Program2, args: Seq<Value>, h: Seq<HeapObj>, h2: Seq<HeapObj>,
    r: PrimRet, s: Seq<u8>) -> bool
{
    match smi_val(args[1]) {
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
        Some(off) => if off < 0 { fails(p, h, h2, r, R_INVALID_ARGUMENT) }
            else { answers_smi(p, h, h2, r, json_skip_end(s, off as int)) },
    }
}

/// `json_skip_whitespace(bytes, offset)`: `json_skip_end` from `offset`;
/// INVALID_ARGUMENT for a negative offset.
pub open spec fn json_skip_whitespace_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(s) => json_skip_whitespace_with(p, args, h, h2, r, s),
        None => fails(p, h, h2, r, R_NOT_BLOB)
            || (blob_maybe_opaque(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && json_skip_whitespace_with(p, args, h, h2, r, Seq::empty())),
    }
}

/// The first index `>= i` holding a backslash or a double quote, or
/// `max(i, length)`.
pub open spec fn json_string_end(s: Seq<u8>, i: int) -> int
    decreases s.len() - i,
{
    if i < 0 || i >= s.len() || s[i] == 0x5c || s[i] == 0x22 { i } else { json_string_end(s, i + 1) }
}

/// The hash of the simple string at `off` (`>= 0`): `prim_core_string::string_hash` of
/// the bytes up to the first double quote, or -1 if a backslash comes
/// first or there is no quote.
pub open spec fn json_string_hash(s: Seq<u8>, off: int) -> int {
    let e = json_string_end(s, off);
    if e < s.len() && s[e] == 0x22 { crate::v2::prim_core_string::string_hash(s.subrange(off, e)) } else { -1 }
}

/// `hash_simple_json_string` once the blob's bytes are `s`.
pub open spec fn hash_simple_json_string_with(p: Program2, args: Seq<Value>, h: Seq<HeapObj>,
    h2: Seq<HeapObj>, r: PrimRet, s: Seq<u8>) -> bool
{
    match smi_val(args[1]) {
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
        Some(off) => if off < 0 { fails(p, h, h2, r, R_INVALID_ARGUMENT) }
            else { answers(h, h2, r, Value::Smi(json_string_hash(s, off as int) as i64)) },
    }
}

/// `hash_simple_json_string(bytes, offset)`: `json_string_hash` at
/// `offset`; INVALID_ARGUMENT for a negative offset.
pub open spec fn hash_simple_json_string_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(s) => hash_simple_json_string_with(p, args, h, h2, r, s),
        None => fails(p, h, h2, r, R_NOT_BLOB)
            || (blob_maybe_opaque(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && hash_simple_json_string_with(p, args, h, h2, r, Seq::empty())),
    }
}

// ---------------------------------------------------------------------------
// Lists.

/// The class tag of instances (`TypeTag::INSTANCE_TAG`).
pub spec const INSTANCE_CLASS_TAG: u16 = 2;

/// `v` is an object of a class with the instance tag (`is_instance`).
pub open spec fn instance_tagged(p: Program2, h: Seq<HeapObj>, v: Value) -> bool {
    match v {
        Value::Obj(id) => (id as int) < h.len() && (h[id as int].class_id as int) < p.class_bits.len()
            && p.class_bits[h[id as int].class_id as int] & 0xf == INSTANCE_CLASS_TAG,
        _ => false,
    }
}

/// The heap with field 1 (the size) of the list `lid` set to `n` and
/// element `j` of the array `aid` set to `v`.
pub open spec fn list_stored(h: Seq<HeapObj>, lid: int, n: i64, aid: int, j: int, v: Value) -> Seq<HeapObj> {
    h.update(lid, HeapObj { body: Body::Instance(h[lid].body->Instance_0.update(1, Value::Smi(n))), ..h[lid] })
        .update(aid, HeapObj { body: Body::Array(h[aid].body->Array_0.update(j, v)), ..h[aid] })
}

/// `list_add` of a mutable list (`h[lid]`, fields `f`: backing, size)
/// whose backing is no array (a large array, the C++ `fast_at`): it fails
/// with INVALID_ARGUMENT (the Toit code then grows the list), or stores the
/// value into an element of some mutable array (the arraylet; which one is
/// not stated) and increments the size.
pub open spec fn list_add_large(p: Program2, args: Seq<Value>, h: Seq<HeapObj>, h2: Seq<HeapObj>,
    r: PrimRet, lid: int, f: Seq<Value>) -> bool
{
    fails(p, h, h2, r, R_INVALID_ARGUMENT) || (r == PrimRet::Success(p.roots[crate::spec_common::NULL_ROOT])
        && match f[1] {
            Value::Smi(n) => 0 <= n && smi_in((n + 1) as i64) && exists|aid: int, j: int|
                0 <= aid < h.len() && aid != lid && h[aid].body is Array && !h[aid].ro
                && 0 <= j < h[aid].body->Array_0.len() && h2 == #[trigger] list_stored(h, lid, (n + 1) as i64, aid, j, args[1]),
            _ => false,
        })
}

/// `list_add(list, value)`: for a mutable instance of the list class with
/// an array backing that has room (`0 <= size < length`, the array not in
/// the program heap): stores the value at `size`, increments the size and
/// answers null. PERMISSION_DENIED for a list in the program heap;
/// INVALID_ARGUMENT for anything else (the Toit code handles it), except
/// for a backing that is no array (`list_add_large`).
pub open spec fn list_add_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> match args[0] {
        Value::Obj(l) => {
            let lid = l as int;
            if !instance_tagged(p, h, args[0]) { fails(p, h, h2, r, R_INVALID_ARGUMENT) }
            else if h[lid].ro { fails(p, h, h2, r, R_PERMISSION_DENIED) }
            else if h[lid].class_id != p.builtin[crate::spec_common::LIST_CLASS] || !(h[lid].body is Instance)
                || h[lid].body->Instance_0.len() < 2 { fails(p, h, h2, r, R_INVALID_ARGUMENT) }
            else {
                let f = h[lid].body->Instance_0;
                match array_val(h, f[0]) {
                    Some(e) => {
                        let aid = f[0]->Obj_0 as int;
                        match f[1] {
                            Value::Smi(n) => if 0 <= n < e.len() && !h[aid].ro {
                                h2 == list_stored(h, lid, (n + 1) as i64, aid, n as int, args[1])
                                    && r == PrimRet::Success(p.roots[crate::spec_common::NULL_ROOT])
                            } else { fails(p, h, h2, r, R_INVALID_ARGUMENT) },
                            _ => fails(p, h, h2, r, R_INVALID_ARGUMENT),
                        }
                    },
                    None => list_add_large(p, args, h, h2, r, lid, f),
                }
            }
        },
        _ => fails(p, h, h2, r, R_INVALID_ARGUMENT),
    }
}

/// The largest smi, its sign bit and the smallest smi as 64-bit integers.
#[cfg(not(target_pointer_width = "32"))]
pub spec const SMI_MAX_BITS: i64 = 0x3fff_ffff_ffff_ffff;
#[cfg(not(target_pointer_width = "32"))]
pub spec const SMI_SIGN_BIT: i64 = 0x4000_0000_0000_0000;
#[cfg(not(target_pointer_width = "32"))]
pub spec const SMI_MIN_BITS: i64 = (-0x4000_0000_0000_0000int) as i64;
#[cfg(target_pointer_width = "32")]
pub spec const SMI_MAX_BITS: i64 = 0x3fff_ffff;
#[cfg(target_pointer_width = "32")]
pub spec const SMI_SIGN_BIT: i64 = 0x4000_0000;
#[cfg(target_pointer_width = "32")]
pub spec const SMI_MIN_BITS: i64 = (-0x4000_0000int) as i64;

/// `Smi::from` of a word: its low `WORD_BITS - 1` bits, sign-extended.
pub open spec fn smi_wrap(x: i64) -> i64 {
    if x & SMI_SIGN_BIT != 0 { (x & SMI_MAX_BITS) | SMI_MIN_BITS } else { x & SMI_MAX_BITS }
}

/// Triangular probing in the index array `e` from `slot` with the next
/// step `step`: the first free slot (holding smi 0), or `None` once the
/// step exceeds the length.
pub open spec fn probe_slot(e: Seq<Value>, slot: int, step: int, mask: int) -> Option<int>
    decreases e.len() + 1 - step,
{
    if !(0 <= slot < e.len()) || step < 1 { None }
    else if e[slot] == Value::Smi(0) { Some(slot) }
    else if step > e.len() { None }
    else { probe_slot(e, (((slot + step) as u64) & (mask as u64)) as int, step + 1, mask) }
}

/// The index array `e` after inserting the hash-and-positions of the old
/// array from index `i` on, in order; `None` if one is no integer or finds
/// no free slot. The old array is `old`, or the index array itself when
/// both are the same (`same`), which the C++ then reads as it changes.
pub open spec fn rebuild_from(h: Seq<HeapObj>, same: bool, old: Seq<Value>, e: Seq<Value>, i: int, mask: int)
    -> Option<Seq<Value>>
    decreases old.len() - i,
{
    if i < 0 || i >= old.len() { Some(e) }
    else if same && e.len() != old.len() { None }
    else {
        let src = if same { e } else { old };
        match int_val(h, src[i]) {
            None => None,
            Some(x) => match probe_slot(e, ((x as u64) & (mask as u64)) as int, 1, mask) {
                None => None,
                Some(slot) => rebuild_from(h, same, old, e.update(slot, Value::Smi(smi_wrap(x))), i + 1, mask),
            },
        }
    }
}

/// The heap with the elements of the array `nid` replaced by `e`.
pub open spec fn with_elements(h: Seq<HeapObj>, nid: int, e: Seq<Value>) -> Seq<HeapObj> {
    h.update(nid, HeapObj { body: Body::Array(e), ..h[nid] })
}

/// `rebuild_hash_index(old, new)`: OUT_OF_RANGE unless both are arrays (a
/// large array: the Toit code handles it); INVALID_ARGUMENT unless the
/// length `n` of `new` is a power of two; PERMISSION_DENIED for a `new` in
/// the program heap; else `new` becomes `rebuild_from` (nothing else
/// changes) and the answer is null, or, for an element that is no integer
/// or finds no free slot, INVALID_ARGUMENT with only `new`'s elements
/// changed (the C++ stops there too).
pub open spec fn rebuild_hash_index_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> match (array_val(h, args[0]), array_val(h, args[1])) {
        (Some(old), Some(e)) => {
            let nid = args[1]->Obj_0 as int;
            let n = e.len();
            if n == 0 || (n as u64) & ((n - 1) as u64) != 0 { fails(p, h, h2, r, R_INVALID_ARGUMENT) }
            else if h[nid].ro { fails(p, h, h2, r, R_PERMISSION_DENIED) }
            else {
                match rebuild_from(h, args[0] == args[1], old, e, 0, n - 1) {
                    Some(e2) => h2 == with_elements(h, nid, e2)
                        && r == PrimRet::Success(p.roots[crate::spec_common::NULL_ROOT]),
                    None => r == PrimRet::Failure(p.roots[R_INVALID_ARGUMENT]) && exists|e2: Seq<Value>|
                        e2.len() == n && #[trigger] with_elements(h, nid, e2) == h2,
                }
            }
        },
        _ => fails(p, h, h2, r, R_OUT_OF_RANGE),
    }
}

// ---------------------------------------------------------------------------
// The family.

pub open spec fn is_read_index(index: int) -> bool {
    index == I_BYTE_ARRAY_IS_RAW_BYTES || index == I_READ_BYTE_ARRAY_LENGTH
        || index == I_BLOB_EQUALS || index == I_STRING_COMPARE || index == I_BLOB_INDEX_OF
        || index == I_STRING_RUNE_COUNT || index == I_STRING_HASH_CODE || index == I_INT_VECTOR_EQUALS
        || index == I_SIZE_OF_JSON_NUMBER || index == I_COMPARE_SIMPLE_JSON_STRING
        || index == I_JSON_SKIP_WHITESPACE || index == I_HASH_SIMPLE_JSON_STRING
        || index == I_LIST_ADD || index == I_REBUILD_HASH_INDEX
}

/// Opaque: the dispatch tables need only its name (each primitive reveals it).
#[verifier::opaque]
pub open spec fn read_family_contract(p: Program2, index: int, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    if index == I_READ_BYTE_ARRAY_LENGTH { byte_array_length_contract(p, args, h, h2, r) }
    else if index == I_BYTE_ARRAY_IS_RAW_BYTES { byte_array_is_raw_bytes_contract(p, args, h, h2, r) }
    else if index == I_BLOB_EQUALS { blob_equals_contract(p, args, h, h2, r) }
    else if index == I_STRING_COMPARE { string_compare_contract(p, args, h, h2, r) }
    else if index == I_BLOB_INDEX_OF { blob_index_of_contract(p, args, h, h2, r) }
    else if index == I_STRING_RUNE_COUNT { string_rune_count_contract(p, args, h, h2, r) }
    else if index == I_STRING_HASH_CODE { string_hash_code_contract(p, args, h, h2, r) }
    else if index == I_INT_VECTOR_EQUALS { int_vector_equals_contract(p, args, h, h2, r) }
    else if index == I_SIZE_OF_JSON_NUMBER { size_of_json_number_contract(p, args, h, h2, r) }
    else if index == I_COMPARE_SIMPLE_JSON_STRING { compare_simple_json_string_contract(p, args, h, h2, r) }
    else if index == I_JSON_SKIP_WHITESPACE { json_skip_whitespace_contract(p, args, h, h2, r) }
    else if index == I_HASH_SIMPLE_JSON_STRING { hash_simple_json_string_contract(p, args, h, h2, r) }
    else if index == I_LIST_ADD { list_add_contract(p, args, h, h2, r) }
    else if index == I_REBUILD_HASH_INDEX { rebuild_hash_index_contract(p, args, h, h2, r) }
    else { true }
}

} // verus!
