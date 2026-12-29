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

//! The only module that touches raw memory, verified against an explicit
//! memory-ownership model (TRUSTED.md section 1).
//!
//! Each view wraps memory owned by the C++ VM and exposes it to verified
//! code as a ghost sequence with small contracts. The views own the
//! `vstd::raw_ptr` permissions of that memory (tracked, erased fields);
//! a type invariant per view ties them to the addresses and, for the heap,
//! to the heap model, so the accessors are verified. Trusted: the
//! derivation points that create the permissions (the constructors at the
//! end of this file). See `TRUSTED.md` for each
//! remaining `external_body`.
//!
//! Views of process memory (`StackMem`) are invalidated by every call that
//! may garbage collect: those calls (`Runtime`) take the view by value and
//! the caller derives a new one afterwards (`Runtime::stack`), so no view
//! survives a GC point (enforced by the type system: a moved-from view
//! cannot be used). Object references read from memory are plain words;
//! that none of them is used after a GC point without being re-read from a
//! root is the GC-safety discipline (DESIGN.md).

use vstd::prelude::*;
use vstd::raw_ptr::*;
use core::sync::atomic::{AtomicUsize, Ordering};
use crate::layout::*;
use toit_spec::types::{HeapObj, Body, Value};

/// `HALF_WORD_SIZE` (src/top.h): string lengths and hash codes are half
/// words.
#[cfg(target_pointer_width = "64")]
pub type HalfWord = u32;
#[cfg(target_pointer_width = "32")]
pub type HalfWord = u16;

verus! {

// ---------------------------------------------------------------------------
// The memory model (verified/core/TRUSTED.md section 1, "Memory model").
//
// Every view below owns permissions (`vstd::raw_ptr::PointsTo`) for the VM
// memory it touches, as tracked (erased) fields, and its ghost content is
// defined from them: the value of element `i` of a table is the value of
// the permission at index `i`. A type invariant (`#[verifier::type_invariant]`)
// ties each permission to the address the accessor computes, so that every
// read and write below is verified against vstd's pointer axioms instead
// of trusted. The permissions come from the derivation points (the
// constructors at the end of this file, `ffi::Runtime::stack` and the calls
// that may GC): there the VM's word that the memory is well formed is
// turned into the bundle. That is the trusted part.

/// The word-size modulus `2^WORD_BITS`.
pub open spec fn modulus() -> int {
    usize::MAX as int + 1
}

/// `x` modulo the word size: the result of wrapping address arithmetic.
pub open spec fn wrap(x: int) -> usize {
    (x % modulus()) as usize
}

/// The pointer to element `i` of the array of `T` at `base` (wrapping
/// address arithmetic, with the provenance of `base`).
pub open spec fn at_index<T>(base: *mut T, i: int) -> *mut T {
    ptr_mut_from_data::<T>(PtrData::<T> {
        addr: wrap(base@.addr + i * size_of::<T>()),
        provenance: base@.provenance,
        metadata: (),
    })
}

/// The array `base[0..len)` lies in the address space.
pub open spec fn array_fits<T>(base: *mut T, len: int) -> bool {
    base@.addr + len * size_of::<T>() <= usize::MAX
}

/// Permission `i` of `perms` is element `i` of the array at `base`, and is
/// initialized.
pub open spec fn elem_ok<T>(perms: Map<int, PointsTo<T>>, base: *mut T, i: int) -> bool {
    &&& perms.contains_key(i)
    &&& perms[i].ptr() == at_index(base, i)
    &&& perms[i].is_init()
}

/// The permissions `perms[0..len)` are the initialized elements of the
/// array at `base`, which lies in the address space.
pub open spec fn array_ok<T>(perms: Map<int, PointsTo<T>>, base: *mut T, len: int) -> bool {
    &&& array_fits(base, len)
    &&& forall|i: int| 0 <= i < len ==> #[trigger] elem_ok(perms, base, i)
}

/// The values of the permissions `perms[0..len)`.
pub open spec fn values<T>(perms: Map<int, PointsTo<T>>, len: int) -> Seq<T> {
    Seq::new(len as nat, |i: int| perms[i].value())
}

/// TRUSTED (Rust's semantics of wrapping pointer arithmetic,
/// `pointer::wrapping_add`): the address moves by `count` elements modulo
/// the word size; the provenance stays. Never undefined behavior (the
/// result is only dereferenced through a permission for its address).
/// Used instead of vstd's `with_addr` so that the code is exactly the
/// former trusted bodies' (`getelementptr T`, scaled addressing).
pub assume_specification<T>[<*mut T>::wrapping_add](p: *mut T, count: usize) -> (q: *mut T)
    ensures q == ptr_mut_from_data::<T>(PtrData::<T> {
        addr: wrap(p@.addr + count * size_of::<T>()), provenance: p@.provenance, metadata: () }),
    opens_invariants none
    no_unwind;

/// TRUSTED (as `wrapping_add`, `pointer::wrapping_offset`): a signed count.
pub assume_specification<T>[<*mut T>::wrapping_offset](p: *mut T, count: isize) -> (q: *mut T)
    ensures q == ptr_mut_from_data::<T>(PtrData::<T> {
        addr: wrap(p@.addr + count * size_of::<T>()), provenance: p@.provenance, metadata: () }),
    opens_invariants none
    no_unwind;

/// Wrapping address arithmetic composes: moving the element `i` of the
/// array at `base` by `k` elements gives element `i + k`.
pub proof fn lemma_at_index_move<T>(base: *mut T, i: int, k: int)
    ensures
        ptr_mut_from_data::<T>(PtrData::<T> {
            addr: wrap(at_index(base, i)@.addr + k * size_of::<T>()),
            provenance: at_index(base, i)@.provenance, metadata: () })
            == at_index(base, i + k),
{
    let m = modulus();
    let s = size_of::<T>() as int;
    let b = base@.addr as int;
    assert(at_index(base, i)@.addr as int == (b + i * s) % m);
    vstd::arithmetic::div_mod::lemma_add_mod_noop(b + i * s, k * s, m);
    vstd::arithmetic::div_mod::lemma_mod_twice(b + i * s, m);
    vstd::arithmetic::div_mod::lemma_mod_twice(k * s, m);
    vstd::arithmetic::div_mod::lemma_add_mod_noop((b + i * s) % m, k * s, m);
    assert(b + i * s + k * s == b + (i + k) * s) by (nonlinear_arith);
}

/// The address of element `i` of an array that lies in the address space
/// is exact (no wrapping).
pub proof fn lemma_at_index_exact<T>(base: *mut T, i: int, len: int)
    requires array_fits(base, len), 0 <= i <= len,
    ensures
        wrap(base@.addr + i * size_of::<T>()) == base@.addr + i * size_of::<T>(),
        base@.addr + i * size_of::<T>() <= base@.addr + len * size_of::<T>(),
{
    assert(0 <= i * size_of::<T>() <= len * size_of::<T>()) by (nonlinear_arith)
        requires 0 <= i <= len, size_of::<T>() >= 0;
    vstd::arithmetic::div_mod::lemma_small_mod((base@.addr + i * size_of::<T>()) as nat, modulus() as nat);
}

/// How many elements before a table's start its `pre` pointer is. Odd:
/// the code table's u16 header fields lie at odd distances before the odd
/// entries, so their offsets from `pre + entry` are even, which a 16-bit
/// load's scaled offset can encode.
pub const PRE: usize = 15;

/// A read-only table of `T` (program data: immutable while the program
/// runs). Owns a permission for each element. `pre` is `ptr` moved back by
/// `PRE` elements: `at` addresses element `i` as `pre + (i + PRE)`, so that
/// a read at a constant negative distance from a computed index (a method
/// header before its entry) folds into the load's offset on targets whose
/// loads take only unsigned offsets (Xtensa).
#[verifier::reject_recursive_types(T)]
pub struct Table<T> {
    ptr: *mut T,
    pre: *mut T,
    len: usize,
    perms: Tracked<Map<int, PointsTo<T>>>,
}

impl<T> Table<T> {
    #[verifier::type_invariant]
    spec fn inv(&self) -> bool {
        &&& array_ok(self.perms@, self.ptr, self.len as int)
        &&& self.pre == at_index(self.ptr, -(PRE as int))
        &&& self.len + PRE <= usize::MAX
    }
}

impl<T: Copy> Table<T> {
    /// TRUSTED (derivation point of the program's tables, format note 24):
    /// the elements of the slice `s`, a part of the program image (the
    /// loader makes it with `image::cast_*` from the image's byte slice),
    /// immutable while the view lives and covered by no other view (no
    /// two tables of the image overlap, nor a table and a program-heap
    /// object: `image::regions_ok`, part of the verdict of an untrusted
    /// image; the method-table literal is no object of the heap model,
    /// format note 24): the permissions of its elements, whose
    /// values are the slice's. Replaces `Table::from_raw` for the program's
    /// tables (the policy tables keep it).
    #[verifier::external_body]
    pub fn from_slice(s: &[T]) -> (r: Table<T>)
        ensures r@ == s@,
    {
        let ptr = s.as_ptr() as *mut T;
        Table { ptr, pre: ptr.wrapping_sub(PRE), len: s.len(), perms: Tracked::assume_new() }
    }

    pub closed spec fn view(&self) -> Seq<T> {
        values(self.perms@, self.len as int)
    }

    /// The identity of this view (the cursors into it carry it): its
    /// pointer.
    pub closed spec fn sid(&self) -> *mut T {
        self.ptr
    }

    #[inline(always)]
    pub fn len(&self) -> (r: usize)
        ensures r == self@.len(),
        no_unwind
    {
        self.len
    }

    #[inline(always)]
    pub fn at(&self, i: usize) -> (r: T)
        requires i < self@.len(),
        ensures r == self@[i as int],
        no_unwind
    {
        proof {
            use_type_invariant(self);
            assert(elem_ok(self.perms@, self.ptr, i as int));
            lemma_at_index_move(self.ptr, -(PRE as int), (i + PRE) as int);
        }
        let p = self.pre.wrapping_add(i + PRE);
        *ptr_ref(p, Tracked(self.perms.borrow().tracked_borrow(i as int)))
    }
}

impl Table<u8> {
    /// The table starts at an even address: a u16 at an even index is
    /// 2-byte aligned.
    pub closed spec fn even(&self) -> bool {
        self.ptr@.addr % 2 == 0
    }

    /// `Table::from_slice` of bytes at an even address (the bytecodes:
    /// their u16 header fields are read with aligned loads); `None` if the
    /// slice's address is odd. TRUSTED as `from_slice`; the parity is the
    /// address the body tests.
    #[verifier::external_body]
    pub fn from_slice_even(s: &[u8]) -> (r: Option<Table<u8>>)
        ensures r matches Some(t) ==> t@ == s@ && t.even(),
    {
        if (s.as_ptr() as usize) & 1 != 0 { return None; }
        let ptr = s.as_ptr() as *mut u8;
        Some(Table { ptr, pre: ptr.wrapping_sub(PRE), len: s.len(), perms: Tracked::assume_new() })
    }

    /// The little-endian u16 at the even index `i` of a table at an even
    /// address. TRUSTED (aligned load): one 16-bit load of the two bytes
    /// the table's permissions cover (`u16::from_le`, so on any byte
    /// order), for targets without unaligned 16-bit loads (Xtensa, the
    /// ESP32 RISC-V cores), where the two byte loads, shift and or cost
    /// four to six instructions (format note 21).
    #[verifier::external_body]
    #[inline(always)]
    pub fn u16_at_even(&self, i: usize) -> (r: u16)
        requires self.even(), i % 2 == 0, i + 1 < self@.len(),
        ensures r == (self@[i as int] as u16) | ((self@[i + 1] as u16) << 8u16),
    {
        // SAFETY: `ptr[i..i+2)` lies in the table (the permissions cover
        // `ptr[0..len)`), immutable while the view lives; `ptr + i` is
        // 2-byte aligned (`ptr` and `i` are even). It is computed as
        // `pre + (i + PRE)` (`pre` is `ptr - PRE`: `from_raw` and the type
        // invariant), so that the header's negative distance folds into the
        // load's offset.
        unsafe { u16::from_le(*(self.pre.wrapping_add(i + PRE) as *const u16)) }
    }

    /// The cursor at index `i` (wrapping address arithmetic; reading
    /// through it requires the index to lie in the table, `Ip::byte`).
    #[inline(always)]
    pub fn cursor(&self, i: usize) -> (r: Ip)
        ensures r@ == i, r.sid() == self.sid(),
    {
        Cursor { ptr: self.ptr.wrapping_add(i), base: Ghost(self.ptr), idx: Ghost(i as int) }
    }
}

/// `wrapping_sub` is subtraction modulo the word size.
pub proof fn lemma_wrapping_sub(a: usize, c: usize)
    ensures vstd::wrapping::usize_specs::wrapping_sub(a, c) as int == (a as int - c as int) % modulus(),
{
    let m = modulus();
    if (a as int) < (c as int) {
        vstd::arithmetic::div_mod::lemma_mod_multiples_vanish(1, a as int - c as int, m);
        vstd::arithmetic::div_mod::lemma_small_mod((a as int - c as int + m) as nat, m as nat);
    } else {
        vstd::arithmetic::div_mod::lemma_small_mod((a as int - c as int) as nat, m as nat);
    }
}

/// The global variables of the process (mutable words, GC roots). Owns a
/// permission for each.
pub struct Globals {
    ptr: *mut usize,
    len: usize,
    perms: Tracked<Map<int, PointsTo<usize>>>,
}

impl Globals {
    #[verifier::type_invariant]
    spec fn inv(&self) -> bool {
        array_ok(self.perms@, self.ptr, self.len as int)
    }

    pub closed spec fn view(&self) -> Seq<usize> {
        values(self.perms@, self.len as int)
    }

    #[inline(always)]
    pub fn len(&self) -> (r: usize)
        ensures r == self@.len(),
    {
        self.len
    }

    #[inline(always)]
    pub fn at(&self, i: usize) -> (r: usize)
        requires i < self@.len(),
        ensures r == self@[i as int],
    {
        proof {
            use_type_invariant(self);
            assert(elem_ok(self.perms@, self.ptr, i as int));
            lemma_at_index_exact(self.ptr, i as int, self.len as int);
        }
        let p = self.ptr.wrapping_add(i);
        *ptr_ref(p, Tracked(self.perms.borrow().tracked_borrow(i as int)))
    }

    #[inline(always)]
    pub fn set(&mut self, i: usize, v: usize)
        requires i < old(self)@.len(),
        ensures final(self)@ == old(self)@.update(i as int, v),
    {
        proof {
            use_type_invariant(&*self);
            assert(elem_ok(self.perms@, self.ptr, i as int));
            lemma_at_index_exact(self.ptr, i as int, self.len as int);
        }
        let ghost old_view = self@;
        let p = self.ptr.wrapping_add(i);
        write_elem(Tracked(self.perms.borrow_mut()), Ghost(self.ptr), Ghost(self.len as int), Ghost(i as int), p, v);
        proof {
            assert(self@ =~= old_view.update(i as int, v));
        }
    }
}

/// Stores `v` into element `k` of the array at `base` through `p` (its
/// pointer), with the permission at key `k`: the permissions stay the
/// array's, with the value of `k` replaced. The callers pass a tracked
/// mutable borrow of the view's permission field, so that the view's type
/// invariant is checked at the end of this call, against this contract
/// (Verus' rule for a mutable borrow of a field of a type with a type
/// invariant; hence `no_unwind`). The borrow is erased: no pointer to the
/// view is passed at run time, so the view can stay in registers.
#[inline(always)]
fn write_elem<T>(Tracked(perms): Tracked<&mut Map<int, PointsTo<T>>>, Ghost(base): Ghost<*mut T>,
                 Ghost(len): Ghost<int>, Ghost(k): Ghost<int>, p: *mut T, v: T)
    requires
        array_ok(*old(perms), base, len),
        0 <= k < len,
        p == at_index(base, k),
    ensures
        array_ok(*final(perms), base, len),
        values(*final(perms), len) == values(*old(perms), len).update(k, v),
    no_unwind
{
    proof { assert(elem_ok(*perms, base, k)); }
    let ghost p0 = *perms;
    ptr_mut_write(p, Tracked(perms.tracked_borrow_mut(k)), v);
    proof {
        assert forall|j: int| 0 <= j < len implies #[trigger] elem_ok(*perms, base, j) by {
            assert(elem_ok(p0, base, j));
        }
        assert(values(*perms, len) =~= values(p0, len).update(k, v));
    }
}

/// The array of the running task's Stack object: frame records at the
/// bottom, the object stack at the top. Only valid until the next call that
/// may GC (those consume it). Owns a permission for each array word and
/// for the three header words the core keeps up to date.
pub struct StackMem {
    /// Untagged address of the Stack object.
    object: *mut usize,
    /// Address of array element 0.
    array: *mut usize,
    len: usize,
    /// The array words by index.
    words: Tracked<Map<int, PointsTo<usize>>>,
    /// The header words by word offset: words `0..=STACK_BCI_WORD` of the
    /// object, of which the core accesses the last three (`is_hdr_word`).
    hdr: Tracked<Map<int, PointsTo<usize>>>,
}

/// The header words of the Stack object the core accesses.
pub open spec fn is_hdr_word(word: usize) -> bool {
    word == STACK_TOP_WORD || word == STACK_FRAME_TOP_WORD || word == STACK_BCI_WORD
}

/// The header permissions of a Stack object at `object`.
pub open spec fn hdr_ok(hdr: Map<int, PointsTo<usize>>, object: *mut usize) -> bool {
    &&& array_fits(object, (STACK_BCI_WORD + 1) as int)
    &&& forall|w: usize| is_hdr_word(w) ==> #[trigger] elem_ok(hdr, object, w as int)
}

/// `write_elem` for the header words.
#[inline(always)]
fn write_hdr(Tracked(hdr): Tracked<&mut Map<int, PointsTo<usize>>>, Ghost(object): Ghost<*mut usize>,
             word: usize, p: *mut usize, v: usize)
    requires
        hdr_ok(*old(hdr), object),
        is_hdr_word(word),
        p == at_index(object, word as int),
    ensures
        hdr_ok(*final(hdr), object),
        final(hdr)[word as int].value() == v,
        forall|w: usize| w != word ==> #[trigger] final(hdr)[w as int] == old(hdr)[w as int],
    no_unwind
{
    proof { assert(elem_ok(*hdr, object, word as int)); }
    let ghost h0 = *hdr;
    ptr_mut_write(p, Tracked(hdr.tracked_borrow_mut(word as int)), v);
    proof {
        assert forall|w: usize| is_hdr_word(w) implies #[trigger] elem_ok(*hdr, object, w as int) by {
            assert(elem_ok(h0, object, w as int));
            if w != word {
                assert(w as int != word as int);
            }
        }
        assert forall|w: usize| w != word implies #[trigger] hdr[w as int] == h0[w as int] by {
            assert(w as int != word as int);
        }
    }
}

impl StackMem {
    #[verifier::type_invariant]
    spec fn inv(&self) -> bool {
        &&& array_ok(self.words@, self.array, self.len as int)
        &&& hdr_ok(self.hdr@, self.object)
    }

    pub closed spec fn view(&self) -> Seq<usize> {
        values(self.words@, self.len as int)
    }

    /// The identity of this view of the stack array: the cursors (`Slot`)
    /// derived from it carry it, and only a view with the same identity can
    /// be read or written through them. It is the array's pointer
    /// (address and provenance): a cursor with the same identity points
    /// into this array, whatever view it was made from. The accessors below
    /// keep it; a view replaced at a GC point (`ffi::Runtime`) has an
    /// identity no contract relates to the old one.
    pub closed spec fn sid(&self) -> *mut usize {
        self.array
    }

    #[inline(always)]
    pub fn len(&self) -> (r: usize)
        ensures r == self@.len(),
    {
        self.len
    }

    /// The cursor at array index `i` (`i == len` is the end, not readable).
    #[inline(always)]
    pub fn slot(&self, i: usize) -> (r: Slot)
        requires i <= self@.len(),
        ensures r@ == i, r.sid() == self.sid(),
    {
        proof {
            use_type_invariant(self);
            lemma_at_index_exact(self.array, i as int, self.len as int);
        }
        Cursor { ptr: self.array.wrapping_add(i), base: Ghost(self.array), idx: Ghost(i as int) }
    }

    #[inline(always)]
    pub fn read(&self, i: usize) -> (r: usize)
        requires i < self@.len(),
        ensures r == self@[i as int],
    {
        self.slot(0).read(i, self)
    }

    #[inline(always)]
    pub fn write(&mut self, i: usize, v: usize)
        requires i < old(self)@.len(),
        ensures
            final(self)@ == old(self)@.update(i as int, v),
            final(self).sid() == old(self).sid(),
            forall|w: usize| #[trigger] final(self).hdr(w) == old(self).hdr(w),
    {
        let s = self.slot(0);
        s.write(i, v, self)
    }

    /// The array index of a cursor into this view.
    #[inline(always)]
    pub fn index(&self, s: Slot) -> (r: usize)
        requires s.sid() == self.sid(), 0 <= s@ <= self@.len(), self@.len() < MAX_STACK_LENGTH,
        ensures r == s@,
    {
        s.diff(self.slot(0))
    }

    /// Copies `n` words from `from..from+n` to `to..to+n` (memmove). Used
    /// for the arguments of tail calls and INVOKE_BLOCK. `copy_words` gets the array pointer and the permissions
    /// (erased), not the view, so that the view can stay in registers.
    #[inline(always)]
    pub fn copy_within(&mut self, from: usize, to: usize, n: usize)
        requires
            from + n <= old(self)@.len(),
            to + n <= old(self)@.len(),
        ensures
            final(self)@.len() == old(self)@.len(),
            forall|i: int| 0 <= i < final(self)@.len() ==> #[trigger] final(self)@[i] ==
                (if to <= i < to + n { old(self)@[i - to + from] } else { old(self)@[i] }),
            final(self).sid() == old(self).sid(),
            forall|w: usize| #[trigger] final(self).hdr(w) == old(self).hdr(w),
    {
        proof { use_type_invariant(&*self); }
        copy_words(self.array, Ghost(self.len as int), Tracked(self.words.borrow_mut()), from, to, n);
    }

    /// The header words of the Stack object (outside the array): word
    /// `word` of the object. The core keeps the task's top, frame top and
    /// bci there (`STACK_TOP_WORD`, `STACK_FRAME_TOP_WORD`,
    /// `STACK_BCI_WORD`) across calls that may GC.
    pub closed spec fn hdr(&self, word: usize) -> usize {
        self.hdr@[word as int].value()
    }

    /// The header fields the core keeps up to date (top, frame top, bci).
    #[inline(always)]
    pub fn header(&self, word: usize) -> (r: usize)
        requires word == STACK_TOP_WORD || word == STACK_FRAME_TOP_WORD || word == STACK_BCI_WORD,
        ensures r == self.hdr(word),
    {
        proof {
            use_type_invariant(self);
            assert(elem_ok(self.hdr@, self.object, word as int));
            lemma_at_index_exact(self.object, word as int, (STACK_BCI_WORD + 1) as int);
        }
        let p = self.object.wrapping_add(word);
        *ptr_ref(p, Tracked(self.hdr.borrow().tracked_borrow(word as int)))
    }

    #[inline(always)]
    pub fn set_header(&mut self, word: usize, v: usize)
        requires word == STACK_TOP_WORD || word == STACK_FRAME_TOP_WORD || word == STACK_BCI_WORD,
        ensures
            final(self)@ == old(self)@,
            final(self).sid() == old(self).sid(),
            final(self).hdr(word) == v,
            forall|w: usize| w != word ==> #[trigger] final(self).hdr(w) == old(self).hdr(w),
    {
        proof {
            use_type_invariant(&*self);
            lemma_at_index_exact(self.object, word as int, (STACK_BCI_WORD + 1) as int);
        }
        let p = self.object.wrapping_add(word);
        write_hdr(Tracked(self.hdr.borrow_mut()), Ghost(self.object), word, p, v);
    }
}


/// Moves stack words in place. When the destination starts above the
/// source, copy from the end so an overlapping write preserves unread words.
#[inline(always)]
fn copy_words(array: *mut usize, Ghost(len): Ghost<int>, Tracked(words): Tracked<&mut Map<int, PointsTo<usize>>>,
              from: usize, to: usize, n: usize)
    requires
        array_ok(*old(words), array, len),
        len <= usize::MAX,
        from + n <= len,
        to + n <= len,
    ensures
        array_ok(*final(words), array, len),
        forall|i: int| 0 <= i < len ==> #[trigger] final(words)[i].value() ==
            (if to <= i < to + n { old(words)[i - to + from].value() } else { old(words)[i].value() }),
    no_unwind
{
    if from == to { return; }
    let mut done = 0usize;
    while done < n
        invariant
            done <= n, from + n <= len, to + n <= len, len <= usize::MAX,
            array_ok(*words, array, len),
            forall|i: int| 0 <= i < len ==> #[trigger] words[i].value() ==
                (if (if from < to { to + n - done <= i < to + n } else { to <= i < to + done }) {
                    old(words)[i - to + from].value()
                } else { old(words)[i].value() }),
        decreases n - done,
    {
        let offset = if from < to { n - 1 - done } else { done };
        let src = from + offset;
        let dst = to + offset;
        proof { assert(elem_ok(*words, array, src as int)); }
        let value = *ptr_ref(array.wrapping_add(src), Tracked(words.tracked_borrow(src as int)));
        let ghost previous = *words;
        write_elem(Tracked(words), Ghost(array), Ghost(len), Ghost(dst as int), array.wrapping_add(dst), value);
        proof {
            assert forall|i: int| 0 <= i < len implies #[trigger] words[i].value() ==
                (if i == dst { value } else { previous[i].value() }) by {
                assert(values(*words, len)[i] == values(previous, len).update(dst as int, value)[i]);
            }
        }
        done += 1;
    }
}

/// A cursor into the elements of a view: a pointer to element `self@` of
/// the view with identity `sid()`. The run loop keeps the object-stack top,
/// the top frame's limit, the frame top and the array end (`Slot`, into a
/// `StackMem`) and the instruction pointer (`Ip`, into the bytecodes) in
/// cursors (registers), so that a slot access or an operand fetch is one
/// load relative to a register. Arithmetic on a cursor is plain address
/// arithmetic (wrapping, never dereferenced by itself); reads and writes
/// require the index to lie in the view the cursor belongs to (cursors are
/// created only by `StackMem::slot` and `Table::<u8>::cursor`). The base
/// pointer and the index are ghost: a cursor is one pointer at run time.
pub struct Cursor<T> {
    ptr: *mut T,
    base: Ghost<*mut T>,
    idx: Ghost<int>,
}

