// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a task can wait for a pin while another task reconfigures it.

No external wiring is needed.
*/

import expect show *
import gpio
import monitor

import .test
import .variants

PIN ::= Variant.CURRENT.unconnected-pin2

main:
  run-test: test

test:
  // The reconfiguration itself changes the level.
  20.repeat:
    test-reconfigure 1: | pin/gpio.Pin |
      pin.configure --input --pull-up
    test-reconfigure 0: | pin/gpio.Pin |
      pin.configure --input --pull-down

  // The level changes later.
  test-reconfigure 1: | pin/gpio.Pin |
    pin.configure --input --pull-down
    sleep --ms=50
    pin.set-pull --up
  test-reconfigure 1: | pin/gpio.Pin |
    pin.configure --input --output --value=0
    sleep --ms=50
    pin.set 1

  // The pin isn't an input for a while.
  test-reconfigure 0: | pin/gpio.Pin |
    pin.configure --output --value=0
    sleep --ms=50
    pin.configure --input --pull-down

  // Reconfiguring the pin without changing the level doesn't end the waiting.
  test-reconfigure 1 --times-out: | pin/gpio.Pin |
    pin.configure --input --pull-down

test-reconfigure value/int --times-out/bool=false [block]:
  pin := gpio.Pin PIN --input --pull-up=(value == 0) --pull-down=(value == 1)
  done := monitor.Latch
  task::
    done.set (catch: with-timeout --ms=500: pin.wait-for value)
  sleep --ms=20
  block.call pin
  expect-equals (times-out ? DEADLINE-EXCEEDED-ERROR : null) done.get
  pin.close
