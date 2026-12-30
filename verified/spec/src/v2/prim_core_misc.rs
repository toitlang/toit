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

//! Contracts of further core primitives (`prim_core::core_contract`):
//! `word_size`, the float arithmetic `float_add` .. `float_mod`, `float_sqrt`,
//! `byte_array_new` and `string_from_rune`. They follow the C++ primitives
//! of src/primitive_core.cc, including the order in which `ARGS` decodes
//! the arguments.

use vstd::prelude::*;
use crate::types::*;
use crate::v2::types::*;
use crate::v2::prim::*;
use crate::v2::prim_core::*;
use crate::v2::prim_core_blob::*;

verus! {

pub spec const I_FLOAT_ADD: int = 56;
pub spec const I_FLOAT_SUBTRACT: int = 57;
pub spec const I_FLOAT_MULTIPLY: int = 58;
pub spec const I_FLOAT_DIVIDE: int = 59;
pub spec const I_FLOAT_MOD: int = 60;
pub spec const I_FLOAT_SQRT: int = 94;
pub spec const I_BYTE_ARRAY_NEW: int = 122;
pub spec const I_STRING_FROM_RUNE: int = 129;
pub spec const I_WORD_SIZE: int = 177;

// ---------------------------------------------------------------------------
// word_size.

/// `WORD_SIZE` of the target the spec is compiled (and verified) for: the
/// size of a machine word in bytes.
#[cfg(not(target_pointer_width = "32"))]
pub spec const WORD_BYTES: i64 = 8;

#[cfg(target_pointer_width = "32")]
pub spec const WORD_BYTES: i64 = 4;

/// `word_size`: the word size in bytes, heap unchanged.
pub open spec fn word_size_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 0 ==> h2 == h && r == PrimRet::Success(Value::Smi(WORD_BYTES))
}

// ---------------------------------------------------------------------------
// Float arithmetic.

/// The bits of `x + y` (op 0), `x - y` (1), `x * y` (2), `x / y` (3) or
/// `fmod(x, y)` (4) for the receiver's bits `x` and the argument's bits
/// `y`: uninterpreted. TRUSTED through the ensures of `fp::binop`
/// (verified/core/src/prims/fp.rs): the result is a function of (op, x, y)
/// only and is the IEEE-754 binary64 result of that operation (round to
/// nearest even; fmod for op 4); when both operands are NaN the result is a
/// NaN whose PAYLOAD is not specified (on i686 the C++ keeps the
/// receiver's payload and the port the argument's; xtensa/riscv32 differ
/// too). Deliberately not identified with `spec_helpers::double_add` etc.
/// (the bytecodes' operations).
pub uninterp spec fn float_arith_bits(op: u8, x: u64, y: u64) -> u64;

/// `float_add` (op 0), `float_subtract` (1), `float_multiply` (2),
/// `float_divide` (3), `float_mod` (4): `ARGS(double, receiver, double,
/// arg)`, so WRONG_OBJECT_TYPE unless both arguments are doubles (an
/// integer argument is not converted); else a freshly boxed double holding
/// `float_arith_bits(op, receiver, arg)`, or the allocation failure with
/// the heap unchanged.
pub open spec fn float_arith_contract(p: Program2, op: u8, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> match (double_val(h, args[0]), double_val(h, args[1])) {
        (Some(x), Some(y)) => boxed_result(p, h, h2, r, crate::spec_common::DOUBLE_CLASS,
            Body::Double(float_arith_bits(op, x, y))),
        _ => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
    }
}

/// `float_sqrt`: `ARGS(double, receiver)`, so WRONG_OBJECT_TYPE unless the
/// argument is a double; else a freshly boxed double or the allocation
/// failure with the heap unchanged. The VALUE is not stated (the C
/// library's sqrt, `fp::libm_unop`, has no ensures): a port that returns
/// its argument, or any other double, verifies (the review's mutant
/// rv-float-sqrt-identity survives).
pub open spec fn float_sqrt_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 1 ==> match double_val(h, args[0]) {
        Some(x) => exists|bits: u64|
            #[trigger] boxed_result(p, h, h2, r, crate::spec_common::DOUBLE_CLASS, Body::Double(bits)),
        None => fails(p, h, h2, r, R_WRONG_OBJECT_TYPE),
    }
}

