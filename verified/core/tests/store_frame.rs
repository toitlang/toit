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

// The trusted stores' memory frame, executed (from the review of
// core/store-frame; section `core-store-test` of verified/check.sh, at 64
// and 32 bits): executes the trusted bodies of
// `Heap::set_word` and `Heap::set_byte` on a simulated heap and card table
// and checks that exactly the memory their contracts name changes:
// `word_address(obj, k)` (W bytes, value v) and `card_address(obj, bias)`
// (NEW_SPACE_POINTERS) for set_word; `byte_target(obj, address, offset)`
// (value v) for set_byte; nothing else in the heap buffer, the card table
// or the external buffer. The spec functions are re-stated here from their
// definitions in view.rs (int arithmetic as i128).

use toit_verified_core::layout::*;
use toit_verified_core::view::Heap;

const W: usize = WORD_SIZE;

// view.rs: word_address(obj, k) = obj - HEAP_TAG + k * WORD_SIZE (int)
fn word_address(obj: usize, k: i128) -> i128 { obj as i128 - HEAP_TAG as i128 + k * W as i128 }
// view.rs: byte_target
fn byte_target(obj: usize, address: usize, offset: usize) -> i128 {
    if address != 0 { address as i128 + offset as i128 } else { obj as i128 - HEAP_TAG as i128 + offset as i128 }
}
// view.rs: card_index(obj) = ((obj - HEAP_TAG) as usize) >> CARD_SIZE_LOG_2; card_address = wrapping_add(bias)
fn card_address(obj: usize, bias: usize) -> usize { ((obj - HEAP_TAG) >> CARD_SIZE_LOG_2).wrapping_add(bias) }

struct Sim {
    heap: Vec<usize>,   // the heap region (word aligned)
    cards: Vec<u8>,     // the card table covering it
    ext: Vec<u8>,       // an external byte buffer
    bias: usize,
}

impl Sim {
    fn new(words: usize) -> Sim {
        let heap = vec![0xA5A5_A5A5usize; words];
        let base = heap.as_ptr() as usize;
        let ncards = ((words * W) >> CARD_SIZE_LOG_2) + 2;
        let cards = vec![0u8; ncards];
        let bias = (cards.as_ptr() as usize).wrapping_sub(base >> CARD_SIZE_LOG_2);
        let ext = vec![0x5Au8; 300];
        Sim { heap, cards, ext, bias }
    }
    fn base(&self) -> usize { self.heap.as_ptr() as usize }
    fn snapshot(&self) -> (Vec<u8>, Vec<u8>, Vec<u8>) {
        let h = unsafe { core::slice::from_raw_parts(self.heap.as_ptr() as *const u8, self.heap.len() * W) }.to_vec();
        (h, self.cards.clone(), self.ext.clone())
    }
}

/// The byte addresses (absolute) that differ between two snapshots.
fn changed(sim: &Sim, before: &(Vec<u8>, Vec<u8>, Vec<u8>), after: &(Vec<u8>, Vec<u8>, Vec<u8>)) -> Vec<(usize, u8)> {
    let mut out = vec![];
    for (i, (a, b)) in before.0.iter().zip(after.0.iter()).enumerate() { if a != b { out.push((sim.base() + i, *b)); } }
    for (i, (a, b)) in before.1.iter().zip(after.1.iter()).enumerate() { if a != b { out.push((sim.cards.as_ptr() as usize + i, *b)); } }
    for (i, (a, b)) in before.2.iter().zip(after.2.iter()).enumerate() { if a != b { out.push((sim.ext.as_ptr() as usize + i, *b)); } }
    out
}

