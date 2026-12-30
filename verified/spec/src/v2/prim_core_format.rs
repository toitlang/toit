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

//! Contracts of the integer formatting primitives (`int64_to_string`,
//! `uint64_to_string`, `printf_style_int64_to_string`,
//! `smi_to_string_base_10`: src/primitive_core.cc `format_integer`) and of
//! `int_parse` (`parse_short_decimal`): the result is the specified text,
//! every byte of it, resp. the specified number, and the error set in the
//! order in which `ARGS` decodes the arguments.

use vstd::prelude::*;
use crate::types::*;
use crate::v2::types::*;
use crate::v2::prim::*;
use crate::v2::prim_core::*;
use crate::v2::prim_core_blob::*;

verus! {

pub spec const I_INT64_TO_STRING: int = 27;
pub spec const I_UINT64_TO_STRING: int = 28;
pub spec const I_PRINTF_STYLE_INT64_TO_STRING: int = 29;
pub spec const I_SMI_TO_STRING_BASE_10: int = 30;
pub spec const I_INT_PARSE: int = 66;

pub spec const R_WRONG_BYTES_TYPE: int = 31;

// ---------------------------------------------------------------------------
// Formatting.

/// The character of digit `d` (`d < 36`): '0'..'9', then 'a'..'z'.
pub open spec fn digit_char(d: nat) -> u8 {
    if d < 10 { (48 + d) as u8 } else { (97 + d - 10) as u8 }
}

/// The digits of `m` in base `b`, most significant first, without leading
/// zeros ("0" for zero).
pub open spec fn digits(m: nat, b: nat) -> Seq<u8>
    decreases m via digits_decreases
{
    if b < 2 || m < b { seq![digit_char(m)] } else { digits(m / b, b).push(digit_char(m % b)) }
}

#[via_fn]
proof fn digits_decreases(m: nat, b: nat) {
    if !(b < 2 || m < b) {
        assert(m / b < m) by (nonlinear_arith) requires b >= 2, m >= b;
    }
}

/// The magnitude `format_integer` writes: `|value|`, or for an unsigned
/// format the value's 64-bit two's complement.
pub open spec fn format_magnitude(value: i64, unsigned: bool) -> nat {
    if value >= 0 { value as nat }
    else if unsigned { (value as int + 0x1_0000_0000_0000_0000int) as nat }
    else { (-(value as int)) as nat }
}

/// The text `format_integer(value, base, unsigned)` produces: a minus sign
/// for a negative signed value, then the digits of the magnitude.
pub open spec fn format_text(value: i64, base: nat, unsigned: bool) -> Seq<u8> {
    let d = digits(format_magnitude(value, unsigned), base);
    if value < 0 && !unsigned { seq![45u8] + d } else { d }
}

/// The value of a digit character in base `b` (`None`: not a digit).
pub open spec fn digit_value(c: u8, b: nat) -> Option<nat> {
    if 48 <= c <= 57 && ((c - 48) as nat) < b { Some((c - 48) as nat) }
    else if 97 <= c <= 122 && ((c - 97 + 10) as nat) < b { Some((c - 97 + 10) as nat) }
    else { None }
}

/// The number a digit string denotes in base `b` (`None`: a non-digit).
pub open spec fn read_digits(s: Seq<u8>, b: nat) -> Option<nat>
    decreases s.len(),
{
    if s.len() == 0 { Some(0) } else {
        match (read_digits(s.drop_last(), b), digit_value(s.last(), b)) {
            (Some(x), Some(d)) => Some(x * b + d),
            _ => None,
        }
    }
}

/// The digits read back to the number, and have no leading zero (what the
/// deleted VeriFast contract `format_result` stated): `digits` is the
/// base-`b` representation.
pub proof fn lemma_digits_read_back(m: nat, b: nat)
    requires 2 <= b <= 36,
    ensures
        read_digits(digits(m, b), b) == Some(m),
        digits(m, b).len() >= 1,
        m > 0 ==> digits(m, b)[0] != 48u8,
    decreases m,
{
    if m < b {
        assert(digits(m, b) =~= seq![digit_char(m)]);
        assert(seq![digit_char(m)].drop_last() =~= Seq::<u8>::empty());
        assert(read_digits(Seq::<u8>::empty(), b) == Some(0nat));
        assert(digit_value(digit_char(m), b) == Some(m));
        assert(seq![digit_char(m)].last() == digit_char(m));
        assert(0nat * b + m == m) by (nonlinear_arith);
        assert(read_digits(seq![digit_char(m)], b) == Some(0nat * b + m));
    } else {
        let q = m / b;
        let d = m % b;
        assert(q < m) by (nonlinear_arith) requires q == m / b, m >= b, b >= 2;
        lemma_digits_read_back(q, b);
        let s = digits(m, b);
        assert(s == digits(q, b).push(digit_char(d)));
        assert(s.drop_last() =~= digits(q, b));
        assert(d < b) by (nonlinear_arith) requires d == m % b, b >= 2;
        assert(digit_value(digit_char(d), b) == Some(d));
        assert(m == q * b + d) by (nonlinear_arith) requires q == m / b, d == m % b, b >= 2;
        assert(q >= 1) by (nonlinear_arith) requires q == m / b, m >= b, b >= 2;
        assert(s.last() == digit_char(d));
        assert(read_digits(s, b) == Some(q * b + d));
        assert(s[0] == digits(q, b)[0]);
    }
}

/// The formatting primitive `index` (one of the four above) with the
/// value `value` and the radix `base` decoded: the new string holds the
/// formatted text.
pub open spec fn format_string_result(p: Program2, h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet,
    value: i64, base: nat, unsigned: bool) -> bool
{
    string_result(p, h, h2, r, format_text(value, base, unsigned))
}

/// `int64_to_string(value, radix)`: an `int64` (else WRONG_OBJECT_TYPE),
/// an `int` radix (`int32_error`), 2..36 (else OUT_OF_RANGE); signed.
/// `printf_style_int64_to_string(value, radix)`: the same, radix 2, 8 or 16
/// (else INVALID_ARGUMENT); the 64-bit two's complement. `uint64_to_string`
/// (an `int64`, base 10, unsigned) and `smi_to_string_base_10` (a smi,
/// base 10, signed).
pub open spec fn format_contract(p: Program2, index: int, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    if index == I_INT64_TO_STRING || index == I_PRINTF_STYLE_INT64_TO_STRING {
        args.len() == 2 ==> match int_val(h, args[0]) {
            None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
            Some(value) => match int32_val(args[1]) {
                None => fails(p, h, h2, r, int32_error(h, args[1])),
                Some(base) => if index == I_INT64_TO_STRING {
                    if 2 <= base <= 36 { format_string_result(p, h, h2, r, value, base as nat, false) }
                    else { fails(p, h, h2, r, R_OUT_OF_RANGE) }
                } else {
                    if base == 2 || base == 8 || base == 16 { format_string_result(p, h, h2, r, value, base as nat, true) }
                    else { fails(p, h, h2, r, R_INVALID_ARGUMENT) }
                },
            },
        }
    } else if index == I_UINT64_TO_STRING {
        args.len() == 1 ==> match int_val(h, args[0]) {
            None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
            Some(value) => format_string_result(p, h, h2, r, value, 10, true),
        }
    } else {
        args.len() == 1 ==> match smi_val(args[0]) {
            None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
            Some(value) => format_string_result(p, h, h2, r, value, 10, false),
        }
    }
}

// ---------------------------------------------------------------------------
// Parsing.

/// `parse_short_decimal`'s digits from position `first` on: decimal digits
/// with `_` separators, a separator neither first nor last. `None`: not
/// such a string.
pub open spec fn decimal_digits(s: Seq<u8>, acc: int, first: bool) -> Option<int>
    decreases s.len(),
{
    if s.len() == 0 { Some(acc) } else {
        let c = s[0];
        let t = s.subrange(1, s.len() as int);
        if 48 <= c <= 57 { decimal_digits(t, 10 * acc + (c - 48), false) }
        else if c == 95 && !first && t.len() > 0 { decimal_digits(t, acc, false) }
        else { None }
    }
}

/// The number `parse_short_decimal` reads from `s`: an optional minus sign,
/// then `decimal_digits` (at least one character).
pub open spec fn short_decimal(s: Seq<u8>) -> Option<int> {
    if s.len() > 0 && s[0] == 45 {
        if s.len() == 1 { None } else {
            match decimal_digits(s.subrange(1, s.len() as int), 0, true) {
                Some(m) => Some(-m),
                None => None,
            }
        }
    } else {
        decimal_digits(s, 0, true)
    }
}

/// `int_parse` once the input's bytes are `s`: smi bounds (else
/// WRONG_OBJECT_TYPE), an `int` block argument (unused); `0 <= from < to <=
/// length` and at most 18 bytes (else OUT_OF_RANGE); the bytes `from..to` a
/// short decimal (else INVALID_ARGUMENT); the integer they denote.
pub open spec fn int_parse_on(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet, s: Seq<u8>) -> bool
{
    match (smi_val(args[1]), smi_val(args[2])) {
        (Some(from), Some(to)) => match int32_val(args[3]) {
            None => fails(p, h, h2, r, int32_error(h, args[3])),
            Some(_) => if !(0 <= from < to <= s.len()) || to - from > 18 {
                fails(p, h, h2, r, R_OUT_OF_RANGE)
            } else {
                match short_decimal(s.subrange(from as int, to as int)) {
                    None => fails(p, h, h2, r, R_INVALID_ARGUMENT),
                    Some(n) => -1_000_000_000_000_000_000int < n < 1_000_000_000_000_000_000int
                        && raw_integer_result(p, h, h2, r, n as i64),
                }
            },
        },
        _ => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
    }
}

/// `int_parse(input, from, to, block)`: a blob (else WRONG_BYTES_TYPE),
/// then `int_parse_on` of its bytes. An argument that may be a blob outside
/// the model (an opaque byte array, TRUSTED.md V5, `blob_maybe_opaque`):
/// that failure, or `int_parse_on` of no bytes (a failure too: an argument
/// error or OUT_OF_RANGE, never a number).
pub open spec fn int_parse_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 4 ==> match blob_bytes(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS) {
        Some(s) => int_parse_on(p, args, h, h2, r, s),
        None => fails(p, h, h2, r, R_WRONG_BYTES_TYPE)
            || (blob_maybe_opaque(p, h, args[0], BLOB_STRINGS_OR_BYTE_ARRAYS, MAX_BYTE_CONTENT_DEPTH)
                && int_parse_on(p, args, h, h2, r, Seq::empty())),
    }
}

// ---------------------------------------------------------------------------
// The family.

pub open spec fn is_format_index(index: int) -> bool {
    index == I_INT64_TO_STRING || index == I_UINT64_TO_STRING
        || index == I_PRINTF_STYLE_INT64_TO_STRING || index == I_SMI_TO_STRING_BASE_10
        || index == I_INT_PARSE
}

/// Opaque: the dispatch tables need only its name (each primitive reveals it).
#[verifier::opaque]
pub open spec fn format_family_contract(p: Program2, index: int, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    if index == I_INT_PARSE { int_parse_contract(p, args, h, h2, r) }
    else { format_contract(p, index, args, h, h2, r) }
}

} // verus!
