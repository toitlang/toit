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

// ---------------------------------------------------------------------------
// Mutable blobs (`Object::mutable_byte_content`, src/objects_runtime.cc).

/// The class tag of byte arrays (`BYTE_ARRAY_TAG`).
pub spec const BYTE_ARRAY_TAG_BITS: u16 = 5;

/// What `Object::mutable_byte_content` makes of a destination argument.
pub enum MutDest {
    /// The bytes `start..start+len` of the byte array `id` of the model
    /// (`Body::Bytes`, not read-only), reached through byte-array slices
    /// and mutable copy-on-write wrappers: nothing is allocated.
    View(int, int, int),
    /// On the way, the immutable copy-on-write wrapper `w` is unshared: a
    /// new byte array holding the bytes `bytes` of its backing (as
    /// `blob_bytes_at` decodes them) becomes its backing and the wrapper
    /// becomes mutable (`unshared`); the view is then `start..start+len` of
    /// the new byte array, or, when the range of an enclosing slice does not
    /// fit (`ok` false), the decoding fails with WRONG_OBJECT_TYPE after the
    /// unsharing.
    Unshare(int, Seq<u8>, bool, int, int),
    /// Fails with root `k` (WRONG_OBJECT_TYPE or PERMISSION_DENIED), heap
    /// unchanged.
    Fail(int),
    /// A byte array outside the model (TRUSTED.md V5) reached without
    /// allocating: WRONG_OBJECT_TYPE, or (a byte array a transferring send
    /// neutered) the empty blob; the heap is unchanged.
    Opaque,
    /// An immutable copy-on-write wrapper whose backing has no bytes in the
    /// model (`blob_bytes_at` is `None`: not a blob, or one outside the
    /// model, which C++ copies too): not stated.
    Other,
}

/// The range `from..to` of a slice applied to a decoded destination
/// (innermost first): out of range is WRONG_OBJECT_TYPE.
pub open spec fn mut_range(d: MutDest, from: i64, to: i64) -> MutDest {
    match d {
        MutDest::View(id, s, l) => if 0 <= from <= to <= l { MutDest::View(id, s + from, to - from) }
            else { MutDest::Fail(R_WRONG_OBJECT_TYPE) },
        MutDest::Unshare(w, b, ok, s, l) => if ok && 0 <= from <= to <= l { MutDest::Unshare(w, b, true, s + from, to - from) }
            else { MutDest::Unshare(w, b, false, 0, 0) },
        _ => d,
    }
}

/// `Object::mutable_byte_content` of `v` with at most `fuel` wrapper
/// instances left: a program-heap (read-only) object fails with
/// PERMISSION_DENIED; a byte array of the model is its bytes; a
/// copy-on-write wrapper (2 fields) follows a mutable one's backing and
/// unshares an immutable one; a byte-array slice (3 fields: a heap object,
/// smi bounds) is the range of what its byte array decodes to; anything
/// else fails with WRONG_OBJECT_TYPE.
pub open spec fn mut_dest_at(p: Program2, h: Seq<HeapObj>, v: Value, fuel: nat) -> MutDest
    decreases fuel,
{
    match v {
        Value::Obj(id) => if (id as int) < h.len() {
            let o = h[id as int];
            let c = o.class_id as int;
            if o.ro { MutDest::Fail(R_PERMISSION_DENIED) }
            else {
                match o.body {
                    Body::Bytes(b) => MutDest::View(id as int, 0, b.len() as int),
                    Body::Instance(f) => if fuel == 0 || c >= p.class_bits.len()
                            || p.class_bits[c] & 0xf != crate::spec_common::INSTANCE_TAG {
                            MutDest::Fail(R_WRONG_OBJECT_TYPE)
                        } else if c == p.builtin[crate::spec_common::BYTE_ARRAY_COW_CLASS] as int {
                            if f.len() < 2 { MutDest::Fail(R_WRONG_OBJECT_TYPE) }
                            else if f[1] == p.roots[crate::spec_common::TRUE_ROOT] {
                                mut_dest_at(p, h, f[0], (fuel - 1) as nat)
                            } else {
                                match blob_bytes_at(p, h, f[0], BLOB_STRINGS_OR_BYTE_ARRAYS, (fuel - 1) as nat) {
                                    Some(b) => MutDest::Unshare(id as int, b, true, 0, b.len() as int),
                                    None => MutDest::Other,
                                }
                            }
                        } else if c == p.builtin[crate::spec_common::BYTE_ARRAY_SLICE_CLASS] as int {
                            if f.len() < 3 { MutDest::Fail(R_WRONG_OBJECT_TYPE) }
                            else {
                                match (f[0], f[1], f[2]) {
                                    (Value::Obj(_), Value::Smi(from), Value::Smi(to)) =>
                                        mut_range(mut_dest_at(p, h, f[0], (fuel - 1) as nat), from, to),
                                    _ => MutDest::Fail(R_WRONG_OBJECT_TYPE),
                                }
                            }
                        } else { MutDest::Fail(R_WRONG_OBJECT_TYPE) },
                    _ => if c < p.class_bits.len() && p.class_bits[c] & 0xf == BYTE_ARRAY_TAG_BITS { MutDest::Opaque }
                        else { MutDest::Fail(R_WRONG_OBJECT_TYPE) },
                }
            }
        } else { MutDest::Fail(R_WRONG_OBJECT_TYPE) },
        _ => MutDest::Fail(R_WRONG_OBJECT_TYPE),
    }
}