#[test]
fn set_word_writes_exactly_the_word_and_the_card() {
    let words = 4096;
    let mut cases = 0;
    for obj_word in [0usize, 1, 7, 31, 32, 33, 63, 64, 100, 255, 1000, 4000] {
        for k in [1usize, 2, 3, 5, 31, 32, 33, 64, 90] {
            if obj_word + k >= words { continue; }
            // Values with every byte distinct from the fill, so that the whole word changes.
            let v: usize = (0x0102_0304_0506_0708u64 as usize).wrapping_add(k);
            let mut sim = Sim::new(words);
            let obj = sim.base() + obj_word * W + HEAP_TAG;
            let bias = sim.bias;
            let ca = card_address(obj, bias);
            // Precondition of the card table: the card lies in the table.
            assert!(ca >= sim.cards.as_ptr() as usize && ca < sim.cards.as_ptr() as usize + sim.cards.len());
            let before = sim.snapshot();
            let mut heap = Heap::new(bias);
            heap.set_word(obj, k, v);
            let after = sim.snapshot();
            let ch = changed(&sim, &before, &after);
            let wa = word_address(obj, k as i128) as usize;
            let mut want: Vec<(usize, u8)> = (0..W).map(|j| (wa + j, v.to_ne_bytes()[j])).collect();
            want.push((ca, NEW_SPACE_POINTERS));
            want.sort();
            let mut got = ch.clone();
            got.sort();
            assert_eq!(got, want, "obj_word {} k {}", obj_word, k);
            // The word written is the one the body's pointer arithmetic names.
            assert_eq!(sim.heap[obj_word + k], v);
            cases += 1;
            // A second store to the same object: the card byte is already
            // NEW_SPACE_POINTERS (written again, unchanged in value).
            let before2 = sim.snapshot();
            let mut heap2 = Heap::new(bias);
            heap2.set_word(obj, k, !v);
            let ch2 = changed(&sim, &before2, &sim.snapshot());
            assert!(ch2.iter().all(|(a, _)| *a >= wa && *a < wa + W), "second store changed {:?}", ch2);
        }
    }
    assert!(cases > 50);
}

#[test]
fn set_byte_writes_exactly_one_byte() {
    let words = 1024;
    let mut cases = 0;
    // Inline content: address == 0, offset = BYTE_ARRAY_CONTENT_BYTE + n.
    for obj_word in [0usize, 3, 31, 32, 500] {
        for n in [0usize, 1, 7, 8, 15, 16, 100] {
            let mut sim = Sim::new(words);
            let obj = sim.base() + obj_word * W + HEAP_TAG;
            let offset = BYTE_ARRAY_CONTENT_BYTE + n;
            let before = sim.snapshot();
            let mut heap = Heap::new(sim.bias);
            heap.set_byte(obj, 0, offset, 0x3C);
            let ch = changed(&sim, &before, &sim.snapshot());
            let t = byte_target(obj, 0, offset) as usize;
            assert_eq!(ch, vec![(t, 0x3C)], "inline obj_word {} n {}", obj_word, n);
            // The byte is content byte n: content pointer obj - HEAP_TAG + BYTE_ARRAY_CONTENT_BYTE.
            assert_eq!(t - (obj - HEAP_TAG + BYTE_ARRAY_CONTENT_BYTE), n);
            cases += 1;
        }
    }
    // External content: address != 0, offset = n.
    for n in [0usize, 1, 2, 255, 299] {
        let mut sim = Sim::new(words);
        let obj = sim.base() + 10 * W + HEAP_TAG;
        let address = sim.ext.as_ptr() as usize;
        let before = sim.snapshot();
        let mut heap = Heap::new(sim.bias);
        heap.set_byte(obj, address, n, 0xC3);
        let ch = changed(&sim, &before, &sim.snapshot());
        let t = byte_target(obj, address, n) as usize;
        assert_eq!(ch, vec![(t, 0xC3)], "external n {}", n);
        assert_eq!(t - address, n);
        cases += 1;
    }
    assert!(cases > 30);
}

/// The card address is injective in the card index (wrapping add), for
/// sampled biases including ones that wrap.
#[test]
fn card_address_wraps_injectively() {
    for bias in [0usize, 1, usize::MAX, usize::MAX - 5, 1usize << (usize::BITS - 1)] {
        let mut seen = std::collections::HashSet::new();
        for c in 0usize..4096 {
            let obj = (c << CARD_SIZE_LOG_2) + HEAP_TAG;
            assert!(seen.insert(card_address(obj, bias)));
        }
    }
}
