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

// double_to_int64 of src/primitive_core.cc (number_to_integer's
// conversion), the real function, for every double: all 2^64 bit patterns
// (NaN, infinities, subnormals, both zeros) as one symbolic value, decided
// bit-precisely by the SMT solver's floating-point theory. The function has
// no loop: nothing is bounded.
//
// Properties (the contract prims/checked_conversions.render gives VeriFast
// is P1 and P2, and that *out is written on success):
//  P1 no undefined behaviour: the conversion to int64 happens only for a
//     value in int64's range (--overflow-check: the cast's overflow);
//  P2 it writes *out only on success (the caller's variable keeps its
//     value on failure);
//  P3 it succeeds exactly for the values in [-2^63, 2^63) (never for NaN
//     or an infinity), and then *out is the value truncated toward zero:
//     the difference between the value and the integer is in [0, 1) away
//     from zero (computed exactly: the integer is a double there, see
//     below).

#define RAW
#define CXXV_NO_ODDBALLS
#include "prelude.h"
using std::fpclassify;  // Used unqualified by an unrelated primitive in this translation unit.
#include "primitive_core.cc"

using namespace toit;

extern "C" double nondet_double();

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  double value = nondet_double();
  int64 before = nondet_int64();
  int64 result = before;
  bool ok = double_to_int64(value, &result);
  // 2^63 and -2^63 are doubles; NaN compares false.
  bool in_range = value >= -9223372036854775808.0 && value < 9223372036854775808.0;
  CXXV_ASSERT(ok == in_range, "P3: succeeds exactly in [-2^63, 2^63)");
  if (!ok) {
    CXXV_ASSERT(result == before, "P2: no write on failure");
    return 0;
  }
  // The integer as a double: exact, since |result| < 2^53 makes it
  // representable, and |value| >= 2^53 makes the value an integer (it is
  // then the result itself). The difference is exact too (Sterbenz, or a
  // difference with 0 or 1 below 2).
  double integral = static_cast<double>(result);
  if (value >= 0) {
    CXXV_ASSERT(result >= 0 && integral <= value && value - integral < 1.0, "P3: truncated toward zero (positive)");
  } else {
    CXXV_ASSERT(result <= 0 && value <= integral && integral - value < 1.0, "P3: truncated toward zero (negative)");
  }
  return 0;
}
