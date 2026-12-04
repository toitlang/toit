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

// The card clause of the primitive heap contract as a model-checker
// property (verified/CONTRACTS.toml [prim_cards], evidence "esbmc"; the
// VeriFast statement is model/objects.render `refs_kept`, `carded`,
// `marks_kept`): for the generational collector, not yet relied on. After
// the primitive returns, every object of the heap before the call whose
// reference words it changed has the card of its header marked in the
// GC's remembered set (the byte GcMetadata::insert_into_remembered_set
// writes: NEW_SPACE_POINTERS at (address >> CARD_SIZE_LOG_2) +
// remembered_set_bias_, src/third_party/dartino/gc_metadata.h), and no card
// byte was cleared: each byte stays as it was or becomes
// NEW_SPACE_POINTERS. A harness gives the cards of the objects it hands the
// primitive an arbitrary initial byte each (cxxv::Cards: the bias set so
// that the first of them is the table's byte 0; a card byte the primitive
// writes outside them is a pointer violation of the job) and states the
// clause with CXXV_CARD, whose property message starts with "card: "
// (contract_check.toit looks for it; the mutants of run.sh name it).
//
// Include after the VM headers (it uses GcMetadata).
#pragma once

#define CXXV_CARD(condition, what) CXXV_ASSERT((condition), "card: " what)

namespace cxxv {

// N consecutive cards from the card of `first` on, each with an arbitrary
// initial byte (kept in `before`).
template<int N>
struct Cards {
  uint8 bytes[N];
  uint8 before[N];
  uword first_card;

  explicit Cards(const void* first) {
    first_card = reinterpret_cast<uword>(first) >> toit::GcMetadata::CARD_SIZE_LOG_2;
    for (int i = 0; i < N; i++) {
      bytes[i] = nondet_uchar();
      before[i] = bytes[i];
    }
    toit::GcMetadata::singleton_.remembered_set_bias_ = reinterpret_cast<uword>(bytes) - first_card;
  }

  // Index of the card of an object's header (the barrier marks the card of
  // the tagged address, the same card: headers are word aligned).
  int index(const void* object) const {
    uword header = reinterpret_cast<uword>(object) - toit::Object::HEAP_TAG;
    return static_cast<int>((header >> toit::GcMetadata::CARD_SIZE_LOG_2) - first_card);
  }

  bool marked(const void* object) const {
    int i = index(object);
    return 0 <= i && i < N && bytes[i] == toit::GcMetadata::NEW_SPACE_POINTERS;
  }

  // Marks only accumulate: every byte as before or NEW_SPACE_POINTERS.
  bool none_cleared() const {
    for (int i = 0; i < N; i++) {
      if (bytes[i] != before[i] && bytes[i] != toit::GcMetadata::NEW_SPACE_POINTERS) return false;
    }
    return true;
  }
};

}  // namespace cxxv
