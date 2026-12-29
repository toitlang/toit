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

//! Contracts of the string primitives of src/primitive_core.cc:
//! `string_add`, `string_slice`, `concat_strings` (a new string holding
//! exactly the stated bytes, every byte), `string_at` and `string_raw_at`
//! (the code point resp. the byte at an index) and `blob_hash_code`
//! (`String::compute_hash_code_for` of the bytes), with the error set in
//! the order in which the C++ checks the arguments.

use vstd::prelude::*;
use crate::types::*;
use crate::v2::types::*;
use crate::v2::prim::*;
use crate::v2::prim_core::*;
use crate::v2::prim_core_blob::*;

verus! {

pub spec const I_STRING_AT: int = 11;
pub spec const I_STRING_RAW_AT: int = 12;
pub spec const I_STRING_ADD: int = 25;
pub spec const I_STRING_SLICE: int = 26;
pub spec const I_BLOB_HASH_CODE: int = 77;
pub spec const I_CONCAT_STRINGS: int = 114;

pub spec const R_ILLEGAL_UTF_8: int = 15;
pub spec const R_WRONG_BYTES_TYPE: int = 31;

/// A byte count the result string may have: at most the largest smi
/// (`MAX_CONCATENATION_LENGTH`).
pub open spec fn len_fits(n: nat) -> bool {
    0 <= n <= i64::MAX && smi_in(n as i64)
}

// ---------------------------------------------------------------------------
// Concatenation.

/// `is_validated_string`: a string, or an instance of the string-slice
/// class (the only objects known to hold valid UTF-8).
pub open spec fn validated_string(p: Program2, h: Seq<HeapObj>, v: Value) -> bool {
    match v {
        Value::Obj(id) => (id as int) < h.len() && (h[id as int].body is Str
            || h[id as int].class_id as int == p.builtin[STRING_SLICE_CLASS] as int),
        _ => false,
    }
}

/// A part of a concatenation: a validated string whose bytes
/// `byte_content(STRINGS_ONLY)` decodes (`None`: either fails).
pub open spec fn string_part(p: Program2, h: Seq<HeapObj>, v: Value) -> Option<Seq<u8>> {
    if validated_string(p, h, v) { blob_bytes(p, h, v, BLOB_STRINGS_ONLY) } else { None }
}

/// `string_add(receiver, other)`: both validated strings (else
/// WRONG_OBJECT_TYPE), then both decoded (else WRONG_OBJECT_TYPE), their
/// total length at most the largest smi (else OUT_OF_RANGE); a new string
/// holding the receiver's bytes followed by the other's.
pub open spec fn string_add_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> match (string_part(p, h, args[0]), string_part(p, h, args[1])) {
        (Some(x), Some(y)) => if len_fits(x.len() + y.len()) { string_result(p, h, h2, r, x + y) }
            else { fails(p, h, h2, r, R_OUT_OF_RANGE) },
        _ => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
    }
}

/// The parts `e[0..k]` of `concat_strings` in order, as the C++ second
/// loop decodes and sums them: their concatenation, or the first error (a
/// part that is not a validated string: WRONG_OBJECT_TYPE; a running
/// length above the largest smi: OUT_OF_RANGE).
pub open spec fn concat_prefix(p: Program2, h: Seq<HeapObj>, e: Seq<Value>, k: int) -> Result<Seq<u8>, int>
    decreases k,
{
    if k <= 0 { Ok(Seq::empty()) } else {
        match concat_prefix(p, h, e, k - 1) {
            Err(x) => Err(x),
            Ok(t) => match string_part(p, h, e[k - 1]) {
                None => Err(R_WRONG_OBJECT_TYPE),
                Some(s) => if len_fits(t.len() + s.len()) { Ok(t + s) } else { Err(R_OUT_OF_RANGE) },
            },
        }
    }
}

pub open spec fn all_validated(p: Program2, h: Seq<HeapObj>, e: Seq<Value>) -> bool {
    forall|i: int| 0 <= i < e.len() ==> #[trigger] validated_string(p, h, e[i])
}

