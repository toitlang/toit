// Copyright (C) 2026 Toit contributors.

// A "model" of mc-verdict-self-test.sh: an assertion outside the harness's
// files (the self-test does not copy this header next to the harness).

static inline void selftest_model_check(int x) {
  __ESBMC_assert(x != 7, "selftest: a model's precondition");
}
