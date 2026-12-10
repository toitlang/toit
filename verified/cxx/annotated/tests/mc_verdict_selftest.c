// Copyright (C) 2026 Toit contributors.

// The planted harness of mc-verdict-self-test.sh: two harness properties
// and the "mutations" the self-test selects with -D. Each mutation fails its
// assertions on the same input (x == 7), so a counterexample that violates
// one also violates the others it fails: ESBMC prints the first of them in
// program order.

int nondet_int(void);

#ifdef OTHER_IN_MODEL
// An assertion outside the harness (a model's: not under the work directory
// the self-test copies the harness to), which a recheck never drops.
#include "mc_verdict_selftest_model.h"
#endif

int main(void) {
  int x = nondet_int();
  int other_holds = 1;
  int expected_holds = 1;
#ifdef VIOLATE_OTHER
  other_holds = x != 7;
#endif
#ifdef VIOLATE_EXPECTED
  expected_holds = x != 7;
#endif
#ifdef OVERFLOW_FIRST
  // One of ESBMC's own checks (--overflow-check) fails first.
  int big = 2147483647;
  if (x == 7) big = big + x;
#endif
#ifdef EXPECTED_FIRST
  __ESBMC_assert(expected_holds, "selftest: the expected property");
#endif
  __ESBMC_assert(other_holds, "selftest: another property");
#ifdef SECOND_OTHER
  __ESBMC_assert(x != 7, "selftest: a second property");
#endif
#ifdef OTHER_IN_MODEL
  selftest_model_check(x);
#endif
#ifdef OVERFLOW_BETWEEN
  // One of ESBMC's own checks fails after the other property and before
  // the expected one: a recheck keeps it.
  int large = 2147483647;
  if (x == 7) large = large + x;
#endif
#ifndef EXPECTED_FIRST
  __ESBMC_assert(expected_holds, "selftest: the expected property");
#endif
#if defined(OVERFLOW_FIRST)
  return big;
#elif defined(OVERFLOW_BETWEEN)
  return large;
#else
  return 0;
#endif
}