// ---------------------------------------------------------------------------
// byte_array_new.

/// `byte_array_new(length, filler)`: `ARGS(int, length, int, filler)` (both
/// decoded before any check), OUT_OF_BOUNDS for a negative length, else a
/// new byte array of `length` bytes, each the low byte of the filler (the
/// `memset`; zero for a zero filler), or the allocation failure with the
/// heap unchanged (also for a length the heap cannot hold).
pub open spec fn byte_array_new_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 2 ==> match int32_val(args[0]) {
        None => fails(p, h, h2, r, int32_error(h, args[0])),
        Some(n) => match int32_val(args[1]) {
            None => fails(p, h, h2, r, int32_error(h, args[1])),
            Some(f) => if n < 0 { fails(p, h, h2, r, R_OUT_OF_BOUNDS) } else {
                byte_array_result(p, h, h2, r, Seq::new(n as nat, |i: int| f as u8))
            },
        },
    }
}

// ---------------------------------------------------------------------------
// string_from_rune.

/// The bytes the C++ primitive writes for code point `c` (UTF-8: one byte
/// up to 0x7f, two up to 0x7ff, three up to 0xffff, else four; each
/// `static_cast<char>` keeps the low byte).
pub open spec fn rune_utf8(c: u32) -> Seq<u8> {
    if c <= 0x7f {
        seq![c as u8]
    } else if c <= 0x7ff {
        seq![(0xc0 | (c >> 6)) as u8, (0x80 | (c & 0x3f)) as u8]
    } else if c <= 0xffff {
        seq![(0xe0 | (c >> 12)) as u8, (0x80 | ((c >> 6) & 0x3f)) as u8, (0x80 | (c & 0x3f)) as u8]
    } else {
        seq![(0xf0 | (c >> 18)) as u8, (0x80 | ((c >> 12) & 0x3f)) as u8,
            (0x80 | ((c >> 6) & 0x3f)) as u8, (0x80 | (c & 0x3f)) as u8]
    }
}

