// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the I2C bus of the ULP with the I2C peripheral of another ESP32.

Board 1 must be an ESP32 with a firmware that supports the ULP. Its program is
  started again after each deep sleep.

The boards must be connected through the pins 13 and 27, which are pins of the
  ULP. On board 1 the pins are connected to pin 14 with resistors of 5kOhm and
  990Ohm. The ULP drives that pin high, and thus uses the resistors as external
  pull-ups.
*/

import esp32
import esp32.ulp
import expect show *
import gpio
import i2c
import system.storage

import .test

SDA ::= 27
SCL ::= 13
PULL-UP ::= 14

ADDRESS ::= 0x42
UNUSED-ADDRESS ::= 0x43

// Commands. The first byte of each write.
/** The next read returns the remaining bytes of this write. */
ECHO ::= 1
/** Reads return 0 until some time has passed. Then they return $ALARM. */
START-ALARM ::= 2

ALARM-DELAY-MS ::= 2_000
/** A negative value, so that the sign is tested as well. */
ALARM ::= -12345

// -----------------------------------------------------------------------------
// Board 1: The controller, which is the ULP.

BUS ::= ulp.I2c --sda=SDA --scl=SCL
PULL-UP-PIN ::= gpio.Pin PULL-UP --input --output --value=1

// The number of transfers that failed.
FAILURES ::= ulp.Shared 0
ROUNDS ::= ulp.Shared 0
UNUSED-ACKS ::= ulp.Shared 0
RESULT ::= ulp.Shared 0
READS ::= ulp.Shared 0

STATE ::= storage.Bucket.open --ram "ulp-i2c"

main-board1:
  run-test: test-board1

test-board1:
  n := STATE.get "step" --if-absent=: 0
  print "STEP $n: wakeup=$esp32.wakeup-cause reset=$esp32.reset-reason"
  STATE["step"] = n + 1
  if n == 0:
    test-echo
    program := start-alarm
    expect program.is-running
    ulp.enable-wakeup
    esp32.deep-sleep (Duration --s=30)
  else if n == 1:
    expect-equals esp32.WAKEUP-ULP esp32.wakeup-cause
    program := start-alarm
    print "  result=$RESULT.value reads=$READS.value failures=$FAILURES.value error=$program.error"
    expect-null program.error
    expect-equals ALARM RESULT.value
    // The ULP read the value while the main processor was sleeping.
    expect READS.value > 10
    expect-equals 0 FAILURES.value
    program.stop
    // The test can be run again.
    STATE.remove "step"

/** Writes two bytes and returns whether the device echoes them. */
echo high/int low/int -> bool:
  ok := BUS.start-write ADDRESS
  if not BUS.write ECHO: ok = false
  if not BUS.write high: ok = false
  if not BUS.write low: ok = false
  BUS.stop
  // Give the device some time to prepare the response.
  5.repeat: ulp.yield
  if not BUS.start-read ADDRESS: ok = false
  received-high := BUS.read
  received-low := BUS.read --last
  BUS.stop
  return ok and received-high == high and received-low == low

test-echo:
  program := ulp.spawn --period=(Duration --ms=10)::
    PULL-UP-PIN.set 1
    // Wait for the device.
    is-present := false
    while not is-present:
      is-present = BUS.start-write ADDRESS
      BUS.stop
      ulp.yield
    // Walk a bit through both bytes, and also send the inverted values.
    bit := 1
    8.repeat:
      if not echo bit 0xff - bit: FAILURES.value++
      if not echo 0xff - bit bit: FAILURES.value++
      ROUNDS.value += 2
      bit += bit
    if not echo 0 0: FAILURES.value++
    if not echo 0xff 0xff: FAILURES.value++
    ROUNDS.value += 2
    if BUS.start-write UNUSED-ADDRESS: UNUSED-ACKS.value++
    BUS.stop
  with-timeout --ms=20_000:
    while program.is-running: sleep --ms=10
  print "  rounds=$ROUNDS.value failures=$FAILURES.value unused=$UNUSED-ACKS.value error=$program.error"
  expect-null program.error
  expect-equals 18 ROUNDS.value
  expect-equals 0 FAILURES.value
  expect-equals 0 UNUSED-ACKS.value
  program.stop

start-alarm -> ulp.Program:
  return ulp.spawn --period=(Duration --ms=50)::
    PULL-UP-PIN.set 1
    if not BUS.start-write ADDRESS: FAILURES.value++
    if not BUS.write START-ALARM: FAILURES.value++
    BUS.stop
    ulp.yield
    while RESULT.value != ALARM:
      if not BUS.start-read ADDRESS: FAILURES.value++
      high := BUS.read
      low := BUS.read --last
      BUS.stop
      RESULT.value = ulp.int16 --high=high --low=low
      READS.value++
      ulp.yield
    ulp.wake-main

// -----------------------------------------------------------------------------
// Board 2: The device.

main-board2:
  run-test --background: test-board2

test-board2:
  target := i2c.Target
      --sda=SDA
      --scl=SCL
      --address=ADDRESS
      --default-response=#[0, 0]
      --pull-up
  while true:
    command := target.read
    if command.size == 0: continue
    if command[0] == ECHO:
      target.write command[1..]
    else if command[0] == START-ALARM:
      sleep --ms=ALARM-DELAY-MS
      target.write #[(ALARM >> 8) & 0xff, ALARM & 0xff]