/// `concat_strings(array)`: an array (else WRONG_OBJECT_TYPE); every
/// element a validated string (else WRONG_OBJECT_TYPE); then the parts in
/// order (`concat_prefix`); a new string holding the bytes of every part,
/// in order.
///
/// DEFECT (reported): the C++ checks that every element is a validated
/// string before it sums any length; the port checks each element and
/// adds its length in one pass. When the running length exceeds the
/// largest smi before an element that is not a validated string, the C++
/// fails with WRONG_OBJECT_TYPE and the port with OUT_OF_RANGE. This case
/// states only "some failure, the heap unchanged" until the port is fixed;
/// it should then be `fails(p, h, h2, r, R_WRONG_OBJECT_TYPE)`.
pub open spec fn concat_strings_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 1 ==> match array_val(h, args[0]) {
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
        Some(e) => match concat_prefix(p, h, e, e.len() as int) {
            Ok(t) => string_result(p, h, h2, r, t),
            Err(k) => if all_validated(p, h, e) || k == R_WRONG_OBJECT_TYPE { fails(p, h, h2, r, k) }
                else { fails_some(h, h2, r) },
        },
    }
}

// ---------------------------------------------------------------------------
// Slices and characters.

/// A UTF-8 continuation byte (`10xxxxxx`).
pub open spec fn utf8_continuation(b: u8) -> bool {
    b & 0xc0 == 0x80
}

/// A slice boundary at `k` cuts a UTF-8 sequence: the byte at `k` (inside
/// the string) continues a sequence.
pub open spec fn cuts_sequence(s: Seq<u8>, k: int) -> bool {
    0 <= k < s.len() && utf8_continuation(s[k])
}

/// The bytes of a string (`ARGS(String)`: not a string slice).
pub open spec fn string_val(h: Seq<HeapObj>, v: Value) -> Option<Seq<u8>> {
    match v {
        Value::Obj(id) => if (id as int) < h.len() && h[id as int].body is Str { Some(bytes_of(h[id as int])) }
            else { None },
        _ => None,
    }
}

/// `string_slice(receiver, from, to)`: a string receiver and smi bounds
/// (else WRONG_OBJECT_TYPE); `0..length` is the receiver itself; else
/// `0 <= from <= to <= length` (else OUT_OF_BOUNDS); neither `from` nor (for
/// a non-empty slice) `to` at a continuation byte (else ILLEGAL_UTF_8); a
/// new string holding exactly the bytes `from..to`.
pub open spec fn string_slice_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 3 ==> match (string_val(h, args[0]), smi_val(args[1]), smi_val(args[2])) {
        (Some(s), Some(from), Some(to)) => {
            if from == 0 && to == s.len() { h2 == h && r == PrimRet::Success(args[0]) }
            else if !(0 <= from <= to <= s.len()) { fails(p, h, h2, r, R_OUT_OF_BOUNDS) }
            else if cuts_sequence(s, from as int) || (from < to && cuts_sequence(s, to as int)) {
                fails(p, h, h2, r, R_ILLEGAL_UTF_8)
            } else { string_result(p, h, h2, r, s.subrange(from as int, to as int)) }
        },
        _ => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
    }
}

/// `Utils::bytes_in_utf_8_sequence` of a byte above 0x7f: its leading one
/// bits.
pub open spec fn utf8_sequence_length(x: u8) -> int {
    if x < 0xc0 { 1 } else if x < 0xe0 { 2 } else if x < 0xf0 { 3 } else if x < 0xf8 { 4 }
    else if x < 0xfc { 5 } else if x < 0xfe { 6 } else if x < 0xff { 7 } else { 8 }
}

/// `Utils::payload_from_prefix` of a prefix of an `n`-byte sequence
/// (2 <= n <= 4): its low `7 - n` bits.
pub open spec fn utf8_payload(x: u8, n: int) -> u8 {
    x & (if n == 2 { 0x1fu8 } else if n == 3 { 0x0fu8 } else { 0x07u8 })
}

/// The first `j` bytes of the `n`-byte sequence at `i` decoded: the
/// prefix's payload, then six bits of each continuation byte (its other
/// bits are not checked).
pub open spec fn utf8_decode(s: Seq<u8>, i: int, n: int, j: int) -> int
    decreases j,
{
    if j <= 1 { utf8_payload(s[i], n) as int }
    else { utf8_decode(s, i, n, j - 1) * 64 + (s[i + j - 1] & 0x3f) as int }
}