impl<T> Clone for Cursor<T> {
    #[inline(always)]
    fn clone(&self) -> (r: Self)
        ensures r == *self,
    {
        proof { use_type_invariant(self); }
        Cursor { ptr: self.ptr, base: self.base, idx: self.idx }
    }
}

impl<T> Copy for Cursor<T> {}

/// A cursor into the stack array.
pub type Slot = Cursor<usize>;

/// A cursor into the bytecodes: the instruction pointer.
pub type Ip = Cursor<u8>;

impl<T> Cursor<T> {
    /// The pointer is element `idx` of the array at `base`.
    #[verifier::type_invariant]
    spec fn inv(&self) -> bool {
        self.ptr == at_index(self.base@, self.idx@)
    }

    pub closed spec fn view(&self) -> int {
        self.idx@
    }

    /// The array the cursor points into (its view's identity).
    pub closed spec fn sid(&self) -> *mut T {
        self.base@
    }

    /// The cursor `k` elements further (negative: towards index 0).
    #[inline(always)]
    pub fn offset(self, k: isize) -> (r: Cursor<T>)
        ensures r@ == self@ + k, r.sid() == self.sid(),
    {
        proof {
            use_type_invariant(&self);
            lemma_at_index_move(self.base@, self.idx@, k as int);
        }
        Cursor { ptr: self.ptr.wrapping_offset(k), base: self.base, idx: Ghost(self.idx@ + k) }
    }
}

impl Cursor<u8> {
    /// The number of elements from `o` to `self` (cursors of the same view,
    /// less than 2^28 elements apart).
    #[inline(always)]
    pub fn diff(self, o: Cursor<u8>) -> (r: usize)
        requires self.sid() == o.sid(), 0 <= o@ <= self@, self@ - o@ < 0x1000_0000,
        ensures r == self@ - o@,
    {
        proof { use_type_invariant(&self); use_type_invariant(&o); }
        let d = self.ptr.addr().wrapping_sub(o.ptr.addr());
        proof { lemma_cursor_diff(self.base@, self.idx@, o.idx@); }
        d / core::mem::size_of::<u8>()
    }

    /// Byte `self@ + k` of the table (the bytecodes).
    #[inline(always)]
    pub fn byte(self, k: usize, t: &Table<u8>) -> (r: u8)
        requires self.sid() == t.sid(), 0 <= self@ + k < t@.len(),
        ensures r == t@[self@ + k],
    {
        proof {
            use_type_invariant(&self);
            use_type_invariant(t);
            assert(elem_ok(t.perms@, t.ptr, self@ + k));
            lemma_at_index_move(t.ptr, self@, k as int);
        }
        let p = self.ptr.wrapping_add(k);
        *ptr_ref(p, Tracked(t.perms.borrow().tracked_borrow(self@ + k)))
    }
}

impl Cursor<usize> {
    /// The number of elements from `o` to `self` (cursors of the same view,
    /// less than 2^28 elements apart).
    #[inline(always)]
    pub fn diff(self, o: Cursor<usize>) -> (r: usize)
        requires self.sid() == o.sid(), 0 <= o@ <= self@, self@ - o@ < 0x1000_0000,
        ensures r == self@ - o@,
    {
        proof { use_type_invariant(&self); use_type_invariant(&o); }
        let d = self.ptr.addr().wrapping_sub(o.ptr.addr());
        proof { lemma_cursor_diff(self.base@, self.idx@, o.idx@); }
        d / WORD_SIZE
    }

    /// Element `self@ + n` of the view.
    #[inline(always)]
    pub fn read(self, n: usize, mem: &StackMem) -> (r: usize)
        requires self.sid() == mem.sid(), 0 <= self@ + n < mem@.len(),
        ensures r == mem@[self@ + n],
    {
        proof {
            use_type_invariant(&self);
            use_type_invariant(mem);
            assert(elem_ok(mem.words@, mem.array, self@ + n));
            lemma_at_index_move(mem.array, self@, n as int);
        }
        let p = self.ptr.wrapping_add(n);
        *ptr_ref(p, Tracked(mem.words.borrow().tracked_borrow(self@ + n)))
    }

    /// Stores `v` into element `self@ + n` of the view.
    #[inline(always)]
    pub fn write(self, n: usize, v: usize, mem: &mut StackMem)
        requires self.sid() == old(mem).sid(), 0 <= self@ + n < old(mem)@.len(),
        ensures
            final(mem)@ == old(mem)@.update(self@ + n, v),
            final(mem).sid() == old(mem).sid(),
            forall|w: usize| #[trigger] final(mem).hdr(w) == old(mem).hdr(w),
    {
        proof {
            use_type_invariant(&self);
            use_type_invariant(&*mem);
            assert(elem_ok(mem.words@, mem.array, self@ + n));
            lemma_at_index_move(mem.array, self@, n as int);
        }
        let p = self.ptr.wrapping_add(n);
        write_elem(Tracked(mem.words.borrow_mut()), Ghost(mem.array), Ghost(mem.len as int), Ghost(self@ + n), p, v);
    }

    /// `self` lies before `o` (two cursors into the array of `mem`, the end
    /// included): a pointer comparison.
    #[inline(always)]
    pub fn lt(self, o: Cursor<usize>, mem: &StackMem) -> (r: bool)
        requires
            self.sid() == mem.sid(), o.sid() == mem.sid(),
            0 <= self@ <= mem@.len(), 0 <= o@ <= mem@.len(),
        ensures r == (self@ < o@),
    {
        proof {
            use_type_invariant(&self);
            use_type_invariant(&o);
            use_type_invariant(mem);
            lemma_at_index_exact(mem.array, self@, mem.len as int);
            lemma_at_index_exact(mem.array, o@, mem.len as int);
            assert((self@ < o@) == (self@ * WORD_SIZE < o@ * WORD_SIZE)) by (nonlinear_arith);
        }
        self.ptr.addr() < o.ptr.addr()
    }
}

/// The distance of two cursors into the same array, less than 2^28
/// elements apart (`diff`): exact, whatever the wrapping of the addresses.
pub proof fn lemma_cursor_diff<T>(base: *mut T, i: int, j: int)
    requires 0 <= j <= i, i - j < 0x1000_0000, size_of::<T>() == WORD_SIZE || size_of::<T>() == 1,
    ensures
        vstd::wrapping::usize_specs::wrapping_sub(
            at_index(base, i)@.addr, at_index(base, j)@.addr) as int / (size_of::<T>() as int) == i - j,
{
    let m = modulus();
    let s = size_of::<T>() as int;
    let b = base@.addr as int;
    let a = at_index(base, i)@.addr;
    let c = at_index(base, j)@.addr;
    assert(a as int == (b + i * s) % m);
    assert(c as int == (b + j * s) % m);
    lemma_wrapping_sub(a, c);
    vstd::arithmetic::div_mod::lemma_sub_mod_noop(b + i * s, b + j * s, m);
    assert(b + i * s - (b + j * s) == (i - j) * s) by (nonlinear_arith);
    assert(0 <= (i - j) * s < m) by (nonlinear_arith)
        requires 0 <= i - j < 0x1000_0000, s == WORD_SIZE || s == 1, m == modulus();
    vstd::arithmetic::div_mod::lemma_small_mod(((i - j) * s) as nat, m as nat);
    assert(((i - j) * s) / s == i - j) by (nonlinear_arith) requires s > 0;
}

/// The class id and class tag a header word encodes (`HeapObject::header`
/// is the smi `class_id << CLASS_ID_OFFSET | class_tag`, plus GC bits above
/// the tag the core does not read).
pub open spec fn hdr_class_id(h: usize) -> usize {
    (((h as isize) >> 1usize) as usize) >> CLASS_ID_OFFSET
}

/// A header whose class id is below 2^16 is no negative smi: its class id
/// is one logical shift (on 32-bit targets the arithmetic shift of the smi
/// tag and the shift of the class id are two instructions).
pub proof fn lemma_class_id_shift(h: usize)
    ensures hdr_class_id(h) < 0x1_0000 ==> h >> 6usize == hdr_class_id(h),
{
    assert(CLASS_ID_OFFSET == 5);
    assert((((((h as isize) >> 1usize) as usize) >> 5usize) < 0x1_0000) ==> h >> 6usize == ((((h as isize) >> 1usize) as usize) >> 5usize)) by (bit_vector);
}

pub open spec fn hdr_class_tag(h: usize) -> usize {
    (((h as isize) >> 1usize) as usize) & CLASS_TAG_MASK
}

/// Word `k` of an object of the model is one the verified accessors use:
/// the header, an instance's fields, an array's length and elements.
pub open spec fn is_word(o: HeapObj, k: int) -> bool {
    k == 0 || match o.body {
        Body::Instance(f) => 1 <= k < 1 + f.len(),
        Body::Array(e) => 1 <= k < 2 + e.len(),
        Body::Double(_) | Body::LargeInt(_) => 1 <= k < 1 + VALUE_WORDS,
        _ => false,
    }
}

/// The number of those words.
pub open spec fn obj_words(o: HeapObj) -> int {
    match o.body {
        Body::Instance(f) => 1 + f.len() as int,
        Body::Array(e) => 2 + e.len() as int,
        Body::Double(_) | Body::LargeInt(_) => 1 + VALUE_WORDS,
        _ => 1,
    }
}

/// The payload of a double (its bits) or large integer (its two's
/// complement).
pub open spec fn value64(o: HeapObj) -> u64 {
    match o.body {
        Body::Double(b) => b,
        Body::LargeInt(x) => x as u64,
        _ => 0,
    }
}

/// Word `j` of a 64-bit payload `b` in native byte order.
#[cfg(target_pointer_width = "64")]
pub open spec fn value_word(b: u64, j: int) -> usize {
    b as usize
}

#[cfg(target_pointer_width = "32")]
pub open spec fn value_word(b: u64, j: int) -> usize {
    #[cfg(target_endian = "little")]
    let low = j == 0;
    #[cfg(target_endian = "big")]
    let low = j == 1;
    if low { (b & 0xffff_ffffu64) as usize } else { (b >> 32u64) as usize }
}

/// TRUSTED (the layout of the heap model, TRUSTED.md section 1 "Memory
/// model", V2; the same facts as verified/CONTRACTS.toml's bridge `heap`):
/// the value `v` of word `k` of an object agrees with the model `o`. The
/// header decodes to the object's class id and to its class' tag; the
/// fields of an instance are words `INSTANCE_FIELDS_WORD..`; an array has
/// its length at `ARRAY_LENGTH_WORD` and its elements from
/// `ARRAY_ELEMENTS_WORD`; references are encoded by `abs::enc` (smis and
/// tagged addresses); a double's bits and a large integer's value are the
/// words from `DOUBLE_VALUE_WORD` resp. `LARGE_INTEGER_VALUE_WORD`
/// (`value_word`). Checked against the C++ by the layout check.
pub open spec fn word_val(o: HeapObj, cb: Seq<u16>, addrs: Seq<usize>, k: int, v: usize) -> bool {
    if k == 0 {
        &&& hdr_class_id(v) == o.class_id
        &&& (o.class_id as int) < cb.len() ==> hdr_class_tag(v) == (cb[o.class_id as int] & 0xf) as usize
    } else {
        match o.body {
            Body::Instance(f) => v == crate::abs::enc(addrs, f[k - INSTANCE_FIELDS_WORD]),
            Body::Array(e) =>
                if k == ARRAY_LENGTH_WORD { v == e.len() } else { v == crate::abs::enc(addrs, e[k - ARRAY_ELEMENTS_WORD]) },
            Body::Double(_) => v == value_word(value64(o), k - DOUBLE_VALUE_WORD),
            Body::LargeInt(_) => v == value_word(value64(o), k - LARGE_INTEGER_VALUE_WORD),
            _ => true,
        }
    }
}

/// The memory of the heap model's objects: one permission per word the
/// verified accessors read or write (key: object id and word index), the
/// exposed provenance of the heap (addresses are computed from tagged
/// words), and the model itself (ghost). Strings and byte arrays add the
/// half words of a string (length, hash code; key: object id and byte
/// offset), their header words (`bwords`: the external length and address
/// of a string, the length, tag and address of a byte array), their
/// content bytes (key: object id and index) and, per object, the pointer
/// to its content (`cptrs`: inline in the object, or the external
/// address). The remembered-set bookkeeping of the model (GENERATIONAL.md
/// section 3.3, `Heap::inv`): the young objects are the ids from
/// `young_base` on (the objects allocated since the last collection;
/// allocation appends), and `running` is the running task's stack object
/// (its words are the core's `StackMem`, written without a barrier; its
/// model contents are those of its last suspension).
pub tracked struct HeapMem {
    pub tracked word_exposures: Map<int, IsExposed>,
    pub tracked exposed: IsExposed,
    pub tracked words: Map<(int, int), PointsTo<usize>>,
    pub tracked halves: Map<(int, int), PointsTo<HalfWord>>,
    pub tracked bwords: Map<(int, int), PointsTo<usize>>,
    pub tracked bytes: Map<(int, int), PointsTo<u8>>,
    pub ghost cptrs: Seq<*mut u8>,
    pub ghost objs: Seq<HeapObj>,
    pub ghost addrs: Seq<usize>,
    pub ghost class_bits: Seq<u16>,
    pub ghost young_base: int,
    pub ghost running: int,
    /// The remembered-set card bytes (one permission per distinct card of a
    /// writable object; `Heap::inv`). Inside the heap model so that a store
    /// and its barrier are one mutation of it.
    pub tracked cards: CardBytes,
}

/// Word pointers retain the provenance of the semispace that supplied them.
pub open spec fn word_exposure(m: HeapMem, id: int) -> IsExposed {
    if m.word_exposures.contains_key(id) { m.word_exposures[id] } else { m.exposed }
}

proof fn object_exposure(tracked m: &HeapMem, id: int) -> (tracked token: IsExposed)
    ensures token == word_exposure(*m, id),
{
    if m.word_exposures.contains_key(id) { *m.word_exposures.tracked_borrow(id) } else { m.exposed }
}

pub open spec fn obj_ptr(m: HeapMem, id: int) -> *mut usize {
    ptr_mut_from_data::<usize>(PtrData::<usize> {
        addr: (m.addrs[id] - HEAP_TAG) as usize, provenance: word_exposure(m, id)@, metadata: () })
}

/// The byte address `a` as a pointer with the heap's exposed provenance.
pub open spec fn addr_ptr(m: HeapMem, a: int) -> *mut u8 {
    ptr_mut_from_data::<u8>(PtrData::<u8> { addr: a as usize, provenance: m.exposed@, metadata: () })
}

/// The half word at byte offset `off` of object `id`.
pub open spec fn half_ptr(m: HeapMem, id: int, off: int) -> *mut HalfWord {
    ptr_mut_from_data::<HalfWord>(PtrData::<HalfWord> {
        addr: (m.addrs[id] - HEAP_TAG + off) as usize, provenance: m.exposed@, metadata: () })
}

/// Object `id` lies in the address space.
pub open spec fn obj_fits(m: HeapMem, id: int) -> bool {
    &&& m.addrs[id] >= HEAP_TAG
    &&& (m.addrs[id] - HEAP_TAG) + WORD_SIZE * obj_words(m.objs[id]) <= usize::MAX
}

/// The permission of word `k` of object `id` is that word's, initialized,
/// and its value agrees with the model.
pub open spec fn word_ok(m: HeapMem, id: int, k: int) -> bool {
    &&& m.words.contains_key((id, k))
    &&& m.words[(id, k)].ptr() == at_index(obj_ptr(m, id), k)
    &&& m.words[(id, k)].is_init()
    &&& word_val(m.objs[id], m.class_bits, m.addrs, k, m.words[(id, k)].value())
}

/// The half word at byte offset `off` of object `id`.
pub open spec fn half_ok(m: HeapMem, id: int, off: int) -> bool {
    &&& m.halves.contains_key((id, off))
    &&& m.halves[(id, off)].ptr() == half_ptr(m, id, off)
    &&& m.halves[(id, off)].is_init()
}

/// Header word `k` of the string or byte array `id`, and its value.
pub open spec fn bword_ok(m: HeapMem, id: int, k: int) -> bool {
    &&& m.bwords.contains_key((id, k))
    &&& m.bwords[(id, k)].ptr() == at_index(obj_ptr(m, id), k)
    &&& m.bwords[(id, k)].is_init()
}

pub open spec fn bword(m: HeapMem, id: int, k: int) -> usize {
    m.bwords[(id, k)].value()
}

/// THE FRAME OF THE HEAP VIEW (verified/gc/REFINE.md 8.9, finding F1 of
/// stage R5): the memory a permission map holds, per key (object id and
/// word index, byte offset or byte index), as the permission's address and
/// value. A verified function writes memory only through permissions it
/// holds, so the memory a store changes is where these maps change; every
/// store of this module ensures its exact update of them (`Heap::held_words`
/// and its siblings).
pub open spec fn held_map<T>(perms: Map<(int, int), PointsTo<T>>) -> Map<(int, int), (int, T)> {
    perms.map_values(|p: PointsTo<T>| (p.ptr()@.addr as int, p.value()))
}

/// The card bytes a card table holds, keyed by address, as the
/// permission's address and value (`Heap::held_cards`).
pub open spec fn held_card_map(c: CardBytes) -> Map<usize, (int, u8)> {
    c.bytes.map_values(|p: PointsTo<u8>| (p.ptr()@.addr as int, p.value()))
}

/// The address of word `k` of the object at the tagged address `obj`.
pub open spec fn word_address(obj: usize, k: int) -> int {
    obj - HEAP_TAG + k * WORD_SIZE
}

/// The byte `Heap::set_byte(obj, address, offset, _)` writes (its body):
/// at `address + offset` (external bytes), or at offset `offset` of the
/// object at the tagged address `obj` when `address` is 0.
pub open spec fn byte_target(obj: usize, address: usize, offset: usize) -> int {
    if address != 0 { address + offset } else { obj - HEAP_TAG + offset }
}

/// The permission of word `k` of object `id` (`word_ok`) is at
/// `word_address` (exact: the object lies in the address space).
proof fn lemma_word_address(m: HeapMem, id: int, k: int)
    requires 0 <= id < m.objs.len(), obj_fits(m, id), is_word(m.objs[id], k),
    ensures at_index(obj_ptr(m, id), k)@.addr as int == word_address(m.addrs[id], k),
{
    let n = obj_words(m.objs[id]);
    assert(0 <= k < n);
    assert(n * WORD_SIZE == WORD_SIZE * n) by (nonlinear_arith);
    lemma_at_index_exact(obj_ptr(m, id), k, n);
}

/// Content byte `i` of object `id`: at its content pointer, the model's.
pub open spec fn byte_ok(m: HeapMem, id: int, i: int) -> bool {
    &&& m.bytes.contains_key((id, i))
    &&& m.bytes[(id, i)].ptr() == at_index(m.cptrs[id], i)
    &&& m.bytes[(id, i)].is_init()
    &&& m.bytes[(id, i)].value() == content(m.objs[id])[i]
}

/// The content of object `id` lies in the address space, byte by byte.
pub open spec fn bytes_ok(m: HeapMem, id: int) -> bool {
    &&& m.cptrs[id]@.addr + content(m.objs[id]).len() <= usize::MAX
    &&& forall|i: int| 0 <= i < content(m.objs[id]).len() ==> #[trigger] byte_ok(m, id, i)
}

/// TRUSTED (the layout of strings, TRUSTED.md section 1 "Memory model",
/// V2): the string `id` has its length and hash code half words; an
/// internal string (length half word not `STRING_SENTINEL`) has that
/// length and its bytes inline from `STRING_CONTENT_BYTE`; an external one
/// has its length and the address of its bytes in the words
/// `STRING_EXTERNAL_LENGTH_WORD` and `STRING_EXTERNAL_ADDRESS_WORD`.
pub open spec fn str_ok(m: HeapMem, id: int) -> bool {
    let base = m.addrs[id] - HEAP_TAG;
    let l = m.halves[(id, STRING_INTERNAL_LENGTH_BYTE as int)].value() as usize;
    &&& m.addrs[id] >= HEAP_TAG
    &&& base + (STRING_EXTERNAL_ADDRESS_WORD + 1) * WORD_SIZE <= usize::MAX
    &&& base + STRING_CONTENT_BYTE <= usize::MAX
    &&& half_ok(m, id, STRING_INTERNAL_LENGTH_BYTE as int)
    &&& half_ok(m, id, STRING_HASH_CODE_BYTE as int)
    &&& if l != STRING_SENTINEL {
            &&& l == content(m.objs[id]).len()
            &&& m.cptrs[id] == addr_ptr(m, base + STRING_CONTENT_BYTE)
        } else {
            &&& bword_ok(m, id, STRING_EXTERNAL_LENGTH_WORD as int)
            &&& bword_ok(m, id, STRING_EXTERNAL_ADDRESS_WORD as int)
            &&& bword(m, id, STRING_EXTERNAL_LENGTH_WORD as int) == content(m.objs[id]).len()
            &&& m.cptrs[id] == addr_ptr(m, bword(m, id, STRING_EXTERNAL_ADDRESS_WORD as int) as int)
        }
    &&& bytes_ok(m, id)
}

/// The class of object `id` has the byte-array tag.
pub open spec fn is_ba_class(m: HeapMem, id: int) -> bool {
    let cid = m.objs[id].class_id as int;
    &&& cid < m.class_bits.len()
    &&& (m.class_bits[cid] & 0xf) as usize == BYTE_ARRAY_TAG
}

/// TRUSTED (the layout of byte arrays, TRUSTED.md section 1 "Memory
/// model", V2 and V5): an object with the byte-array tag (or a byte array
/// of the model) has its length word; a negative one is `-1 - length` of
/// an external byte array, which has its tag and address words. The model
/// has it as a byte array (`Body::Bytes`) exactly when it is internal or
/// external with raw bytes (`RAW_BYTE_TAG`) at a non-null address; then
/// its bytes are inline from `BYTE_ARRAY_CONTENT_BYTE` or at the address.
pub open spec fn ba_ok(m: HeapMem, id: int) -> bool {
    let base = m.addrs[id] - HEAP_TAG;
    let raw = bword(m, id, BYTE_ARRAY_LENGTH_WORD as int) as isize;
    let o = m.objs[id];
    &&& m.addrs[id] >= HEAP_TAG
    &&& base + (BYTE_ARRAY_EXTERNAL_TAG_WORD + 1) * WORD_SIZE <= usize::MAX
    &&& base + BYTE_ARRAY_CONTENT_BYTE <= usize::MAX
    &&& bword_ok(m, id, BYTE_ARRAY_LENGTH_WORD as int)
    &&& raw < 0 ==> bword_ok(m, id, BYTE_ARRAY_EXTERNAL_TAG_WORD as int)
        && bword_ok(m, id, BYTE_ARRAY_EXTERNAL_ADDRESS_WORD as int)
    &&& (o.body is Bytes) == (raw >= 0 || (bword(m, id, BYTE_ARRAY_EXTERNAL_TAG_WORD as int) == RAW_BYTE_TAG
        && bword(m, id, BYTE_ARRAY_EXTERNAL_ADDRESS_WORD as int) != 0))
    &&& o.body is Bytes ==> {
        &&& if raw >= 0 {
                &&& content(o).len() == raw
                &&& m.cptrs[id] == addr_ptr(m, base + BYTE_ARRAY_CONTENT_BYTE)
            } else {
                &&& content(o).len() == -1 - raw
                &&& m.cptrs[id] == addr_ptr(m, bword(m, id, BYTE_ARRAY_EXTERNAL_ADDRESS_WORD as int) as int)
            }
        &&& bytes_ok(m, id)
    }
}

/// The strings and byte arrays of the heap.
pub open spec fn blob_mem_ok(m: HeapMem) -> bool {
    &&& m.cptrs.len() == m.objs.len()
    &&& forall|id: int| 0 <= id < m.objs.len() && m.objs[id].body is Str ==> #[trigger] str_ok(m, id)
    &&& forall|id: int| 0 <= id < m.objs.len() && (m.objs[id].body is Bytes || is_ba_class(m, id))
            ==> #[trigger] ba_ok(m, id)
}

/// The heap invariant: the permissions of every word of every object.
pub open spec fn heap_ok(m: HeapMem) -> bool {
    &&& m.addrs.len() == m.objs.len()
    &&& forall|id: int| 0 <= id < m.objs.len() ==> #[trigger] obj_fits(m, id)
    &&& forall|id: int, k: int| 0 <= id < m.objs.len() && is_word(m.objs[id], k) ==> #[trigger] word_ok(m, id, k)
    &&& blob_mem_ok(m)
}

/// The heap invariant does not depend on the card bytes.
pub proof fn lemma_heap_ok_cards(m1: HeapMem, m2: HeapMem)
    requires heap_ok(m1), m2 == (HeapMem { cards: m2.cards, ..m1 }),
    ensures heap_ok(m2),
{
    assert forall|id: int| 0 <= id < m2.objs.len() implies #[trigger] obj_fits(m2, id) by {
        assert(obj_fits(m1, id));
    }
    assert forall|id: int, k: int| 0 <= id < m2.objs.len() && is_word(m2.objs[id], k) implies #[trigger] word_ok(m2, id, k) by {
        assert(word_ok(m1, id, k));
    }
    assert forall|id: int, i: int| #[trigger] byte_ok(m2, id, i) == byte_ok(m1, id, i) by {}
    assert forall|id: int| 0 <= id < m2.objs.len() && m2.objs[id].body is Str implies #[trigger] str_ok(m2, id) by {
        assert(str_ok(m1, id));
        assert(bytes_ok(m1, id));
    }
    assert forall|id: int| 0 <= id < m2.objs.len() && (m2.objs[id].body is Bytes || is_ba_class(m2, id))
        implies #[trigger] ba_ok(m2, id) by {
        assert(is_ba_class(m2, id) == is_ba_class(m1, id));
        assert(ba_ok(m1, id));
        if m1.objs[id].body is Bytes { assert(bytes_ok(m1, id)); }
    }
}

