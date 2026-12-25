// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the ADC of the ULP and the error handling, both in deep sleep.

Must be run on an ESP32 with a firmware that supports the ULP. Doesn't need any
  wiring. Nothing must drive pin 32. The levels are created with the internal
  pull resistors.

The program is started again after each deep sleep.
*/

import esp32
import esp32.ulp
import expect show *
import system.storage

import .test

SAMPLE-COUNT ::= 100

// The program that samples the ADC is started without $ulp.spawn. Its variables
// are read directly from the memory of the ULP, in the order of their first use.
SAMPLES ::= ulp.Shared 0
MIN ::= ulp.Shared 32767
MAX ::= ulp.Shared 0
SAMPLES-SLOT ::= ulp.HEADER-SIZE_
MIN-SLOT ::= ulp.HEADER-SIZE_ + 1
MAX-SLOT ::= ulp.HEADER-SIZE_ + 2
ADC ::= ulp.Adc 32

VALUE ::= ulp.Shared 20_000
STATE ::= storage.Bucket.open --ram "ulp-adc-error"

add-1000 x/int -> int:
  return x + 1000

main:
  run-test: test

test:
  n := STATE.get "step" --if-absent=: 0
  print "STEP $n: wakeup=$esp32.wakeup-cause reset=$esp32.reset-reason"
  STATE["step"] = n + 1
  if n == 0:
    // Both ends of the range.
    [true, false].do: | pull-up/bool |
      start-adc --pull-up=pull-up --period=(Duration --ms=1)
      while (ulp.read_ ulp.HEADER-STATUS_) == 0: sleep --ms=5
      check-samples --pull-up=pull-up
    // The same in deep sleep.
    start-adc --pull-up --period=(Duration --ms=20)
    go-to-sleep
  else if n == 1:
    expect-woken-by-ulp
    // The program wakes the main processor just before it ends.
    while ulp.is-running_: sleep --ms=5
    check-samples --pull-up
    ulp.stop
    program := start-failing
    expect program.is-running
    go-to-sleep
  else if n == 2:
    // An error also wakes the main processor.
    expect-woken-by-ulp
    check-failed start-failing
    esp32.deep-sleep (Duration --ms=100)
  else if n == 3:
    // The error is still available after another deep sleep.
    expect-equals esp32.WAKEUP-TIMER esp32.wakeup-cause
    program := start-failing
    check-failed program
    // The program starts from the beginning after it was stopped.
    program.stop
    program = start-failing
    expect program.is-running
    expect-null program.error
    program.stop
    // The test can be run again.
    STATE.remove "step"

go-to-sleep:
  ulp.enable-wakeup
  esp32.deep-sleep (Duration --s=30)

expect-woken-by-ulp:
  expect-equals esp32.RESET-DEEPSLEEP esp32.reset-reason
  expect-equals esp32.WAKEUP-ULP esp32.wakeup-cause

start-failing -> ulp.Program:
  return ulp.spawn --period=(Duration --ms=10)::
    while true:
      VALUE.value = add-1000 VALUE.value
      ulp.yield

check-failed program/ulp.Program:
  print "  value=$VALUE.value error=$program.error"
  expect-not program.is-running
  // The last addition that fits.
  expect-equals 32_000 VALUE.value
  error := program.error
  expect (error.starts-with "OVERFLOW (")
  expect (error.contains "ulp-adc-error-test.toit:")

start-adc --pull-up/bool --period/Duration:
  image := ulp.compile_::
    SAMPLES.value = 0
    SAMPLE-COUNT.repeat:
      v := ADC.get
      SAMPLES.value++
      MIN.value = min v MIN.value
      MAX.value = max v MAX.value
      ulp.yield
    ulp.wake-main
  ulp.stop_
  ulp.load_ image.bytes
  image.resources.do: it.configure_
  // Use the internal pull resistor to get a known voltage.
  ulp.configure-pin_ 32 true false pull-up (not pull-up) false false
  ulp.start_ period.in-us

check-samples --pull-up/bool:
  samples := ulp.read_ SAMPLES-SLOT
  minimum := ulp.read_ MIN-SLOT
  maximum := ulp.read_ MAX-SLOT
  print "  pull-up=$pull-up samples=$samples min=$minimum max=$maximum"
  expect-equals SAMPLE-COUNT samples
  if pull-up: expect minimum > 3900
  else: expect maximum < 200
