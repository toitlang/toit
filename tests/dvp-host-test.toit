// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can be
// found in the tests/LICENSE file.

import expect show *
import dvp
import system

VALID-DATA ::= [4, 13, 14, 18, 19, 21, 22, 23]

main:
  // Wrong number of data pins.
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=[4, 13, 14] --pclk=25 --vsync=26 --href=27 --buffer-size=64
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=[4, 13, 14, 18, 19, 21, 22, 23, 32] --pclk=25 --vsync=26 --href=27 --buffer-size=64

  // Negative pin numbers.
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=[-1, 13, 14, 18, 19, 21, 22, 23] --pclk=25 --vsync=26 --href=27 --buffer-size=64
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=VALID-DATA --pclk=-1 --vsync=26 --href=27 --buffer-size=64

  // Duplicate pin numbers (within data, or across control lines).
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=[4, 4, 14, 18, 19, 21, 22, 23] --pclk=25 --vsync=26 --href=27 --buffer-size=64
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=VALID-DATA --pclk=4 --vsync=26 --href=27 --buffer-size=64
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=VALID-DATA --pclk=25 --vsync=25 --href=27 --buffer-size=64

  // Out-of-range (>= 64) pin numbers.
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=[64, 13, 14, 18, 19, 21, 22, 23] --pclk=25 --vsync=26 --href=27 --buffer-size=64
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=VALID-DATA --pclk=64 --vsync=26 --href=27 --buffer-size=64

  // Invalid packings.
  [-1, 4].do: | packing/int |
    expect-throw "INVALID_ARGUMENT":
      open --packing=packing
  // Swapping needs complete pairs.
  expect-throw "INVALID_ARGUMENT":
    open --buffer-size=17 --packing=dvp.Port.PACKING-SWAP-PAIRS
  // The bytes of a JPEG must stay as they are.
  [dvp.Port.PACKING-SWAP-PAIRS, dvp.Port.PACKING-EVEN-BYTES, dvp.Port.PACKING-ODD-BYTES].do: | packing/int |
    expect-throw "INVALID_ARGUMENT":
      open --jpeg --packing=packing

  // Invalid buffer sizes and buffer counts.
  expect-throw "INVALID_ARGUMENT": open --buffer-size=15
  expect-throw "INVALID_ARGUMENT": open --buffer-count=0
  expect-throw "INVALID_ARGUMENT": open --buffer-count=4

  // A single buffer can't hold an older and a newer frame.
  expect-throw "INVALID_ARGUMENT": open --buffer-count=1 --grab-latest

  // On host platforms, valid arguments get as far as the missing primitive.
  if system.platform != system.PLATFORM-FREERTOS:
    expect-valid: open
    expect-valid: open --jpeg
    expect-valid: open --jpeg --packing=dvp.Port.PACKING-NONE
    expect-valid: open --packing=dvp.Port.PACKING-SWAP-PAIRS
    expect-valid: open --buffer-size=17 --packing=dvp.Port.PACKING-EVEN-BYTES
    expect-valid: open --buffer-size=17 --packing=dvp.Port.PACKING-ODD-BYTES
    expect-valid: open --no-grab-latest
    // The default of 'grab-latest' depends on the number of buffers.
    expect-valid:
      dvp.Port --data=VALID-DATA --pclk=25 --vsync=26 --href=27 --buffer-size=64 --buffer-count=1
    expect-valid: open --buffer-count=1 --no-grab-latest

expect-valid [block]:
  expect-throw "PRIMITIVE_LOOKUP_FAILED" block

open -> none
    --buffer-size/int=64
    --buffer-count/int=2
    --jpeg/bool=false
    --packing/int=dvp.Port.PACKING-NONE
    --grab-latest/bool=(buffer-count > 1):
  port := dvp.Port
      --data=VALID-DATA
      --pclk=25
      --vsync=26
      --href=27
      --buffer-size=buffer-size
      --buffer-count=buffer-count
      --jpeg=jpeg
      --packing=packing
      --grab-latest=grab-latest
  port.close
