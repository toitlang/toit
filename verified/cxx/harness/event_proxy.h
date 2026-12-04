// Copyright (C) 2026 Toit contributors.

#pragma once

#include "prelude.h"
#include "objects.h"

namespace cxxv {
using namespace toit;

struct EventProxy {
  uword words[4];
  Object* object;
  bool byte_array;
  bool external;
  word tag;
  bool live;

  void initialize(void* target) {
    bool heap = nondet_bool();
    words[0] = nondet_ulong() & ~uword{1};
    words[1] = nondet_ulong();
    live = nondet_bool();
    words[2] = live ? reinterpret_cast<uword>(target) : 0;
    tag = nondet_word();
    words[3] = static_cast<uword>(tag);
    object = heap ? static_cast<Object*>(HeapObject::from_address(reinterpret_cast<uword>(words)))
                  : reinterpret_cast<Object*>(nondet_ulong() & ~uword{1});
    byte_array = heap && ((words[0] >> 1) & 15) == BYTE_ARRAY_TAG;
    external = words[1] > UINTPTR_MAX / 2;
  }

  bool has_type(word first, word last) const {
    return byte_array && external && first <= tag && tag <= last;
  }

  // Whether the argument can be an object of the program heap (read-only;
  // the read-only clause, oom_clean.h CXXV_RO_KEPT): any object but an
  // external byte array tagged other than RawByteTag, which the image check
  // does not admit (verified/spec/src/v2/image.rs `ba_content`: external
  // bytes only with RawByteTag), so never a resource proxy.
  bool may_be_read_only() const { return !(byte_array && external) || tag == RawByteTag; }

  // The words before the call, and whether they are all unchanged.
  uword saved[4];
  void save() {
    saved[0] = words[0];
    saved[1] = words[1];
    saved[2] = words[2];
    saved[3] = words[3];
  }
  bool unchanged() const {
    return saved[0] == words[0] && saved[1] == words[1] && saved[2] == words[2] && saved[3] == words[3];
  }
  // The read-only clause for this argument.
  bool ro_kept() const { return !may_be_read_only() || unchanged(); }
  // The card clause for this argument (card_clause.h CXXV_CARD): its words
  // changed only if it is a byte array, whose words after the header
  // (length, external address, tag) hold no reference.
  bool refs_kept() const { return byte_array || unchanged(); }
};

}  // namespace cxxv
