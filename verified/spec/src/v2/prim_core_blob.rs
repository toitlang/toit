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

//! Definitions shared by the contracts of the blob primitives
//! (`prim_core_*`): the bytes of a blob argument as `Object::byte_content`
//! decodes it, and results that are new strings or byte arrays with exactly
//! the stated bytes.

use vstd::prelude::*;
use crate::types::*;
use crate::v2::types::*;
use crate::v2::prim::*;
use crate::v2::prim_core::*;

verus! {

/// Which byte contents a blob argument may have (`Object::byte_content`):
/// strings and string slices only, or strings, byte arrays and their
/// slices and copy-on-write wrappers.
pub spec const BLOB_STRINGS_ONLY: u8 = 0;
pub spec const BLOB_STRINGS_OR_BYTE_ARRAYS: u8 = 1;

/// Indices into `Program.builtin` of the wrapper classes (BUILTIN_CLASS_IDS).
pub spec const STRING_SLICE_CLASS: int = 5;
pub spec const STRING_BYTE_SLICE_CLASS: int = 6;

/// The wrapper instances `Object::byte_content` follows at most.
pub spec const MAX_BYTE_CONTENT_DEPTH: nat = 8;

/// The bytes `Object::byte_content` decodes from `v` (`mode` one of the
/// two above), following at most `fuel` wrapper instances: a string; for
/// `BLOB_STRINGS_OR_BYTE_ARRAYS` a byte array of the model; a string slice
/// or string-byte slice (and for `BLOB_STRINGS_OR_BYTE_ARRAYS` a byte-array
/// slice) of such a blob with smi bounds `0 <= from <= to <= length`, as
/// that range; for `BLOB_STRINGS_OR_BYTE_ARRAYS` a copy-on-write wrapper of
/// such a blob. `None`: anything else, including the byte arrays the model
/// treats as opaque (TRUSTED.md, V5), whose bytes the contracts do not
/// state.
pub open spec fn blob_bytes_at(p: Program2, h: Seq<HeapObj>, v: Value, mode: u8, fuel: nat) -> Option<Seq<u8>>
    decreases fuel,
{
    match v {
        Value::Obj(id) => if (id as int) < h.len() {
            let o = h[id as int];
            let c = o.class_id as int;
            match o.body {
                Body::Str(s) => Some(s),
                Body::Bytes(b) => if mode != BLOB_STRINGS_ONLY { Some(b) } else { None },
                Body::Instance(f) => if fuel == 0 || c >= p.class_bits.len()
                        || p.class_bits[c] & 0xf != crate::spec_common::INSTANCE_TAG { None }
                    else if mode != BLOB_STRINGS_ONLY && c == p.builtin[crate::spec_common::BYTE_ARRAY_COW_CLASS] as int {
                        if f.len() >= 2 { blob_bytes_at(p, h, f[0], mode, (fuel - 1) as nat) } else { None }
                    } else if (mode != BLOB_STRINGS_ONLY && c == p.builtin[crate::spec_common::BYTE_ARRAY_SLICE_CLASS] as int)
                        || c == p.builtin[STRING_SLICE_CLASS] as int || c == p.builtin[STRING_BYTE_SLICE_CLASS] as int {
                        if f.len() >= 3 {
                            match (blob_bytes_at(p, h, f[0], mode, (fuel - 1) as nat), f[1], f[2]) {
                                (Some(s), Value::Smi(from), Value::Smi(to)) =>
                                    if 0 <= from <= to <= s.len() { Some(s.subrange(from as int, to as int)) } else { None },
                                _ => None,
                            }
                        } else { None }
                    } else { None },
                _ => None,
            }
        } else { None },
        _ => None,
    }
}

pub open spec fn blob_bytes(p: Program2, h: Seq<HeapObj>, v: Value, mode: u8) -> Option<Seq<u8>> {
    blob_bytes_at(p, h, v, mode, MAX_BYTE_CONTENT_DEPTH)
}

/// A new string holding exactly the bytes `text` (the heap grows by it), or
/// an out-of-memory result with the heap unchanged.
pub open spec fn string_result(p: Program2, h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet, text: Seq<u8>) -> bool {
    boxed_result(p, h, h2, r, crate::spec_common::STRING_CLASS, Body::Str(text))
}

/// A new byte array holding exactly the bytes `b`, or an out-of-memory
/// result with the heap unchanged.
pub open spec fn byte_array_result(p: Program2, h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet, b: Seq<u8>) -> bool {
    boxed_result(p, h, h2, r, crate::spec_common::BYTE_ARRAY_CLASS, Body::Bytes(b))
}

/// Some failure, the heap unchanged (an argument outside the model).
pub open spec fn fails_some(h: Seq<HeapObj>, h2: Seq<HeapObj>, r: PrimRet) -> bool {
    h2 == h && r is Failure
}

} // verus!
