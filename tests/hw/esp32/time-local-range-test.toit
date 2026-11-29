// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

import .test

/**
Tests that a local time newlib cannot convert is null, not the timestamp -1.

ESP-IDF's newlib mktime fails for a year outside [-8100, 11900] without
  setting errno; the seconds-since-epoch-local primitive detected a failure
  by errno and returned -1 (1969-12-31T23:59:59) for such a year.
*/

seconds-since-epoch-local year/int month/int day/int hour/int min/int sec/int is-dst/bool? -> int?:
  #primitive.core.seconds-since-epoch-local

main:
  run-test: test

test:
  [11901, 13000, 100_000, -8101, -13000].do: | year/int |
    expect-null (seconds-since-epoch-local year 0 1 12 0 0 null)
  expect-not-null (seconds-since-epoch-local 2026 0 1 12 0 0 null)
  expect-not-null (seconds-since-epoch-local 11899 0 1 12 0 0 null)
