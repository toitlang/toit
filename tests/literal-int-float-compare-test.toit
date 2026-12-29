// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Comparisons of literal integers and floats must give the same result as
// comparisons at runtime, which don't lose the precision of big integers.

main:
  // 2^53 + 1 is rounded to 2^53 when it is converted to a float.
  expect-not 9007199254740993 == 9007199254740992.0
  expect 9007199254740993 != 9007199254740992.0
  expect 9007199254740993 > 9007199254740992.0
  expect 9007199254740993 >= 9007199254740992.0
  expect-not 9007199254740993 < 9007199254740992.0
  expect-not 9007199254740993 <= 9007199254740992.0

  expect-not 9007199254740992.0 == 9007199254740993
  expect-not 9007199254740992.0 > 9007199254740993
  expect-not 9007199254740992.0 >= 9007199254740993
  expect 9007199254740992.0 < 9007199254740993
  expect 9007199254740992.0 <= 9007199254740993

  // The biggest integer is rounded to 2^63.
  expect 9223372036854775807 < 9223372036854775808.0
  expect-not 9223372036854775807 == 9223372036854775808.0

  expect 9007199254740992 == 9007199254740992.0
  expect 9007199254740994 == 9007199254740994.0
  expect 499 == 499.0
  expect 499 < 499.5

  expect-equals 9007199254740992.0 (9007199254740993 + 0.0)