/// A sanity check of `rune_utf8`: the bytes of a Unicode scalar value are
/// one well-formed UTF-8 sequence (Unicode table 3-7, `sound::utf8_ok`).
pub proof fn lemma_rune_utf8_ok(c: u32)
    requires c <= 0x10ffff, !(0xd800 <= c && c <= 0xdfff),
    ensures
        1 <= rune_utf8(c).len() <= 4,
        crate::v2::sound::utf8_seq_len(rune_utf8(c), 0) == rune_utf8(c).len(),
        crate::v2::sound::utf8_ok(rune_utf8(c)),
{
    use crate::v2::sound::{utf8_from, utf8_seq_len};
    let s = rune_utf8(c);
    if c <= 0x7f {
        assert((c as u8) < 0x80) by (bit_vector) requires c <= 0x7f;
    } else if c <= 0x7ff {
        let (b0, b1) = ((0xc0 | (c >> 6)) as u8, (0x80 | (c & 0x3f)) as u8);
        assert(0xc2 <= b0 && b0 <= 0xdf && 0x80 <= b1 && b1 < 0xc0) by (bit_vector)
            requires 0x80 <= c && c <= 0x7ff, b0 == (0xc0 | (c >> 6)) as u8, b1 == (0x80 | (c & 0x3f)) as u8;
    } else if c <= 0xffff {
        let (b0, b1, b2) = ((0xe0 | (c >> 12)) as u8, (0x80 | ((c >> 6) & 0x3f)) as u8, (0x80 | (c & 0x3f)) as u8);
        assert(0xe0 <= b0 && b0 <= 0xef && 0x80 <= b1 && b1 < 0xc0 && 0x80 <= b2 && b2 < 0xc0
            && (b0 == 0xe0 ==> 0xa0 <= b1) && (b0 == 0xed ==> b1 <= 0x9f)) by (bit_vector)
            requires 0x800 <= c && c <= 0xffff, !(0xd800 <= c && c <= 0xdfff),
                b0 == (0xe0 | (c >> 12)) as u8, b1 == (0x80 | ((c >> 6) & 0x3f)) as u8, b2 == (0x80 | (c & 0x3f)) as u8;
    } else {
        let (b0, b1, b2, b3) = ((0xf0 | (c >> 18)) as u8, (0x80 | ((c >> 12) & 0x3f)) as u8,
            (0x80 | ((c >> 6) & 0x3f)) as u8, (0x80 | (c & 0x3f)) as u8);
        assert(0xf0 <= b0 && b0 <= 0xf4 && 0x80 <= b1 && b1 < 0xc0 && 0x80 <= b2 && b2 < 0xc0
            && 0x80 <= b3 && b3 < 0xc0 && (b0 == 0xf0 ==> 0x90 <= b1) && (b0 == 0xf4 ==> b1 <= 0x8f)) by (bit_vector)
            requires 0x10000 <= c && c <= 0x10ffff,
                b0 == (0xf0 | (c >> 18)) as u8, b1 == (0x80 | ((c >> 12) & 0x3f)) as u8,
                b2 == (0x80 | ((c >> 6) & 0x3f)) as u8, b3 == (0x80 | (c & 0x3f)) as u8;
    }
    assert(utf8_seq_len(s, 0) == s.len());
    assert(utf8_from(s, s.len() as int));
    assert(utf8_from(s, 0));
    reveal(crate::v2::sound::utf8_ok);
}

/// `string_from_rune(rune)`: `ARGS(int, rune)`; INVALID_ARGUMENT outside
/// [0, 0x10ffff] (`Utils::MAX_UNICODE`) and for a surrogate (0xd800 ..
/// 0xdfff); else a new string whose bytes are exactly the rune's UTF-8
/// encoding, or the allocation failure with the heap unchanged.
pub open spec fn string_from_rune_contract(p: Program2, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    args.len() == 1 ==> match int32_val(args[0]) {
        None => fails(p, h, h2, r, int32_error(h, args[0])),
        Some(c) => if c < 0 || c > 0x10ffff || (0xd800 <= c && c <= 0xdfff) {
            fails(p, h, h2, r, R_INVALID_ARGUMENT)
        } else {
            string_result(p, h, h2, r, rune_utf8(c as u32))
        },
    }
}

// ---------------------------------------------------------------------------
// The family.

pub open spec fn is_misc_index(index: int) -> bool {
    index == I_WORD_SIZE || (I_FLOAT_ADD <= index <= I_FLOAT_MOD)
        || index == I_FLOAT_SQRT || index == I_BYTE_ARRAY_NEW || index == I_STRING_FROM_RUNE
}

/// The contract of core primitive `index` of this family (`is_misc_index`).
/// Opaque, so that the dispatch tables stay within their resource limits:
/// each primitive reveals it.
#[verifier::opaque]
pub open spec fn misc_contract(p: Program2, index: int, args: Seq<Value>,
    h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool
{
    if index == I_WORD_SIZE { word_size_contract(p, args, h, h2, r) }
    else if I_FLOAT_ADD <= index <= I_FLOAT_MOD {
        float_arith_contract(p, (index - I_FLOAT_ADD) as u8, args, h, h2, r)
    }
    else if index == I_FLOAT_SQRT { float_sqrt_contract(p, args, h, h2, r) }
    else if index == I_BYTE_ARRAY_NEW { byte_array_new_contract(p, args, h, h2, r) }
    else { string_from_rune_contract(p, args, h, h2, r) }
}

} // verus!
