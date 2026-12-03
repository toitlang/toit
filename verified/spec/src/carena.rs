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

//! An append-only sequence in chunks of `CHUNK` elements, for the walk's
//! arena of kept kinds (`v2::walk`): the arena of a large method's pending
//! obligations holds a few hundred kinds (12 bytes each), and as one vector
//! it grew by doubling to 6 KB, which a device's allocator (cmpctmalloc)
//! serves only from two adjacent free pages: on a fragmented heap with 30-50
//! KB free the verification then ran out of memory. A `CArena` never asks
//! for more than one chunk (3 KB) at a time and never copies its elements.
//! Verified on top of the trusted accessors of `xvec` (no new trusted code).

use vstd::prelude::*;
use alloc::vec::Vec;
use crate::xvec::{ix_ref, vix, try_push, try_with_capacity, Oom};

verus! {

/// Elements per chunk: 3 KB of 12-byte kinds, so that a chunk fits one
/// 4 KB page with the allocator's overhead.
pub const CHUNK: usize = 256;

/// The elements of full chunks `full` followed by `tail`.
pub open spec fn flat<T>(full: Seq<Vec<T>>, tail: Seq<T>) -> Seq<T> {
    Seq::new((CHUNK * full.len() + tail.len()) as nat, |i: int|
        if i < CHUNK * full.len() { full[i / (CHUNK as int)]@[i % (CHUNK as int)] }
        else { tail[i - CHUNK * full.len()] })
}

/// Every chunk of `full` is full.
pub open spec fn chunks_full<T>(full: Seq<Vec<T>>) -> bool {
    forall|j: int| 0 <= j < full.len() ==> #[trigger] full[j]@.len() == CHUNK
}

/// Moving a full tail to the full chunks keeps the elements.
proof fn lemma_flat_move<T>(full: Seq<Vec<T>>, t: Vec<T>, empty: Seq<T>)
    requires chunks_full(full), t@.len() == CHUNK, empty.len() == 0,
    ensures chunks_full(full.push(t)), flat(full.push(t), empty) == flat(full, t@),
{
    let f1 = full.push(t);
    assert forall|j: int| 0 <= j < f1.len() implies #[trigger] f1[j]@.len() == CHUNK by {
        if j < full.len() { assert(f1[j] == full[j]); }
    }
    let a = flat(f1, empty);
    let b = flat(full, t@);
    assert(a.len() == b.len());
    assert forall|i: int| 0 <= i < a.len() implies #[trigger] a[i] == b[i] by {
        if i >= CHUNK * full.len() {
            assert(i / (CHUNK as int) == full.len());
            assert(i % (CHUNK as int) == i - CHUNK * full.len());
        } else {
            assert(i / (CHUNK as int) < full.len());
            assert(f1[i / (CHUNK as int)] == full[i / (CHUNK as int)]);
        }
    }
    assert(a =~= b);
}

/// Pushing to the tail pushes to the elements.
proof fn lemma_flat_push<T>(full: Seq<Vec<T>>, tail: Seq<T>, x: T)
    ensures flat(full, tail.push(x)) == flat(full, tail).push(x),
{
    let a = flat(full, tail.push(x));
    let b = flat(full, tail).push(x);
    assert forall|i: int| 0 <= i < a.len() implies #[trigger] a[i] == b[i] by {}
    assert(a =~= b);
}

/// The full chunks (`CHUNK` elements each) and the last, partial one.
pub struct CArena<T> {
    pub full: Vec<Vec<T>>,
    pub tail: Vec<T>,
}

impl<T> View for CArena<T> {
    type V = Seq<T>;

    open spec fn view(&self) -> Seq<T> {
        flat(self.full@, self.tail@)
    }
}

impl<T: Copy> CArena<T> {
    /// The shape: every chunk full, the tail at most a chunk, the length a
    /// `usize`.
    pub open spec fn ok(&self) -> bool {
        &&& chunks_full(self.full@)
        &&& self.tail@.len() <= CHUNK
        &&& CHUNK * self.full@.len() + self.tail@.len() < usize::MAX
    }

    /// An empty sequence (no allocation).
    pub fn new() -> (r: CArena<T>)
        ensures r.ok(), r@ == Seq::<T>::empty(),
    {
        let r = CArena { full: Vec::new(), tail: Vec::new() };
        proof { assert(r@ =~= Seq::<T>::empty()); }
        r
    }

    #[inline(always)]
    pub fn len(&self) -> (r: usize)
        requires self.ok(),
        ensures r == self@.len(),
    {
        CHUNK * self.full.len() + self.tail.len()
    }