/// The blobs are unchanged by a change of object `id` that is no blob
/// before or after and keeps its class (only `words` and `objs` change).
pub proof fn lemma_blob_frame(m0: HeapMem, m1: HeapMem, id: int)
    requires
        blob_mem_ok(m0),
        m1.halves == m0.halves, m1.bwords == m0.bwords, m1.bytes == m0.bytes, m1.cptrs == m0.cptrs,
        m1.word_exposures == m0.word_exposures, m1.exposed == m0.exposed, m1.addrs == m0.addrs, m1.class_bits == m0.class_bits,
        m1.objs.len() == m0.objs.len(),
        0 <= id < m0.objs.len(),
        forall|j: int| 0 <= j < m0.objs.len() && j != id ==> #[trigger] m1.objs[j] == m0.objs[j],
        !is_blob(m0.objs[id]), !is_blob(m1.objs[id]),
        m1.objs[id].class_id == m0.objs[id].class_id,
    ensures blob_mem_ok(m1),
{
    assert forall|j: int| 0 <= j < m1.objs.len() && m1.objs[j].body is Str implies #[trigger] str_ok(m1, j) by {
        assert(j != id);
        assert(str_ok(m0, j));
        assert forall|i: int| 0 <= i < content(m1.objs[j]).len() implies #[trigger] byte_ok(m1, j, i) by {
            assert(byte_ok(m0, j, i));
        }
    }
    assert forall|j: int| 0 <= j < m1.objs.len() && (m1.objs[j].body is Bytes || is_ba_class(m1, j))
        implies #[trigger] ba_ok(m1, j) by {
        if j == id {
            assert(is_ba_class(m0, j));
            assert(ba_ok(m0, j));
        } else {
            assert(m1.objs[j] == m0.objs[j]);
            assert(ba_ok(m0, j));
            if m1.objs[j].body is Bytes {
                assert forall|i: int| 0 <= i < content(m1.objs[j]).len() implies #[trigger] byte_ok(m1, j, i) by {
                    assert(byte_ok(m0, j, i));
                }
            }
        }
    }
}

/// Stores `w` into word `k` of object `id` through `p` and makes `o2` the
/// model's object `id`: `o2` has the same words, word `k` agrees with `w`,
/// the others with their values as before; neither is a blob. (A tracked
/// borrow of the heap's permission field, as `write_elem`.)
#[inline(always)]
fn write_heap_word(Tracked(m): Tracked<&mut HeapMem>, Ghost(id): Ghost<int>, k: usize, p: *mut usize, w: usize,
                   Ghost(o2): Ghost<HeapObj>)
    requires
        heap_ok(*old(m)),
        0 <= id < old(m).objs.len(),
        is_word(old(m).objs[id], k as int),
        p == at_index(obj_ptr(*old(m), id), k as int),
        obj_words(o2) == obj_words(old(m).objs[id]),
        forall|j: int| #[trigger] is_word(o2, j) == is_word(old(m).objs[id], j),
        word_val(o2, old(m).class_bits, old(m).addrs, k as int, w),
        forall|j: int, x: usize| j != k && is_word(o2, j) ==>
            #[trigger] word_val(o2, old(m).class_bits, old(m).addrs, j, x)
                == word_val(old(m).objs[id], old(m).class_bits, old(m).addrs, j, x),
        !is_blob(o2), !is_blob(old(m).objs[id]),
        o2.class_id == old(m).objs[id].class_id,
    ensures
        heap_ok(*final(m)),
        final(m).objs == old(m).objs.update(id, o2),
        final(m).addrs == old(m).addrs,
        final(m).class_bits == old(m).class_bits,
        final(m).word_exposures == old(m).word_exposures, final(m).exposed == old(m).exposed,
        final(m).cptrs == old(m).cptrs,
        final(m).young_base == old(m).young_base, final(m).running == old(m).running, final(m).cards == old(m).cards,
        final(m).halves == old(m).halves, final(m).bwords == old(m).bwords,
        final(m).bytes == old(m).bytes,
        held_map(final(m).words) == held_map(old(m).words).insert((id, k as int), (p@.addr as int, w)),
    no_unwind
{
    let ghost m0 = *m;
    proof { assert(word_ok(m0, id, k as int)); }
    ptr_mut_write(p, Tracked(m.words.tracked_borrow_mut((id, k as int))), w);
    proof {
        assert(held_map(m.words) =~= held_map(m0.words).insert((id, k as int), (p@.addr as int, w)));
        m.objs = m0.objs.update(id, o2);
        assert forall|j: int| 0 <= j < m.objs.len() implies #[trigger] obj_fits(*m, j) by {
            assert(obj_fits(m0, j));
        }
        assert forall|j: int, kk: int| 0 <= j < m.objs.len() && is_word(m.objs[j], kk) implies
            #[trigger] word_ok(*m, j, kk) by {
            if j == id {
                assert(is_word(m0.objs[id], kk));
                if kk != k as int {
                    assert(word_ok(m0, j, kk));
                    assert(word_val(o2, m0.class_bits, m0.addrs, kk, m0.words[(j, kk)].value())
                        == word_val(m0.objs[id], m0.class_bits, m0.addrs, kk, m0.words[(j, kk)].value()));
                }
            } else {
                assert(word_ok(m0, j, kk));
            }
        }
        lemma_blob_frame(m0, *m, id);
    }
}

/// The words are unchanged by a change of the blob `id`'s bytes (only
/// `bytes` and `objs` change; the new object has the old class and kind).
pub proof fn lemma_word_frame(m0: HeapMem, m1: HeapMem, id: int)
    requires
        heap_ok(m0),
        m1.words == m0.words, m1.word_exposures == m0.word_exposures, m1.exposed == m0.exposed, m1.addrs == m0.addrs, m1.class_bits == m0.class_bits,
        m1.objs.len() == m0.objs.len(),
        0 <= id < m0.objs.len(),
        forall|j: int| 0 <= j < m0.objs.len() && j != id ==> #[trigger] m1.objs[j] == m0.objs[j],
        is_blob(m0.objs[id]), is_blob(m1.objs[id]),
        m1.objs[id].class_id == m0.objs[id].class_id,
    ensures
        forall|j: int| 0 <= j < m1.objs.len() ==> #[trigger] obj_fits(m1, j),
        forall|j: int, k: int| 0 <= j < m1.objs.len() && is_word(m1.objs[j], k) ==> #[trigger] word_ok(m1, j, k),
{
    assert forall|j: int| 0 <= j < m1.objs.len() implies #[trigger] obj_fits(m1, j) by {
        assert(obj_fits(m0, j));
    }
    assert forall|j: int, k: int| 0 <= j < m1.objs.len() && is_word(m1.objs[j], k) implies #[trigger] word_ok(m1, j, k) by {
        if j == id {
            assert(k == 0);
        }
        assert(word_ok(m0, j, k));
    }
}

/// Stores `v` into content byte `i` of the blob `id` through `p` (its
/// pointer): the model's content of `id` gets `v` at `i`.
#[inline(always)]
fn write_content_byte(Tracked(m): Tracked<&mut HeapMem>, Ghost(id): Ghost<int>, Ghost(i): Ghost<int>, p: *mut u8, v: u8)
    requires
        heap_ok(*old(m)),
        0 <= id < old(m).objs.len(),
        is_blob(old(m).objs[id]),
        0 <= i < content(old(m).objs[id]).len(),
        p == at_index(old(m).cptrs[id], i),
    ensures
        heap_ok(*final(m)),
        final(m).objs == old(m).objs.update(id,
            with_content(old(m).objs[id], content(old(m).objs[id]).update(i, v))),
        final(m).addrs == old(m).addrs,
        final(m).class_bits == old(m).class_bits,
        final(m).word_exposures == old(m).word_exposures, final(m).exposed == old(m).exposed,
        final(m).cptrs == old(m).cptrs,
        final(m).young_base == old(m).young_base, final(m).running == old(m).running, final(m).cards == old(m).cards,
        final(m).halves == old(m).halves, final(m).bwords == old(m).bwords,
        final(m).words == old(m).words,
        held_map(final(m).bytes) == held_map(old(m).bytes).insert((id, i), (p@.addr as int, v)),
    no_unwind
{
    let ghost m0 = *m;
    let ghost o = m0.objs[id];
    proof {
        if o.body is Str { assert(str_ok(m0, id)); } else { assert(ba_ok(m0, id)); }
        assert(byte_ok(m0, id, i));
    }
    ptr_mut_write(p, Tracked(m.bytes.tracked_borrow_mut((id, i))), v);
    proof {
        assert(held_map(m.bytes) =~= held_map(m0.bytes).insert((id, i), (p@.addr as int, v)));
        let o2 = with_content(o, content(o).update(i, v));
        m.objs = m0.objs.update(id, o2);
        assert(m.bytes.dom() =~= m0.bytes.dom());
        assert(byte_ok(*m, id, i));
        lemma_bytes_written(m0, *m, id, i, i + 1);
    }
}

/// After the bytes `ks` of the blob `id` are written (the permissions of
/// the other bytes unchanged, those in `ks` with the new content's
/// values), the heap invariant holds again.
pub proof fn lemma_bytes_written(m0: HeapMem, m1: HeapMem, id: int, lo: int, hi: int)
    requires
        heap_ok(m0),
        0 <= id < m0.objs.len(),
        is_blob(m0.objs[id]),
        m1.words == m0.words, m1.halves == m0.halves, m1.bwords == m0.bwords, m1.cptrs == m0.cptrs,
        m1.word_exposures == m0.word_exposures, m1.exposed == m0.exposed, m1.addrs == m0.addrs, m1.class_bits == m0.class_bits,
        m1.objs.len() == m0.objs.len(),
        forall|j: int| 0 <= j < m0.objs.len() && j != id ==> #[trigger] m1.objs[j] == m0.objs[j],
        m1.objs[id] == with_content(m0.objs[id], content(m1.objs[id])),
        content(m1.objs[id]).len() == content(m0.objs[id]).len(),
        m1.bytes.dom() == m0.bytes.dom(),
        forall|key: (int, int)| !(key.0 == id && lo <= key.1 < hi) ==> #[trigger] m1.bytes[key] == m0.bytes[key],
        forall|k: int| lo <= k < hi ==> #[trigger] byte_ok(m1, id, k),
        forall|k: int| 0 <= k < content(m0.objs[id]).len() && !(lo <= k < hi) ==>
            #[trigger] content(m1.objs[id])[k] == content(m0.objs[id])[k],
    ensures heap_ok(m1),
{
    let o = m0.objs[id];
    lemma_word_frame(m0, m1, id);
    assert forall|j: int| 0 <= j < m1.objs.len() && m1.objs[j].body is Str implies #[trigger] str_ok(m1, j) by {
        assert(str_ok(m0, j));
        assert forall|k: int| 0 <= k < content(m1.objs[j]).len() implies #[trigger] byte_ok(m1, j, k) by {
            assert(byte_ok(m0, j, k));
        }
    }
    assert forall|j: int| 0 <= j < m1.objs.len() && (m1.objs[j].body is Bytes || is_ba_class(m1, j))
        implies #[trigger] ba_ok(m1, j) by {
        assert(is_ba_class(m1, j) == is_ba_class(m0, j));
        assert(ba_ok(m0, j));
        if m1.objs[j].body is Bytes {
            assert forall|k: int| 0 <= k < content(m1.objs[j]).len() implies #[trigger] byte_ok(m1, j, k) by {
                assert(byte_ok(m0, j, k));
            }
        }
    }
}

/// One permission per physical card byte (objects on the same card share it).
pub tracked struct CardBytes {
    pub tracked exposed: IsExposed,
    pub tracked bytes: Map<usize, PointsTo<u8>>,
}

pub open spec fn card_index(obj: usize) -> usize {
    ((obj - HEAP_TAG) as usize) >> CARD_SIZE_LOG_2
}

/// The card byte of the object at `obj` under the bias `bias`.
pub open spec fn card_address(obj: usize, bias: usize) -> usize {
    card_index(obj).wrapping_add(bias)
}

spec fn card_ok(c: CardBytes, a: usize) -> bool {
    &&& c.bytes.contains_key(a)
    &&& c.bytes[a].ptr() == ptr_mut_from_data::<u8>(PtrData::<u8> {
        addr: a, provenance: c.exposed@, metadata: (),
    })
}

#[inline(always)]
fn mark_card(Tracked(c): Tracked<&mut CardBytes>, a: usize)
    requires card_ok(*old(c), a),
    ensures
        forall|k: usize| card_ok(*old(c), k) ==> #[trigger] card_ok(*final(c), k),
        final(c).exposed == old(c).exposed, final(c).bytes.dom() == old(c).bytes.dom(),
        final(c).bytes[a].is_init(), final(c).bytes[a].value() == NEW_SPACE_POINTERS,
        forall|k: usize| k != a && old(c).bytes.contains_key(k) ==>
            #[trigger] final(c).bytes[k] == old(c).bytes[k],
        held_card_map(*final(c)) == held_card_map(*old(c)).insert(a, (a as int, NEW_SPACE_POINTERS)),
    no_unwind
{
    let p: *mut u8 = with_exposed_provenance(a, Tracked(c.exposed));
    ptr_mut_write(p, Tracked(c.bytes.tracked_borrow_mut(a)), NEW_SPACE_POINTERS);
    proof {
        assert(held_card_map(*c) =~= held_card_map(*old(c)).insert(a, (a as int, NEW_SPACE_POINTERS)));
    }
}

/// The card of the object at `obj` is marked: the card byte at
/// `card_index(obj) + bias` (wrapping) holds `NEW_SPACE_POINTERS`.
spec fn marked(c: CardBytes, obj: usize, bias: usize) -> bool {
    let a = card_address(obj, bias);
    card_ok(c, a) && c.bytes[a].is_init() && c.bytes[a].value() == NEW_SPACE_POINTERS
}

/// A reference to a young object: an id from `yb` on.
pub open spec fn young_ref(yb: int, v: Value) -> bool {
    match v {
        Value::Obj(id) => id as int >= yb,
        _ => false,
    }
}

