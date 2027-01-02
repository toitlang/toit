// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a task that waits for a fast signal doesn't keep other tasks from running.

No setup is needed. The signal is generated on an unconnected pin.
*/

import expect show *
import gpio
import gpio.pwm show Pwm
import monitor

import .test
import .variants

PIN ::= Variant.CURRENT.unconnected-pin3

main:
  run-test: test

test:
  [1_000, 20_000, 50_000].do: | frequency/int |
    pin := gpio.Pin PIN --input --output
    pwm := Pwm --frequency=frequency
    // The PWM uses the same pin, which stays an input.
    shared/any := pin
    channel := pwm.start shared --duty-factor=0.5
    changes := 0
    stop := false
    stopped := monitor.Latch
    task::
      while not stop:
        pin.wait-for (changes & 1)
        changes++
        yield
      stopped.set true
    start := Time.monotonic-us
    100.repeat: sleep --ms=2
    duration := Time.monotonic-us - start
    stop = true
    stopped.get
    channel.close
    pwm.close
    pin.close
    print "$(frequency)Hz: $changes changes in $(duration / 1000)ms"
    expect changes > 50
    expect duration < 1_000_000
