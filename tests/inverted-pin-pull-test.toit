// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import gpio

class TestPin extends gpio.VirtualPin:
  pull/string? := null

  constructor:
    super:: null

  num -> int: return 7

  set-pull --up/bool=false --down/bool=false --off/bool=false:
    pull = "$(up ? "up" : "")$(down ? "down" : "")$(off ? "off" : "")"

main:
  pin := TestPin
  inverted := gpio.InvertedPin pin
  inverted.set-pull --up
  expect-equals "down" pin.pull
  inverted.set-pull --down
  expect-equals "up" pin.pull
  inverted.set-pull --off
  expect-equals "off" pin.pull