/// THE REMEMBERED-SET INVARIANT (GENERATIONAL.md section 3.3; part of
/// `Heap::inv`): every old (id below `yb`), writable object other than the
/// running stack that holds a reference to a young object has its card
/// marked. Opaque: only the heap's mutators look inside.
#[verifier::opaque]
spec fn rs_held(objs: Seq<HeapObj>, addrs: Seq<usize>, yb: int, running: int, c: CardBytes, bias: usize) -> bool {
    forall|i: int, j: int| 0 <= i < objs.len() && i < yb && i != running && !objs[i].ro
        && 0 <= j < toit_spec::v2::gc::obj_vals(objs[i]).len()
        && young_ref(yb, #[trigger] toit_spec::v2::gc::obj_vals(objs[i])[j])
        ==> marked(c, addrs[i], bias)
}

/// A change of object `id` keeps the invariant if its card is marked, or if
/// its values and its `ro` flag do not change (blob contents).
proof fn lemma_rs_update(objs: Seq<HeapObj>, addrs: Seq<usize>, yb: int, running: int, c: CardBytes, bias: usize,
                         id: int, o2: HeapObj)
    requires
        rs_held(objs, addrs, yb, running, c, bias), 0 <= id < objs.len(),
        marked(c, addrs[id], bias)
            || (toit_spec::v2::gc::obj_vals(o2) == toit_spec::v2::gc::obj_vals(objs[id]) && o2.ro == objs[id].ro),
    ensures rs_held(objs.update(id, o2), addrs, yb, running, c, bias),
{
    reveal(rs_held);
    let objs2 = objs.update(id, o2);
    assert forall|i: int, j: int| 0 <= i < objs2.len() && i < yb && i != running && !objs2[i].ro
        && 0 <= j < toit_spec::v2::gc::obj_vals(objs2[i]).len()
        && young_ref(yb, #[trigger] toit_spec::v2::gc::obj_vals(objs2[i])[j])
        implies marked(c, addrs[i], bias) by {
        if i != id {
            assert(objs2[i] == objs[i]);
        } else if !marked(c, addrs[id], bias) {
            assert(toit_spec::v2::gc::obj_vals(objs[i])[j] == toit_spec::v2::gc::obj_vals(o2)[j]);
        }
    }
}

/// Marks only accumulating keeps the invariant: it holds for every card
/// table that has the marks of `c`.
proof fn lemma_rs_cards(objs: Seq<HeapObj>, addrs: Seq<usize>, yb: int, running: int, c: CardBytes, bias: usize)
    requires rs_held(objs, addrs, yb, running, c, bias),
    ensures
        forall|c2: CardBytes| (forall|a: usize| #[trigger] marked(c, a, bias) ==> marked(c2, a, bias))
            ==> #[trigger] rs_held(objs, addrs, yb, running, c2, bias),
{
    reveal(rs_held);
}

/// Appending an object keeps the invariant: it is young (`yb` is at most
/// the number of objects).
proof fn lemma_rs_push(objs: Seq<HeapObj>, addrs: Seq<usize>, yb: int, running: int, c: CardBytes, bias: usize,
                       o: HeapObj, tagged: usize)
    requires rs_held(objs, addrs, yb, running, c, bias), yb <= objs.len(), addrs.len() == objs.len(),
    ensures rs_held(objs.push(o), addrs.push(tagged), yb, running, c, bias),
{
    reveal(rs_held);
    let objs2 = objs.push(o);
    let addrs2 = addrs.push(tagged);
    assert forall|i: int, j: int| 0 <= i < objs2.len() && i < yb && i != running && !objs2[i].ro
        && 0 <= j < toit_spec::v2::gc::obj_vals(objs2[i]).len()
        && young_ref(yb, #[trigger] toit_spec::v2::gc::obj_vals(objs2[i])[j])
        implies marked(c, addrs2[i], bias) by {
        assert(objs2[i] == objs[i] && addrs2[i] == addrs[i]);
    }
}

/// New elements of the array `d` keep the invariant if its card is marked
/// or if they are its old ones.
proof fn lemma_rs_array(objs: Seq<HeapObj>, addrs: Seq<usize>, yb: int, running: int, c: CardBytes, bias: usize, d: int)
    requires rs_held(objs, addrs, yb, running, c, bias), 0 <= d < objs.len(), objs[d].body is Array,
    ensures
        forall|e2: Seq<Value>, c2: CardBytes|
            (forall|a: usize| #[trigger] marked(c, a, bias) ==> marked(c2, a, bias))
            && (marked(c2, addrs[d], bias)
                || (e2.len() == objs[d].body->Array_0.len()
                    && forall|k: int| 0 <= k < e2.len() ==> #[trigger] e2[k] == objs[d].body->Array_0[k]))
            ==> #[trigger] rs_held(objs.update(d, HeapObj { class_id: objs[d].class_id, ro: objs[d].ro, body: Body::Array(e2) }), addrs, yb, running, c2, bias),
{
    lemma_rs_cards(objs, addrs, yb, running, c, bias);
    assert forall|e2: Seq<Value>, c2: CardBytes|
        (forall|a: usize| #[trigger] marked(c, a, bias) ==> marked(c2, a, bias))
        && (marked(c2, addrs[d], bias)
            || (e2.len() == objs[d].body->Array_0.len()
                && forall|k: int| 0 <= k < e2.len() ==> #[trigger] e2[k] == objs[d].body->Array_0[k]))
        implies #[trigger] rs_held(objs.update(d, HeapObj { class_id: objs[d].class_id, ro: objs[d].ro, body: Body::Array(e2) }), addrs, yb, running, c2, bias) by {
        let o2 = HeapObj { class_id: objs[d].class_id, ro: objs[d].ro, body: Body::Array(e2) };
        assert(rs_held(objs, addrs, yb, running, c2, bias));
        if !marked(c2, addrs[d], bias) {
            assert(e2 =~= objs[d].body->Array_0);
        }
        lemma_rs_update(objs, addrs, yb, running, c2, bias, d, o2);
    }
}

/// A store into object `id` followed by its barrier keeps the invariant:
/// for every card table with the marks of `c` and the mark of `id`.
proof fn lemma_rs_store(objs: Seq<HeapObj>, addrs: Seq<usize>, yb: int, running: int, c: CardBytes, bias: usize,
                        id: int, o2: HeapObj)
    requires rs_held(objs, addrs, yb, running, c, bias), 0 <= id < objs.len(),
    ensures
        forall|c2: CardBytes| (forall|a: usize| #[trigger] marked(c, a, bias) ==> marked(c2, a, bias)) && marked(c2, addrs[id], bias)
            ==> #[trigger] rs_held(objs.update(id, o2), addrs, yb, running, c2, bias),
{
    lemma_rs_cards(objs, addrs, yb, running, c, bias);
    assert forall|c2: CardBytes| (forall|a: usize| #[trigger] marked(c, a, bias) ==> marked(c2, a, bias)) && marked(c2, addrs[id], bias)
        implies #[trigger] rs_held(objs.update(id, o2), addrs, yb, running, c2, bias) by {
        assert(rs_held(objs, addrs, yb, running, c2, bias));
        lemma_rs_update(objs, addrs, yb, running, c2, bias, id, o2);
    }
}

/// New contents of a blob (`with_content`: its values, none, and its
/// flags stay) keep the invariant.
proof fn lemma_rs_content(objs: Seq<HeapObj>, addrs: Seq<usize>, yb: int, running: int, c: CardBytes, bias: usize, id: int)
    requires rs_held(objs, addrs, yb, running, c, bias), 0 <= id < objs.len(),
    ensures
        forall|s: Seq<u8>| #[trigger] rs_held(objs.update(id, with_content(objs[id], s)), addrs, yb, running, c, bias),
{
    assert forall|s: Seq<u8>| #[trigger] rs_held(objs.update(id, with_content(objs[id], s)), addrs, yb, running, c, bias) by {
        let o = objs[id];
        assert(toit_spec::v2::gc::obj_vals(with_content(o, s)) == toit_spec::v2::gc::obj_vals(o));
        lemma_rs_update(objs, addrs, yb, running, c, bias, id, with_content(o, s));
    }
}

/// The remembered-set invariant of a heap view (`Heap::lemma_rs_inv`; the
/// collector's `gen::rs_ok` for the old objects of the minor heap, the
/// running stack aside: GENERATIONAL.md section 3.3).
pub open spec fn rs_inv(h: Heap) -> bool {
    forall|i: int, j: int| 0 <= i < h.objs().len() && i < h.young_base() && i != h.running() && !h.objs()[i].ro
        && 0 <= j < toit_spec::v2::gc::obj_vals(h.objs()[i]).len()
        && young_ref(h.young_base(), #[trigger] toit_spec::v2::gc::obj_vals(h.objs()[i])[j])
        ==> h.card_marked(h.addrs()[i])
}

/// The ensures of the trusted `Heap::set_word` keep the remembered-set
/// invariant (so that its type-invariant claim follows from them): only
/// the object at `obj` changes, its card is marked, no mark is lost.
pub proof fn lemma_set_word_rs(h1: Heap, h2: Heap, obj: usize)
    requires
        rs_inv(h1),
        h2.addrs() == h1.addrs(), h2.young_base() == h1.young_base(), h2.running() == h1.running(),
        h2.objs().len() == h1.objs().len(),
        forall|i: int| 0 <= i < h1.objs().len() && h1.addrs()[i] != obj ==> #[trigger] h2.objs()[i] == h1.objs()[i],
        forall|i: int| 0 <= i < h1.objs().len() && h1.addrs()[i] == obj ==> (#[trigger] h2.objs()[i]).ro == h1.objs()[i].ro,
        h2.card_marked(obj),
        forall|other: usize| #[trigger] h1.card_marked(other) ==> h2.card_marked(other),
    ensures rs_inv(h2),
{
    assert forall|i: int, j: int| 0 <= i < h2.objs().len() && i < h2.young_base() && i != h2.running() && !h2.objs()[i].ro
        && 0 <= j < toit_spec::v2::gc::obj_vals(h2.objs()[i]).len()
        && young_ref(h2.young_base(), #[trigger] toit_spec::v2::gc::obj_vals(h2.objs()[i])[j])
        implies h2.card_marked(h2.addrs()[i]) by {
        if h1.addrs()[i] != obj {
            assert(h2.objs()[i] == h1.objs()[i]);
            assert(h1.card_marked(h1.addrs()[i]));
        }
    }
}

/// Access to heap objects. A word with the heap tag that the core reads
/// from a root (the object stack, a global, a program table) or from a
/// field of such an object designates a live object (the GC maintains this;
/// TRUSTED.md, "heap integrity"). Owns the permissions of the words the
/// verified accessors use (`HeapMem`), valid until the next call that may
/// GC (which produces new ones).
pub struct Heap {
    remembered_set_bias: usize,
    mem: Tracked<HeapMem>,
    /// The C++ heap's accounting counters (`quota::HeapAcct`), ghost: no
    /// verified code changes them; the calls into C++ that allocate or
    /// collect produce a heap view whose counters their contracts state
    /// (the accounting clause, `quota::acct_ok`).
    acct: Ghost<crate::quota::HeapAcct>,
}

/// The word permissions handed to the heap are indexed by its next object
/// ID and word offset. Only the object's words belong in this map.
pub(crate) open spec fn inline_keys(id: int, o: HeapObj) -> Set<(int, int)> {
    Seq::new(obj_words(o) as nat, |k: int| (id, k)).to_set()
}

pub(crate) open spec fn inline_word(words: Map<(int, int), PointsTo<usize>>, id: int, k: int, top: usize,
                    o: HeapObj, cb: Seq<u16>, addr: Seq<usize>) -> bool {
    let perm = words[(id, k)];
    &&& perm.ptr()@.addr == top + k * WORD_SIZE
    &&& perm.is_init()
    &&& word_val(o, cb, addr, k, perm.value())
}

/// Count the possible header addresses. A header occupies at least one word
/// and its exclusive end fits in usize, excluding the last aligned address.
#[cfg(target_pointer_width = "32")]
proof fn header_count_32(m: HeapMem)
    requires
        heap_ok(m), m.addrs.no_duplicates(),
        forall|i: int| 0 <= i < m.addrs.len() ==> #[trigger] m.addrs[i] & 3 == HEAP_TAG,
    ensures m.objs.len() < 0x4000_0000,
{
    let possible = Seq::new(0x3fff_ffff, |slot: int| (4 * slot + 1) as usize);
    assert forall|a: usize| m.addrs.to_set().contains(a) implies possible.to_set().contains(a) by {
        let i = choose|i: int| 0 <= i < m.addrs.len() && m.addrs[i] == a;
        assert(obj_fits(m, i));
        assert(obj_words(m.objs[i]) >= 1);
        assert(a % 4 == 1) by (bit_vector) requires a & 3 == 1;
        let slot = a as int / 4;
        assert(0 <= slot < possible.len());
        assert(possible[slot] == a);
    }
    m.addrs.unique_seq_to_set();
    possible.lemma_cardinality_of_set();
    vstd::set_lib::lemma_len_subset(m.addrs.to_set(), possible.to_set());
}

/// Supply any missing remembered-set card permission and the count bound
/// for targets whose address space alone permits more objects.
#[verifier::external_body]
proof fn inline_page_metadata(tracked cards: &CardBytes, tracked m: &HeapMem, bias: usize,
                              tagged: usize, o: HeapObj,
                              tracked words: &Map<(int, int), PointsTo<usize>>)
                              -> (tracked incoming: Map<usize, PointsTo<u8>>)
    requires
        tagged & 3 == HEAP_TAG, !o.ro, o.body is Instance || o.body is Double,
        words.dom() == inline_keys(m.objs.len() as int, o),
        forall|k: int| is_word(o, k) ==> #[trigger] inline_word(
            *words, m.objs.len() as int, k, (tagged - HEAP_TAG) as usize, o, m.class_bits, m.addrs),
    ensures
        WORD_SIZE == 8 ==> m.objs.len() + 1 < 0x4000_0000,
        ({
            let a = card_address(tagged, bias);
            !card_ok(*cards, a) ==> {
                &&& incoming.dom() == set![a]
                &&& card_ok(CardBytes { exposed: cards.exposed, bytes: incoming }, a)
            }
        }),
{ Map::tracked_empty() }

proof fn install_inline_card(tracked m: &mut HeapMem, a: usize, tracked incoming: Map<usize, PointsTo<u8>>, bias: usize)
    requires
        !card_ok(old(m).cards, a), incoming.dom() == set![a],
        card_ok(CardBytes { exposed: old(m).cards.exposed, bytes: incoming }, a),
    ensures
        card_ok(final(m).cards, a),
        forall|k: usize| card_ok(old(m).cards, k) ==> #[trigger] card_ok(final(m).cards, k)
            && final(m).cards.bytes[k] == old(m).cards.bytes[k],
        *final(m) == (HeapMem { cards: final(m).cards, ..*old(m) }),
        final(m).objs == old(m).objs, final(m).addrs == old(m).addrs,
        final(m).young_base == old(m).young_base, final(m).running == old(m).running,
        heap_ok(*old(m)) ==> heap_ok(*final(m)),
        rs_held(old(m).objs, old(m).addrs, old(m).young_base, old(m).running, old(m).cards, bias) ==>
            rs_held(final(m).objs, final(m).addrs, final(m).young_base, final(m).running, final(m).cards, bias),
        final(m).cards.bytes == old(m).cards.bytes.union_prefer_right(incoming),
{
    let ghost m1 = *m;
    m.cards.bytes.tracked_union_prefer_right(incoming);
    if heap_ok(m1) { lemma_heap_ok_cards(m1, *m); }
    if rs_held(m1.objs, m1.addrs, m1.young_base, m1.running, m1.cards, bias) {
        lemma_rs_cards(m1.objs, m1.addrs, m1.young_base, m1.running, m1.cards, bias);
        assert forall|o: usize| #[trigger] marked(m1.cards, o, bias) implies marked(m.cards, o, bias) by {
            assert(card_ok(m1.cards, card_address(o, bias)));
        }
    }
}

/// Appending an address preserves the encoding of a modeled object's
/// existing references, all of which were already encodable.
proof fn written_word_after_append(o: HeapObj, cb: Seq<u16>, addr: Seq<usize>, tagged: usize, k: int, value: usize)
    requires crate::abs::obj_model_ok(o, cb, addr), is_word(o, k), word_val(o, cb, addr, k, value),
    ensures word_val(o, cb, addr.push(tagged), k, value),
{
    if k > 0 {
        match o.body {
            Body::Instance(f) => { assert(crate::abs::encodable(addr, f[k - INSTANCE_FIELDS_WORD])); },
            Body::Array(e) if k >= ARRAY_ELEMENTS_WORD => { assert(crate::abs::encodable(addr, e[k - ARRAY_ELEMENTS_WORD])); },
            _ => {},
        }
    }
}

proof fn install_inline_words(tracked m: &mut HeapMem, tagged: usize, o: HeapObj, tracked token: IsExposed,
                              tracked words: Map<(int, int), PointsTo<usize>>)
    requires
        heap_ok(*old(m)), crate::abs::heap_model_ok(old(m).objs, old(m).addrs, old(m).class_bits),
        tagged >= HEAP_TAG, tagged - HEAP_TAG + obj_words(o) * WORD_SIZE <= usize::MAX,
        o.body is Instance || o.body is Double, crate::abs::obj_model_ok(o, old(m).class_bits, old(m).addrs),
        words.dom() == inline_keys(old(m).objs.len() as int, o),
        forall|k: int| is_word(o, k) ==> #[trigger] inline_word(words, old(m).objs.len() as int, k,
            (tagged - HEAP_TAG) as usize, o, old(m).class_bits, old(m).addrs),
        forall|key: (int, int)| words.contains_key(key) ==> (#[trigger] words[key]).ptr()@.provenance == token@,
    ensures
        heap_ok(*final(m)), final(m).objs == old(m).objs.push(o),
        final(m).addrs == old(m).addrs.push(tagged), final(m).class_bits == old(m).class_bits,
        final(m).cptrs == old(m).cptrs.push(addr_ptr(*old(m), 0)),
        final(m).young_base == old(m).young_base, final(m).running == old(m).running, final(m).cards == old(m).cards,
        final(m).words == old(m).words.union_prefer_right(words),
        final(m).halves == old(m).halves, final(m).bwords == old(m).bwords, final(m).bytes == old(m).bytes,
{
    let before = *m;
    let n = m.objs.len() as int;
    let indices = Seq::new(obj_words(o) as nat, |k: int| (n, k));
    m.word_exposures.tracked_insert(n, token);
    m.words.tracked_union_prefer_right(words);
    m.objs = m.objs.push(o);
    m.addrs = m.addrs.push(tagged);
    m.cptrs = m.cptrs.push(addr_ptr(before, 0));
    assert forall|id: int| 0 <= id < m.objs.len() implies #[trigger] obj_fits(*m, id) by {
        if id != n { assert(obj_fits(before, id)); }
    }
    assert forall|id: int, k: int| 0 <= id < m.objs.len() && is_word(m.objs[id], k)
        implies #[trigger] word_ok(*m, id, k) by {
        if id == n {
            assert(indices[k] == (n, k));
            assert(inline_word(words, n, k, (tagged - HEAP_TAG) as usize, o, before.class_bits, before.addrs));
            assert(words.contains_key((n, k)));
            lemma_at_index_exact(obj_ptr(*m, id), k, obj_words(o));
            written_word_after_append(o, before.class_bits, before.addrs, tagged, k, words[(n, k)].value());
        } else {
            if indices.contains((id, k)) {
                let j = choose|j: int| 0 <= j < indices.len() && indices[j] == (id, k);
            }
            assert(!words.contains_key((id, k)));
            assert(word_ok(before, id, k));
            assert(crate::abs::obj_model_ok(before.objs[id], before.class_bits, before.addrs));
            written_word_after_append(before.objs[id], before.class_bits, before.addrs, tagged, k, before.words[(id, k)].value());
        }
    }
    assert forall|id: int| 0 <= id < m.objs.len() && m.objs[id].body is Str implies #[trigger] str_ok(*m, id) by {
        assert(id < n); assert(str_ok(before, id));
        assert forall|k: int| 0 <= k < content(m.objs[id]).len() implies #[trigger] byte_ok(*m, id, k) by {
            assert(byte_ok(before, id, k));
        }
    }
    assert forall|id: int| 0 <= id < m.objs.len() && (m.objs[id].body is Bytes || is_ba_class(*m, id))
        implies #[trigger] ba_ok(*m, id) by {
        assert(id < n); assert(ba_ok(before, id));
        if m.objs[id].body is Bytes {
            assert forall|k: int| 0 <= k < content(m.objs[id]).len() implies #[trigger] byte_ok(*m, id, k) by {
                assert(byte_ok(before, id, k));
            }
        }
    }
}

impl Heap {
    #[verifier::type_invariant]
    spec fn inv(&self) -> bool {
        &&& heap_ok(self.mem@)
        &&& forall|id: int| 0 <= id < self.mem@.objs.len() && !self.mem@.objs[id].ro ==>
            #[trigger] card_ok(self.mem@.cards, card_address(self.mem@.addrs[id], self.remembered_set_bias))
        // The remembered-set invariant (`rs_inv`).
        &&& self.mem@.young_base <= self.mem@.objs.len()
        &&& rs_held(self.mem@.objs, self.mem@.addrs, self.mem@.young_base, self.mem@.running, self.mem@.cards,
                    self.remembered_set_bias)
    }

    /// An exclusively owned allocation header cannot occupy any live
    /// object's header word, irrespective of pointer provenance.
    #[inline(always)]
    pub(crate) fn prove_fresh_header(&self, Ghost(tagged): Ghost<usize>, Tracked(fresh): Tracked<&mut PointsTo<usize>>)
        requires
            tagged >= HEAP_TAG, old(fresh).ptr()@.addr == tagged - HEAP_TAG,
        ensures
            *final(fresh) == *old(fresh),
            forall|id: int| 0 <= id < self.objs().len() ==> #[trigger] self.addrs()[id] != tagged,
        no_unwind
    {
        proof {
            use_type_invariant(self);
            if exists|id: int| 0 <= id < self.objs().len() && #[trigger] self.addrs()[id] == tagged {
                let id = choose|id: int| 0 <= id < self.objs().len() && #[trigger] self.addrs()[id] == tagged;
                let m = self.mem@;
                assert(word_ok(m, id, 0));
                assert(obj_fits(m, id));
                lemma_at_index_exact(obj_ptr(m, id), 0, 0);
                let tracked live = self.mem.borrow().words.tracked_borrow((id, 0int));
                fresh.is_disjoint(live);
                assert(live.ptr()@.addr == tagged - HEAP_TAG);
            }
        }
    }

    /// An exclusively owned word permission (the allocation window's, at
    /// the chunk-end sentinel) meets no permission the heap holds.
    #[inline(always)]
    pub(crate) fn prove_unheld(&self, Ghost(a): Ghost<int>, Tracked(fresh): Tracked<&mut PointsTo<usize>>)
        requires old(fresh).ptr()@.addr == a,
        ensures *final(fresh) == *old(fresh), unheld(self, a),
        no_unwind
    {
        proof {
            let m = self.mem@;
            if exists|key: (int, int)| #[trigger] self.held_words().contains_key(key)
                && !(self.held_words()[key].0 + WORD_SIZE <= a || a + WORD_SIZE <= self.held_words()[key].0) {
                let key = choose|key: (int, int)| #[trigger] self.held_words().contains_key(key)
                    && !(self.held_words()[key].0 + WORD_SIZE <= a || a + WORD_SIZE <= self.held_words()[key].0);
                let tracked p = self.mem.borrow().words.tracked_borrow(key);
                fresh.is_disjoint(p);
            }
            if exists|key: (int, int)| #[trigger] self.held_bwords().contains_key(key)
                && !(self.held_bwords()[key].0 + WORD_SIZE <= a || a + WORD_SIZE <= self.held_bwords()[key].0) {
                let key = choose|key: (int, int)| #[trigger] self.held_bwords().contains_key(key)
                    && !(self.held_bwords()[key].0 + WORD_SIZE <= a || a + WORD_SIZE <= self.held_bwords()[key].0);
                let tracked p = self.mem.borrow().bwords.tracked_borrow(key);
                fresh.is_disjoint(p);
            }
            if exists|key: (int, int)| #[trigger] self.held_halves().contains_key(key)
                && !(self.held_halves()[key].0 + WORD_SIZE / 2 <= a || a + WORD_SIZE <= self.held_halves()[key].0) {
                let key = choose|key: (int, int)| #[trigger] self.held_halves().contains_key(key)
                    && !(self.held_halves()[key].0 + WORD_SIZE / 2 <= a || a + WORD_SIZE <= self.held_halves()[key].0);
                let tracked p = self.mem.borrow().halves.tracked_borrow(key);
                fresh.is_disjoint(p);
                assert(vstd::layout::size_of::<HalfWord>() == WORD_SIZE / 2);
            }
            if exists|key: (int, int)| #[trigger] self.held_bytes().contains_key(key)
                && !(self.held_bytes()[key].0 + 1 <= a || a + WORD_SIZE <= self.held_bytes()[key].0) {
                let key = choose|key: (int, int)| #[trigger] self.held_bytes().contains_key(key)
                    && !(self.held_bytes()[key].0 + 1 <= a || a + WORD_SIZE <= self.held_bytes()[key].0);
                let tracked p = self.mem.borrow().bytes.tracked_borrow(key);
                fresh.is_disjoint(p);
            }
            if exists|c: usize| #[trigger] self.held_cards().contains_key(c)
                && !(self.held_cards()[c].0 + 1 <= a || a + WORD_SIZE <= self.held_cards()[c].0) {
                let c = choose|c: usize| #[trigger] self.held_cards().contains_key(c)
                    && !(self.held_cards()[c].0 + 1 <= a || a + WORD_SIZE <= self.held_cards()[c].0);
                let tracked p = self.mem.borrow().cards.bytes.tracked_borrow(c);
                fresh.is_disjoint(p);
            }
        }
    }

    #[inline(always)]
    pub(crate) fn register_inline(&mut self, p: &crate::exec::Program, Ghost(top): Ghost<usize>,
                                  Ghost(tagged): Ghost<usize>, Ghost(o): Ghost<HeapObj>,
                                  Tracked(token): Tracked<IsExposed>, Tracked(words): Tracked<Map<(int, int), PointsTo<usize>>>)
        requires
            tagged >= HEAP_TAG, top == tagged - HEAP_TAG, tagged & 3 == HEAP_TAG,
            !crate::exec::in_ro(p, tagged),
            top + obj_words(o) * WORD_SIZE <= usize::MAX,
            !o.ro, o.body is Instance || o.body is Double,
            crate::abs::obj_model_ok(o, old(self).class_bits(), old(self).addrs()),
            crate::abs::heap_model_ok(old(self).objs(), old(self).addrs(), old(self).class_bits()),
            forall|id: int| 0 <= id < old(self).objs().len() ==> #[trigger] old(self).addrs()[id] != tagged,
            forall|key: (int, int)| words.contains_key(key) ==> (#[trigger] words[key]).ptr()@.provenance == token@,
            words.dom() == inline_keys(old(self).objs().len() as int, o),
            forall|k: int| is_word(o, k) ==> #[trigger] inline_word(
                words, old(self).objs().len() as int, k, top, o, old(self).class_bits(), old(self).addrs()),
        ensures inline_registered(old(self), final(self), tagged, p.ro_start, p.ro_size, o),
    {
        proof {
            use_type_invariant(&*self);
            let before = self.mem@;
            let old_cards = self.mem@.cards;
            let bias = self.remembered_set_bias;
            let a = card_address(tagged, bias);
            let needs_count_bound = WORD_SIZE == 8 && before.objs.len() + 1 >= 0x4000_0000;
            lemma_rs_cards(before.objs, before.addrs, before.young_base, before.running, old_cards, bias);
            if needs_count_bound || !card_ok(old_cards, a) {
                let tracked mut incoming = inline_page_metadata(&self.mem.borrow().cards, self.mem.borrow(), bias, tagged, o, &words);
                if !card_ok(old_cards, a) {
                    if self.mem@.cards.bytes.contains_key(a) {
                        // A permission held under the key `a` is not one
                        // for the byte at `a` (that one is `incoming`'s).
                        let ghost inc0 = incoming;
                        let tracked held = self.mem.borrow().cards.bytes.tracked_borrow(a);
                        incoming.tracked_borrow_mut(a).is_disjoint(held);
                        assert(incoming =~= inc0);
                        assert(old_cards.bytes[a].ptr()@.addr != a);
                    }
                    install_inline_card(self.mem.borrow_mut(), a, incoming, bias);
                }
            }
            lemma_rs_push(before.objs, before.addrs, before.young_base, before.running, self.mem@.cards, bias, o, tagged);
            let mid = self.mem@;
            install_inline_words(self.mem.borrow_mut(), tagged, o, token, words);
            // The frame (`inline_held`).
            let n = before.objs.len() as int;
            let keys = Seq::new(obj_words(o) as nat, |k: int| (n, k));
            assert(mid.words == before.words && mid.bwords == before.bwords && mid.halves == before.halves
                && mid.bytes == before.bytes);
            assert forall|key: (int, int)| #[trigger] held_map(self.mem@.words).contains_key(key) <==>
                (held_map(before.words).contains_key(key) || (key.0 == n && 0 <= key.1 < obj_words(o))) by {
                if key.0 == n && 0 <= key.1 < obj_words(o) {
                    assert(keys[key.1] == key);
                    assert(keys.contains(key));
                }
                if words.contains_key(key) {
                    assert(keys.contains(key));
                    let j = choose|j: int| 0 <= j < keys.len() && keys[j] == key;
                }
            }
            assert forall|key: (int, int)| held_map(before.words).contains_key(key) && !(key.0 == n && 0 <= key.1 < obj_words(o))
                implies #[trigger] held_map(self.mem@.words)[key] == held_map(before.words)[key] by {
                if words.contains_key(key) {
                    assert(keys.contains(key));
                    let j = choose|j: int| 0 <= j < keys.len() && keys[j] == key;
                }
            }
            assert forall|k: int| 0 <= k < obj_words(o) implies (#[trigger] held_map(self.mem@.words)[(n, k)]).0 == word_address(tagged, k) by {
                assert(keys[k] == (n, k));
                assert(keys.contains((n, k)));
                assert(is_word(o, k));
                assert(inline_word(words, n, k, top, o, before.class_bits, before.addrs));
            }
            assert forall|a2: usize| #[trigger] held_card_map(self.mem@.cards).contains_key(a2) && a2 != a
                implies held_card_map(old_cards).contains_key(a2) && held_card_map(self.mem@.cards)[a2] == held_card_map(old_cards)[a2] by {
            }
            assert forall|a2: usize| #[trigger] held_card_map(self.mem@.cards).contains_key(a2)
                && held_card_map(old_cards).contains_key(a2)
                && held_card_map(self.mem@.cards)[a2].0 == held_card_map(old_cards)[a2].0
                implies held_card_map(self.mem@.cards)[a2] == held_card_map(old_cards)[a2] by {
                if a2 == a && !card_ok(old_cards, a) {
                    assert(card_ok(self.mem@.cards, a));
                }
            }
            #[cfg(target_pointer_width = "32")]
            header_count_32(self.mem@);
            assert forall|obj: usize| old(self).card_marked(obj) implies #[trigger] self.card_marked(obj) by {
                let a = card_address(obj, bias);
                assert(card_ok(old_cards, a));
                assert(card_ok(self.mem@.cards, a));
            }
            assert(self.mem@.objs.subrange(0, before.objs.len() as int) =~= before.objs);
            assert(self.mem@.addrs.subrange(0, before.addrs.len() as int) =~= before.addrs);
            assert(self.mem@.cptrs.subrange(0, before.objs.len() as int) =~= before.cptrs);
        }
    }

    /// The C++ heap's accounting counters (`quota::HeapAcct`).
    pub closed spec fn acct(&self) -> crate::quota::HeapAcct {
        self.acct@
    }

    /// The heap model: the objects of the process as abstract heap objects
    /// (`State2::heap`, object ids are indices) ...
    pub closed spec fn objs(&self) -> Seq<HeapObj> {
        self.mem@.objs
    }

    /// ... and their current addresses (tagged words). The contracts of
    /// the accessors and of the calls that may GC (`ffi::Runtime`) relate
    /// memory to this model (TRUSTED.md, "Heap model").
    pub closed spec fn addrs(&self) -> Seq<usize> {
        self.mem@.addrs
    }

    /// The program's class bits (class tag and instance size per class id),
    /// which the objects' headers follow.
    pub closed spec fn class_bits(&self) -> Seq<u16> {
        self.mem@.class_bits
    }

    /// The content pointers of the strings and byte arrays (`Content`
    /// views carry them; the accessors keep them, the calls that may GC do
    /// not promise anything about them).
    pub closed spec fn cptrs(&self) -> Seq<*mut u8> {
        self.mem@.cptrs
    }

    /// Word `k` of object `id` (`obj` is its address).
    #[inline(always)]
    fn read_word(&self, obj: usize, k: usize, Ghost(id): Ghost<int>) -> (r: usize)
        requires
            0 <= id < self.objs().len(),
            obj == self.addrs()[id],
            is_word(self.objs()[id], k as int),
        ensures word_val(self.objs()[id], self.class_bits(), self.addrs(), k as int, r),
    {
        proof {
            use_type_invariant(self);
            assert(word_ok(self.mem@, id, k as int));
            assert(obj_fits(self.mem@, id));
        }
        let p: *mut usize = with_exposed_provenance(obj - HEAP_TAG, Tracked(object_exposure(self.mem.borrow(), id)));
        *ptr_ref(p.wrapping_add(k), Tracked(self.mem.borrow().words.tracked_borrow((id, k as int))))
    }

    /// The header word of object `id` (`read_word` of word 0, without the
    /// zero offset: `wrapping_add(0)` changes the run loop's register
    /// allocation, 5 percent more instructions on the smi loops).
    #[inline(always)]
    fn read_header(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: usize)
        requires
            0 <= id < self.objs().len(),
            obj == self.addrs()[id],
        ensures word_val(self.objs()[id], self.class_bits(), self.addrs(), 0, r),
    {
        proof {
            use_type_invariant(self);
            assert(word_ok(self.mem@, id, 0));
            assert(obj_fits(self.mem@, id));
            lemma_at_index_exact(obj_ptr(self.mem@, id), 0, 0);
        }
        let p: *mut usize = with_exposed_provenance(obj - HEAP_TAG, Tracked(object_exposure(self.mem.borrow(), id)));
        *ptr_ref(p, Tracked(self.mem.borrow().words.tracked_borrow((id, 0))))
    }

    /// Stores `w` into word `k` of the writable object `id`, which becomes
    /// `o2` in the model (as `write_heap_word`), then marks its card (the
    /// write barrier): one mutation of the heap model (`store_marked`), so
    /// that the remembered-set clause of `Heap::inv` is checked after both
    /// stores, which run in this order.
    #[inline(always)]
    fn write_word_marked(&mut self, obj: usize, k: usize, w: usize, Ghost(id): Ghost<int>, Ghost(o2): Ghost<HeapObj>)
        requires
            0 <= id < old(self).objs().len(),
            old(self).addrs().len() == old(self).objs().len(),
            obj == old(self).addrs()[id],
            !old(self).objs()[id].ro,
            is_word(old(self).objs()[id], k as int),
            obj_words(o2) == obj_words(old(self).objs()[id]),
            forall|j: int| #[trigger] is_word(o2, j) == is_word(old(self).objs()[id], j),
            word_val(o2, old(self).class_bits(), old(self).addrs(), k as int, w),
            forall|j: int, x: usize| j != k && is_word(o2, j) ==>
                #[trigger] word_val(o2, old(self).class_bits(), old(self).addrs(), j, x)
                    == word_val(old(self).objs()[id], old(self).class_bits(), old(self).addrs(), j, x),
            !is_blob(o2), !is_blob(old(self).objs()[id]),
            o2.ro == old(self).objs()[id].ro,
            o2.class_id == old(self).objs()[id].class_id,
        ensures
            final(self).acct() == old(self).acct(),
            final(self).objs() == old(self).objs().update(id, o2),
            final(self).remembered_set_bias == old(self).remembered_set_bias,
            final(self).addrs() == old(self).addrs(),
            final(self).class_bits() == old(self).class_bits(),
            final(self).cptrs() == old(self).cptrs(),
            final(self).young_base() == old(self).young_base(), final(self).running() == old(self).running(),
            forall|j: int| #[trigger] final(self).blob_layout(j) == old(self).blob_layout(j),
            final(self).card_marked(obj),
            forall|other: usize| #[trigger] final(self).card_marked(other) ==
                (old(self).card_marked(other) || card_index(obj) == card_index(other)),
            final(self).held_words() == old(self).held_words().insert((id, k as int), (word_address(obj, k as int), w)),
            final(self).held_bwords() == old(self).held_bwords(),
            final(self).held_halves() == old(self).held_halves(),
            final(self).held_bytes() == old(self).held_bytes(),
            final(self).held_cards() == old(self).held_cards().insert(card_address(obj, old(self).bias()),
                (card_address(obj, old(self).bias()) as int, NEW_SPACE_POINTERS)),
    {
        proof {
            use_type_invariant(&*self);
            assert(obj_fits(self.mem@, id));
            assert(card_ok(self.mem@.cards, card_address(obj, self.remembered_set_bias)));
            let m = self.mem@;
            lemma_rs_store(m.objs, m.addrs, m.young_base, m.running, m.cards, self.remembered_set_bias, id, o2);
            lemma_word_address(m, id, k as int);
        }
        let p: *mut usize = with_exposed_provenance(obj - HEAP_TAG, Tracked(object_exposure(self.mem.borrow(), id)));
        store_marked(Tracked(self.mem.borrow_mut()), Ghost(id), k, p.wrapping_add(k), w, Ghost(o2), obj, &self.remembered_set_bias);
    }

    pub closed spec fn card_marked(&self, obj: usize) -> bool {
        marked(self.mem@.cards, obj, self.remembered_set_bias)
    }

    /// The first young object (`HeapMem::young_base`).
    pub closed spec fn young_base(&self) -> int {
        self.mem@.young_base
    }

    /// The running task's stack object (`HeapMem::running`).
    pub closed spec fn running(&self) -> int {
        self.mem@.running
    }

    /// The published remembered-set bias of this execution interval.
    pub closed spec fn bias(&self) -> usize {
        self.remembered_set_bias
    }

    /// The card byte at address `a`, if the heap holds its permission (a
    /// pointer to address `a` with the heap's card provenance) and it is
    /// initialized.
    pub closed spec fn card_byte(&self, a: usize) -> Option<u8> {
        if card_ok(self.mem@.cards, a) && self.mem@.cards.bytes[a].is_init() { Some(self.mem@.cards.bytes[a].value()) } else { None }
    }

    /// The layout words of object `id` as the heap holds them (`str_ok`,
    /// `ba_ok`): the length half word of a string (its length, or
    /// `STRING_SENTINEL` for an external string), and the length word of a
    /// byte array (`BYTE_ARRAY_LENGTH_WORD`; `-1 - length` for an external
    /// one). The model has neither (`HeapObj` has the content, whose length
    /// they encode); the collector's layout of a string or byte array (its
    /// size) is computed from them. Every store of this module keeps them
    /// (the stores into strings and byte arrays, `set_field`,
    /// `set_element`, `array_copy`, `set_word`: their ensures).
    pub closed spec fn blob_layout(&self, id: int) -> (usize, usize) {
        (self.mem@.halves[(id, STRING_INTERNAL_LENGTH_BYTE as int)].value() as usize,
         bword(self.mem@, id, BYTE_ARRAY_LENGTH_WORD as int))
    }

    /// THE FRAME OF THE HEAP VIEW (`held_map`; verified/gc/REFINE.md 8.9):
    /// every word the heap holds (the modelled words: headers, fields,
    /// array lengths and elements, value words), per key (object id, word
    /// index), as its address and value.
    pub closed spec fn held_words(&self) -> Map<(int, int), (int, usize)> {
        held_map(self.mem@.words)
    }

    /// ... the header words of the strings and byte arrays it holds
    /// (external length and address, byte array length, tag and address) ...
    pub closed spec fn held_bwords(&self) -> Map<(int, int), (int, usize)> {
        held_map(self.mem@.bwords)
    }

    /// ... the half words of the strings (length, hash code; key: object
    /// id and byte offset) ...
    pub closed spec fn held_halves(&self) -> Map<(int, int), (int, HalfWord)> {
        held_map(self.mem@.halves)
    }

    /// ... the content bytes of the strings and byte arrays (inline or
    /// external; key: object id and index) ...
    pub closed spec fn held_bytes(&self) -> Map<(int, int), (int, u8)> {
        held_map(self.mem@.bytes)
    }

    /// ... and the card bytes (key: address). These five are all the
    /// memory the heap view holds (`HeapMem`'s permissions).
    pub closed spec fn held_cards(&self) -> Map<usize, (int, u8)> {
        held_card_map(self.mem@.cards)
    }

    /// THE LINK FROM A MARK TO THE CARD BYTE (GENERATIONAL.md section 3.3,
    /// item 4): the card of `obj` is marked exactly when the card byte at
    /// `card_index(obj) + bias` (wrapping) holds `NEW_SPACE_POINTERS`.
    pub proof fn lemma_card_byte(&self, obj: usize)
        ensures self.card_marked(obj) == (self.card_byte(card_index(obj).wrapping_add(self.bias())) == Some(NEW_SPACE_POINTERS)),
    {
    }

    /// THE REMEMBERED-SET INVARIANT holds for every heap view
    /// (`Heap::inv`): the young objects follow the old ones, and every old,
    /// writable object other than the running stack that refers to a young
    /// object has its card marked. (No code: a proof step for exec
    /// contexts, as `use_type_invariant` needs one.)
    #[inline(always)]
    pub fn rs_inv_holds(&self)
        ensures self.young_base() <= self.objs().len(), rs_inv(*self),
    {
        proof {
            use_type_invariant(self);
            reveal(rs_held);
        }
    }

    /// The class id of object `id` (`obj` is its address): the header's
    /// class id.
    #[inline(always)]
    pub fn class_id(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: usize)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
        ensures r == self.objs()[id].class_id,
    {
        let header = self.read_header(obj, Ghost(id));
        // One logical shift (a class id is below 2^16, so the header is no
        // negative smi: `lemma_class_id_shift`).
        proof { lemma_class_id_shift(header); }
        header >> (CLASS_ID_OFFSET + 1)
    }

    /// The class tag of object `id`: the header's tag, which is its class'
    /// tag in the class bits.
    #[inline(always)]
    pub fn class_tag(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: usize)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            (self.objs()[id].class_id as int) < self.class_bits().len(),
        ensures r == (self.class_bits()[self.objs()[id].class_id as int] & 0xf) as usize,
    {
        let header = self.read_header(obj, Ghost(id));
        (((header as isize) >> 1) as usize) & CLASS_TAG_MASK
    }

    /// Field `f` of the instance `id`: the encoding of the abstract field
    /// (`crate::abs::enc`).
    #[inline(always)]
    pub fn field(&self, obj: usize, f: usize, Ghost(id): Ghost<int>) -> (r: usize)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Instance,
            f < self.objs()[id].body->Instance_0.len(),
        ensures r == crate::abs::enc(self.addrs(), self.objs()[id].body->Instance_0[f as int]),
    {
        proof {
            use_type_invariant(self);
            assert(obj_fits(self.mem@, id));
        }
        self.read_word(obj, INSTANCE_FIELDS_WORD + f, Ghost(id))
    }

    /// Stores the encoding `w` of the encodable value `v` into field `f` of
    /// the instance `id` (with the write barrier): the model's field
    /// becomes `v`.
    #[inline(always)]
    pub fn set_field(&mut self, obj: usize, f: usize, w: usize, Ghost(id): Ghost<int>, Ghost(v): Ghost<Value>)
        requires
            0 <= id < old(self).objs().len(),
            old(self).addrs().len() == old(self).objs().len(),
            obj == old(self).addrs()[id],
            old(self).objs()[id].body is Instance,
            f < old(self).objs()[id].body->Instance_0.len(),
            !old(self).objs()[id].ro,
            w == crate::abs::enc(old(self).addrs(), v),
            crate::abs::encodable(old(self).addrs(), v),
        ensures
            final(self).acct() == old(self).acct(),
            final(self).card_marked(obj),
            forall|other: usize| #[trigger] final(self).card_marked(other) ==
                (old(self).card_marked(other) || card_index(obj) == card_index(other)),
            final(self).objs() == old(self).objs().update(id, HeapObj {
                body: Body::Instance(old(self).objs()[id].body->Instance_0.update(f as int, v)),
                ..old(self).objs()[id]
            }),
            final(self).addrs() == old(self).addrs(),
            final(self).class_bits() == old(self).class_bits(),
            final(self).cptrs() == old(self).cptrs(),
            final(self).young_base() == old(self).young_base(), final(self).running() == old(self).running(),
            // The layout words of every string and byte array stay (`blob_layout`).
            forall|j: int| #[trigger] final(self).blob_layout(j) == old(self).blob_layout(j),
            // THE FRAME (REFINE.md 8.9): the memory the heap holds changes in
            // the field's word and the card byte of `obj` only.
            final(self).bias() == old(self).bias(),
            final(self).held_words() == old(self).held_words().insert((id, (INSTANCE_FIELDS_WORD + f) as int),
                (word_address(obj, (INSTANCE_FIELDS_WORD + f) as int), w)),
            final(self).held_bwords() == old(self).held_bwords(),
            final(self).held_halves() == old(self).held_halves(),
            final(self).held_bytes() == old(self).held_bytes(),
            final(self).held_cards() == old(self).held_cards().insert(card_address(obj, old(self).bias()),
                (card_address(obj, old(self).bias()) as int, NEW_SPACE_POINTERS)),
    {
        proof {
            use_type_invariant(&*self);
            assert(obj_fits(self.mem@, id));
        }
        let ghost o = self.objs()[id];
        let ghost o2 = HeapObj { body: Body::Instance(o.body->Instance_0.update(f as int, v)), ..o };
        proof {
            assert forall|j: int, x: usize| j != (INSTANCE_FIELDS_WORD + f) as int && is_word(o2, j) implies
                #[trigger] word_val(o2, self.class_bits(), self.addrs(), j, x)
                    == word_val(o, self.class_bits(), self.addrs(), j, x) by {
                if j != 0 {
                    assert(o2.body->Instance_0[j - INSTANCE_FIELDS_WORD] == o.body->Instance_0[j - INSTANCE_FIELDS_WORD]);
                }
            }
        }
        self.write_word_marked(obj, INSTANCE_FIELDS_WORD + f, w, Ghost(id), Ghost(o2));
    }

    /// The length of the array `id` (its length word).
    #[inline(always)]
    pub fn array_length(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: usize)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Array,
        ensures r == self.objs()[id].body->Array_0.len(),
    {
        self.read_word(obj, ARRAY_LENGTH_WORD, Ghost(id))
    }

    /// Element `i` of the array `id`: the encoding of the abstract element.
    #[inline(always)]
    pub fn element(&self, obj: usize, i: usize, Ghost(id): Ghost<int>) -> (r: usize)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Array,
            i < self.objs()[id].body->Array_0.len(),
        ensures r == crate::abs::enc(self.addrs(), self.objs()[id].body->Array_0[i as int]),
    {
        proof {
            use_type_invariant(self);
            assert(obj_fits(self.mem@, id));
        }
        self.read_word(obj, ARRAY_ELEMENTS_WORD + i, Ghost(id))
    }

    /// Stores the encoding `w` of the encodable value `v` into element `i`
    /// of the array `id` (with the write barrier): the model's element
    /// becomes `v`.
    #[inline(always)]
    pub fn set_element(&mut self, obj: usize, i: usize, w: usize, Ghost(id): Ghost<int>, Ghost(v): Ghost<Value>)
        requires
            0 <= id < old(self).objs().len(),
            old(self).addrs().len() == old(self).objs().len(),
            obj == old(self).addrs()[id],
            old(self).objs()[id].body is Array,
            i < old(self).objs()[id].body->Array_0.len(),
            !old(self).objs()[id].ro,
            w == crate::abs::enc(old(self).addrs(), v),
            crate::abs::encodable(old(self).addrs(), v),
        ensures
            final(self).acct() == old(self).acct(),
            final(self).card_marked(obj),
            forall|other: usize| #[trigger] final(self).card_marked(other) ==
                (old(self).card_marked(other) || card_index(obj) == card_index(other)),
            final(self).objs() == old(self).objs().update(id, HeapObj {
                body: Body::Array(old(self).objs()[id].body->Array_0.update(i as int, v)),
                ..old(self).objs()[id]
            }),
            final(self).addrs() == old(self).addrs(),
            final(self).class_bits() == old(self).class_bits(),
            final(self).cptrs() == old(self).cptrs(),
            final(self).young_base() == old(self).young_base(), final(self).running() == old(self).running(),
            // The layout words of every string and byte array stay (`blob_layout`).
            forall|j: int| #[trigger] final(self).blob_layout(j) == old(self).blob_layout(j),
            // THE FRAME (REFINE.md 8.9): the memory the heap holds changes in
            // the element's word and the card byte of `obj` only.
            final(self).bias() == old(self).bias(),
            final(self).held_words() == old(self).held_words().insert((id, (ARRAY_ELEMENTS_WORD + i) as int),
                (word_address(obj, (ARRAY_ELEMENTS_WORD + i) as int), w)),
            final(self).held_bwords() == old(self).held_bwords(),
            final(self).held_halves() == old(self).held_halves(),
            final(self).held_bytes() == old(self).held_bytes(),
            final(self).held_cards() == old(self).held_cards().insert(card_address(obj, old(self).bias()),
                (card_address(obj, old(self).bias()) as int, NEW_SPACE_POINTERS)),
    {
        proof {
            use_type_invariant(&*self);
            assert(obj_fits(self.mem@, id));
        }
        let ghost o = self.objs()[id];
        let ghost o2 = HeapObj { body: Body::Array(o.body->Array_0.update(i as int, v)), ..o };
        proof {
            assert forall|j: int, x: usize| j != (ARRAY_ELEMENTS_WORD + i) as int && is_word(o2, j) implies
                #[trigger] word_val(o2, self.class_bits(), self.addrs(), j, x)
                    == word_val(o, self.class_bits(), self.addrs(), j, x) by {
                if j >= ARRAY_ELEMENTS_WORD {
                    assert(o2.body->Array_0[j - ARRAY_ELEMENTS_WORD] == o.body->Array_0[j - ARRAY_ELEMENTS_WORD]);
                }
            }
        }
        self.write_word_marked(obj, ARRAY_ELEMENTS_WORD + i, w, Ghost(id), Ghost(o2));
    }

    /// The 64-bit payload of the double or large integer `id`: its value
    /// word (two words on 32-bit targets).
    #[cfg(target_pointer_width = "64")]
    #[inline(always)]
    fn read_value64(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: u64)
        requires
            0 <= id < self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Double || self.objs()[id].body is LargeInt,
        ensures r == value64(self.objs()[id]),
    {
        let w = self.read_word(obj, DOUBLE_VALUE_WORD, Ghost(id));
        let ghost b = value64(self.objs()[id]);
        proof { assert(w == b as usize ==> w as u64 == b) by (bit_vector); }
        w as u64
    }

    #[cfg(target_pointer_width = "32")]
    #[inline(always)]
    fn read_value64(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: u64)
        requires
            0 <= id < self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Double || self.objs()[id].body is LargeInt,
        ensures r == value64(self.objs()[id]),
    {
        let first = self.read_word(obj, DOUBLE_VALUE_WORD, Ghost(id));
        let second = self.read_word(obj, DOUBLE_VALUE_WORD + 1, Ghost(id));
        #[cfg(target_endian = "little")]
        let (lo, hi) = (first, second);
        #[cfg(target_endian = "big")]
        let (lo, hi) = (second, first);
        let ghost b = value64(self.objs()[id]);
        proof {
            assert(lo == (b & 0xffff_ffffu64) as usize && hi == (b >> 32u64) as usize
                ==> ((lo as u64) | ((hi as u64) << 32u64)) == b) by (bit_vector);
        }
        (lo as u64) | ((hi as u64) << 32)
    }

    /// The bits of the double `id` (its value word).
    #[inline(always)]
    pub fn double_bits(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: u64)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Double,
        ensures r == self.objs()[id].body->Double_0,
    {
        self.read_value64(obj, Ghost(id))
    }

    /// The value of the large integer `id` (its value word).
    #[inline(always)]
    pub fn large_int(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: i64)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is LargeInt,
        ensures r == self.objs()[id].body->LargeInt_0,
    {
        let b = self.read_value64(obj, Ghost(id));
        let ghost x = self.objs()[id].body->LargeInt_0;
        proof { assert(b == x as u64 ==> b as i64 == x) by (bit_vector); }
        b as i64
    }

    /// The length half word of the string `id`.
    #[inline(always)]
    fn string_half(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: usize)
        requires
            0 <= id < self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Str,
        ensures
            r == self.mem@.halves[(id, STRING_INTERNAL_LENGTH_BYTE as int)].value() as usize,
            str_ok(self.mem@, id),
    {
        proof {
            use_type_invariant(self);
            assert(str_ok(self.mem@, id));
        }
        let p: *mut HalfWord = with_exposed_provenance(obj - HEAP_TAG + STRING_INTERNAL_LENGTH_BYTE,
            Tracked(self.mem.borrow().exposed));
        *ptr_ref(p, Tracked(self.mem.borrow().halves.tracked_borrow((id, STRING_INTERNAL_LENGTH_BYTE as int)))) as usize
    }

    /// Header word `k` of the string or byte array `id`.
    #[inline(always)]
    fn read_bword(&self, obj: usize, k: usize, Ghost(id): Ghost<int>) -> (r: usize)
        requires
            0 <= id < self.objs().len(),
            obj == self.addrs()[id],
            bword_ok(self.mem@, id, k as int),
            self.addrs()[id] >= HEAP_TAG,
            self.addrs()[id] - HEAP_TAG + (k + 1) * WORD_SIZE <= usize::MAX,
        ensures r == bword(self.mem@, id, k as int),
    {
        proof {
            lemma_at_index_exact(obj_ptr(self.mem@, id), k as int, (k + 1) as int);
        }
        let p: *mut usize = with_exposed_provenance(obj - HEAP_TAG, Tracked(object_exposure(self.mem.borrow(), id)));
        *ptr_ref(p.wrapping_add(k), Tracked(self.mem.borrow().bwords.tracked_borrow((id, k as int))))
    }

    /// The length of the string `id` (internal: the 32-bit length field;
    /// external: the length word).
    #[inline(always)]
    pub fn string_len(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: usize)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Str,
        ensures r == self.objs()[id].body->Str_0.len(),
    {
        let internal = self.string_half(obj, Ghost(id));
        if internal != STRING_SENTINEL {
            internal
        } else {
            self.read_bword(obj, STRING_EXTERNAL_LENGTH_WORD, Ghost(id))
        }
    }

    /// The content pointer of the string `id` and its length.
    #[inline(always)]
    fn string_ptr(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: (*mut u8, usize))
        requires
            0 <= id < self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Str,
        ensures
            r.0 == self.mem@.cptrs[id],
            r.1 == content(self.objs()[id]).len(),
            bytes_ok(self.mem@, id),
    {
        let internal = self.string_half(obj, Ghost(id));
        if internal != STRING_SENTINEL {
            let p: *mut u8 = with_exposed_provenance(obj - HEAP_TAG + STRING_CONTENT_BYTE, Tracked(self.mem.borrow().exposed));
            (p, internal)
        } else {
            let a = self.read_bword(obj, STRING_EXTERNAL_ADDRESS_WORD, Ghost(id));
            let n = self.read_bword(obj, STRING_EXTERNAL_LENGTH_WORD, Ghost(id));
            let p: *mut u8 = with_exposed_provenance(a, Tracked(self.mem.borrow().exposed));
            (p, n)
        }
    }

    /// Byte `i` of the string `id` (inline content or external memory).
    #[inline(always)]
    pub fn string_byte(&self, obj: usize, i: usize, Ghost(id): Ghost<int>) -> (r: u8)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Str,
            i < self.objs()[id].body->Str_0.len(),
        ensures r == self.objs()[id].body->Str_0[i as int],
    {
        let (p, n) = self.string_ptr(obj, Ghost(id));
        proof { assert(byte_ok(self.mem@, id, i as int)); }
        *ptr_ref(p.wrapping_add(i), Tracked(self.mem.borrow().bytes.tracked_borrow((id, i as int))))
    }

    /// Whether the object `id`, whose class has the byte-array tag, is a
    /// byte array in the model (`Body::Bytes`), and then its length. The
    /// model's byte arrays are exactly the internal ones and the external
    /// ones with raw bytes (`RAW_BYTE_TAG`) at a non-null address; other
    /// external byte arrays (mapped files, proxies of resources, whose
    /// address is not program-accessible memory) are opaque objects of the
    /// model (TRUSTED.md, "Heap model").
    #[inline(always)]
    pub fn bytes_len(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: Option<usize>)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            (self.objs()[id].class_id as int) < self.class_bits().len(),
            (self.class_bits()[self.objs()[id].class_id as int] & 0xf) as usize == BYTE_ARRAY_TAG,
        ensures
            r is Some == self.objs()[id].body is Bytes,
            r is Some ==> r->0 == self.objs()[id].body->Bytes_0.len(),
    {
        proof {
            use_type_invariant(self);
            assert(is_ba_class(self.mem@, id));
            assert(ba_ok(self.mem@, id));
        }
        let raw = self.read_bword(obj, BYTE_ARRAY_LENGTH_WORD, Ghost(id)) as isize;
        if raw >= 0 { return Some(raw as usize); }
        let tag = self.read_bword(obj, BYTE_ARRAY_EXTERNAL_TAG_WORD, Ghost(id));
        let address = self.read_bword(obj, BYTE_ARRAY_EXTERNAL_ADDRESS_WORD, Ghost(id));
        if tag == RAW_BYTE_TAG && address != 0 { Some((-1 - raw) as usize) } else { None }
    }

    /// The external tag and length of a byte array the model treats as
    /// opaque (`bytes_len` is None: external, and not raw bytes at a
    /// non-null address), as the C++ `ByteArray::external_tag()` and
    /// `ByteArray::Bytes(..).length()` read them. The model has nothing for
    /// these words: any values.
    #[inline(always)]
    pub fn opaque_tag_len(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: (usize, usize))
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            (self.objs()[id].class_id as int) < self.class_bits().len(),
            (self.class_bits()[self.objs()[id].class_id as int] & 0xf) as usize == BYTE_ARRAY_TAG,
            !(self.objs()[id].body is Bytes),
    {
        proof {
            use_type_invariant(self);
            assert(is_ba_class(self.mem@, id));
            assert(ba_ok(self.mem@, id));
        }
        let raw = self.read_bword(obj, BYTE_ARRAY_LENGTH_WORD, Ghost(id)) as isize;
        // Internal byte arrays are in the model (not reached).
        if raw >= 0 { return (0, raw as usize); }
        let tag = self.read_bword(obj, BYTE_ARRAY_EXTERNAL_TAG_WORD, Ghost(id));
        // External: the length word holds `-1 - length` (`ByteArray::raw_length`).
        (tag, (-1 - raw) as usize)
    }

    /// The content pointer of the byte array `id` (of the model) and its
    /// length.
    #[inline(always)]
    fn bytes_ptr(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: (*mut u8, usize))
        requires
            0 <= id < self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Bytes,
        ensures
            r.0 == self.mem@.cptrs[id],
            r.1 == content(self.objs()[id]).len(),
            bytes_ok(self.mem@, id),
    {
        proof {
            use_type_invariant(self);
            assert(ba_ok(self.mem@, id));
        }
        let raw = self.read_bword(obj, BYTE_ARRAY_LENGTH_WORD, Ghost(id)) as isize;
        if raw >= 0 {
            let p: *mut u8 = with_exposed_provenance(obj - HEAP_TAG + BYTE_ARRAY_CONTENT_BYTE, Tracked(self.mem.borrow().exposed));
            (p, raw as usize)
        } else {
            let a = self.read_bword(obj, BYTE_ARRAY_EXTERNAL_ADDRESS_WORD, Ghost(id));
            let p: *mut u8 = with_exposed_provenance(a, Tracked(self.mem.borrow().exposed));
            (p, (-1 - raw) as usize)
        }
    }

    /// Byte `i` of the byte array `id`.
    #[inline(always)]
    pub fn byte_at(&self, obj: usize, i: usize, Ghost(id): Ghost<int>) -> (r: u8)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Bytes,
            i < self.objs()[id].body->Bytes_0.len(),
        ensures r == self.objs()[id].body->Bytes_0[i as int],
    {
        let (p, n) = self.bytes_ptr(obj, Ghost(id));
        proof { assert(byte_ok(self.mem@, id, i as int)); }
        *ptr_ref(p.wrapping_add(i), Tracked(self.mem.borrow().bytes.tracked_borrow((id, i as int))))
    }

    /// Stores `b` into byte `i` of the byte array `id`, outside the program
    /// heap (bytes hold no references: no write barrier).
    #[inline(always)]
    pub fn set_byte_at(&mut self, obj: usize, i: usize, b: u8, Ghost(id): Ghost<int>)
        requires
            0 <= id < old(self).objs().len(),
            old(self).addrs().len() == old(self).objs().len(),
            obj == old(self).addrs()[id],
            old(self).objs()[id].body is Bytes,
            i < old(self).objs()[id].body->Bytes_0.len(),
            !old(self).objs()[id].ro,
        ensures
            final(self).acct() == old(self).acct(),
            final(self).objs() == old(self).objs().update(id, HeapObj {
                body: Body::Bytes(old(self).objs()[id].body->Bytes_0.update(i as int, b)),
                ..old(self).objs()[id]
            }),
            final(self).addrs() == old(self).addrs(),
            final(self).class_bits() == old(self).class_bits(),
            final(self).cptrs() == old(self).cptrs(),
            final(self).young_base() == old(self).young_base(), final(self).running() == old(self).running(),
            // No card byte changes: no reference is stored (the bias and every
            // card byte the heap holds stay).
            final(self).bias() == old(self).bias(),
            forall|a: usize| #[trigger] final(self).card_byte(a) == old(self).card_byte(a),
            // The layout words of every string and byte array stay (`blob_layout`).
            forall|j: int| #[trigger] final(self).blob_layout(j) == old(self).blob_layout(j),
            // THE FRAME (REFINE.md 8.9): the memory the heap holds changes in
            // content byte `i` of `id` only.
            final(self).held_words() == old(self).held_words(),
            final(self).held_bwords() == old(self).held_bwords(),
            final(self).held_halves() == old(self).held_halves(),
            final(self).held_bytes() == old(self).held_bytes().insert((id, i as int),
                (old(self).cptrs()[id]@.addr + i, b)),
            final(self).held_cards() == old(self).held_cards(),
    {
        proof {
            use_type_invariant(&*self);
            let m = self.mem@;
            lemma_rs_content(m.objs, m.addrs, m.young_base, m.running, self.mem@.cards, self.remembered_set_bias, id);
            lemma_byte_address(m, id, i as int);
        }
        let (p, n) = self.bytes_ptr(obj, Ghost(id));
        write_content_byte(Tracked(self.mem.borrow_mut()), Ghost(id), Ghost(i as int), p.wrapping_add(i), b);
    }

    /// The header word of a heap object.
    #[verifier::external_body]
    #[inline(always)]
    pub fn header(&self, obj: usize) -> (r: usize)
        requires obj & 3 == 1,
    {
        unsafe { *((obj - HEAP_TAG) as *const usize) }
    }

    /// Word `k` of a heap object (k >= 1), within the object.
    #[verifier::external_body]
    #[inline(always)]
    pub fn word(&self, obj: usize, k: usize) -> (r: usize)
        requires obj & 3 == 1,
    {
        unsafe { *((obj - HEAP_TAG) as *const usize).add(k) }
    }

    /// The 64-bit payload starting at word `k` of a heap object (word
    /// aligned only: two words on 32-bit targets).
    #[verifier::external_body]
    #[inline(always)]
    pub fn word64(&self, obj: usize, k: usize) -> (r: u64)
        requires obj & 3 == 1,
    {
        unsafe { core::ptr::read_unaligned((obj - HEAP_TAG + k * WORD_SIZE) as *const u64) }
    }

    /// Stores into word `k` of an object of the process heap, with the
    /// write barrier: the object at `obj` (a writable instance or array of
    /// the model, `k` one of its field or element words, `v` the word of an
    /// encodable value of the model) keeps its class, flag and other
    /// modelled words, word `k` holds `v` (the model's value there is
    /// encodable, so a well-formed object of the model stays one); the
    /// other objects, the addresses, the remembered-set bookkeeping and
    /// the layout words of the strings and byte arrays (`blob_layout`)
    /// stay; the card of `obj` is marked and no mark is lost (its body
    /// stores the word and the card byte); of the memory the heap holds
    /// (`held_words` and its siblings) exactly that word (its permission's
    /// address is `word_address(obj, k)`) and that card byte change. These
    /// ensures imply `Heap::inv`'s remembered-set clause
    /// (`view::lemma_set_word_rs`); the rest of `Heap::inv` after the call
    /// is, as for every external_body `&mut self` function, the body's own
    /// claim. Only the checked loop calls it (plain Rust,
    /// not checked by Verus): its four stores check the object's kind, the
    /// word's bounds and that the object is writable at run time; that `obj`
    /// and `v` are values of the model is the checked loop's own, unverified
    /// operand-stack integrity (TRUSTED.md section 4 and "The
    /// remembered-set invariant in the heap view").
    #[verifier::external_body]
    #[inline(always)]
    pub fn set_word(&mut self, obj: usize, k: usize, v: usize)
        requires
            obj & 3 == 1,
            exists|id: int| 0 <= id < old(self).objs().len() && #[trigger] old(self).addrs()[id] == obj
                && !old(self).objs()[id].ro
                && (old(self).objs()[id].body is Instance || old(self).objs()[id].body is Array)
                && is_word(old(self).objs()[id], k as int) && k >= 1
                && !(old(self).objs()[id].body is Array && k == ARRAY_LENGTH_WORD),
            exists|val: Value| crate::abs::encodable(old(self).addrs(), val) && crate::abs::enc(old(self).addrs(), val) == v,
        ensures
            final(self).acct() == old(self).acct(),
            final(self).addrs() == old(self).addrs(),
            final(self).class_bits() == old(self).class_bits(),
            final(self).cptrs() == old(self).cptrs(),
            final(self).young_base() == old(self).young_base(),
            final(self).running() == old(self).running(),
            final(self).bias() == old(self).bias(),
            final(self).objs().len() == old(self).objs().len(),
            forall|i: int| 0 <= i < old(self).objs().len() && old(self).addrs()[i] != obj ==>
                #[trigger] final(self).objs()[i] == old(self).objs()[i],
            forall|i: int| 0 <= i < old(self).objs().len() && old(self).addrs()[i] == obj ==> {
                &&& (#[trigger] final(self).objs()[i]).class_id == old(self).objs()[i].class_id
                &&& final(self).objs()[i].ro == old(self).objs()[i].ro
                &&& forall|j: int| #[trigger] is_word(final(self).objs()[i], j) == is_word(old(self).objs()[i], j)
                &&& is_word(old(self).objs()[i], k as int) ==>
                        word_val(final(self).objs()[i], old(self).class_bits(), old(self).addrs(), k as int, v)
                &&& forall|j: int, x: usize| j != k && is_word(old(self).objs()[i], j) ==>
                        #[trigger] word_val(final(self).objs()[i], old(self).class_bits(), old(self).addrs(), j, x)
                            == word_val(old(self).objs()[i], old(self).class_bits(), old(self).addrs(), j, x)
                &&& crate::abs::obj_model_ok(old(self).objs()[i], old(self).class_bits(), old(self).addrs()) ==>
                        crate::abs::obj_model_ok(final(self).objs()[i], old(self).class_bits(), old(self).addrs())
            },
            final(self).card_marked(obj),
            forall|other: usize| #[trigger] final(self).card_marked(other) ==
                (old(self).card_marked(other) || card_index(obj) == card_index(other)),
            forall|j: int| #[trigger] final(self).blob_layout(j) == old(self).blob_layout(j),
            exists|i: int| 0 <= i < old(self).objs().len() && #[trigger] old(self).addrs()[i] == obj
                && final(self).held_words() == old(self).held_words().insert((i, k as int), (word_address(obj, k as int), v)),
            final(self).held_bwords() == old(self).held_bwords(),
            final(self).held_halves() == old(self).held_halves(),
            final(self).held_bytes() == old(self).held_bytes(),
            final(self).held_cards() == old(self).held_cards().insert(card_address(obj, old(self).bias()),
                (card_address(obj, old(self).bias()) as int, NEW_SPACE_POINTERS)),
    {
        unsafe {
            *((obj - HEAP_TAG) as *mut usize).add(k) = v;
            let card = ((obj - HEAP_TAG) >> CARD_SIZE_LOG_2).wrapping_add(self.remembered_set_bias);
            *(card as *mut u8) = NEW_SPACE_POINTERS;
        }
    }

    /// Byte `i` at byte offset `offset` of a heap object, or of the external
    /// memory at address `address` if `address != 0`.
    #[verifier::external_body]
    #[inline(always)]
    pub fn byte(&self, obj: usize, address: usize, offset: usize) -> (r: u8) {
        unsafe {
            if address != 0 {
                *(address as *const u8).add(offset)
            } else {
                *((obj - HEAP_TAG) as *const u8).add(offset)
            }
        }
    }

    /// Stores `v` into the byte at `byte_target(obj, address, offset)`
    /// (`address + offset` for external bytes, `address` the byte array's
    /// address word; offset `offset` of the object at `obj` when `address`
    /// is 0): content byte `i` (that address minus the content pointer) of
    /// the writable byte array `id` at `obj`. The model's byte `i` becomes
    /// `v`, as for `set_byte_at`; of the memory the heap holds exactly that
    /// byte changes (no card byte: no reference is stored). Its body stores
    /// that one byte. Only the checked loop calls it (plain Rust, not checked
    /// by Verus): `Machine::bytes_at` checks the kind, that the byte array is
    /// writable and the index against its length at run time and computes
    /// `address` and `offset` from the byte array's own words (the index is
    /// the one `bytes_at` gets: `n`, or `from + n` through a
    /// `ByteArraySlice_`); that `obj` is a value of the model, and that its
    /// run-time `!is_ro` is the model's `!ro` (`abs::heap_model_ok`), are
    /// the checked loop's own unverified integrity, as for `set_word`
    /// (TRUSTED.md section 0's "checked loop" row, section 4). PENDING
    /// REVIEW: proposed in core-store-frame-2/TEXT-CHANGE.md section 3.
    #[verifier::external_body]
    #[inline(always)]
    pub fn set_byte(&mut self, obj: usize, address: usize, offset: usize, v: u8)
        requires
            exists|id: int| #[trigger] old(self).addrs()[id] == obj && {
                let i = byte_target(obj, address, offset) - old(self).cptrs()[id]@.addr;
                &&& 0 <= id < old(self).objs().len()
                &&& old(self).objs()[id].body is Bytes && !old(self).objs()[id].ro
                &&& 0 <= i < old(self).objs()[id].body->Bytes_0.len()
            },
        ensures
            final(self).acct() == old(self).acct(),
            final(self).addrs() == old(self).addrs(),
            final(self).class_bits() == old(self).class_bits(),
            final(self).cptrs() == old(self).cptrs(),
            final(self).young_base() == old(self).young_base(),
            final(self).running() == old(self).running(),
            final(self).bias() == old(self).bias(),
            exists|id: int| #[trigger] old(self).addrs()[id] == obj && {
                let i = byte_target(obj, address, offset) - old(self).cptrs()[id]@.addr;
                &&& 0 <= id < old(self).objs().len()
                &&& old(self).objs()[id].body is Bytes && !old(self).objs()[id].ro
                &&& 0 <= i < old(self).objs()[id].body->Bytes_0.len()
                &&& final(self).objs() == old(self).objs().update(id, HeapObj {
                        body: Body::Bytes(old(self).objs()[id].body->Bytes_0.update(i, v)),
                        ..old(self).objs()[id]
                    })
                &&& final(self).held_bytes() == old(self).held_bytes().insert((id, i), (byte_target(obj, address, offset), v))
            },
            forall|a: usize| #[trigger] final(self).card_byte(a) == old(self).card_byte(a),
            forall|j: int| #[trigger] final(self).blob_layout(j) == old(self).blob_layout(j),
            final(self).held_words() == old(self).held_words(),
            final(self).held_bwords() == old(self).held_bwords(),
            final(self).held_halves() == old(self).held_halves(),
            final(self).held_cards() == old(self).held_cards(),
    {
        unsafe {
            if address != 0 {
                *(address as *mut u8).add(offset) = v;
            } else {
                *((obj - HEAP_TAG) as *mut u8).add(offset) = v;
            }
        }
    }

    /// The half word (`HalfWord`) at byte offset `offset` of a heap object.
    #[verifier::external_body]
    #[inline(always)]
    pub fn half_word_at(&self, obj: usize, offset: usize) -> (r: usize) {
        unsafe { *(((obj - HEAP_TAG) as *const u8).add(offset) as *const HalfWord) as usize }
    }
}

