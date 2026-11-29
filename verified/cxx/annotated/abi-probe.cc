// Copyright (C) 2026 Toit contributors.
//
// The ABI facts that the meaning of the rendered C++ depends on beyond its
// tokens, for device-check.sh: each fact is the size (less one) of a
// zero-initialized array, which `nm -S` reads from the object file, so the
// probe is compiled but never run (the device has no host to run it on).
// device-check.sh compiles it with the host 32-bit flags of the proofs and
// with each device's compile command and compares.

#include <stddef.h>
#include <stdint.h>
#include <atomic>
#include <type_traits>
#include "top.h"

namespace {
template <typename T> struct After { char c; T x; };
}

#define FACT(name, value) extern "C" { char toit_abi_##name[(value) + 1]; }
#define TYPE(name, T) \
  FACT(sizeof_##name, sizeof(T)) \
  FACT(alignof_##name, alignof(T)) \
  FACT(offset_after_char_##name, offsetof(After<T>, x))

TYPE(short, short)
TYPE(int, int)
TYPE(long, long)
TYPE(long_long, long long)
TYPE(float, float)
TYPE(double, double)
TYPE(long_double, long double)
TYPE(pointer, void*)
TYPE(wchar_t, wchar_t)
TYPE(bool, bool)
TYPE(size_t, size_t)
TYPE(word, word)
TYPE(uword, uword)
TYPE(int64, int64)
TYPE(uint64, uint64)
TYPE(int32, int32)
TYPE(int16, int16)
TYPE(atomic_word, std::atomic<word>)
TYPE(atomic_uint64, std::atomic<uint64>)
FACT(char_is_signed, static_cast<char>(-1) < 0 ? 1 : 0)
FACT(wchar_t_is_signed, static_cast<wchar_t>(-1) < 0 ? 1 : 0)
FACT(little_endian, __BYTE_ORDER__ == __ORDER_LITTLE_ENDIAN__ ? 1 : 0)
FACT(word_size, WORD_SIZE)
FACT(flt_eval_method, __FLT_EVAL_METHOD__ < 0 ? 9 : __FLT_EVAL_METHOD__)
FACT(signed_right_shift_arithmetic, ((-8) >> 1) == -4 ? 1 : 0)
// Which C type each fixed-width typedef is (the same sizes can be different
// types: overloads, templates and the renderer's type names follow it).
#define SAME(name, T, U) FACT(name, (std::is_same<T, U>::value) ? 1 : 0)
SAME(word_is_int, word, int)
SAME(word_is_long, word, long)
SAME(int32_is_int, int32, int)
SAME(int32_is_long, int32, long)
SAME(uint32_is_unsigned, uint32, unsigned)
SAME(uint32_is_unsigned_long, uint32, unsigned long)
SAME(int64_is_long_long, int64, long long)
SAME(size_t_is_unsigned, size_t, unsigned)
SAME(uint8_is_unsigned_char, uint8, unsigned char)
