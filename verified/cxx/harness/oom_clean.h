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

#include <type_traits>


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

// The retry rule's class (a) (verified/CONTRACTS.toml [prim_retry] `a`,
// evidence "esbmc"): a primitive that never fails for want of memory. A
// harness states, right after each call of the primitive and so on every
// path, that the result is cxxv::not_oom_result (model/objects.render
// `not_oom`, the same statement as VeriFast's). The property message starts
// with "not_oom: " (contract_check.toit looks for it; the mutants of run.sh
// name it).
#define CXXV_NOT_OOM(result, what) CXXV_ASSERT(cxxv::not_oom_result(result), "not_oom: " what)
// The same for a primitive that returns the process's null object, which a
// harness gives as an arbitrary word (an extern HeapObject*): stated for a
// null object that is a heap reference, as the VM's is (the image
// verifier's roots_ok: the null root is the null class's oddball). An
// implication, not an assumption: the job's other properties keep the
// arbitrary word.
#define CXXV_NOT_OOM_OR_NULL(result, null, what) \
  CXXV_ASSERT(!toit::is_heap_object(null) || cxxv::not_oom_result(result), "not_oom: " what)
// The same for task_transfer, whose transfer result is the task it switches
// to, marked (cxxv::marked_task_result).
#define CXXV_NOT_OOM_OR_TASK(result, task, what) \
  CXXV_ASSERT(cxxv::not_oom_result(result) || cxxv::marked_task_result(result, task), "not_oom: " what)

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

// Whether a primitive's result is no out-of-memory failure in the retry
// protocol's sense (v2_primitive_failed compares the unmarked error with the
// three roots): no marked word at all (a smi or a heap reference), or an
// immediate error (FAIL) naming an error root other than the three. A marked
// heap reference (Error::from of a root) is not accepted: which root it is
// depends on the program. With the loader's distinct error roots
// (Program::has_valid_error_roots) such a result never decodes to one of
// the three (VeriFast: model/retry.h not_oom_no_retry).
inline bool not_oom_result(toit::Object* result) {
  ::uword w = reinterpret_cast<::uword>(result);
  if ((w & toit::Error::ERROR_TAG) != toit::Error::ERROR_TAG) return true;
  ::uword index = w >> toit::Error::ERROR_SHIFT;
  return index >= static_cast<::uword>(toit::Program::FIRST_ERROR_INDEX) &&
         index < static_cast<::uword>(toit::Program::ROOT_COUNT) &&
         index != static_cast<::uword>(toit::Program::ALLOCATION_FAILED_INDEX) &&
         index != static_cast<::uword>(toit::Program::MALLOC_FAILED_INDEX) &&
         index != static_cast<::uword>(toit::Program::CROSS_PROCESS_GC_INDEX);
}

// task_transfer's result on a transfer: Primitive::mark_as_error of the task
// it switches to, `task` (the harness's argument; read through it, not
// through the marked word, whose integer-made pointer ESBMC cannot follow):
// a marked reference to an object whose class tag is TASK_TAG. No such
// object is one of the three roots: they are strings (the image verifier's
// roots_ok, every root from ROOT_FIRST_STRING_I on a string: spec
// v2/image.rs string_root).
inline bool marked_task_result(toit::Object* result, toit::Object* task) {
  if (!toit::is_heap_object(task) || toit::HeapObject::cast(task)->class_tag() != toit::TASK_TAG) return false;
  return reinterpret_cast<::uword>(result) == (reinterpret_cast<::uword>(task) | toit::Error::ERROR_TAG);
}