// ---------------------------------------------------------------------------
// Primitives (src/prims): numbers, strings and byte arrays. The heap model
// `obj_model_ok` (abs.rs) relates only instances and arrays to memory; the
// accessors below relate the other bodies the primitives read and write.

/// The bytes of a string or byte array.
pub open spec fn content(o: HeapObj) -> Seq<u8> {
    match o.body {
        Body::Str(s) => s,
        Body::Bytes(b) => b,
        _ => Seq::empty(),
    }
}

pub open spec fn is_blob(o: HeapObj) -> bool {
    o.body is Str || o.body is Bytes
}

/// `o` with its bytes replaced by `s` (same kind of body).
pub open spec fn with_content(o: HeapObj, s: Seq<u8>) -> HeapObj {
    HeapObj {
        body: match o.body {
            Body::Str(_) => Body::Str(s),
            Body::Bytes(_) => Body::Bytes(s),
            b => b,
        },
        ..o
    }
}

/// The class tag of class `cid` (`abs::tag_bits`).
pub open spec fn class_tag_of(cb: Seq<u16>, cid: int) -> int {
    (cb[cid] & 0xfu16) as int
}

/// The bytes of a string or byte array (`Heap::string_content`,
/// `Heap::byte_array_content`): the object `id()` of the heap model,
/// `slen()` bytes at its content pointer. Valid until the next GC point:
/// primitives never reach one (they report an allocation failure instead,
/// `prims::PrimOutcome`), so a `Content` never outlives the primitive call
/// that created it (a heap after a GC point relates no content pointer to
/// the old ones: `content_ok` cannot hold for an old view).
pub struct Content {
    ptr: *mut u8,
    len: usize,
    id: Ghost<int>,
    writable: Ghost<bool>,
}

