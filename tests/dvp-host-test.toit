// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can be
// found in the tests/LICENSE file.

import expect show *
import esp32.dvp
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

  // Invalid byte-swap combinations.
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=VALID-DATA --pclk=25 --vsync=26 --href=27 --buffer-size=64 --jpeg=true --byte-swap=true
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=VALID-DATA --pclk=25 --vsync=26 --href=27 --buffer-size=17 --byte-swap=true

  // Invalid buffer sizes, buffer counts, and byte strides.
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=VALID-DATA --pclk=25 --vsync=26 --href=27 --buffer-size=8
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=VALID-DATA --pclk=25 --vsync=26 --href=27 --buffer-size=64 --buffer-count=0
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=VALID-DATA --pclk=25 --vsync=26 --href=27 --buffer-size=64 --buffer-count=4
  expect-throw "INVALID_ARGUMENT":
    dvp.Port --data=VALID-DATA --pclk=25 --vsync=26 --href=27 --buffer-size=64 --byte-stride=3

  // On host platforms, valid DVP creation cleanly reports PRIMITIVE_LOOKUP_FAILED.
  if system.platform != system.PLATFORM-FREERTOS:
    expect-throw "PRIMITIVE_LOOKUP_FAILED":
      dvp.Port --data=VALID-DATA --pclk=25 --vsync=26 --href=27 --buffer-size=64