// A copy of an object's words, taken before the call: Snapshot<sizeof(T)>.
// `same()` holds when every word is as it was. The copy and the comparison
// are chains of single-word reads unrolled at compile time (no loop, so no
// unwinding bound of the job applies to them; one word at a time, which
// ESBMC extracts from the object far more cheaply than a whole-object
// copy). The size must be a multiple of the word size (the VM's structures
// and heap objects are).
// Each word of the object is read as its bytes (Bytes::word), not through a
// word pointer: ESBMC 8.6 reads a word at a non-zero offset of a struct
// from the struct's first bytes when the fields there are narrower than a
// word (a bool, uint8 or uint16 field; harness/snapshot_reach.cc), so a
// write to such a field went unseen.
template<size_t K>
struct Bytes {
  // The little-endian word of the K bytes at p (K = sizeof(uword); the
  // targets are little-endian: abi-probe.cc).
  static ::uword word(const unsigned char* p) {
    return Bytes<K - 1>::word(p) | (static_cast<::uword>(p[K - 1]) << (8 * (K - 1)));
  }
};
template<>
struct Bytes<0> {
  static ::uword word(const unsigned char*) { return 0; }
};
// The word at p: from its bytes, or (an array of word-sized scalars, where
// the read is right) through a word pointer, which costs ESBMC less.
inline ::uword word_at(const unsigned char* p, bool by_bytes) {
  return by_bytes ? Bytes<sizeof(::uword)>::word(p) : *reinterpret_cast<const ::uword*>(p);
}
// The first `count` of N words (count and by_bytes are constants of the job:
// the guards fold away).
template<size_t N>
struct Words {
  static void copy(::uword* to, const unsigned char* from, size_t count, bool by_bytes) {
    Words<N - 1>::copy(to, from, count, by_bytes);
    if (N - 1 < count) to[N - 1] = word_at(from + (N - 1) * sizeof(::uword), by_bytes);
  }
  static bool same(const ::uword* a, const unsigned char* b, size_t count, bool by_bytes) {
    return (N - 1 >= count || a[N - 1] == word_at(b + (N - 1) * sizeof(::uword), by_bytes)) &&
           Words<N - 1>::same(a, b, count, by_bytes);
  }
};
template<>
struct Words<0> {
  static void copy(::uword*, const unsigned char*, size_t, bool) {}
  static bool same(const ::uword*, const unsigned char*, size_t, bool) { return true; }
};
// Whether T (or its arrays' element) is a scalar of a word's size: a word
// array, whose words ESBMC reads right.
template<typename T>
struct IsWordScalar {
  typedef typename std::remove_cv<typename std::remove_all_extents<T>::type>::type E;
  static const bool value = std::is_scalar<E>::value && sizeof(E) == sizeof(::uword);
};

// A snapshot of an object of type T (Snapshot<sizeof(T)>(const T*)) covers
// the object as ESBMC lays it out, which can be longer than Clang's
// sizeof(T): ESBMC places the members itself (64-bit integers and doubles
// 8-aligned even for i686, whose sizeof aligns them to 4; a class with
// virtual functions otherwise than the Itanium ABI), so sizeof(Process)
// bytes stopped short of its last members (README, "The device ABI"). The
// extent is the distance to the next object of the type (object + 1, in
// ESBMC's layout), at most twice sizeof(T) (asserted). Any other pointer
// (a word array) covers BYTES. A word array (IsWordScalar) is read word by
// word, everything else byte by byte.
template<size_t BYTES>
class Snapshot {
  static_assert(BYTES % sizeof(::uword) == 0 && BYTES > 0, "a snapshot covers whole words");
  static const size_t WORDS = 2 * BYTES / sizeof(::uword);

 public:
  explicit Snapshot(const void* object)
      : object_(static_cast<const unsigned char*>(object)), count_(BYTES / sizeof(::uword)), by_bytes_(true) {
    Words<WORDS>::copy(copy_, object_, count_, by_bytes_);
  }
  template<typename T>
  explicit Snapshot(const T* object)
      : object_(reinterpret_cast<const unsigned char*>(object)), count_(extent(object)), by_bytes_(!IsWordScalar<T>::value) {
    __ESBMC_assert(count_ <= WORDS, "the snapshot covers the object");
    Words<WORDS>::copy(copy_, object_, count_, by_bytes_);
  }

  bool same() const { return Words<WORDS>::same(copy_, object_, count_, by_bytes_); }

 private:
  template<typename T>
  static size_t extent(const T* object) {
    if (sizeof(T) != BYTES) return BYTES / sizeof(::uword);
    size_t bytes = reinterpret_cast<const unsigned char*>(object + 1) - reinterpret_cast<const unsigned char*>(object);
    return (bytes + sizeof(::uword) - 1) / sizeof(::uword);
  }

  const unsigned char* object_;
  size_t count_;
  bool by_bytes_;
  ::uword copy_[WORDS];
};

}  // namespace cxxv
