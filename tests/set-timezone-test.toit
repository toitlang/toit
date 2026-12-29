// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

PROCESSES ::= 4
ITERATIONS ::= 20_000

/**
Tests that processes can change the timezone at the same time.
*/
main:
  test-reset
  test-concurrent

seconds-of-local-noon -> int:
  return (Time.local 2020 1 8 12).s-since-epoch

test-reset:
  utc-noon := (Time.utc 2020 1 8 12).s-since-epoch
  set-timezone ""
  default-noon := seconds-of-local-noon
  set-timezone "EST5"
  expect-equals (utc-noon + 5 * 3600) seconds-of-local-noon
  set-timezone "CET-1"
  expect-equals (utc-noon - 3600) seconds-of-local-noon
  set-timezone ""
  expect-equals default-noon seconds-of-local-noon

test-concurrent:
  // The program only succeeds if all processes finish without an error.
  PROCESSES.repeat: | index |
    spawn::
      ITERATIONS.repeat: set-timezone "CET-$(it % 10)CEST,M3.5.0,M10.5.0/$index"
