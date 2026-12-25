// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests globals that are initialized with constants that are declared later.

class Connection:
  // Static fields come before the globals of the library.
  static timeout-ms/int := DEFAULT-TIMEOUT-MS

limit := LIMIT
name := NAME
chained := CHAINED
both := LIMIT + DEFAULT-TIMEOUT-MS

// These values are computed at compile time.
LIMIT ::= 5 * 60
DEFAULT-TIMEOUT-MS ::= 10 * 1000
CHAINED ::= LIMIT + 1
NAME ::= true ? "name" : "other"

// The initializers refer to each other, but the values are known.
CYCLE-A/int ::= true ? 1 + 1 : CYCLE-B
CYCLE-B/int ::= CYCLE-A

test-read:
  expect-equals 300 limit
  expect-equals "name" name
  expect-equals 301 chained
  expect-equals 10_300 both
  expect-equals 10_000 Connection.timeout-ms
  expect-equals 2 CYCLE-A
  expect-equals 2 CYCLE-B

test-write:
  // The globals must be modified somewhere, as they are inlined otherwise.
  limit++
  name += "s"
  chained--
  both = 0
  Connection.timeout-ms += 5
  expect-equals 301 limit
  expect-equals "names" name
  expect-equals 300 chained
  expect-equals 0 both
  expect-equals 10_005 Connection.timeout-ms

main:
  test-read
  test-write
