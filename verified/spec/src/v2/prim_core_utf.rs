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

//! Contracts of the byte-transforming primitives of src/primitive_core.cc:
//! `crc` (the checksum, byte by byte), `byte_array_is_valid_string_content`
//! and `byte_array_convert_to_string` (UTF-8 validation, the new string's
//! bytes), `string_to_utf_16` and `utf_16_to_string` (the conversions of
//! `Utils::utf_8_to_16` and `Utils::utf_16le_to_8`, stated as decoding to
//! code points and encoding them, every byte of the result), each with its
//! error set in the order in which `ARGS` decodes the arguments.

use vstd::prelude::*;
use crate::types::*;
use crate::v2::types::*;
use crate::v2::prim::*;
use crate::v2::prim_core::*;
use crate::v2::prim_core_blob::*;

verus! {

pub spec const I_BYTE_ARRAY_IS_VALID_STRING_CONTENT: int = 125;
pub spec const I_BYTE_ARRAY_CONVERT_TO_STRING: int = 126;
pub spec const I_CRC: int = 128;
pub spec const I_STRING_TO_UTF_16: int = 131;
pub spec const I_UTF_16_TO_STRING: int = 132;

pub spec const R_ILLEGAL_UTF_8: int = 15;

// ---------------------------------------------------------------------------
// crc.

/// The table index of one step: the byte xor the checksum's low byte
/// (big-endian, `width` 8..64: the checksum's top byte, bits
/// `width - 8 .. width`).
pub open spec fn crc_index(checksum: u64, byte: u8, width: i64) -> int {
    let shifted = if width != 0 { checksum >> ((width - 8) as u64) } else { checksum };
    (((byte as u64) ^ shifted) & 0xffu64) as int
}

/// The checksum after one step with the table entry `entry`.
pub open spec fn crc_next(checksum: u64, width: i64, entry: i64) -> u64 {
    (if width != 0 { checksum << 8u64 } else { checksum >> 8u64 }) ^ (entry as u64)
}

/// The checksum after the bytes `data`, first byte first, with the table
/// `table` (256 entries; `None`: an entry that is not an integer, which
/// fails the primitive when a step uses it).
pub open spec fn crc_bytes(checksum: u64, width: i64, data: Seq<u8>, table: Seq<Option<i64>>) -> Option<u64>
    decreases data.len(),
{
    if data.len() == 0 { Some(checksum) } else {
        match table[crc_index(checksum, data[0], width)] {
            None => None,
            Some(e) => crc_bytes(crc_next(checksum, width, e), width, data.drop_first(), table),
        }
    }
}

/// The checksum masked to `width` bits (no mask for 0 and 64).
pub open spec fn crc_mask(x: u64, width: i64) -> u64 {
    if width & 63 != 0 { x & (((1u64 << ((width & 63) as u64)) - 1) as u64) } else { x }
}

/// The backing array of a `List` instance (`get_array_from_list`): an
/// instance of the List class whose first field is an array.
pub open spec fn list_array(p: Program2, h: Seq<HeapObj>, v: Value) -> Option<Seq<Value>> {
    match v {
        Value::Obj(id) => if (id as int) < h.len() {
            let o = h[id as int];
            let c = o.class_id as int;
            match o.body {
                Body::Instance(f) => if c < p.class_bits.len() && p.class_bits[c] & 0xf == crate::spec_common::INSTANCE_TAG
                        && o.class_id == p.builtin[crate::spec_common::LIST_CLASS] && f.len() >= 1 {
                    array_val(h, f[0])
                } else { None },
                _ => None,
            }
        } else { None },
        _ => None,
    }
}

/// The checksum of `data` with the table `table`: WRONG_OBJECT_TYPE if a
/// step uses an entry that is not an integer, else the masked checksum.
pub open spec fn crc_result(p: Program2, h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    acc: i64, width: i64, data: Seq<u8>, table: Seq<Option<i64>>) -> bool
{
    match crc_bytes(acc as u64, width, data, table) {
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
        Some(x) => raw_integer_result(p, h, h2, r, crc_mask(x, width) as i64),
    }
}

/// The table argument: a List backed by an array of 256 elements (their
/// integer values), else a blob of 256 bytes; a list or blob of another
/// length INVALID_ARGUMENT; anything else WRONG_OBJECT_TYPE. A value that
/// may be a blob outside the model (TRUSTED.md V5, `blob_maybe_opaque`):
/// INVALID_ARGUMENT (an empty one) or WRONG_OBJECT_TYPE.
pub open spec fn crc_with_table(p: Program2, h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    tv: Value, acc: i64, width: i64, data: Seq<u8>) -> bool
{
    match list_array(p, h, tv) {
        Some(e) => if e.len() != 256 { fails(p, h, h2, r, R_INVALID_ARGUMENT) } else {
            crc_result(p, h, h2, r, acc, width, data, Seq::new(256, |i: int| int_val(h, e[i])))
        },
        None => match blob_bytes(p, h, tv, BLOB_STRINGS_OR_BYTE_ARRAYS) {
            Some(b) => if b.len() != 256 { fails(p, h, h2, r, R_INVALID_ARGUMENT) } else {
                crc_result(p, h, h2, r, acc, width, data, Seq::new(256, |i: int| Some(b[i] as i64)))
            },
            None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE)
                || (blob_maybe_opaque(p, h, tv, BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                    && fails(p, h, h2, r, R_INVALID_ARGUMENT)),
        },
    }
}

/// `crc(accumulator, width, data, from, to, table)` after the data's bytes
/// `s`: `from` and `to` smis (else WRONG_OBJECT_TYPE); `width` 0 or 8..64
/// (else INVALID_ARGUMENT); `from == to`: the accumulator itself; else
/// `0 <= from <= to <= length` (else OUT_OF_BOUNDS) and the checksum of
/// `s[from..to]`.
pub open spec fn crc_on(p: Program2, args: Seq<Value>, h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    acc: i64, width: i64, s: Seq<u8>) -> bool
{
    match (smi_val(args[3]), smi_val(args[4])) {
        (Some(from), Some(to)) =>
            if (width != 0 && width < 8) || width > 64 { fails(p, h, h2, r, R_INVALID_ARGUMENT) }
            else if to == from { h2 == h && r == PrimRet::Success(args[0]) }
            else if !(0 <= from <= to <= s.len()) { fails(p, h, h2, r, R_OUT_OF_BOUNDS) }
            else { crc_with_table(p, h, h2, r, args[5], acc, width, s.subrange(from as int, to as int)) },
        _ => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
    }
}

/// `crc`: an integer accumulator and a smi width (else WRONG_OBJECT_TYPE),
/// a blob (else WRONG_BYTES_TYPE; a blob outside the model: that, or the
/// primitive on no bytes), then `crc_on`.
pub open spec fn crc_contract(p: Program2, args: Seq<Value>, h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool {
    args.len() == 6 ==> match int_val(h, args[0]) {
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
        Some(acc) => match smi_val(args[1]) {
            None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
            Some(width) => match blob_bytes(p, h, args[2], BLOB_STRINGS_OR_BYTE_ARRAYS) {
                // (A blob longer than i64::MAX bytes, which no memory holds, is left
                // open: the port compares `to` with the length cast to `i64`.)
                Some(s) => s.len() <= 0x7fff_ffff_ffff_ffff ==> crc_on(p, args, h, h2, r, acc, width, s),
                None => fails(p, h, h2, r, crate::v2::prim_core_format::R_WRONG_BYTES_TYPE)
                    || (blob_maybe_opaque(p, h, args[2], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                        && crc_on(p, args, h, h2, r, acc, width, Seq::empty())),
            },
        },
    }
}

// ---------------------------------------------------------------------------
// UTF-8 validation.

/// `byte_array_is_valid_string_content(bytes, start, end)` (`validate`
/// false) and `byte_array_convert_to_string` (`validate` true) after the
/// bytes `s`: `int` bounds (`int32_error`), `0 <= start <= end <= length`
/// (else OUT_OF_BOUNDS); whether `s[start..end]` is well-formed UTF-8,
/// resp. a new string with exactly those bytes (ILLEGAL_UTF_8 if they are
/// not well-formed).
pub open spec fn utf8_check_on(p: Program2, convert: bool, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet, s: Seq<u8>) -> bool
{
    match int32_val(args[1]) {
        None => fails(p, h, h2, r, int32_error(h, args[1])),
        Some(start) => match int32_val(args[2]) {
            None => fails(p, h, h2, r, int32_error(h, args[2])),
            Some(end) => if !(0 <= start <= end <= s.len()) { fails(p, h, h2, r, R_OUT_OF_BOUNDS) } else {
                let t = s.subrange(start as int, end as int);
                if !convert { h2 == h && r == PrimRet::Success(bool_val(p, crate::v2::sound::utf8_ok(t))) }
                else if !crate::v2::sound::utf8_ok(t) { fails(p, h, h2, r, R_ILLEGAL_UTF_8) }
                else { string_result(p, h, h2, r, t) }
            },
        },
    }
}

/// A blob (else WRONG_BYTES_TYPE; a blob outside the model: that, or the
/// primitive on no bytes), then `utf8_check_on`.
pub open spec fn utf8_check_contract(p: Program2, convert: bool, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 3 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(s) => utf8_check_on(p, convert, args, h, h2, r, s),
        None => fails(p, h, h2, r, crate::v2::prim_core_format::R_WRONG_BYTES_TYPE)
            || (blob_maybe_opaque(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && utf8_check_on(p, convert, args, h, h2, r, Seq::empty())),
    }
}

// ---------------------------------------------------------------------------
// UTF-8 to UTF-16 (`Utils::utf_8_to_16`, which reads any bytes).

/// The length of the sequence a byte above 0x7f announces
/// (`Utils::bytes_in_utf_8_sequence`: its leading one bits; 5 stands for
/// 5..8).
pub open spec fn utf8_lead_count(b: u8) -> int {
    if b < 0xc0 { 1 } else if b < 0xe0 { 2 } else if b < 0xf0 { 3 } else if b < 0xf8 { 4 } else { 5 }
}

/// The payload bits of a lead byte of an `n`-byte sequence
/// (`Utils::payload_from_prefix`).
pub open spec fn utf8_lead_payload(b: u8, n: int) -> int {
    (b & (if n == 2 { 0x1fu8 } else if n == 3 { 0x0fu8 } else { 0x07u8 })) as int
}

/// The value of the first `j` bytes of the `n`-byte sequence at `i`: the
/// lead byte's payload, then six bits of each following byte.
pub open spec fn utf8_bits(s: Seq<u8>, i: int, n: int, j: int) -> int
    decreases j,
{
    if j <= 1 { utf8_lead_payload(s[i], n) }
    else { utf8_bits(s, i, n, j - 1) * 64 + (s[i + j - 1] & 0x3fu8) as int }
}

/// The number of bytes `Utils::utf_8_to_16` reads at `i`: 1 for an ASCII
/// byte or a byte that does not start a 2..4-byte sequence that fits in
/// `s`, else the sequence's length.
pub open spec fn utf8_char_len(s: Seq<u8>, i: int) -> int {
    let b = s[i];
    let n = utf8_lead_count(b);
    if b <= 0x7f || n < 2 || n > 4 || n > s.len() - i { 1 } else { n }
}

/// The code point `Utils::utf_8_to_16` reads at `i`: the ASCII byte, the
/// replacement character U+FFFD for a byte that does not start a
/// 2..4-byte sequence that fits, else the sequence's bits.
pub open spec fn utf8_to_16_cp_at(s: Seq<u8>, i: int) -> int {
    let b = s[i];
    let n = utf8_lead_count(b);
    if b <= 0x7f { b as int }
    else if n < 2 || n > 4 || n > s.len() - i { 0xfffd }
    else { utf8_bits(s, i, n, n) }
}

/// The code points `Utils::utf_8_to_16` reads from index `i` on.
pub open spec fn utf8_decode_from(s: Seq<u8>, i: int) -> Seq<int>
    decreases s.len() - i,
{
    if i < 0 || i >= s.len() { Seq::empty() }
    else { seq![utf8_to_16_cp_at(s, i)] + utf8_decode_from(s, i + utf8_char_len(s, i)) }
}

/// The UTF-16 code units of a code point (a surrogate pair above U+FFFF).
pub open spec fn utf16_units(c: int) -> Seq<u16> {
    if c < 0x10000 { seq![c as u16] }
    else { seq![(0xd800 + (c - 0x10000) / 0x400) as u16, (0xdc00 + (c - 0x10000) % 0x400) as u16] }
}

/// The UTF-16 code units of the code points `cps`.
pub open spec fn utf16_encode(cps: Seq<int>) -> Seq<u16>
    decreases cps.len(),
{
    if cps.len() == 0 { Seq::empty() } else { utf16_units(cps[0]) + utf16_encode(cps.drop_first()) }
}

/// The bytes of the code units `u`, little-endian.
pub open spec fn utf16le_bytes(u: Seq<u16>) -> Seq<u8> {
    Seq::new((2 * u.len()) as nat, |k: int| if k % 2 == 0 { (u[k / 2] % 256) as u8 } else { (u[k / 2] / 256) as u8 })
}

/// Every code point is at most U+10FFFF (true when the bytes are a slice
/// of well-formed UTF-8).
pub open spec fn cps_in_unicode(cps: Seq<int>) -> bool
    decreases cps.len(),
{
    cps.len() == 0 || (cps[0] <= 0x10ffff && cps_in_unicode(cps.drop_first()))
}

/// A new byte array of `n` bytes (any content), or an out-of-memory result
/// with the heap unchanged.
pub open spec fn byte_array_of_length(p: Program2, h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet, n: int) -> bool {
    exists|b: Seq<u8>| b.len() == n && #[trigger] byte_array_result(p, h, h2, r, b)
}

/// `string_to_utf_16(utf_8)`: a string or string slice (else
/// WRONG_OBJECT_TYPE), at most 0xfff_ffff bytes (else OUT_OF_BOUNDS); a
/// new byte array with the UTF-16LE encoding of the code points
/// `utf8_decode_from(s, 0)`, every byte, when they are all at most
/// U+10FFFF; else (bytes that are no slice of well-formed UTF-8) a new
/// byte array of that encoding's length.
pub open spec fn string_to_utf_16_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 1 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_ONLY) {
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
        Some(s) => if s.len() > 0x0fff_ffff { fails(p, h, h2, r, R_OUT_OF_BOUNDS) } else {
            let cps = utf8_decode_from(s, 0);
            let u = utf16_encode(cps);
            if cps_in_unicode(cps) { byte_array_result(p, h, h2, r, utf16le_bytes(u)) }
            else { byte_array_of_length(p, h, h2, r, 2 * u.len() as int) }
        },
    }
}

// ---------------------------------------------------------------------------
// UTF-16 to UTF-8 (`Utils::utf_16le_to_8`).

/// Code unit `k` of the little-endian bytes `s`.
pub open spec fn utf16le_unit(s: Seq<u8>, k: int) -> int {
    s[2 * k] as int + 256 * s[2 * k + 1] as int
}

/// The number of units read at unit `i`: 2 for a high surrogate followed
/// by a low surrogate, else 1.
pub open spec fn utf16_char_len(s: Seq<u8>, i: int) -> int {
    let u = utf16le_unit(s, i);
    if 0xd800 <= u <= 0xdbff && i + 1 < s.len() / 2 && 0xdc00 <= utf16le_unit(s, i + 1) <= 0xdfff { 2 } else { 1 }
}

/// The code point read at unit `i`: a surrogate pair's code point; an
/// unpaired surrogate becomes U+FFFD; any other unit itself.
pub open spec fn utf16_char_at(s: Seq<u8>, i: int) -> int {
    let u = utf16le_unit(s, i);
    if !(0xd800 <= u <= 0xdfff) { u }
    else if utf16_char_len(s, i) == 2 { 0x10000 + (u - 0xd800) * 0x400 + (utf16le_unit(s, i + 1) - 0xdc00) }
    else { 0xfffd }
}

/// The code points of the units from unit `i` on.
pub open spec fn utf16_decode_from(s: Seq<u8>, i: int) -> Seq<int>
    decreases s.len() / 2 - i,
{
    if i < 0 || i >= s.len() / 2 { Seq::empty() }
    else { seq![utf16_char_at(s, i)] + utf16_decode_from(s, i + utf16_char_len(s, i)) }
}

/// The UTF-8 bytes of a code point (at most U+10FFFF).
pub open spec fn utf8_char_bytes(c: int) -> Seq<u8> {
    if c <= 0x7f { seq![c as u8] }
    else if c <= 0x7ff { seq![(0xc0 + c / 64) as u8, (0x80 + c % 64) as u8] }
    else if c <= 0xffff { seq![(0xe0 + c / 4096) as u8, (0x80 + (c / 64) % 64) as u8, (0x80 + c % 64) as u8] }
    else { seq![(0xf0 + c / 262144) as u8, (0x80 + (c / 4096) % 64) as u8, (0x80 + (c / 64) % 64) as u8, (0x80 + c % 64) as u8] }
}

/// The UTF-8 bytes of the code points `cps`.
pub open spec fn utf8_encode(cps: Seq<int>) -> Seq<u8>
    decreases cps.len(),
{
    if cps.len() == 0 { Seq::empty() } else { utf8_char_bytes(cps[0]) + utf8_encode(cps.drop_first()) }
}

/// `utf_16_to_string` after the bytes `s`: an even length (else
/// INVALID_ARGUMENT), at most 0x3fff_ffff bytes (else OUT_OF_BOUNDS), a
/// UTF-8 length in the smi range (else OUT_OF_BOUNDS); a new string with
/// the UTF-8 encoding of the code points `utf16_decode_from(s, 0)`, every
/// byte.
pub open spec fn utf_16_to_string_on(p: Program2, h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet, s: Seq<u8>) -> bool {
    if s.len() % 2 != 0 { fails(p, h, h2, r, R_INVALID_ARGUMENT) }
    else if s.len() > 0x3fff_ffff { fails(p, h, h2, r, R_OUT_OF_BOUNDS) }
    else {
        let t = utf8_encode(utf16_decode_from(s, 0));
        if !smi_in(t.len() as i64) { fails(p, h, h2, r, R_OUT_OF_BOUNDS) }
        else { string_result(p, h, h2, r, t) }
    }
}

/// `utf_16_to_string(utf_16)`: a blob (else WRONG_BYTES_TYPE; a blob
/// outside the model: that, or the primitive on no bytes), then
/// `utf_16_to_string_on`.
pub open spec fn utf_16_to_string_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 1 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(s) => utf_16_to_string_on(p, h, h2, r, s),
        None => fails(p, h, h2, r, crate::v2::prim_core_format::R_WRONG_BYTES_TYPE)
            || (blob_maybe_opaque(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && utf_16_to_string_on(p, h, h2, r, Seq::empty())),
    }
}

// ---------------------------------------------------------------------------
// The family.

pub open spec fn is_utf_index(index: int) -> bool {
    index == I_CRC || index == I_BYTE_ARRAY_IS_VALID_STRING_CONTENT || index == I_BYTE_ARRAY_CONVERT_TO_STRING
        || index == I_STRING_TO_UTF_16 || index == I_UTF_16_TO_STRING
}

/// Opaque: the dispatch tables need only its name (each primitive reveals it).
#[verifier::opaque]
pub open spec fn utf_family_contract(p: Program2, index: int, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    if index == I_CRC { crc_contract(p, args, h, h2, r) }
    else if index == I_BYTE_ARRAY_IS_VALID_STRING_CONTENT { utf8_check_contract(p, false, args, h, h2, r) }
    else if index == I_BYTE_ARRAY_CONVERT_TO_STRING { utf8_check_contract(p, true, args, h, h2, r) }
    else if index == I_STRING_TO_UTF_16 { string_to_utf_16_contract(p, args, h, h2, r) }
    else { utf_16_to_string_contract(p, args, h, h2, r) }
}

} // verus!
