// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A UART that can't be opened doesn't leave anything behind.

A program may try again without ever yielding. Finalizers only run when it yields, so
  it would run out of memory if a failed attempt needed one to be cleaned up.
*/

import expect show *
import uart

HEAP ::= 200_000
ATTEMPTS ::= 10_000

main:
  set-max-heap-size_ HEAP
  expected := catch: open
  expect-not-null expected
  ATTEMPTS.repeat:
    expect-equals expected (catch: open)

open -> uart.Port:
  return uart.Port "/dev/this-device-does-not-exist" --baud-rate=115200