    /// Element `i`.
    #[inline(always)]
    pub fn at(&self, i: usize) -> (r: T)
        requires self.ok(), i < self@.len(),
        ensures r == self@[i as int],
    {
        // Most methods' arenas fit the tail.
        if self.full.len() == 0 {
            return vix(&self.tail, i);
        }
        let j = i / CHUNK;
        let k = i % CHUNK;
        if j < self.full.len() {
            proof {
                assert(i < CHUNK * self.full@.len()) by (nonlinear_arith)
                    requires j == i / CHUNK, j < self.full@.len(), CHUNK > 0;
                assert(self.full@[j as int]@.len() == CHUNK);
            }
            vix(ix_ref(self.full.as_slice(), j), k)
        } else {
            proof {
                assert(i >= CHUNK * self.full@.len()) by (nonlinear_arith)
                    requires j == i / CHUNK, j >= self.full@.len(), CHUNK > 0;
                assert(k == i - CHUNK * self.full@.len()) by (nonlinear_arith)
                    requires j == i / CHUNK, k == i % CHUNK, j == self.full@.len(), CHUNK > 0;
            }
            vix(&self.tail, k)
        }
    }

    /// Appends `x`, or `Err(Oom)` (the elements then unspecified).
    pub fn try_push(&mut self, x: T) -> (r: Result<(), Oom>)
        requires old(self).ok(),
        ensures final(self).ok(), r is Ok ==> final(self)@ == old(self)@.push(x),
    {
        if self.len() >= usize::MAX - 1 {
            return Err(Oom);
        }
        if self.tail.len() == CHUNK {
            // A new tail of one chunk first; the full one moves to the chunks.
            let mut t: Vec<T> = match try_with_capacity(CHUNK) { Ok(t) => t, Err(e) => return Err(e) };
            core::mem::swap(&mut t, &mut self.tail);
            let ghost f0 = self.full@;
            proof { lemma_flat_move(f0, t, self.tail@); }
            if try_push(&mut self.full, t).is_err() {
                // The full chunks are unchanged and the tail empty: the
                // shape holds, the elements are lost (the caller fails).
                return Err(Oom);
            }
            proof { assert(self@ == old(self)@); }
        }
        let ghost s1 = self@;
        let ghost t1 = self.tail@;
        if try_push(&mut self.tail, x).is_err() {
            return Err(Oom);
        }
        proof { lemma_flat_push(self.full@, t1, x); }
        Ok(())
    }

    /// Appends the first `n` elements of `k`, or `Err(Oom)` (the elements
    /// then unspecified). When the tail has room for all of them (the usual
    /// case) they are pushed to it directly.
    pub fn try_push_prefix(&mut self, k: &Vec<T>, n: usize) -> (r: Result<(), Oom>)
        requires old(self).ok(), n <= k@.len(),
        ensures final(self).ok(), r is Ok ==> final(self)@ == old(self)@ + k@.subrange(0, n as int),
    {
        let ghost a0 = self@;
        let mut i = 0;
        proof { assert(a0 =~= a0 + k@.subrange(0, 0)); }
        if n <= CHUNK && self.tail.len() <= CHUNK - n && self.len() < usize::MAX - n {
            while i < n
                invariant
                    n <= k@.len(), 0 <= i <= n, self.ok(), self@ == a0 + k@.subrange(0, i as int),
                    self.tail@.len() + (n - i) <= CHUNK,
                    CHUNK * self.full@.len() + self.tail@.len() + (n - i) < usize::MAX,
                decreases n - i,
            {
                let ghost t1 = self.tail@;
                if try_push(&mut self.tail, vix(k, i)).is_err() {
                    return Err(Oom);
                }
                proof {
                    lemma_flat_push(self.full@, t1, k@[i as int]);
                    assert(self@ =~= a0 + k@.subrange(0, i + 1));
                }
                i += 1;
            }
            return Ok(());
        }
        while i < n
            invariant n <= k@.len(), 0 <= i <= n, self.ok(), self@ == a0 + k@.subrange(0, i as int),
            decreases n - i,
        {
            self.try_push(vix(k, i))?;
            proof { assert(self@ =~= a0 + k@.subrange(0, i + 1)); }
            i += 1;
        }
        Ok(())
    }

    /// Empties the sequence, keeping the tail's allocation (the next
    /// method's arena reuses it).
    pub fn clear(&mut self)
        ensures final(self).ok(), final(self)@ == Seq::<T>::empty(),
    {
        self.full = Vec::new();
        self.tail.clear();
        proof { assert(self@ =~= Seq::<T>::empty()); }
    }
}

} // verus!