impl Content {
    pub closed spec fn id(&self) -> int {
        self.id@
    }

    pub closed spec fn slen(&self) -> nat {
        self.len as nat
    }

    /// The bytes may be written: a string or a byte array with inline or
    /// raw external bytes, outside the program heap.
    pub closed spec fn writable(&self) -> bool {
        self.writable@
    }

    /// The pointer to the bytes.
    pub closed spec fn cptr(&self) -> *mut u8 {
        self.ptr
    }

    #[inline(always)]
    pub fn len(&self) -> (r: usize)
        ensures r == self.slen(),
    {
        self.len
    }
}

/// A content view of object `c.id()` of the heap: its bytes are `c.slen()`
/// long, at the object's content pointer.
pub open spec fn content_ok(h: &Heap, c: &Content) -> bool {
    &&& 0 <= c.id() < h.objs().len()
    &&& is_blob(h.objs()[c.id()])
    &&& content(h.objs()[c.id()]).len() == c.slen()
    &&& h.cptrs().len() == h.objs().len()
    &&& h.cptrs()[c.id()] == c.cptr()
    // A writable view is of a mutable object (not in the program heap).
    &&& c.writable() ==> !h.objs()[c.id()].ro
}

/// `new` is `old` with one object appended at the tagged address `r`, which
/// is new and outside the program heap (`ro_start..ro_start+ro_size`); the
/// model stays below 2^30 objects; the content pointers of the old objects
/// stay (nothing moves).
pub open spec fn appended(old: &Heap, new: &Heap, r: usize, ro_start: usize, ro_size: usize) -> bool {
    let n = old.objs().len();
    &&& new.objs().len() == n + 1
    &&& new.addrs().len() == n + 1
    &&& old.addrs().len() == n
    &&& new.objs().subrange(0, n as int) == old.objs()
    &&& new.addrs().subrange(0, n as int) == old.addrs()
    &&& new.addrs()[n as int] == r
    &&& new.class_bits() == old.class_bits()
    &&& r & 3 == 1
    &&& forall|i: int| 0 <= i < n ==> #[trigger] old.addrs()[i] != r
    &&& !(ro_start <= r && r < ro_start + ro_size)
    &&& !new.objs()[n as int].ro
    &&& n + 1 < 0x4000_0000
    &&& old.cptrs().len() == n
    &&& new.cptrs().len() == n + 1
    &&& new.cptrs().subrange(0, n as int) == old.cptrs()
}

/// The contract of inline allocation (`Heap::register_inline`, whose
/// ensures this is): `new` is `old` with the object `o` appended at the
/// tagged address `tagged` (`appended`, outside the program heap
/// `ro_start..ro_start+ro_size`), the counters, the young boundary and the
/// running stack stay, and no mark is lost. Public, so that statements
/// about the core's stores outside this crate use the contract itself
/// (verified/gc/src/crefine.rs).
pub open spec fn inline_registered(old: &Heap, new: &Heap, tagged: usize, ro_start: usize, ro_size: usize, o: HeapObj) -> bool {
    &&& new.acct() == old.acct()
    &&& appended(old, new, tagged, ro_start, ro_size)
    &&& new.objs() == old.objs().push(o)
    &&& forall|a: usize| old.card_marked(a) ==> #[trigger] new.card_marked(a)
    &&& new.young_base() == old.young_base() && new.running() == old.running()
    &&& inline_held(old, new, tagged, o)
}

/// The frame of inline allocation (REFINE.md 8.9): the heap gains the
/// words of the new object (id `old.objs().len()`, its `obj_words(o)` words
/// from the address `tagged - HEAP_TAG` on) and possibly the card byte of
/// its address; nothing it held before changes (no other key, no other
/// view, the bias).
pub open spec fn inline_held(old: &Heap, new: &Heap, tagged: usize, o: HeapObj) -> bool {
    let n = old.objs().len() as int;
    &&& forall|key: (int, int)| #[trigger] new.held_words().contains_key(key) <==>
            (old.held_words().contains_key(key) || (key.0 == n && 0 <= key.1 < obj_words(o)))
    &&& forall|key: (int, int)| old.held_words().contains_key(key) && !(key.0 == n && 0 <= key.1 < obj_words(o)) ==>
            #[trigger] new.held_words()[key] == old.held_words()[key]
    &&& forall|k: int| 0 <= k < obj_words(o) ==> (#[trigger] new.held_words()[(n, k)]).0 == word_address(tagged, k)
    &&& new.held_bwords() == old.held_bwords()
    &&& new.held_halves() == old.held_halves()
    &&& new.held_bytes() == old.held_bytes()
    &&& forall|a: usize| #[trigger] old.held_cards().contains_key(a) ==> new.held_cards().contains_key(a)
    &&& forall|a: usize| #[trigger] new.held_cards().contains_key(a) && a != card_address(tagged, old.bias()) ==>
            old.held_cards().contains_key(a) && new.held_cards()[a] == old.held_cards()[a]
    // No card byte held at the same address before and after changes (the
    // new object's card permission, if it is taken over, is no write).
    &&& forall|a: usize| #[trigger] new.held_cards().contains_key(a) && old.held_cards().contains_key(a)
            && new.held_cards()[a].0 == old.held_cards()[a].0 ==> new.held_cards()[a] == old.held_cards()[a]
    &&& new.bias() == old.bias()
    &&& forall|j: int| #[trigger] new.blob_layout(j) == old.blob_layout(j)
}

/// No permission the heap holds meets the word at the address `a`
/// (`[a, a + WORD_SIZE)`): a word written there is outside the memory the
/// heap view holds (`held_words` and its siblings).
pub open spec fn unheld(h: &Heap, a: int) -> bool {
    &&& forall|key: (int, int)| #[trigger] h.held_words().contains_key(key) ==>
            h.held_words()[key].0 + WORD_SIZE <= a || a + WORD_SIZE <= h.held_words()[key].0
    &&& forall|key: (int, int)| #[trigger] h.held_bwords().contains_key(key) ==>
            h.held_bwords()[key].0 + WORD_SIZE <= a || a + WORD_SIZE <= h.held_bwords()[key].0
    &&& forall|key: (int, int)| #[trigger] h.held_halves().contains_key(key) ==>
            h.held_halves()[key].0 + WORD_SIZE / 2 <= a || a + WORD_SIZE <= h.held_halves()[key].0
    &&& forall|key: (int, int)| #[trigger] h.held_bytes().contains_key(key) ==>
            h.held_bytes()[key].0 + 1 <= a || a + WORD_SIZE <= h.held_bytes()[key].0
    &&& forall|c: usize| #[trigger] h.held_cards().contains_key(c) ==>
            h.held_cards()[c].0 + 1 <= a || a + WORD_SIZE <= h.held_cards()[c].0
}

/// THE CONTRACT OF INLINE ALLOCATION WITH ITS WINDOW (`ffi::Runtime::bump`
/// on success, and `alloc::bump_instance`, `alloc::bump_double`;
/// verified/gc/REFINE.md 8.11): register_inline's contract
/// (`inline_registered`: the object `o` appended at `tagged`, its words
/// held, nothing else the heap held changed) and the one word the
/// allocation writes outside the held memory: the chunk-end sentinel at
/// `word_address(tagged, obj_words(o))`, just past the new object
/// (`ffi::reserve_new_space` writes it through the allocation window's
/// permission), which no permission the heap holds meets. The window's
/// other writes are the new object's words (held afterwards) and the
/// allocation top (the C++ `SemiSpace::top_`, outside the heap's pages).
pub open spec fn inline_allocated(old: &Heap, new: &Heap, tagged: usize, ro_start: usize, ro_size: usize, o: HeapObj) -> bool {
    &&& inline_registered(old, new, tagged, ro_start, ro_size, o)
    &&& (o.body is Instance || o.body is Double)
    &&& unheld(new, word_address(tagged, obj_words(o)))
}

/// THE FRAME OF AN ALLOCATION BY C++ (`ffi::Allocator`; TRUSTED: the
/// ensures of its five functions on success; PENDING REVIEW, proposed for
/// verified/core/TRUSTED.md in core-store-frame-2/TEXT-CHANGE.md section
/// 5): one object appended at the tagged address `r` (`appended`); the
/// young boundary, the running stack and the bias stay; every word,
/// header word, half word and content byte the heap held stays held with
/// its address and value, and every one it holds afterwards that it did
/// not hold before is the new object's (key `old.objs().len()`); every card
/// byte it held stays held at its address, with its value or marked
/// (`NEW_SPACE_POINTERS`: an allocation straight into the old space marks
/// the new object's card), but the entry under the new object's card
/// address, which may be taken over by the new object's card permission;
/// a card byte it holds afterwards that it did not hold before is the new
/// object's card; the layout words of the old strings and byte arrays stay.
pub open spec fn cxx_allocated(old: &Heap, new: &Heap, r: usize, ro_start: usize, ro_size: usize) -> bool {
    let n = old.objs().len() as int;
    &&& appended(old, new, r, ro_start, ro_size)
    &&& new.young_base() == old.young_base() && new.running() == old.running() && new.bias() == old.bias()
    &&& forall|key: (int, int)| #[trigger] old.held_words().contains_key(key) ==>
            new.held_words().contains_key(key) && new.held_words()[key] == old.held_words()[key]
    &&& forall|key: (int, int)| #[trigger] new.held_words().contains_key(key) && !old.held_words().contains_key(key) ==> key.0 == n
    &&& forall|key: (int, int)| #[trigger] old.held_bwords().contains_key(key) ==>
            new.held_bwords().contains_key(key) && new.held_bwords()[key] == old.held_bwords()[key]
    &&& forall|key: (int, int)| #[trigger] new.held_bwords().contains_key(key) && !old.held_bwords().contains_key(key) ==> key.0 == n
    &&& forall|key: (int, int)| #[trigger] old.held_halves().contains_key(key) ==>
            new.held_halves().contains_key(key) && new.held_halves()[key] == old.held_halves()[key]
    &&& forall|key: (int, int)| #[trigger] new.held_halves().contains_key(key) && !old.held_halves().contains_key(key) ==> key.0 == n
    &&& forall|key: (int, int)| #[trigger] old.held_bytes().contains_key(key) ==>
            new.held_bytes().contains_key(key) && new.held_bytes()[key] == old.held_bytes()[key]
    &&& forall|key: (int, int)| #[trigger] new.held_bytes().contains_key(key) && !old.held_bytes().contains_key(key) ==> key.0 == n
    &&& forall|a: usize| #[trigger] old.held_cards().contains_key(a) ==> new.held_cards().contains_key(a)
    &&& forall|a: usize| #[trigger] old.held_cards().contains_key(a) && a != card_address(r, old.bias()) ==>
            new.held_cards()[a].0 == old.held_cards()[a].0
            && (new.held_cards()[a].1 == old.held_cards()[a].1 || new.held_cards()[a].1 == NEW_SPACE_POINTERS)
    &&& forall|a: usize| #[trigger] new.held_cards().contains_key(a) && !old.held_cards().contains_key(a) ==>
            a == card_address(r, old.bias())
    &&& forall|j: int| 0 <= j < n ==> #[trigger] new.blob_layout(j) == old.blob_layout(j)
}

/// The facts behind a content view of object `id`: its bytes.
pub proof fn lemma_blob_bytes(m: HeapMem, id: int)
    requires heap_ok(m), 0 <= id < m.objs.len(), is_blob(m.objs[id]),
    ensures bytes_ok(m, id),
{
    if m.objs[id].body is Str { assert(str_ok(m, id)); } else { assert(ba_ok(m, id)); }
}

/// The permission of content byte `i` of the blob `id` (`byte_ok`) is at
/// its content pointer plus `i` (exact: the content lies in the address
/// space).
proof fn lemma_byte_address(m: HeapMem, id: int, i: int)
    requires heap_ok(m), 0 <= id < m.objs.len(), is_blob(m.objs[id]), 0 <= i < content(m.objs[id]).len(),
    ensures at_index(m.cptrs[id], i)@.addr as int == m.cptrs[id]@.addr + i,
{
    lemma_blob_bytes(m, id);
    let len = content(m.objs[id]).len() as int;
    assert(size_of::<u8>() == 1);
    assert(len * size_of::<u8>() == len);
    assert(array_fits(m.cptrs[id], len));
    lemma_at_index_exact(m.cptrs[id], i, len);
    assert(i * size_of::<u8>() == i) by (nonlinear_arith) requires size_of::<u8>() == 1;
}

/// Moves heap words or blob bytes, preserving the original source values
/// even when the two ranges overlap in the same object.
#[inline(always)]
fn perm_memmove<T: Copy>(Tracked(perms): Tracked<&mut Map<(int, int), PointsTo<T>>>, dst: *mut T, src: *mut T,
                   n: usize, backwards: bool, Ghost(d): Ghost<int>, Ghost(dk): Ghost<int>, Ghost(s): Ghost<int>, Ghost(sk): Ghost<int>)
    requires
        backwards == (dk > sk),
        forall|k: int| 0 <= k < n ==> #[trigger] old(perms).contains_key((d, dk + k))
            && old(perms)[(d, dk + k)].ptr() == at_index(dst, k) && old(perms)[(d, dk + k)].is_init(),
        forall|k: int| 0 <= k < n ==> #[trigger] old(perms).contains_key((s, sk + k))
            && old(perms)[(s, sk + k)].ptr() == at_index(src, k) && old(perms)[(s, sk + k)].is_init(),
    ensures
        final(perms).dom() == old(perms).dom(),
        forall|key: (int, int)| old(perms).contains_key(key) ==>
            (#[trigger] final(perms)[key]).ptr() == old(perms)[key].ptr()
            && final(perms)[key].is_init() == old(perms)[key].is_init(),
        forall|key: (int, int)| !(key.0 == d && dk <= key.1 < dk + n) ==>
            #[trigger] final(perms)[key] == old(perms)[key],
        forall|k: int| 0 <= k < n ==>
            #[trigger] final(perms)[(d, dk + k)].value() == old(perms)[(s, sk + k)].value(),
    no_unwind
{
    let mut done = 0usize;
    while done < n
        invariant
            done <= n, backwards == (dk > sk),
            perms.dom() == old(perms).dom(),
            forall|k: int| 0 <= k < n ==> #[trigger] old(perms).contains_key((d, dk + k))
                && old(perms)[(d, dk + k)].ptr() == at_index(dst, k) && old(perms)[(d, dk + k)].is_init(),
            forall|k: int| 0 <= k < n ==> #[trigger] old(perms).contains_key((s, sk + k))
                && old(perms)[(s, sk + k)].ptr() == at_index(src, k) && old(perms)[(s, sk + k)].is_init(),
            forall|key: (int, int)| old(perms).contains_key(key) ==>
                (#[trigger] perms[key]).ptr() == old(perms)[key].ptr()
                && perms[key].is_init() == old(perms)[key].is_init(),
            forall|key: (int, int)| !(key.0 == d && (if backwards {
                dk + n - done <= key.1 < dk + n
            } else { dk <= key.1 < dk + done })) ==> #[trigger] perms[key] == old(perms)[key],
            forall|k: int| (if backwards { n - done <= k < n } else { 0 <= k < done }) ==>
                #[trigger] perms[(d, dk + k)].value() == old(perms)[(s, sk + k)].value(),
        decreases n - done,
    {
        let k = if backwards { n - 1 - done } else { done };
        let ghost source = (s, sk + k);
        let ghost target = (d, dk + k);
        proof {
            assert(old(perms).contains_key(source));
            assert(old(perms).contains_key(target));
            assert(perms[source] == old(perms)[source]);
        }
        let value = *ptr_ref(src.wrapping_add(k), Tracked(perms.tracked_borrow(source)));
        ptr_mut_write(dst.wrapping_add(k), Tracked(perms.tracked_borrow_mut(target)), value);
        done += 1;
    }
}

/// Fills the owned bytes of a blob, preserving all other permissions.
#[inline(always)]
fn perm_memset(Tracked(perms): Tracked<&mut Map<(int, int), PointsTo<u8>>>, dst: *mut u8, v: u8, n: usize,
               Ghost(d): Ghost<int>, Ghost(dk): Ghost<int>)
    requires
        forall|k: int| dk <= k < dk + n ==> #[trigger] old(perms).contains_key((d, k))
            && old(perms)[(d, k)].ptr() == at_index(dst, k - dk) && old(perms)[(d, k)].is_init(),
    ensures
        final(perms).dom() == old(perms).dom(),
        forall|key: (int, int)| old(perms).contains_key(key) ==>
            (#[trigger] final(perms)[key]).ptr() == old(perms)[key].ptr()
            && final(perms)[key].is_init() == old(perms)[key].is_init(),
        forall|key: (int, int)| !(key.0 == d && dk <= key.1 < dk + n) ==>
            #[trigger] final(perms)[key] == old(perms)[key],
        forall|k: int| dk <= k < dk + n ==> #[trigger] final(perms)[(d, k)].value() == v,
    no_unwind
{
    let mut i = 0usize;
    while i < n
        invariant
            i <= n,
            perms.dom() == old(perms).dom(),
            forall|key: (int, int)| old(perms).contains_key(key) ==>
                (#[trigger] perms[key]).ptr() == old(perms)[key].ptr()
                && perms[key].is_init() == old(perms)[key].is_init(),
            forall|key: (int, int)| !(key.0 == d && dk <= key.1 < dk + i) ==>
                #[trigger] perms[key] == old(perms)[key],
            forall|k: int| dk <= k < dk + i ==> #[trigger] perms[(d, k)].value() == v,
            forall|k: int| dk <= k < dk + n ==> #[trigger] old(perms).contains_key((d, k))
                && old(perms)[(d, k)].ptr() == at_index(dst, k - dk) && old(perms)[(d, k)].is_init(),
        decreases n - i,
    {
        let ghost key = (d, dk + i);
        proof { assert(old(perms).contains_key(key)); }
        ptr_mut_write(dst.wrapping_add(i), Tracked(perms.tracked_borrow_mut(key)), v);
        i += 1;
    }
}

/// The permissions of the content bytes `to..to+n` of blob `id` are at
/// `at_index(p, k)` for `p` the pointer to byte `to`.
pub proof fn lemma_content_range(m: HeapMem, id: int, p: *mut u8, to: int, n: int)
    requires
        heap_ok(m), 0 <= id < m.objs.len(), is_blob(m.objs[id]),
        0 <= to, to + n <= content(m.objs[id]).len(),
        p == at_index(m.cptrs[id], to),
    ensures
        forall|k: int| 0 <= k < n ==> #[trigger] m.bytes.contains_key((id, to + k))
            && m.bytes[(id, to + k)].ptr() == at_index(p, k) && m.bytes[(id, to + k)].is_init(),
{
    lemma_blob_bytes(m, id);
    assert forall|k: int| 0 <= k < n implies #[trigger] m.bytes.contains_key((id, to + k))
        && m.bytes[(id, to + k)].ptr() == at_index(p, k) && m.bytes[(id, to + k)].is_init() by {
        assert(byte_ok(m, id, to + k));
        lemma_at_index_move(m.cptrs[id], to, k);
    }
}

/// memmove of the content bytes `src[from..from+n]` to `dst[to..to+n]`
/// (`content_copy`), with the model update.
#[inline(always)]
fn copy_content(Tracked(m): Tracked<&mut HeapMem>, pd: *mut u8, ps: *mut u8, n: usize, backwards: bool,
                Ghost(d): Ghost<int>, Ghost(to): Ghost<int>, Ghost(s): Ghost<int>, Ghost(from): Ghost<int>)
    requires
        backwards == (to > from),
        heap_ok(*old(m)),
        0 <= d < old(m).objs.len(), 0 <= s < old(m).objs.len(),
        is_blob(old(m).objs[d]), is_blob(old(m).objs[s]),
        0 <= to, to + n <= content(old(m).objs[d]).len(),
        0 <= from, from + n <= content(old(m).objs[s]).len(),
        pd == at_index(old(m).cptrs[d], to),
        ps == at_index(old(m).cptrs[s], from),
    ensures
        heap_ok(*final(m)),
        final(m).objs == old(m).objs.update(d,
            with_content(old(m).objs[d], Seq::new(content(old(m).objs[d]).len(), |k: int|
                if to <= k < to + n { content(old(m).objs[s])[k - to + from] }
                else { content(old(m).objs[d])[k] }))),
        final(m).addrs == old(m).addrs,
        final(m).class_bits == old(m).class_bits,
        final(m).word_exposures == old(m).word_exposures, final(m).exposed == old(m).exposed,
        final(m).cptrs == old(m).cptrs,
        final(m).young_base == old(m).young_base, final(m).running == old(m).running, final(m).cards == old(m).cards,
        final(m).halves == old(m).halves, final(m).bwords == old(m).bwords,
        final(m).words == old(m).words,
        held_map(final(m).bytes).dom() == held_map(old(m).bytes).dom(),
        forall|key: (int, int)| held_map(old(m).bytes).contains_key(key) && !(key.0 == d && to <= key.1 < to + n) ==>
            #[trigger] held_map(final(m).bytes)[key] == held_map(old(m).bytes)[key],
        forall|k: int| to <= k < to + n ==> #[trigger] held_map(final(m).bytes)[(d, k)]
            == (old(m).cptrs[d]@.addr + k, held_map(old(m).bytes)[(s, k - to + from)].1),
    no_unwind
{
    let ghost m0 = *m;
    proof {
        lemma_content_range(m0, d, pd, to, n as int);
        lemma_content_range(m0, s, ps, from, n as int);
        lemma_blob_bytes(m0, d);
        lemma_blob_bytes(m0, s);
    }
    perm_memmove(Tracked(&mut m.bytes), pd, ps, n, backwards, Ghost(d), Ghost(to), Ghost(s), Ghost(from));
    proof {
        let od = m0.objs[d];
        let cs = content(m0.objs[s]);
        let cd = content(od);
        let c1 = Seq::new(cd.len(), |k: int| if to <= k < to + n { cs[k - to + from] } else { cd[k] });
        m.objs = m0.objs.update(d, with_content(od, c1));
        assert forall|k: int| to <= k < to + n implies #[trigger] byte_ok(*m, d, k) by {
            assert(byte_ok(m0, d, k));
            assert(byte_ok(m0, s, from + (k - to)));
            assert(m.bytes[(d, k)].ptr() == m0.bytes[(d, k)].ptr());
            assert(m.bytes[(d, k)].is_init());
            assert(m.bytes[(d, to + (k - to))].value() == m0.bytes[(s, from + (k - to))].value());
            assert(content(m.objs[d]) == c1);
            assert(c1[k] == cs[k - to + from]);
        }
        assert(content(m.objs[d]) == c1);
        lemma_bytes_written(m0, *m, d, to, to + n);
        assert(held_map(m.bytes).dom() =~= held_map(m0.bytes).dom());
        assert forall|k: int| to <= k < to + n implies #[trigger] held_map(m.bytes)[(d, k)]
            == (m0.cptrs[d]@.addr + k, held_map(m0.bytes)[(s, k - to + from)].1) by {
            assert(byte_ok(m0, d, k));
            assert(byte_ok(m0, s, from + (k - to)));
            lemma_byte_address(m0, d, k);
            assert(m.bytes[(d, to + (k - to))].value() == m0.bytes[(s, from + (k - to))].value());
        }
    }
}

/// memset of the content bytes `dst[to..to+n]` (`content_fill`), with
/// the model update.
#[inline(always)]
fn fill_content(Tracked(m): Tracked<&mut HeapMem>, pd: *mut u8, v: u8, n: usize, Ghost(d): Ghost<int>, Ghost(to): Ghost<int>)
    requires
        heap_ok(*old(m)),
        0 <= d < old(m).objs.len(),
        is_blob(old(m).objs[d]),
        0 <= to, to + n <= content(old(m).objs[d]).len(),
        pd == at_index(old(m).cptrs[d], to),
    ensures
        heap_ok(*final(m)),
        final(m).objs == old(m).objs.update(d,
            with_content(old(m).objs[d], Seq::new(content(old(m).objs[d]).len(), |k: int|
                if to <= k < to + n { v } else { content(old(m).objs[d])[k] }))),
        final(m).addrs == old(m).addrs,
        final(m).class_bits == old(m).class_bits,
        final(m).word_exposures == old(m).word_exposures, final(m).exposed == old(m).exposed,
        final(m).cptrs == old(m).cptrs,
        final(m).young_base == old(m).young_base, final(m).running == old(m).running, final(m).cards == old(m).cards,
        final(m).halves == old(m).halves, final(m).bwords == old(m).bwords,
        final(m).words == old(m).words,
        held_map(final(m).bytes).dom() == held_map(old(m).bytes).dom(),
        forall|key: (int, int)| held_map(old(m).bytes).contains_key(key) && !(key.0 == d && to <= key.1 < to + n) ==>
            #[trigger] held_map(final(m).bytes)[key] == held_map(old(m).bytes)[key],
        forall|k: int| to <= k < to + n ==> #[trigger] held_map(final(m).bytes)[(d, k)] == (old(m).cptrs[d]@.addr + k, v),
    no_unwind
{
    let ghost m0 = *m;
    proof {
        lemma_blob_bytes(m0, d);
        assert forall|k: int| to <= k < to + n implies #[trigger] m0.bytes.contains_key((d, k))
            && m0.bytes[(d, k)].ptr() == at_index(pd, k - to) && m0.bytes[(d, k)].is_init() by {
            assert(byte_ok(m0, d, k));
            lemma_at_index_move(m0.cptrs[d], to, k - to);
        }
    }
    perm_memset(Tracked(&mut m.bytes), pd, v, n, Ghost(d), Ghost(to));
    proof {
        let od = m0.objs[d];
        let cd = content(od);
        let c1 = Seq::new(cd.len(), |k: int| if to <= k < to + n { v } else { cd[k] });
        m.objs = m0.objs.update(d, with_content(od, c1));
        assert forall|k: int| to <= k < to + n implies #[trigger] byte_ok(*m, d, k) by {
            assert(byte_ok(m0, d, k));
            assert(m.bytes[(d, k)].ptr() == m0.bytes[(d, k)].ptr());
            assert(m.bytes[(d, k)].is_init());
            assert(m.bytes[(d, k)].value() == v);
            assert(content(m.objs[d]) == c1);
            assert(c1[k] == v);
        }
        assert(content(m.objs[d]) == c1);
        lemma_bytes_written(m0, *m, d, to, to + n);
        assert(held_map(m.bytes).dom() =~= held_map(m0.bytes).dom());
        assert forall|k: int| to <= k < to + n implies #[trigger] held_map(m.bytes)[(d, k)] == (m0.cptrs[d]@.addr + k, v) by {
            assert(byte_ok(m0, d, k));
            lemma_byte_address(m0, d, k);
        }
    }
}

/// Stores `v` into the hash-code half word of the string `id` (not in the
/// model).
#[inline(always)]
fn write_hash(Tracked(m): Tracked<&mut HeapMem>, Ghost(id): Ghost<int>, p: *mut HalfWord, v: HalfWord)
    requires
        heap_ok(*old(m)),
        0 <= id < old(m).objs.len(),
        old(m).objs[id].body is Str,
        p == half_ptr(*old(m), id, STRING_HASH_CODE_BYTE as int),
    ensures
        heap_ok(*final(m)),
        final(m).objs == old(m).objs,
        final(m).addrs == old(m).addrs,
        final(m).class_bits == old(m).class_bits,
        final(m).word_exposures == old(m).word_exposures, final(m).exposed == old(m).exposed,
        final(m).cptrs == old(m).cptrs,
        final(m).young_base == old(m).young_base, final(m).running == old(m).running, final(m).cards == old(m).cards,
        final(m).bwords == old(m).bwords,
        forall|j: int| #[trigger] final(m).halves[(j, STRING_INTERNAL_LENGTH_BYTE as int)]
            == old(m).halves[(j, STRING_INTERNAL_LENGTH_BYTE as int)],
        final(m).words == old(m).words, final(m).bytes == old(m).bytes,
        held_map(final(m).halves) == held_map(old(m).halves).insert((id, STRING_HASH_CODE_BYTE as int), (p@.addr as int, v)),
    no_unwind
{
    let ghost m0 = *m;
    proof { assert(str_ok(m0, id)); }
    ptr_mut_write(p, Tracked(m.halves.tracked_borrow_mut((id, STRING_HASH_CODE_BYTE as int))), v);
    proof {
        assert(held_map(m.halves) =~= held_map(m0.halves).insert((id, STRING_HASH_CODE_BYTE as int), (p@.addr as int, v)));
        assert forall|j: int| 0 <= j < m.objs.len() implies #[trigger] obj_fits(*m, j) by {
            assert(obj_fits(m0, j));
        }
        assert forall|j: int, k: int| 0 <= j < m.objs.len() && is_word(m.objs[j], k) implies #[trigger] word_ok(*m, j, k) by {
            assert(word_ok(m0, j, k));
        }
        assert forall|j: int| 0 <= j < m.objs.len() && m.objs[j].body is Str implies #[trigger] str_ok(*m, j) by {
            assert(str_ok(m0, j));
            assert(m.halves[(j, STRING_INTERNAL_LENGTH_BYTE as int)] == m0.halves[(j, STRING_INTERNAL_LENGTH_BYTE as int)]);
            assert forall|k: int| 0 <= k < content(m.objs[j]).len() implies #[trigger] byte_ok(*m, j, k) by {
                assert(byte_ok(m0, j, k));
            }
        }
        assert forall|j: int| 0 <= j < m.objs.len() && (m.objs[j].body is Bytes || is_ba_class(*m, j))
            implies #[trigger] ba_ok(*m, j) by {
            assert(ba_ok(m0, j));
            if m.objs[j].body is Bytes {
                assert forall|k: int| 0 <= k < content(m.objs[j]).len() implies #[trigger] byte_ok(*m, j, k) by {
                    assert(byte_ok(m0, j, k));
                }
            }
        }
    }
}

