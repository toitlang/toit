// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that opening a UART port without enough memory reports the lack of memory.

Setup:
The unconnected pin 1 must not be connected.
*/

import expect show *
import uart

import .test
import .variants

RX := Variant.CURRENT.unconnected-pin1

main:
  run-test: test

test:
  // With different sizes other allocations fail.
  4.repeat: test-open --size=(4000 - it * 511)

test-open --size/int:
  ballast := List 1000
  used := 0
  // Fills the memory. Small holes stay free, so that the primitive can create an error message.
  [size, 400].do: | block-size/int |
    while used < ballast.size:
      exception := catch: ballast[used] = create-off-heap-byte-array block-size
      if exception: break
      used++

  // Frees it again step by step, until the port can be opened.
  failures := 0
  opened := false
  while not opened:
    exception := catch:
      port := uart.Port --rx=RX --tx=null --baud-rate=115200 --large-buffers
      port.close
      opened = true
    if exception:
      failures++
      if exception != "ALLOCATION_FAILED" and exception != "OUT_OF_MEMORY":
        expect-equals "MALLOC_FAILED" exception
    expect used > 0
    used--
    ballast[used] = null
  expect failures > 0