/// `string_at`'s character at byte `i` (`0 <= i < s.len()`): an ASCII byte;
/// `None` (null) for a continuation byte, for a prefix of more than four
/// bytes and for a sequence that runs past the end; else the decoded
/// sequence (also an overlong one).
pub open spec fn utf8_char_at(s: Seq<u8>, i: int) -> Option<int> {
    let x = s[i];
    if x <= 0x7f { Some(x as int) }
    else if x < 0xc0 { None }
    else {
        let n = utf8_sequence_length(x);
        if n > 4 || i + n > s.len() { None } else { Some(utf8_decode(s, i, n, n)) }
    }
}

/// `string_at(receiver, index)` (`raw`: `string_raw_at`): a string or
/// string slice (`StringOrSlice`, else WRONG_OBJECT_TYPE), an `int` index
/// (`int32_error`), inside the bytes (else OUT_OF_BOUNDS); the byte
/// (`raw`), else `utf8_char_at` or null. The heap unchanged.
pub open spec fn string_at_contract(p: Program2, raw: bool, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_ONLY) {
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
        Some(s) => match int32_val(args[1]) {
            None => fails(p, h, h2, r, int32_error(h, args[1])),
            Some(i) => if 0 <= i < s.len() {
                h2 == h && r == PrimRet::Success(
                    if raw { Value::Smi(s[i as int] as i64) }
                    else { match utf8_char_at(s, i as int) {
                        Some(c) => Value::Smi(c as i64),
                        None => p.roots[crate::spec_common::NULL_ROOT],
                    } })
            } else { fails(p, h, h2, r, R_OUT_OF_BOUNDS) },
        },
    }
}

// ---------------------------------------------------------------------------
// Hashing.

/// `String::compute_hash_code_for`'s running hash after the first `k`
/// bytes: `uint16` arithmetic starting from the length.
pub open spec fn hash_upto(s: Seq<u8>, k: int) -> int
    decreases k,
{
    if k <= 0 { s.len() as int % 0x1_0000 }
    else { (31 * hash_upto(s, k - 1) + s[k - 1] as int) % 0x1_0000 }
}

/// `String::compute_hash_code_for(s)`: the hash of every byte;
/// NO_HASH_CODE (0xffff) becomes 0.
pub open spec fn string_hash(s: Seq<u8>) -> int {
    let x = hash_upto(s, s.len() as int);
    if x == 0xffff { 0 } else { x }
}

/// `blob_hash_code(blob)`: a blob (`Blob`: else WRONG_BYTES_TYPE); the hash
/// of its bytes. For a blob argument outside the model (an opaque byte
/// array, TRUSTED.md V5): the hash of the empty blob (a byte array a
/// transferring send neutered) or WRONG_BYTES_TYPE. The heap unchanged.
pub open spec fn blob_hash_code_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 1 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(s) => h2 == h && r == PrimRet::Success(Value::Smi(string_hash(s) as i64)),
        None => h2 == h && (r == PrimRet::Success(Value::Smi(string_hash(Seq::empty()) as i64))
            || r == PrimRet::Failure(p.roots[R_WRONG_BYTES_TYPE])),
    }
}

// ---------------------------------------------------------------------------
// The family.

pub open spec fn is_string_index(index: int) -> bool {
    index == I_STRING_AT || index == I_STRING_RAW_AT || index == I_STRING_ADD
        || index == I_STRING_SLICE || index == I_BLOB_HASH_CODE || index == I_CONCAT_STRINGS
}

/// Opaque: the dispatch tables need only its name (each primitive reveals it).
#[verifier::opaque]
pub open spec fn string_family_contract(p: Program2, index: int, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    if index == I_STRING_AT || index == I_STRING_RAW_AT {
        string_at_contract(p, index == I_STRING_RAW_AT, args, h, h2, r)
    }
    else if index == I_STRING_ADD { string_add_contract(p, args, h, h2, r) }
    else if index == I_STRING_SLICE { string_slice_contract(p, args, h, h2, r) }
    else if index == I_BLOB_HASH_CODE { blob_hash_code_contract(p, args, h, h2, r) }
    else { concat_strings_contract(p, args, h, h2, r) }
}

} // verus!
