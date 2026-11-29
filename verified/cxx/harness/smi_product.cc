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

// smi_product of src/primitive_core.cc (smi_multiply's smi path: the
// tagged product with __builtin_mul_overflow), the real function, for
// every word `receiver` and every smi `arg` (every even word: a symbolic
// value of the word's width each, no bound; the function has no loop).
//
// Properties (the contract prims/checked_conversions.render gives VeriFast
// is P1-P3):
//  P1 no undefined behaviour (--overflow-check; the builtin's overflow is
//     its result, not undefined);
//  P2 it writes *product only on success;
//  P3 on success *product is tagged as a smi.
// With CXXV_SMI_PRODUCT_EXACT also which smi (the functional
// specification; VeriFast's contract does not need it):
//  P4 it succeeds exactly when the tagged product receiver * 2 * value(arg)
//     fits a word, and then *product is that word, its Smi::value half of
//     it. Since [MIN_SMI_VALUE, MAX_SMI_VALUE] is half the word's range
//     (checked below), that is: exactly when receiver * value(arg) is a
//     smi, and then that smi. The exact product is the builtin's own
//     definition (the infinitely precise product) into twice the word's
//     width: relating it to the word-sized one is an equivalence of
//     multipliers for the solver (model-check-jobs.sh).

#define RAW
#define CXXV_NO_ODDBALLS
#include "prelude.h"
using std::fpclassify;  // Used unqualified by an unrelated primitive in this translation unit.
#include "primitive_core.cc"

using namespace toit;

#if CXXV_WORD_BITS == 64
typedef __int128 wide;
#else
typedef int64_t wide;
#endif

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  word receiver = nondet_word();
  word tagged = nondet_word();
  CXXV_ASSUME((tagged & 1) == 0);  // A smi (the contract's precondition).
  Object* arg = reinterpret_cast<Object*>(tagged);
  CXXV_ASSERT(is_smi(arg), "the argument is a smi");
  Smi* before = reinterpret_cast<Smi*>(nondet_word());
  Smi* product = before;
  bool ok = smi_product(receiver, arg, &product);
  if (!ok) {
    CXXV_ASSERT(product == before, "P2: no write on failure");
  } else {
    CXXV_ASSERT(is_smi(product), "P3: the result is tagged as a smi");
  }
#ifdef CXXV_SMI_PRODUCT_EXACT
  static_assert(Smi::MIN_SMI_VALUE == INTPTR_MIN / 2 && Smi::MAX_SMI_VALUE == INTPTR_MAX / 2, "smis are half the words");
  CXXV_ASSERT(static_cast<wide>(tagged) == 2 * static_cast<wide>(Smi::value(arg)), "the tagged smi is twice its value");
  wide exact;
  CXXV_ASSERT(!__builtin_mul_overflow(receiver, tagged, &exact), "twice the width holds the product");
  bool fits = exact >= INTPTR_MIN && exact <= INTPTR_MAX;
  CXXV_ASSERT(ok == fits, "P4: succeeds exactly when the tagged product fits a word");
  if (ok) {
    CXXV_ASSERT(reinterpret_cast<word>(product) == exact, "P4: the result is the tagged product");
    CXXV_ASSERT(2 * static_cast<wide>(Smi::value(product)) == exact, "P4: its value is half the tagged product");
  }
#endif
  return 0;
}
