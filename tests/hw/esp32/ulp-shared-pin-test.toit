// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that the main processor and the ULP can use the same pins.

Must be run on an ESP32 with a firmware that supports the ULP. Doesn't need any
  wiring. Nothing must drive the pins 4, 14, 15, 32, and 33.

The program is started again after each deep sleep.
*/

import esp32
import esp32.ulp
import expect show *
import gpio
import monitor
import system.storage

import .test

LOOP ::= gpio.Pin 4 --input --output
PULLED ::= gpio.Pin 15 --input --pull-up
DRAIN ::= gpio.Pin 14 --input --output --open-drain --pull-up --value=1

// The ULP sets the pins to the given values when it isn't -1.
COMMAND ::= ulp.Shared -1
SEEN-LOOP ::= ulp.Shared -1
SEEN-PULLED ::= ulp.Shared -1
SEEN-DRAIN ::= ulp.Shared -1
FIRST-LOOP ::= ulp.Shared -1
TICKS ::= ulp.Shared 0

STATE ::= storage.Bucket.open --ram "ulp-shared-pin"

start -> ulp.Program:
  return ulp.spawn --period=(Duration --ms=2)::
    FIRST-LOOP.value = LOOP.get
    while true:
      if COMMAND.value >= 0:
        LOOP.set COMMAND.value
        DRAIN.set COMMAND.value
        COMMAND.value = -1
      SEEN-LOOP.value = LOOP.get
      SEEN-PULLED.value = PULLED.get
      SEEN-DRAIN.value = DRAIN.get
      TICKS.value = (TICKS.value + 1) & 0xfff
      ulp.yield

/** Waits until the ULP has seen the latest changes. */
settle:
  sleep --ms=10

/** Lets the ULP set the pins. */
command value/int:
  COMMAND.value = value
  settle
  expect-equals -1 COMMAND.value

expect-in-use [block]:
  expect-equals "ALREADY_IN_USE" (catch block)

expect-running:
  before := TICKS.value
  settle
  expect-not-equals before TICKS.value

main:
  run-test: test

test:
  n := STATE.get "step" --if-absent=: 0
  print "STEP $n: wakeup=$esp32.wakeup-cause reset=$esp32.reset-reason"
  STATE["step"] = n + 1
  if n == 0:
    test-listener
    2.repeat: test-shared
    test-closed
    test-process
    go-to-sleep
  else if n == 1:
    test-after-sleep
    // The program ends during the deep sleep.
    test-ended
  else if n == 2:
    test-after-ended
    // The test can be run again.
    STATE.remove "step"

/** A pin can't be used by the ULP while a task waits for an edge. */
test-listener:
  print "  listener"
  LOOP.set 0
  waiting := monitor.Latch
  done := monitor.Latch
  task::
    waiting.set true
    LOOP.wait-for 1
    done.set true
  waiting.get
  settle
  expect-in-use: start
  // The failure doesn't have any effect on the pins.
  LOOP.set 1
  with-timeout --ms=500: done.get
  expect-equals 1 PULLED.get

test-shared:
  print "  shared"
  LOOP.set 1
  DRAIN.set 1
  program := start
  settle
  // The level didn't change.
  expect-equals 1 FIRST-LOOP.value
  expect-equals 1 LOOP.get
  expect-equals 1 PULLED.get
  expect-equals 1 SEEN-PULLED.value

  // The main processor sets the pins.
  [0, 1, 0, 1, 0].do:
    LOOP.set it
    DRAIN.set it
    expect-equals it LOOP.get
    expect-equals it DRAIN.get
    settle
    expect-equals it SEEN-LOOP.value
    expect-equals it SEEN-DRAIN.value

  // The ULP sets the pins.
  [1, 0, 1].do:
    command it
    expect-equals it LOOP.get
    expect-equals it DRAIN.get

  LOOP.wait-for 1
  expect-in-use: LOOP.wait-for 0
  expect-in-use: LOOP.configure --input
  expect-in-use: LOOP.set-open-drain true
  expect-in-use: PULLED.set-pull --down
  expect-in-use: gpio.Pin 4 --input
  expect-equals 1 PULLED.get
  expect program.is-running

  program.stop
  // The pins keep their level and configuration, and work without restriction.
  expect-equals 1 LOOP.get
  expect-equals 1 DRAIN.get
  expect-equals 1 PULLED.get
  LOOP.set 0
  DRAIN.set 0
  expect-equals 0 LOOP.get
  expect-equals 0 DRAIN.get
  // The wait needs an interrupt.
  task::
    sleep --ms=20
    LOOP.set 1
  with-timeout --ms=500: LOOP.wait-for 1
  PULLED.set-pull --down
  sleep --ms=1
  expect-equals 0 PULLED.get
  PULLED.set-pull --up
  sleep --ms=1
  expect-equals 1 PULLED.get