impl Heap {
    /// The bytes of the string `id` (inline or external). Writable exactly
    /// when the string is not in the program heap.
    #[inline(always)]
    pub fn string_content(&self, obj: usize, Ghost(id): Ghost<int>) -> (r: Content)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Str,
        ensures
            r.id() == id,
            r.slen() == content(self.objs()[id]).len(),
            r.writable() == !self.objs()[id].ro,
            content_ok(self, &r),
    {
        proof { use_type_invariant(self); }
        let (p, n) = self.string_ptr(obj, Ghost(id));
        Content { ptr: p, len: n, id: Ghost(id), writable: Ghost(!self.objs()[id].ro) }
    }

    /// The bytes of the byte array `id` of the model (`Body::Bytes`: by V5
    /// internal, or external with the raw-bytes tag at a non-null address;
    /// `bytes_len` tells a model byte array from an opaque one). Writable
    /// when `for_write` and not in the program heap.
    #[inline(always)]
    pub fn byte_array_content(&self, obj: usize, Ghost(id): Ghost<int>, for_write: bool) -> (r: Content)
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Bytes,
        ensures
            r.id() == id,
            r.slen() == content(self.objs()[id]).len(),
            r.writable() == (for_write && !self.objs()[id].ro),
            content_ok(self, &r),
    {
        proof { use_type_invariant(self); }
        let (p, n) = self.bytes_ptr(obj, Ghost(id));
        let ghost wr = for_write && !self.objs()[id].ro;
        Content { ptr: p, len: n, id: Ghost(id), writable: Ghost(wr) }
    }

    /// The hash code cached in the string `id` (`String::NO_HASH_CODE` if
    /// not computed yet; a 32-bit field holding 16 bits, as
    /// `String::_raw_hash_code`). Not in the model: any value.
    #[inline(always)]
    pub fn string_hash_field(&self, obj: usize, Ghost(id): Ghost<int>) -> u16
        requires
            0 <= id < self.objs().len(),
            self.addrs().len() == self.objs().len(),
            obj == self.addrs()[id],
            self.objs()[id].body is Str,
    {
        proof {
            use_type_invariant(self);
            assert(str_ok(self.mem@, id));
        }
        let p: *mut HalfWord = with_exposed_provenance(obj - HEAP_TAG + STRING_HASH_CODE_BYTE,
            Tracked(self.mem.borrow().exposed));
        *ptr_ref(p, Tracked(self.mem.borrow().halves.tracked_borrow((id, STRING_HASH_CODE_BYTE as int)))) as u16
    }

    /// Caches the hash code of the string `id` (not in the program heap).
    /// The model does not include it, so it is unchanged.
    #[inline(always)]
    pub fn set_string_hash_field(&mut self, obj: usize, Ghost(id): Ghost<int>, v: u16)
        requires
            0 <= id < old(self).objs().len(),
            old(self).addrs().len() == old(self).objs().len(),
            obj == old(self).addrs()[id],
            old(self).objs()[id].body is Str,
            !old(self).objs()[id].ro,
        ensures
            final(self).acct() == old(self).acct(),
            final(self).objs() == old(self).objs(),
            final(self).addrs() == old(self).addrs(),
            final(self).class_bits() == old(self).class_bits(),
            final(self).cptrs() == old(self).cptrs(),
            final(self).young_base() == old(self).young_base(), final(self).running() == old(self).running(),
            // No card byte changes: no reference is stored (the bias and every
            // card byte the heap holds stay).
            final(self).bias() == old(self).bias(),
            forall|a: usize| #[trigger] final(self).card_byte(a) == old(self).card_byte(a),
            // The layout words of every string and byte array stay (`blob_layout`).
            forall|j: int| #[trigger] final(self).blob_layout(j) == old(self).blob_layout(j),
            // THE FRAME (REFINE.md 8.9): the memory the heap holds changes in
            // the hash-code half word of `id` only.
            final(self).held_words() == old(self).held_words(),
            final(self).held_bwords() == old(self).held_bwords(),
            final(self).held_halves() == old(self).held_halves().insert((id, STRING_HASH_CODE_BYTE as int),
                (obj - HEAP_TAG + STRING_HASH_CODE_BYTE, v as HalfWord)),
            final(self).held_bytes() == old(self).held_bytes(),
            final(self).held_cards() == old(self).held_cards(),
    {
        proof {
            use_type_invariant(&*self);
            assert(str_ok(self.mem@, id));
        }
        let p: *mut HalfWord = with_exposed_provenance(obj - HEAP_TAG + STRING_HASH_CODE_BYTE,
            Tracked(self.mem.borrow().exposed));
        write_hash(Tracked(self.mem.borrow_mut()), Ghost(id), p, v as HalfWord);
    }

    /// Byte `i` of a content view.
    #[inline(always)]
    pub fn content_at(&self, c: &Content, i: usize) -> (r: u8)
        requires content_ok(self, c), i < c.slen(),
        ensures r == content(self.objs()[c.id()])[i as int],
    {
        proof {
            use_type_invariant(self);
            lemma_blob_bytes(self.mem@, c.id());
            assert(byte_ok(self.mem@, c.id(), i as int));
        }
        *ptr_ref(c.ptr.wrapping_add(i), Tracked(self.mem.borrow().bytes.tracked_borrow((c.id(), i as int))))
    }

    /// Stores byte `i` of a writable content view.
    #[inline(always)]
    pub fn content_set(&mut self, c: &Content, i: usize, v: u8)
        requires content_ok(old(self), c), i < c.slen(), c.writable(),
        ensures
            final(self).acct() == old(self).acct(),
            final(self).objs() == old(self).objs().update(c.id(),
                with_content(old(self).objs()[c.id()], content(old(self).objs()[c.id()]).update(i as int, v))),
            final(self).addrs() == old(self).addrs(),
            final(self).class_bits() == old(self).class_bits(),
            final(self).cptrs() == old(self).cptrs(),
            final(self).young_base() == old(self).young_base(), final(self).running() == old(self).running(),
            // No card byte changes: no reference is stored (the bias and every
            // card byte the heap holds stay).
            final(self).bias() == old(self).bias(),
            forall|a: usize| #[trigger] final(self).card_byte(a) == old(self).card_byte(a),
            // The layout words of every string and byte array stay (`blob_layout`).
            forall|j: int| #[trigger] final(self).blob_layout(j) == old(self).blob_layout(j),
            // THE FRAME (REFINE.md 8.9): the memory the heap holds changes in
            // content byte `i` of `c.id()` only.
            final(self).held_words() == old(self).held_words(),
            final(self).held_bwords() == old(self).held_bwords(),
            final(self).held_halves() == old(self).held_halves(),
            final(self).held_bytes() == old(self).held_bytes().insert((c.id(), i as int), (c.cptr()@.addr + i, v)),
            final(self).held_cards() == old(self).held_cards(),
    {
        proof {
            use_type_invariant(&*self);
            let m = self.mem@;
            lemma_rs_content(m.objs, m.addrs, m.young_base, m.running, self.mem@.cards, self.remembered_set_bias, c.id());
            lemma_byte_address(m, c.id(), i as int);
        }
        write_content_byte(Tracked(self.mem.borrow_mut()), Ghost(c.id()), Ghost(i as int), c.ptr.wrapping_add(i), v);
    }

    /// memmove of `n` bytes from `src[from..]` to `dst[to..]` (`dst`
    /// writable; the views may be of the same object).
    #[inline(always)]
    pub fn content_copy(&mut self, dst: &Content, to: usize, src: &Content, from: usize, n: usize)
        requires
            content_ok(old(self), dst), content_ok(old(self), src), dst.writable(),
            to + n <= dst.slen(), from + n <= src.slen(),
        ensures
            final(self).acct() == old(self).acct(),
            final(self).objs() == old(self).objs().update(dst.id(),
                with_content(old(self).objs()[dst.id()], Seq::new(dst.slen(), |k: int|
                    if to <= k < to + n { content(old(self).objs()[src.id()])[k - to + from] }
                    else { content(old(self).objs()[dst.id()])[k] }))),
            final(self).addrs() == old(self).addrs(),
            final(self).class_bits() == old(self).class_bits(),
            final(self).cptrs() == old(self).cptrs(),
            final(self).young_base() == old(self).young_base(), final(self).running() == old(self).running(),
            // No card byte changes: no reference is stored (the bias and every
            // card byte the heap holds stay).
            final(self).bias() == old(self).bias(),
            forall|a: usize| #[trigger] final(self).card_byte(a) == old(self).card_byte(a),
            // The layout words of every string and byte array stay (`blob_layout`).
            forall|j: int| #[trigger] final(self).blob_layout(j) == old(self).blob_layout(j),
            // THE FRAME (REFINE.md 8.9): the memory the heap holds changes in
            // the content bytes `to..to+n` of `dst.id()` only, which get the
            // source's old bytes.
            final(self).held_words() == old(self).held_words(),
            final(self).held_bwords() == old(self).held_bwords(),
            final(self).held_halves() == old(self).held_halves(),
            final(self).held_bytes().dom() == old(self).held_bytes().dom(),
            forall|key: (int, int)| old(self).held_bytes().contains_key(key) && !(key.0 == dst.id() && to <= key.1 < to + n)
                ==> #[trigger] final(self).held_bytes()[key] == old(self).held_bytes()[key],
            forall|k: int| to <= k < to + n ==> #[trigger] final(self).held_bytes()[(dst.id(), k)]
                == (dst.cptr()@.addr + k, old(self).held_bytes()[(src.id(), k - to + from)].1),
            final(self).held_cards() == old(self).held_cards(),
    {
        proof {
            use_type_invariant(&*self);
            let m = self.mem@;
            lemma_rs_content(m.objs, m.addrs, m.young_base, m.running, self.mem@.cards, self.remembered_set_bias, dst.id());
        }
        copy_content(Tracked(self.mem.borrow_mut()), dst.ptr.wrapping_add(to), src.ptr.wrapping_add(from), n, to > from,
            Ghost(dst.id()), Ghost(to as int), Ghost(src.id()), Ghost(from as int));
    }

    /// memset of `n` bytes at `dst[to..]`.
    #[inline(always)]
    pub fn content_fill(&mut self, dst: &Content, to: usize, n: usize, v: u8)
        requires content_ok(old(self), dst), dst.writable(), to + n <= dst.slen(),
        ensures
            final(self).acct() == old(self).acct(),
            final(self).objs() == old(self).objs().update(dst.id(),
                with_content(old(self).objs()[dst.id()], Seq::new(dst.slen(), |k: int|
                    if to <= k < to + n { v } else { content(old(self).objs()[dst.id()])[k] }))),
            final(self).addrs() == old(self).addrs(),
            final(self).class_bits() == old(self).class_bits(),
            final(self).cptrs() == old(self).cptrs(),
            final(self).young_base() == old(self).young_base(), final(self).running() == old(self).running(),
            // No card byte changes: no reference is stored (the bias and every
            // card byte the heap holds stay).
            final(self).bias() == old(self).bias(),
            forall|a: usize| #[trigger] final(self).card_byte(a) == old(self).card_byte(a),
            // The layout words of every string and byte array stay (`blob_layout`).
            forall|j: int| #[trigger] final(self).blob_layout(j) == old(self).blob_layout(j),
            // THE FRAME (REFINE.md 8.9): the memory the heap holds changes in
            // the content bytes `to..to+n` of `dst.id()` only, which get `v`.
            final(self).held_words() == old(self).held_words(),
            final(self).held_bwords() == old(self).held_bwords(),
            final(self).held_halves() == old(self).held_halves(),
            final(self).held_bytes().dom() == old(self).held_bytes().dom(),
            forall|key: (int, int)| old(self).held_bytes().contains_key(key) && !(key.0 == dst.id() && to <= key.1 < to + n)
                ==> #[trigger] final(self).held_bytes()[key] == old(self).held_bytes()[key],
            forall|k: int| to <= k < to + n ==> #[trigger] final(self).held_bytes()[(dst.id(), k)] == (dst.cptr()@.addr + k, v),
            final(self).held_cards() == old(self).held_cards(),
    {
        proof {
            use_type_invariant(&*self);
            let m = self.mem@;
            lemma_rs_content(m.objs, m.addrs, m.young_base, m.running, self.mem@.cards, self.remembered_set_bias, dst.id());
        }
        fill_content(Tracked(self.mem.borrow_mut()), dst.ptr.wrapping_add(to), v, n, Ghost(dst.id()), Ghost(to as int));
    }

