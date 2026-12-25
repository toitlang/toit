// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Compares the results of the ULP coprocessor with the results of the normal
  virtual machine.

Must be run on an ESP32 with a firmware that supports the ULP. Doesn't need any
  wiring.
*/

import esp32.ulp

import .test
import ...esp32-ulp-test as host

/** Runs the programs on the real coprocessor. */
class Hardware:
  image/ulp.Image_
  inputs_/Map ::= {:}
  static runs := 0

  constructor .image:

  set-slot index/int value/int -> none: inputs_[index] = value

  tick -> none:
    ulp.stop_
    ulp.load_ image.bytes
    inputs_.do: | index value | ulp.write_ (10 + index) (value & 0xffff)
    ulp.start_ 500
    runs++
    deadline := Time.monotonic-us + 200_000
    while status == 0:
      if Time.monotonic-us > deadline: throw "TIMEOUT"

  slot index/int -> int: return ulp.from-uint16_ (ulp.read_ (10 + index))
  status -> int: return ulp.read_ ulp.HEADER-STATUS_

main:
  run-test: test

test:
  host.machine-factory = :: Hardware it
  host.values = [0, 1, 2, 100, 255, 16384, 32766, 32767, -1, -2, -100, -256, -16385, -32767, -32768]
  [["binary", :: host.test-binary-operations],
   ["unary", :: host.test-unary-operations],
   ["comparisons", :: host.test-comparisons],
   ["control-flow", :: host.test-control-flow],
   ["functions", :: host.test-functions]].do: | entry |
    start := Time.monotonic-us
    entry[1].call
    print "$entry[0]: ok, $Hardware.runs programs so far, $((Time.monotonic-us - start) / 1000)ms"
  ulp.stop
