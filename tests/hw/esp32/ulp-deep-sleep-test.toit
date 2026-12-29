// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that ULP programs run in deep sleep, wake the main processor, and that the
  main program attaches to them again.

Must be run on an ESP32 with a firmware that supports the ULP. Doesn't need any
  wiring. Nothing must drive the pins 4, 14, 15, 32, and 33.

The program is started again after each deep sleep.
*/

import esp32
import esp32.ulp
import expect show *
import gpio
import gpio.adc as gpio
import system.storage

import .test

PERIOD-MS ::= 5
// One edge needs two periods.
FIRST-LIMIT ::= 100
SECOND-LIMIT ::= 200
OVERFLOW-LIMIT ::= 250

EDGES ::= ulp.Shared 0
TICKS ::= ulp.Shared 0
LIMIT ::= ulp.Shared FIRST-LIMIT
UP ::= ulp.Shared 0
DOWN ::= ulp.Shared 0
// The program drives the pin and reads it back.
LOOP ::= gpio.Pin 4 --input --output
PULLED-UP ::= gpio.Pin 15 --input --pull-up
PULLED-DOWN ::= gpio.Pin 14 --input --pull-down

LEVEL ::= ulp.Shared -1
ADC ::= ulp.Adc 35
BUS ::= ulp.I2c --sda=32 --scl=33 --pull-up
ACKS ::= ulp.Shared 0
BYTES ::= ulp.Shared 0

STATE ::= storage.Bucket.open --ram "ulp-deep-sleep"

main:
  run-test: test

test:
  n := STATE.get "step" --if-absent=: 0
  print "STEP $n: wakeup=$esp32.wakeup-cause reset=$esp32.reset-reason"
  STATE["step"] = n + 1
  if n == 0:
    program := start
    expect program.is-running
    // Nearly nothing has been counted so far.
    expect EDGES.value < 10
    go-to-sleep
  else if n == 1:
    expect-woken-by-ulp
    program := start
    expect program.is-running
    expect-null program.error
    check-counters FIRST-LIMIT
    // The main processor can change variables of the running program.
    LIMIT.value = SECOND-LIMIT
    go-to-sleep
  else if n == 2:
    expect-woken-by-ulp
    program := start
    expect program.is-running
    check-counters SECOND-LIMIT
    program.stop
    expect-not program.is-running
    // The pins are still open and can be used without the ULP.
    LOOP.set 1
    expect-equals 1 LOOP.get
    LOOP.close
    (gpio.Pin 4 --input).close
    test-peripherals
    test-replace
    test-stop
    // The test can be run again.
    STATE.remove "step"

start -> ulp.Program:
  return ulp.spawn --period=(Duration --ms=PERIOD-MS)::
    level := 0
    last := 0
    while true:
      level = 1 - level
      LOOP.set level
      now := LOOP.get
      if last == 0 and now == 1:
        EDGES.value++
        if EDGES.value == LIMIT.value: ulp.wake-main
        // Fails with an overflow. The test stops the program earlier.
        if EDGES.value == OVERFLOW-LIMIT: EDGES.value = EDGES.value << 10
      last = now
      TICKS.value++
      UP.value += PULLED-UP.get
      DOWN.value += PULLED-DOWN.get
      ulp.yield

go-to-sleep:
  ulp.enable-wakeup
  // The ULP is supposed to wake the main processor after about a second.
  esp32.deep-sleep (Duration --s=30)

expect-woken-by-ulp:
  expect-equals esp32.RESET-DEEPSLEEP esp32.reset-reason
  expect-equals esp32.WAKEUP-ULP esp32.wakeup-cause

/** Checks the counters after a wakeup at the given $limit. */
check-counters limit/int:
  edges := EDGES.value
  ticks := TICKS.value
  up := UP.value
  down := DOWN.value
  print "  edges=$edges ticks=$ticks up=$up down=$down"
  // The program continues to count while the main processor boots.
  expect limit <= edges < OVERFLOW-LIMIT
  // There is one edge every two ticks. The counters are not read at the same
  // time.
  expect (ticks - 2 * edges).abs <= 4
  // The pull resistors stayed active during the deep sleep.
  expect (ticks - up).abs <= 4
  expect-equals 0 down

test-peripherals:
  adc := gpio.Adc 35
  adc.close
  program := ulp.spawn --period=(Duration --ms=10)::
    sum := 0
    8.repeat: sum += ADC.get >> 3
    LEVEL.value = sum
    // Nobody answers.
    ACKS.value += (BUS.start-write 0x48) ? 1 : 0
    BUS.stop
    100.repeat: BYTES.value = BUS.read
  while program.is-running: sleep --ms=1
  expect-null program.error
  expect 0 <= LEVEL.value <= 4095
  expect-equals 0 ACKS.value
  expect-equals 0xff BYTES.value
  // The ULP has the ADC until the program is stopped.
  expect-equals "ALREADY_IN_USE" (catch: gpio.Adc 34)
  program.stop
  adc = gpio.Adc 34
  adc.close

test-replace:
  // A program that has ended can be replaced by a different one.
  program := ulp.spawn --period=(Duration --ms=10):: TICKS.value++
  while program.is-running: sleep --ms=1
  expect-equals 1 TICKS.value
  program = ulp.spawn --period=(Duration --s=1)::
    while true: ulp.yield
  // A running one can't.
  expect-equals "ALREADY_IN_USE" (catch: ulp.spawn --period=(Duration --ms=10):: TICKS.value = 3)
  program.stop

test-stop:
  // The program never yields.
  program := ulp.spawn --period=(Duration --s=1)::
    while true: null
  sleep --ms=50
  expect program.is-running
  before := Time.monotonic-us
  ulp.stop
  elapsed-us := Time.monotonic-us - before
  print "  stopped an endless loop in $(elapsed-us)us"
  expect elapsed-us < 100_000
  expect-not program.is-running