    /// memmove of `n` elements from `src[from..]` to `dst[to..]` of two
    /// arrays (possibly the same), with the write barrier on `dst`.
    #[inline(always)]
    pub fn array_copy(&mut self, dst: usize, to: usize, src: usize, from: usize, n: usize,
                      Ghost(d): Ghost<int>, Ghost(s): Ghost<int>)
        requires
            0 <= d < old(self).objs().len(),
            0 <= s < old(self).objs().len(),
            old(self).addrs().len() == old(self).objs().len(),
            dst == old(self).addrs()[d],
            src == old(self).addrs()[s],
            old(self).objs()[d].body is Array,
            old(self).objs()[s].body is Array,
            !old(self).objs()[d].ro,
            to + n <= old(self).objs()[d].body->Array_0.len(),
            from + n <= old(self).objs()[s].body->Array_0.len(),
        ensures
            final(self).acct() == old(self).acct(),
            n != 0 ==> final(self).card_marked(dst),
            forall|other: usize| #[trigger] final(self).card_marked(other) ==
                (old(self).card_marked(other) || (n != 0 && card_index(dst) == card_index(other))),
            final(self).objs() == old(self).objs().update(d, HeapObj {
                body: Body::Array(Seq::new(old(self).objs()[d].body->Array_0.len(), |k: int|
                    if to <= k < to + n { old(self).objs()[s].body->Array_0[k - to + from] }
                    else { old(self).objs()[d].body->Array_0[k] })),
                ..old(self).objs()[d]
            }),
            final(self).addrs() == old(self).addrs(),
            final(self).class_bits() == old(self).class_bits(),
            final(self).cptrs() == old(self).cptrs(),
            final(self).young_base() == old(self).young_base(), final(self).running() == old(self).running(),
            // The layout words of every string and byte array stay (`blob_layout`).
            forall|j: int| #[trigger] final(self).blob_layout(j) == old(self).blob_layout(j),
            // THE FRAME (REFINE.md 8.9): the memory the heap holds changes in
            // the element words `to..to+n` of `dst`, which get the source's
            // old words, and, if `n != 0`, the card byte of `dst` only.
            final(self).bias() == old(self).bias(),
            final(self).held_words().dom() == old(self).held_words().dom(),
            forall|key: (int, int)| old(self).held_words().contains_key(key)
                && !(key.0 == d && ARRAY_ELEMENTS_WORD + to <= key.1 < ARRAY_ELEMENTS_WORD + to + n)
                ==> #[trigger] final(self).held_words()[key] == old(self).held_words()[key],
            forall|k: int| 0 <= k < n ==> #[trigger] final(self).held_words()[(d, ARRAY_ELEMENTS_WORD + to + k)]
                == (word_address(dst, ARRAY_ELEMENTS_WORD + to + k), old(self).held_words()[(s, ARRAY_ELEMENTS_WORD + from + k)].1),
            final(self).held_bwords() == old(self).held_bwords(),
            final(self).held_halves() == old(self).held_halves(),
            final(self).held_bytes() == old(self).held_bytes(),
            final(self).held_cards() == (if n != 0 {
                old(self).held_cards().insert(card_address(dst, old(self).bias()),
                    (card_address(dst, old(self).bias()) as int, NEW_SPACE_POINTERS))
            } else { old(self).held_cards() }),
    {
        proof {
            use_type_invariant(&*self);
            assert(obj_fits(self.mem@, d));
            assert(obj_fits(self.mem@, s));
            assert(card_ok(self.mem@.cards, card_address(dst, self.remembered_set_bias)));
            let m = self.mem@;
            lemma_rs_array(m.objs, m.addrs, m.young_base, m.running, m.cards, self.remembered_set_bias, d);
        }
        let pd: *mut usize = with_exposed_provenance(dst - HEAP_TAG, Tracked(object_exposure(self.mem.borrow(), d)));
        let ps: *mut usize = with_exposed_provenance(src - HEAP_TAG, Tracked(object_exposure(self.mem.borrow(), s)));
        let pd = pd.wrapping_add(ARRAY_ELEMENTS_WORD + to);
        let ps = ps.wrapping_add(ARRAY_ELEMENTS_WORD + from);
        // The memmove, then the barrier for a nonempty range: one mutation
        // of the heap model.
        copy_marked(Tracked(self.mem.borrow_mut()), pd, ps, n, to, from, Ghost(d), Ghost(s), dst, &self.remembered_set_bias);
    }
}

/// The card of `obj` is the byte at `card` (`card_address`), and only the
/// objects of its card share it.
proof fn lemma_card_of(obj: usize, bias: usize, card: usize)
    requires card == ((obj - HEAP_TAG) as usize >> CARD_SIZE_LOG_2).wrapping_add(bias), obj >= HEAP_TAG,
    ensures
        card == card_address(obj, bias),
        forall|o: usize| #[trigger] card_address(o, bias) == card <==> card_index(o) == card_index(obj),
{
    let dest = card_index(obj);
    assert forall|k: usize| #[trigger] k.wrapping_add(bias) == dest.wrapping_add(bias) implies k == dest by {
        assert(k == dest) by (bit_vector) requires k.wrapping_add(bias) == dest.wrapping_add(bias);
    }
}

/// A word store and its barrier as one mutation of the heap model (in this
/// order: the word, then the card byte of `obj`).
#[inline(always)]
fn store_marked(Tracked(m): Tracked<&mut HeapMem>, Ghost(id): Ghost<int>, k: usize, p: *mut usize, w: usize,
                Ghost(o2): Ghost<HeapObj>, obj: usize, bias: &usize)
    requires
        heap_ok(*old(m)),
        0 <= id < old(m).objs.len(),
        is_word(old(m).objs[id], k as int),
        p == at_index(obj_ptr(*old(m), id), k as int),
        obj_words(o2) == obj_words(old(m).objs[id]),
        forall|j: int| #[trigger] is_word(o2, j) == is_word(old(m).objs[id], j),
        word_val(o2, old(m).class_bits, old(m).addrs, k as int, w),
        forall|j: int, x: usize| j != k && is_word(o2, j) ==>
            #[trigger] word_val(o2, old(m).class_bits, old(m).addrs, j, x)
                == word_val(old(m).objs[id], old(m).class_bits, old(m).addrs, j, x),
        !is_blob(o2), !is_blob(old(m).objs[id]),
        o2.class_id == old(m).objs[id].class_id,
        obj >= HEAP_TAG, card_ok(old(m).cards, card_address(obj, *bias)),
    ensures
        heap_ok(*final(m)),
        final(m).objs == old(m).objs.update(id, o2),
        final(m).addrs == old(m).addrs,
        final(m).class_bits == old(m).class_bits,
        final(m).word_exposures == old(m).word_exposures, final(m).exposed == old(m).exposed,
        final(m).cptrs == old(m).cptrs,
        final(m).young_base == old(m).young_base, final(m).running == old(m).running,
        final(m).halves == old(m).halves, final(m).bwords == old(m).bwords,
        forall|a: usize| card_ok(old(m).cards, a) ==> #[trigger] card_ok(final(m).cards, a),
        forall|o: usize| #[trigger] marked(final(m).cards, o, *bias)
            == (marked(old(m).cards, o, *bias) || card_index(obj) == card_index(o)),
        final(m).bytes == old(m).bytes,
        held_map(final(m).words) == held_map(old(m).words).insert((id, k as int), (p@.addr as int, w)),
        held_card_map(final(m).cards) == held_card_map(old(m).cards).insert(card_address(obj, *bias),
            (card_address(obj, *bias) as int, NEW_SPACE_POINTERS)),
    no_unwind
{
    write_heap_word(Tracked(&mut *m), Ghost(id), k, p, w, Ghost(o2));
    let card = ((obj - HEAP_TAG) >> CARD_SIZE_LOG_2).wrapping_add(*bias);
    proof { lemma_card_of(obj, *bias, card); }
    let ghost m1 = *m;
    mark_card(Tracked(&mut m.cards), card);
    proof { lemma_heap_ok_cards(m1, *m); }
}

/// `copy_elements` and, for a nonempty range, the barrier of `dst`, as one
/// mutation of the heap model.
#[inline(always)]
fn copy_marked(Tracked(m): Tracked<&mut HeapMem>, pd: *mut usize, ps: *mut usize, n: usize, to: usize, from: usize,
               Ghost(d): Ghost<int>, Ghost(s): Ghost<int>, dst: usize, bias: &usize)
    requires
        heap_ok(*old(m)),
        0 <= d < old(m).objs.len(),
        0 <= s < old(m).objs.len(),
        old(m).objs[d].body is Array,
        old(m).objs[s].body is Array,
        to + n <= old(m).objs[d].body->Array_0.len(),
        from + n <= old(m).objs[s].body->Array_0.len(),
        pd == at_index(obj_ptr(*old(m), d), ARRAY_ELEMENTS_WORD + to),
        ps == at_index(obj_ptr(*old(m), s), ARRAY_ELEMENTS_WORD + from),
        dst >= HEAP_TAG, card_ok(old(m).cards, card_address(dst, *bias)),
    ensures
        heap_ok(*final(m)),
        final(m).objs == old(m).objs.update(d, HeapObj {
            body: Body::Array(Seq::new(old(m).objs[d].body->Array_0.len(), |k: int|
                if to <= k < to + n { old(m).objs[s].body->Array_0[k - to + from] }
                else { old(m).objs[d].body->Array_0[k] })),
            ..old(m).objs[d]
        }),
        final(m).addrs == old(m).addrs,
        final(m).class_bits == old(m).class_bits,
        final(m).word_exposures == old(m).word_exposures, final(m).exposed == old(m).exposed,
        final(m).cptrs == old(m).cptrs,
        final(m).young_base == old(m).young_base, final(m).running == old(m).running,
        final(m).halves == old(m).halves, final(m).bwords == old(m).bwords,
        forall|a: usize| card_ok(old(m).cards, a) ==> #[trigger] card_ok(final(m).cards, a),
        forall|o: usize| #[trigger] marked(final(m).cards, o, *bias)
            == (marked(old(m).cards, o, *bias) || (n != 0 && card_index(dst) == card_index(o))),
        final(m).bytes == old(m).bytes,
        held_map(final(m).words).dom() == held_map(old(m).words).dom(),
        forall|key: (int, int)| held_map(old(m).words).contains_key(key)
            && !(key.0 == d && ARRAY_ELEMENTS_WORD + to <= key.1 < ARRAY_ELEMENTS_WORD + to + n) ==>
            #[trigger] held_map(final(m).words)[key] == held_map(old(m).words)[key],
        forall|k: int| 0 <= k < n ==> #[trigger] held_map(final(m).words)[(d, ARRAY_ELEMENTS_WORD + to + k)]
            == (word_address(old(m).addrs[d], ARRAY_ELEMENTS_WORD + to + k),
                held_map(old(m).words)[(s, ARRAY_ELEMENTS_WORD + from + k)].1),
        held_card_map(final(m).cards) == (if n != 0 {
            held_card_map(old(m).cards).insert(card_address(dst, *bias), (card_address(dst, *bias) as int, NEW_SPACE_POINTERS))
        } else { held_card_map(old(m).cards) }),
    no_unwind
{
    copy_elements(Tracked(&mut *m), pd, ps, n, to, from, Ghost(d), Ghost(s));
    if n != 0 {
        let card = ((dst - HEAP_TAG) >> CARD_SIZE_LOG_2).wrapping_add(*bias);
        proof { lemma_card_of(dst, *bias, card); }
        let ghost m1 = *m;
        mark_card(Tracked(&mut m.cards), card);
        proof { lemma_heap_ok_cards(m1, *m); }
    }
}

/// The elements of `array_copy`: the memmove and the model's new array.
#[inline(always)]
fn copy_elements(Tracked(m): Tracked<&mut HeapMem>, pd: *mut usize, ps: *mut usize, n: usize, to: usize, from: usize,
                 Ghost(d): Ghost<int>, Ghost(s): Ghost<int>)
    requires
        heap_ok(*old(m)),
        0 <= d < old(m).objs.len(),
        0 <= s < old(m).objs.len(),
        old(m).objs[d].body is Array,
        old(m).objs[s].body is Array,
        to + n <= old(m).objs[d].body->Array_0.len(),
        from + n <= old(m).objs[s].body->Array_0.len(),
        pd == at_index(obj_ptr(*old(m), d), ARRAY_ELEMENTS_WORD + to),
        ps == at_index(obj_ptr(*old(m), s), ARRAY_ELEMENTS_WORD + from),
    ensures
        heap_ok(*final(m)),
        final(m).objs == old(m).objs.update(d, HeapObj {
            body: Body::Array(Seq::new(old(m).objs[d].body->Array_0.len(), |k: int|
                if to <= k < to + n { old(m).objs[s].body->Array_0[k - to + from] }
                else { old(m).objs[d].body->Array_0[k] })),
            ..old(m).objs[d]
        }),
        final(m).addrs == old(m).addrs,
        final(m).class_bits == old(m).class_bits,
        final(m).word_exposures == old(m).word_exposures, final(m).exposed == old(m).exposed,
        final(m).cptrs == old(m).cptrs,
        final(m).young_base == old(m).young_base, final(m).running == old(m).running, final(m).cards == old(m).cards,
        final(m).halves == old(m).halves, final(m).bwords == old(m).bwords,
        final(m).bytes == old(m).bytes,
        held_map(final(m).words).dom() == held_map(old(m).words).dom(),
        forall|key: (int, int)| held_map(old(m).words).contains_key(key)
            && !(key.0 == d && ARRAY_ELEMENTS_WORD + to <= key.1 < ARRAY_ELEMENTS_WORD + to + n) ==>
            #[trigger] held_map(final(m).words)[key] == held_map(old(m).words)[key],
        forall|k: int| 0 <= k < n ==> #[trigger] held_map(final(m).words)[(d, ARRAY_ELEMENTS_WORD + to + k)]
            == (word_address(old(m).addrs[d], ARRAY_ELEMENTS_WORD + to + k),
                held_map(old(m).words)[(s, ARRAY_ELEMENTS_WORD + from + k)].1),
    no_unwind
{
    let ghost m0 = *m;
    let ghost dk = (ARRAY_ELEMENTS_WORD + to) as int;
    let ghost sk = (ARRAY_ELEMENTS_WORD + from) as int;
    proof {
        assert forall|k: int| 0 <= k < n implies #[trigger] m0.words.contains_key((d, dk + k))
            && m0.words[(d, dk + k)].ptr() == at_index(pd, k) && m0.words[(d, dk + k)].is_init() by {
            assert(word_ok(m0, d, dk + k));
            lemma_at_index_move(obj_ptr(m0, d), dk, k);
        }
        assert forall|k: int| 0 <= k < n implies #[trigger] m0.words.contains_key((s, sk + k))
            && m0.words[(s, sk + k)].ptr() == at_index(ps, k) && m0.words[(s, sk + k)].is_init() by {
            assert(word_ok(m0, s, sk + k));
            lemma_at_index_move(obj_ptr(m0, s), sk, k);
        }
        assert(m.words == m0.words);
    }
    perm_memmove(Tracked(&mut m.words), pd, ps, n, to > from, Ghost(d), Ghost(dk), Ghost(s), Ghost(sk));
    proof {
        let od = m0.objs[d];
        let e0 = od.body->Array_0;
        let es = m0.objs[s].body->Array_0;
        let e1 = Seq::new(e0.len(), |k: int| if to <= k < to + n { es[k - to + from] } else { e0[k] });
        let o2 = HeapObj { body: Body::Array(e1), ..od };
        m.objs = m0.objs.update(d, o2);
        assert forall|j: int| 0 <= j < m.objs.len() implies #[trigger] obj_fits(*m, j) by {
            assert(obj_fits(m0, j));
        }
        assert forall|j: int, kk: int| 0 <= j < m.objs.len() && is_word(m.objs[j], kk) implies
            #[trigger] word_ok(*m, j, kk) by {
            assert(obj_ptr(*m, j) == obj_ptr(m0, j));
            if j == d {
                assert(is_word(od, kk));
            }
            assert(word_ok(m0, j, kk));
            assert(m.words.contains_key((j, kk)));
            assert(m.words[(j, kk)].ptr() == m0.words[(j, kk)].ptr());
            assert(m.words[(j, kk)].is_init());
            if j == d && dk <= kk < dk + n {
                let k = kk - dk;
                assert(m.words[(d, dk + k)].value() == m0.words[(s, sk + k)].value());
                assert(is_word(m0.objs[s], sk + k));
                assert(word_ok(m0, s, sk + k));
                assert(e1[kk - ARRAY_ELEMENTS_WORD] == es[kk - ARRAY_ELEMENTS_WORD - to + from]);
                assert(word_val(o2, m.class_bits, m.addrs, kk, m.words[(j, kk)].value()));
            } else {
                assert(m.words[(j, kk)] == m0.words[(j, kk)]);
                if j == d && kk >= ARRAY_ELEMENTS_WORD {
                    assert(e1[kk - ARRAY_ELEMENTS_WORD] == e0[kk - ARRAY_ELEMENTS_WORD]);
                }
            }
        }
        lemma_blob_frame(m0, *m, d);
        assert(held_map(m.words).dom() =~= held_map(m0.words).dom());
        assert forall|k: int| 0 <= k < n implies #[trigger] held_map(m.words)[(d, ARRAY_ELEMENTS_WORD + to + k)]
            == (word_address(m0.addrs[d], ARRAY_ELEMENTS_WORD + to + k),
                held_map(m0.words)[(s, ARRAY_ELEMENTS_WORD + from + k)].1) by {
            assert(word_ok(m0, d, dk + k));
            assert(word_ok(m0, s, sk + k));
            assert(obj_fits(m0, d));
            lemma_word_address(m0, d, dk + k);
            assert(m.words[(d, dk + k)].value() == m0.words[(s, sk + k)].value());
        }
    }
}

/// A path Verus proves unreachable (`requires false`: no caller can meet
/// the precondition), marked as such for the compiler so that it can drop
/// the path (the range check before the dispatch's jump table). TRUSTED
/// only in that Verus' proof of the callers is sound.
#[verifier::external_body]
#[inline(always)]
pub fn proven_unreachable<A>() -> A
    requires false,
{
    // SAFETY: unreachable: every call site is proven dead (requires false).
    unsafe { core::hint::unreachable_unchecked() }
}

/// The preemption flag: the interpreter's watermark, set to
/// `PREEMPTION_MARKER` by the scheduler from another thread. No contract:
/// its value is environment nondeterminism.
#[verifier::external_body]
pub struct Preemption {
    watermark: *const AtomicUsize,
}

/// The core's reads of the preemption word, in order: whether each read
/// found preemption requested (the word is `PREEMPTION_MARKER`); and
/// whether the core has cleared the word since the log was made. Ghost
/// only (nothing at run time). Its fields are private and `new` makes an
/// empty log that is not cleared, so only the reading functions of
/// `Preemption` below (`requested`, `word_read`) append to it and only
/// `Preemption::clear` sets `cleared` (nothing resets it); `word` and the
/// store that clears are private: a verified contract saying that a
/// function's log grew by a read says that the function read the word, and
/// one saying that the log is not cleared says that the function did not
/// clear it (docs/sandbox-guarantee.md, clause 8). The reads and the clear
/// require a log that is not cleared (no read of a log follows its clear),
/// and the clear requires that the last read found a request.
pub tracked struct ReadLog {
    ghost reads: Seq<bool>,
    ghost cleared: bool,
}

impl ReadLog {
    /// The reads so far.
    pub closed spec fn reads(&self) -> Seq<bool> {
        self.reads
    }

    /// Whether the core cleared the word (`Preemption::clear`) since the log
    /// was made.
    pub closed spec fn cleared(&self) -> bool {
        self.cleared
    }

    /// An empty log, not cleared.
    pub proof fn new() -> (tracked r: ReadLog)
        ensures r.reads() == Seq::<bool>::empty(), !r.cleared(),
    {
        ReadLog { reads: Seq::empty(), cleared: false }
    }
}

impl Preemption {
    /// The watermark word: `PREEMPTION_MARKER` (all ones) when preemption is
    /// requested; any other value otherwise (null while the core runs; the
    /// call's room check is `free < (word | needed)`, which a request makes
    /// fail and any other value leaves at `free < needed` or stricter).
    /// Private: every read outside this impl is logged (`ReadLog`).
    #[verifier::external_body]
    #[inline(always)]
    fn word(&self) -> usize {
        unsafe { (*self.watermark).load(Ordering::Relaxed) }
    }

    /// Reads the word: whether preemption is requested. The read is
    /// appended to `log`, which must not be cleared.
    #[inline(always)]
    pub fn requested(&self, Tracked(log): Tracked<&mut ReadLog>) -> (r: bool)
        requires !old(log).cleared(),
        ensures final(log).reads() == old(log).reads().push(r), !final(log).cleared(),
    {
        let r = self.word() == PREEMPTION_MARKER;
        proof { log.reads = log.reads.push(r); }
        r
    }

    /// Reads the word itself (the call's room check); the read, whether it
    /// found preemption requested, is appended to `log`, which must not be
    /// cleared.
    #[inline(always)]
    pub fn word_read(&self, Tracked(log): Tracked<&mut ReadLog>) -> (w: usize)
        requires !old(log).cleared(),
        ensures final(log).reads() == old(log).reads().push(w == PREEMPTION_MARKER), !final(log).cleared(),
    {
        let w = self.word();
        proof { log.reads = log.reads.push(w == PREEMPTION_MARKER); }
        w
    }

    /// `requested` for the run loop of programs that were not accepted
    /// (machine.rs, outside `verus!`), which keeps no log. `requires false`
    /// keeps verified code from reading the word without logging it.
    #[inline(always)]
    pub fn requested_unlogged(&self) -> (r: bool)
        requires false,
    {
        self.word() == PREEMPTION_MARKER
    }

    /// The store that clears the word. Private: every clear outside this
    /// impl is logged (`clear`).
    #[verifier::external_body]
    fn store_clear(&self) {
        unsafe { (*self.watermark).store(0, Ordering::Relaxed) }
    }

    /// Clears the word (the core acknowledges a request on its way out of
    /// the run loop): only right after a read that found a request, and
    /// once; `log` records it (`cleared`), after which no read of it is
    /// possible.
    #[inline(always)]
    pub fn clear(&self, Tracked(log): Tracked<&mut ReadLog>)
        requires
            !old(log).cleared(),
            old(log).reads().len() > 0,
            old(log).reads().last(),
        ensures final(log).reads() == old(log).reads(), final(log).cleared(),
    {
        self.store_clear();
        proof { log.cleared = true; }
    }

    /// `clear` for the run loop of programs that were not accepted
    /// (machine.rs, outside `verus!`), which keeps no log. `requires false`
    /// keeps verified code from clearing the word without logging it.
    #[inline(always)]
    pub fn clear_unlogged(&self)
        requires false,
    {
        self.store_clear()
    }

    #[verifier::external_body]
    pub fn request(&self) {
        unsafe { (*self.watermark).store(PREEMPTION_MARKER, Ordering::Relaxed) }
    }
}

} // verus!

// The derivation points (TRUSTED.md section 1, "Memory model"). Invisible to
// the verifier: they create the views, and with them the permissions
// (`Tracked::assume_new`), which the type invariants relate to the
// addresses. What each assumes is stated in its comment and in TRUSTED.md.
impl<T> Table<T> {
    /// TRUSTED (derivation point): `ptr[0..len)` is an initialized,
    /// aligned array of `T` in the address space, immutable while the view
    /// lives and covered by no other view: the permissions of its elements.
    ///
    /// # Safety
    /// `ptr..ptr+len` must be valid, aligned and immutable while the view
    /// lives.
    pub unsafe fn from_raw(ptr: *const T, len: usize) -> Self {
        Table { ptr: ptr as *mut T, pre: (ptr as *mut T).wrapping_sub(PRE), len, perms: Tracked::assume_new() }
    }
}

impl Globals {
    /// TRUSTED (derivation point): `ptr[0..len)` are the process' global
    /// variables, initialized words in the address space that nothing else
    /// accesses while the core runs (V1): the permissions of the words.
    ///
    /// # Safety
    /// `ptr..ptr+len` must be the process' global variables.
    pub unsafe fn from_raw(ptr: *mut usize, len: usize) -> Self {
        Globals { ptr, len, perms: Tracked::assume_new() }
    }
}

impl StackMem {
    /// TRUSTED (derivation point, at entry and after every GC point:
    /// `ffi::Runtime::stack`): the Stack object at `stack - HEAP_TAG` has
    /// an array of `len` (its length word) initialized words at word
    /// `array_word` and, if `len > 0`, the top, record-top and bci header
    /// words, all in the address space and accessed by nothing else while
    /// the view lives: the permissions of those words.
    ///
    /// # Safety
    /// `stack` must be the tagged pointer of the running task's Stack object
    /// and `array_word` the word offset of its array.
    pub unsafe fn from_stack(stack: usize, array_word: usize) -> Self {
        let object = (stack - HEAP_TAG) as *mut usize;
        let len = *object.add(STACK_LENGTH_WORD);
        StackMem { object, array: object.add(array_word), len, words: Tracked::assume_new(), hdr: Tracked::assume_new() }
    }
}

impl Heap {
    /// TRUSTED (derivation point, at entry; the calls that may GC produce
    /// the heap after them by their contracts): the process' heap is well
    /// formed (V2): every object of the heap model (the ghost state the run
    /// loop's precondition names) lies at its address with the header,
    /// fields, length and elements `view::word_val` states, in the address
    /// space and accessed by nothing else while the core runs: the
    /// permissions of those words and the distinct GC card bytes covering
    /// writable objects, under the published bias for this execution interval.
    /// Every permission of the heap view (the words above; the header words,
    /// the length and hash half words and the content bytes, inline or
    /// external, of the strings and byte arrays: V2, V5, `str_ok`, `ba_ok`;
    /// the card bytes) is initialized and is the memory at its address: the
    /// value it carries is the one the address holds (`held_words`,
    /// `held_bwords`, `held_halves`, `held_bytes`, `held_cards`: address and
    /// value of each). One exception to "initialized": the content bytes of
    /// a new string (one an `ffi::Allocator::string` call has just made) are
    /// neither chosen nor written by that call; each holds a definite value,
    /// whatever the memory held before (it may be what a previous owner of the
    /// memory, also another process, left there), and keeps it, up to the next
    /// derivation point, until the core writes it. Definite rests on
    /// the memory the VM takes and returns: heap pages
    /// by `mprotect` (Linux and macOS: no `madvise`, no `munmap` of a held
    /// range), by `VirtualAlloc`/`VirtualFree` (Windows), by
    /// `heap_caps_aligned_alloc`/`heap_caps_free` (ESP32) and
    /// `aligned_alloc`/`free` (EC618); the content of a long (external)
    /// string by the platform's `malloc` (`AllocationManager::alloc`),
    /// assumed to hand out no memory whose content may still change by
    /// itself (such as memory under `MADV_FREE`); unchanged rests on the
    /// last clause of this paragraph.
    /// The same holds for the heap view that each call that
    /// may GC and each `ffi::Allocator` call hands out, and while the core
    /// runs (from `Heap::new` in `toit_v2_run` until the run loop returns)
    /// nothing but the core writes that memory between two such derivation
    /// points. PENDING REVIEW: proposed in core-store-frame-2/TEXT-CHANGE.md
    /// section 4.
    ///
    /// No formal content (not part of the trusted text above): the heap
    /// model's ghost fields `young_base` and `running` are what
    /// `view::rs_inv` is stated over (the young objects are the ids from
    /// `young_base` on; `running` is left out because the core writes its
    /// words without a barrier). Nothing constrains them here or at a call
    /// that may GC, so the remembered-set clause of `Heap::inv` holds with
    /// `young_base == 0` and gives no proof a fact about the C++'s card
    /// bytes; the proved content is that every verified mutator keeps it for
    /// every young boundary. The minor collection's derivation point (T1,
    /// `entry::derive_minor` of the collector) does not refer to them.
    pub fn new(remembered_set_bias: usize) -> Self {
        // The counters: whatever the C++ has (no property; the run loop's
        // precondition, the trusted inter-run contract, states `acct_ok`).
        Heap { remembered_set_bias, mem: Tracked::assume_new(), acct: crate::quota::counters() }
    }
}

impl Preemption {
    /// # Safety
    /// `watermark` must point to the interpreter's `std::atomic<Object**>`.
    pub unsafe fn from_raw(watermark: *const AtomicUsize) -> Self {
        Preemption { watermark }
    }
}
