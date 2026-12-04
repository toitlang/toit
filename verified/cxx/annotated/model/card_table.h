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

// The GC metadata's remembered set (src/third_party/dartino/gc_metadata.h),
// shared by the collector's renderings (heap/semispace.render,
// heap/remembered_card.render, ...) and the card clause of the primitives
// (CONTRACTS.toml [prim_cards]; README "The card clause"): the fields of
// GcMetadata::singleton_, the card of an address (one byte per
// CARD_SIZE = 2^CARD_SIZE_LOG_2 bytes of the heap: 32 words), the byte of
// a card at its biased address, the published mapping of the metadata
// setup check (`published_card`; its lemma `published_card_address` is
// proved in heap/remembered_card.render), and, for the card clause, the
// bytes of the cards of the whole published heap as one resource
// (`card_table`; its lemmas are proved in
// blob/mutable_byte_content.render). Only prototypes here: the includers
// verify with different provers.

#ifndef TOIT_CARD_TABLE_H
#define TOIT_CARD_TABLE_H

#include "../model/objects.gen.h"
//@ #include "../model/arith.gh"

// The metadata subsystem owns a separate table of object starts.
typedef struct GcMetadata {
  uword starts_bias_;
  uword mark_bits_bias_;
  uword remembered_set_bias_;
  uword overflow_bits_bias_;
  uword lowest_address_;
  uword heap_extent_;
  uint8 *page_type_bytes_;
  uint8 *remembered_set_;
} GcMetadata;
extern GcMetadata GcMetadata_singleton_;

/*@
fixpoint int card(uword address) { return address / GcMetadata_CARD_SIZE; }
fixpoint uint8 *table_address(int index,uword bias) {
  return (uint8 *)truncate_unsigned(index+bias,8*sizeof(word));
}

// The metadata setup check establishes these fields for the published heap.
predicate published_card(uword address; uint8 *slot) =
    [_]GcMetadata_singleton_.lowest_address_ |-> ?first &*&
    [_]GcMetadata_singleton_.heap_extent_ |-> ?extent &*&
    [_]GcMetadata_singleton_.remembered_set_ |-> ?table &*&
    [_]GcMetadata_singleton_.remembered_set_bias_ |-> ?bias &*&
    first % GcMetadata_CARD_SIZE == 0 &*& extent % GcMetadata_CARD_SIZE == 0 &*&
    first <= address &*& address < first + extent &*& first + extent <= UINTPTR_MAX &*&
    (uword)table + card(extent) <= UINTPTR_MAX &*&
    bias == truncate_unsigned((uword)table - card(first),8*sizeof(word)) &*&
    slot == (uint8 *)((uword)table + card(address-first));

lemma void published_card_address(uword address);
    requires published_card(address,?slot);
    ensures published_card(address,slot) &*& [_]GcMetadata_singleton_.remembered_set_bias_ |-> ?bias &*&
            slot == table_address(card(address),bias);

// The card clause's view of the remembered set: the bytes of the cards
// k .. k + n - 1, each at its biased address (the address the barrier
// computes, insert_into_remembered_set: (address >> CARD_SIZE_LOG_2) +
// remembered_set_bias_), with their values cs.
predicate card_bytes(uword bias, int k, int n; list<unsigned char> cs) =
    n <= 0 ? cs == nil :
      u_character(table_address(k, bias), ?c) &*& card_bytes(bias, k + 1, n - 1, ?cs0) &*& cs == cons(c, cs0);

// Every card of the published heap [lowest_address_, lowest_address_ +
// heap_extent_), from its first card k0 = card(lowest_address_) on: the
// published fields with the facts the metadata setup check establishes
// (those of published_card) and the card bytes. Byte i is the byte of card
// k0 + i; card_table_slot shows it is the byte of the published table,
// remembered_set_ + i (GcMetadata::remembered_set_for).
predicate card_table(int k0; list<unsigned char> cs) =
    [_]GcMetadata_singleton_.lowest_address_ |-> ?first &*&
    [_]GcMetadata_singleton_.heap_extent_ |-> ?extent &*&
    [_]GcMetadata_singleton_.remembered_set_ |-> ?table &*&
    [_]GcMetadata_singleton_.remembered_set_bias_ |-> ?bias &*&
    first % GcMetadata_CARD_SIZE == 0 &*& extent % GcMetadata_CARD_SIZE == 0 &*& 0 <= first &*&
    first + extent <= UINTPTR_MAX &*& (uword)table + card(extent) <= UINTPTR_MAX &*&
    bias == truncate_unsigned((uword)table - card(first),8*sizeof(word)) &*&
    k0 == card(first) &*& card_bytes(bias, k0, card(extent), cs);

lemma void card_bytes_length(uword bias, int k, int n);
    requires [?f]card_bytes(bias, k, n, ?cs);
    ensures [f]card_bytes(bias, k, n, cs) &*& length(cs) == (n <= 0 ? 0 : n);

// Take out the byte of card k + i, and put it back with a new value.
lemma void card_bytes_take(uword bias, int k, int n, int i);
    requires card_bytes(bias, k, n, ?cs) &*& 0 <= i &*& i < n;
    ensures card_bytes(bias, k, i, take(i, cs)) &*& u_character(table_address(k + i, bias), nth(i, cs)) &*&
            card_bytes(bias, k + i + 1, n - i - 1, drop(i + 1, cs));

lemma void card_bytes_give(uword bias, int k, int n, int i, list<unsigned char> cs, unsigned char v);
    requires card_bytes(bias, k, i, take(i, cs)) &*& u_character(table_address(k + i, bias), v) &*&
             card_bytes(bias, k + i + 1, n - i - 1, drop(i + 1, cs)) &*& 0 <= i &*& i < n &*& length(cs) == n;
    ensures card_bytes(bias, k, n, update(i, v, cs));

// The card clause's hypothesis `covered` (model/objects.render) from the
// page admission: every address of a chunk that GcMetadata::contains_chunk
// admits (the FreeRTOS allocate_chunk check; on hosts every page run of the
// reserved range, gc-host-pages) has its card among the table's, and so
// has every object header in it (README "The card clause", `covered`).
lemma void chunk_card(uword first, uword extent, uword start, uword size, uword address);
    requires first % GcMetadata_CARD_SIZE == 0 &*& extent % GcMetadata_CARD_SIZE == 0 &*& 0 <= first &*& 0 < size &*&
             start >= first &*& size <= extent &*& start - first <= extent - size &*& start <= address &*& address < start + size;
    ensures card(first) <= card(address) &*& card(address) < card(first) + card(extent);

// The byte of card k0 + i of the table is the published table's byte i:
// GcMetadata::remembered_set_for(address) for every address of that card.
lemma void card_table_slot(uword address);
    requires [?f]card_table(?k0, ?cs) &*& k0 <= card(address) &*& card(address) < k0 + length(cs);
    ensures [f]card_table(k0, cs) &*& published_card(address, ?slot) &*& [_]GcMetadata_singleton_.remembered_set_ |-> ?table &*&
            slot == (uint8 *)((uword)table + (card(address) - k0));
@*/

#endif