pub open spec fn mut_dest(p: Program2, h: Seq<HeapObj>, v: Value) -> MutDest {
    mut_dest_at(p, h, v, MAX_BYTE_CONTENT_DEPTH)
}

/// `h1` is `h` after unsharing the copy-on-write wrapper `w` with a new
/// byte array (appended, writable) holding `b`: the wrapper's backing is
/// the new byte array and it is mutable (field 1 is `true`). The new
/// object's class id is not stated.
pub open spec fn unshared(p: Program2, h: Seq<HeapObj>, h1: Seq<HeapObj>, w: int, b: Seq<u8>) -> bool {
    &&& 0 <= w < h.len() && h[w].body is Instance && h[w].body->Instance_0.len() >= 2
    &&& h1.len() == h.len() + 1
    &&& h1.subrange(0, h.len() as int) == h.update(w, HeapObj {
            body: Body::Instance(h[w].body->Instance_0.update(0, Value::Obj(h.len() as usize))
                .update(1, p.roots[crate::spec_common::TRUE_ROOT])),
            ..h[w] })
    &&& h1[h.len() as int].body == Body::Bytes(b)
    &&& !h1[h.len() as int].ro
}

/// `h` with the bytes `at..at+b.len()` of the byte array `id` replaced by
/// `b` (the other bytes and objects unchanged).
pub open spec fn write_bytes(h: Seq<HeapObj>, id: int, at: int, b: Seq<u8>) -> Seq<HeapObj> {
    let old = bytes_of(h[id]);
    h.update(id, HeapObj {
        body: Body::Bytes(old.subrange(0, at) + b + old.subrange(at + b.len(), old.len() as int)),
        ..h[id] })
}

/// The argument may be a byte array outside the model (TRUSTED.md V5),
/// directly or through the wrappers `blob_bytes_at` follows (copy-on-write
/// wrappers, and slices of every slice class with the range `0..0`): the
/// only case in which `blob_bytes_at` is None and the C++ may see bytes
/// (the empty blob of a neutered array). For every other value without
/// bytes in the model the C++ fails (`_A_T_Blob`: WRONG_BYTES_TYPE).
pub open spec fn blob_maybe_opaque(p: Program2, h: Seq<HeapObj>, v: Value, mode: u8, fuel: nat) -> bool
    decreases fuel,
{
    match v {
        Value::Obj(id) => (id as int) < h.len() && {
            let o = h[id as int];
            let c = o.class_id as int;
            match o.body {
                Body::Bytes(_) | Body::Str(_) => false,
                Body::Instance(f) => fuel > 0 && c < p.class_bits.len()
                    && p.class_bits[c] & 0xf == crate::spec_common::INSTANCE_TAG && (
                    (mode != BLOB_STRINGS_ONLY && c == p.builtin[crate::spec_common::BYTE_ARRAY_COW_CLASS] as int
                        && f.len() >= 2 && blob_maybe_opaque(p, h, f[0], mode, (fuel - 1) as nat))
                    || (((mode != BLOB_STRINGS_ONLY && c == p.builtin[crate::spec_common::BYTE_ARRAY_SLICE_CLASS] as int)
                            || c == p.builtin[STRING_SLICE_CLASS] as int || c == p.builtin[STRING_BYTE_SLICE_CLASS] as int)
                        && f.len() >= 3 && f[1] == Value::Smi(0) && f[2] == Value::Smi(0)
                        && blob_maybe_opaque(p, h, f[0], mode, (fuel - 1) as nat))),
                _ => mode != BLOB_STRINGS_ONLY && c < p.class_bits.len()
                    && p.class_bits[c] & 0xf == BYTE_ARRAY_TAG_BITS,
            }
        },
        _ => false,
    }
}

} // verus!