/** The ULP continues to use a pin that has been closed. */
test-closed:
  print "  closed"
  other := gpio.Pin 32 --input
  expect-in-use: ulp.spawn --period=(Duration --ms=5):: TICKS.value = BUS.read
  other.close

  program := ulp.spawn --period=(Duration --ms=2)::
    level := 0
    while true:
      CLOSED.set level
      TICKS.value += CLOSED.get
      level = 1 - level
      ulp.yield
  expect-running
  CLOSED.close
  expect-running
  // It can only be opened with the same configuration.
  expect-in-use: gpio.Pin 33 --input
  expect-in-use: gpio.Pin 33 --input --pull-up
  pin := gpio.Pin 33 --input --output
  expect-running
  seen := {}
  20.repeat:
    seen.add pin.get
    sleep --ms=1
  expect-equals 2 seen.size
  program.stop
  pin.set 1
  expect-equals 1 pin.get
  pin.close

  // The pins of a bus can't be shared.
  program = ulp.spawn --period=(Duration --ms=5)::
    while true:
      TICKS.value = BUS.read
      ulp.yield
  expect-in-use: gpio.Pin 32 --input
  program.stop
  (gpio.Pin 32 --input).close

CLOSED ::= gpio.Pin 33 --input --output
BUS ::= ulp.I2c --sda=32 --scl=33 --pull-up

/** The program and its pins survive the process that started it. */
test-process:
  print "  process"
  LOOP.close
  PULLED.close
  DRAIN.close
  spawn::
    start
    settle
    command 1
  sleep --ms=500
  // Pins can be opened as the other process has terminated.
  loop := gpio.Pin 4 --input --output
  pulled := gpio.Pin 15 --input --pull-up
  drain := gpio.Pin 14 --input --output --open-drain --pull-up
  expect-equals 1 loop.get
  expect-equals 1 pulled.get
  expect-equals 1 drain.get
  loop.close
  pulled.close
  drain.close
  // The next step continues with this program.

go-to-sleep:
  esp32.deep-sleep (Duration --ms=500)

test-after-sleep:
  print "  after sleep"
  // The ULP protects its pins, even though nobody has attached to it.
  expect-in-use: gpio.Pin 4 --input
  // Opening the pin (with a default value of 0) doesn't change its level.
  expect-equals 1 LOOP.get
  expect-equals 1 PULLED.get
  expect-equals 1 DRAIN.get
  program := start
  expect program.is-running
  expect-equals 1 SEEN-LOOP.value
  expect-running
  LOOP.set 0
  settle
  expect-equals 0 SEEN-LOOP.value
  command 1
  expect-equals 1 LOOP.get
  expect-in-use: PULLED.configure --input
  program.stop
  expect-equals 1 LOOP.get
  expect-equals 1 PULLED.get
  LOOP.set 0
  expect-equals 0 LOOP.get

start-ending -> ulp.Program:
  return ulp.spawn --period=(Duration --ms=2)::
    50.repeat: ulp.yield
    LOOP.set 1

test-ended:
  print "  ended"
  LOOP.set 0
  program := start-ending
  sleep --ms=200
  expect-not program.is-running
  expect-equals 1 LOOP.get
  LOOP.set 0
  expect-equals 0 LOOP.get
  program.stop
  start-ending
  go-to-sleep

test-after-ended:
  print "  after ended"
  program := start-ending
  expect-not program.is-running
  expect-null program.error
  LOOP.set 1
  expect-equals 1 LOOP.get
  LOOP.set 0
  expect-equals 0 LOOP.get
  expect-equals 1 PULLED.get
  program.stop
  LOOP.set 1
  expect-equals 1 LOOP.get
