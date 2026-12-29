// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// ARG: rmt uart

import expect show *
import gpio
import pixel_strip show PixelStrip
import rmt

import .pixel-strip-shared
import .test

/**
Runs a lot of other code, so that the code that outputs the pixels has to be
  loaded from the flash again, as in a program that does more than this test.

The RMT channel must be refilled every 40us. A slow interrupt handler makes it
  repeat old pixels.

Only for the short frames. A long one isn't over when the program starts to wait,
  and FreeRTOS then sometimes disables the interrupts for too long.
*/
replace-cached-code -> none:
  map := {:}
  40.repeat: map["key-$(it * 7919 % 1000)"] = "$(%.3f it / 3.0)"
  keys := map.keys.sort
  parts := (keys.join ",").split ","
  expect-equals 40 parts.size
  expect-equals 1250 (float.parse "1.25e3").to-int
  expect-equals "done" (catch: throw "done")

main args:
  run-test:
    backend := args[0]
    expect (["rmt", "uart"].contains backend)

    ready := gpio.Pin READY-PIN --input --pull-down
    strip/PixelStrip := ?
    if backend == "rmt":
      strip = PixelStrip.rmt PIXELS --pin=DATA-PIN
    else:
      strip = PixelStrip.uart PIXELS --pin=DATA-PIN

    red := ByteArray PIXELS
    green := ByteArray PIXELS
    blue := ByteArray PIXELS
    try:
      FRAME-COUNT.repeat: | frame |
        ready.wait-for 1
        fill-frame frame red green blue
        if not rmt.DMA-SUPPORTED: replace-cached-code
        strip.output red green blue
        // UART output is buffered. Give it time to reach the wire before the
        //   next frame or close tears down the peripheral.
        sleep --ms=10
        ready.wait-for 0
    finally:
      strip.close
      ready.close
