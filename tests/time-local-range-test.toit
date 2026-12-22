// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// The seconds-since-epoch-local primitive returns null when the C library
// cannot convert the date, and never a timestamp of another date. The
// ESP32's newlib fails for a year outside [-8100, 11900] without setting
// errno; the primitive took that failure for the timestamp -1
// (1969-12-31T23:59:59 local time).

seconds-since-epoch-local year/int month/int day/int hour/int min/int sec/int is-dst/bool? -> int?:
  #primitive.core.seconds-since-epoch-local

time-info timestamp/int is-utc/bool -> List:
  #primitive.core.time-info

// Null, or a timestamp whose local date is the one asked for.
check year/int:
  seconds := seconds-since-epoch-local year 0 1 12 0 0 null
  if seconds == null: return
  expect-not-equals -1 seconds
  info := time-info seconds false
  expect-equals year info[5]
  expect-equals 0 info[4]
  expect-equals 1 info[3]

main:
  check 1970
  check 2026
  check 11899
  check 11901
  check 13000
  check 100_000
  check -8099
  check -8101
  check -13000
