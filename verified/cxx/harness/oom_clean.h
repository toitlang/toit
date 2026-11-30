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

// The retry rule of a C++ primitive as a model-checker property
// (verified/CONTRACTS.toml [prim_retry], evidence "esbmc"): when the
// primitive returns an out-of-memory failure (MALLOC_FAILED,
// ALLOCATION_FAILED, CROSS_PROCESS_GC: the errors the retry protocol
// answers with a collection and a second call), the state the caller can
// observe is the state before the call. A harness states it with
// CXXV_OOM_CLEAN, whose property message starts with "oom_clean: "
// (contract_check.toit looks for it; the mutants of run.sh name it), and
// compares whole objects with cxxv::Snapshot (every byte of the object,
// padding included, as it was before the call).
//
// Include after the VM headers (it uses Program and Error).
#pragma once


#define CXXV_OOM_CLEAN(condition, what) CXXV_ASSERT((condition), "oom_clean: " what)

// The read-only clause of the primitive heap contract (verified/CONTRACTS.toml
// [prim_readonly], evidence "esbmc"; model/objects.render `ro_kept`): every
// object of the program heap (read-only) is unchanged after the call, on
// every path and for every result. A harness places objects the primitive
// may take for read-only ones among its arguments and compares them, every
// word and so every byte, with a cxxv::Snapshot taken before the call. The
// property message starts with "ro_kept: " (contract_check.toit looks for
// it; the mutants of run.sh name it).
#define CXXV_RO_KEPT(condition, what) CXXV_ASSERT((condition), "ro_kept: " what)

namespace cxxv {

// The value FAIL(index) returns (Primitive::mark_as_error of the index).
inline toit::Object* failure_value(int index) {
  return reinterpret_cast<toit::Object*>((static_cast<::uword>(index) << toit::Error::ERROR_SHIFT) |
                                         toit::Error::ERROR_TAG);
}

// Whether a primitive's result is an out-of-memory failure, which the
// retry protocol retries after a collection.
inline bool is_oom_result(toit::Object* result) {
  return result == failure_value(toit::Program::MALLOC_FAILED_INDEX) ||
         result == failure_value(toit::Program::ALLOCATION_FAILED_INDEX) ||
         result == failure_value(toit::Program::CROSS_PROCESS_GC_INDEX);
}

// A copy of an object's words, taken before the call: Snapshot<sizeof(T)>.
// `same()` holds when every word is as it was. The copy and the comparison
// are chains of single-word reads unrolled at compile time (no loop, so no
// unwinding bound of the job applies to them; one word at a time, which
// ESBMC extracts from the object far more cheaply than a whole-object
// copy). The size must be a multiple of the word size (the VM's structures
// and heap objects are).
template<size_t N>
struct Words {
  static void copy(::uword* to, const ::uword* from) {
    Words<N - 1>::copy(to, from);
    to[N - 1] = from[N - 1];
  }
  static bool same(const ::uword* a, const ::uword* b) { return a[N - 1] == b[N - 1] && Words<N - 1>::same(a, b); }
};
template<>
struct Words<0> {
  static void copy(::uword*, const ::uword*) {}
  static bool same(const ::uword*, const ::uword*) { return true; }
};

template<size_t BYTES>
class Snapshot {
  static_assert(BYTES % sizeof(::uword) == 0 && BYTES > 0, "a snapshot covers whole words");
  static const size_t WORDS = BYTES / sizeof(::uword);

 public:
  explicit Snapshot(const void* object) : object_(static_cast<const ::uword*>(object)) {
    Words<WORDS>::copy(copy_, object_);
  }

  bool same() const { return Words<WORDS>::same(copy_, object_); }

 private:
  const ::uword* object_;
  ::uword copy_[WORDS];
};

}  // namespace cxxv
