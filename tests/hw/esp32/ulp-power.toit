// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Helps to measure the current consumption of ULP programs in deep sleep.

This program can't check anything by itself. It needs an instrument that measures
  the current of the ESP32. Use a bare module, as the USB converter and the
  voltage regulator of a development board need more current than the ESP32.
  The measurement must not be done while the board is connected to USB.

Must be run on an ESP32 with a firmware that supports the ULP. Pins 27 and 34
  must not be connected. The program must be installed as container.

The program goes through the $MODES. It is awake for a second and then
  sleeps for $SLEEP. The long sleeps are separated by the current peaks
  of the boots, so the modes can be identified without the serial output: the
  first mode (without the ULP) is preceded by three boots in quick succession.
*/

import esp32
import esp32.ulp
import gpio
import system.storage

SLEEP ::= Duration --s=30

MODES ::= [
  "no ULP program",
  "counter, 5ms",
  "counter, 20ms",
  "counter, 100ms",
  "ADC, 8 samples every 100ms",
  "ADC, 8 samples every second",
  "always active",
]

PIN ::= gpio.Pin 27 --input --pull-up
ADC ::= ulp.Adc 34
COUNT ::= ulp.Shared 0
LEVEL ::= ulp.Shared 0

STATE ::= storage.Bucket.open --ram "ulp-power"

main:
  step := STATE.get "step" --if-absent=: 0
  STATE["step"] = (step + 1) % (MODES.size + 2)
  ulp.stop
  if step < 2:
    // Marks the beginning of a round.
    esp32.deep-sleep (Duration --ms=500)

  mode := step - 2
  print "$mode: $MODES[mode]"
  if mode == 1: start-counter --period=(Duration --ms=5)
  else if mode == 2: start-counter --period=(Duration --ms=20)
  else if mode == 3: start-counter --period=(Duration --ms=100)
  else if mode == 4: start-adc --period=(Duration --ms=100)
  else if mode == 5: start-adc --period=(Duration --s=1)
  else if mode == 6: start-endless
  sleep --ms=1_000
  esp32.deep-sleep SLEEP

/** The program of the documentation of the `esp32.ulp` library. */
start-counter --period/Duration:
  ulp.spawn --period=period::
    last := PIN.get
    while true:
      now := PIN.get
      if last == 1 and now == 0:
        COUNT.value++
        if COUNT.value == 100: ulp.wake-main
      last = now
      ulp.yield

start-adc --period/Duration:
  ulp.spawn --period=period::
    while true:
      sum := 0
      8.repeat: sum += ADC.get
      LEVEL.value = sum >> 3
      ulp.yield

start-endless:
  ulp.spawn --period=(Duration --s=1)::
    while true: null
