// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

/**
Counts pulses and supervises a voltage with the ultra-low-power coprocessor (ULP)
  while the main processor is in deep sleep.

The main processor only wakes up after 100 pulses, when the voltage is too low,
  or after an hour.

Requires an ESP32 with the `esp32-ulp` firmware.
Connect a button (or a reed switch) between pin 27 and GND, and the voltage that
  should be supervised to pin 34.
*/

import esp32
import esp32.ulp
import gpio

PULSES ::= ulp.Shared 0
VOLTAGE ::= ulp.Shared 0

BUTTON ::= gpio.Pin 27 --input --pull-up
SUPPLY ::= ulp.Adc 34

// The raw value of the ADC.
MIN-VOLTAGE ::= 1000

main:
  // After a deep sleep this call attaches to the program that is still running.
  program := ulp.spawn --period=(Duration --ms=10)::
    last := BUTTON.get
    was-low := false
    while true:
      now := BUTTON.get
      if last == 1 and now == 0:
        PULSES.value = PULSES.value == 32767 ? 0 : PULSES.value + 1
        if PULSES.value == 100: ulp.wake-main
      last = now

      VOLTAGE.value = SUPPLY.get
      is-low := VOLTAGE.value < MIN-VOLTAGE
      // Only report the change.
      if is-low and not was-low: ulp.wake-main
      was-low = is-low

      ulp.yield

  if program.error: print "The ULP program failed: $program.error"
  if esp32.wakeup-cause == esp32.WAKEUP-ULP: print "Woken by the ULP"
  print "Pulses: $PULSES.value, voltage: $VOLTAGE.value"

  ulp.enable-wakeup
  esp32.deep-sleep (Duration --h=1)
