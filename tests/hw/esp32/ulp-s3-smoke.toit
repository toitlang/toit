// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Self-contained ESP32-S3 ULP-RISC-V hardware smoke test (no external wiring).

Uses ESP32-S3 RTC GPIOs 6, 7, and 8 (must be unconnected).
Run as a container (or via `jag container install`) so the program restarts
  after deep-sleep wakeup and completes both phases, printing "ALL-DONE".
*/

import esp32
import esp32.ulp
import expect show *
import gpio
import system.storage

RES ::= ulp.Shared 0
AUX ::= ulp.Shared 0
PRE-SET ::= ulp.Shared 10
STALE ::= ulp.Shared 77
OTHER ::= ulp.Shared 0

// Shared RTC GPIOs (no external wiring needed; matches unconnected S3 rig pins 6/7/8).
LOOP ::= gpio.Pin 6 --input --output
PULLED-UP ::= gpio.Pin 7 --input --pull-up
PULLED-DOWN ::= gpio.Pin 8 --input --pull-down
ADC ::= ulp.Adc 6
BUS ::= ulp.I2c --sda=7 --scl=8 --pull-up
COMMAND ::= ulp.Shared -1
SEEN-LOOP ::= ulp.Shared -1
SEEN-UP ::= ulp.Shared -1
SEEN-DOWN ::= ulp.Shared -1
ADC-MIN ::= ulp.Shared 32767
ADC-MAX ::= ulp.Shared 0
I2C-ACKS ::= ulp.Shared 0
I2C-BYTE ::= ulp.Shared 0

// Deep-sleep wakeup state.
SLEEP-TICKS ::= ulp.Shared 0
SLEEP-EDGES ::= ulp.Shared 0
STATE ::= storage.Bucket.open --ram "ulp-s3-smoke"

compute-helper a/int b/int -> int:
  x := (a + b) ^ 0x55
  y := min (max x -100) 1000
  return (y << 1) - (a >> 1)

yield-helper count/int -> int:
  sum := 0
  count.repeat: | i |
    sum += i + 1
    ulp.yield
  return sum

wait-ended program/ulp.Program --timeout-ms/int=2000 -> none:
  deadline := Time.monotonic-us + timeout-ms * 1000
  while program.is-running:
    if Time.monotonic-us > deadline: throw "TIMEOUT"
    sleep --ms=5

main:
  step := STATE.get "step" --if-absent=: 0
  print "STEP $step: target=$ulp.target_ mem=$ulp.available-memory wakeup=$esp32.wakeup-cause reset=$esp32.reset-reason"
  expect-equals ulp.TARGET-ESP32S3_ ulp.target_
  expect ulp.available-memory > 0

  if step == 0:
    ulp.stop
    test-compute
    test-errors
    test-shared-isolation
    test-yield-persistence
    test-adc
    test-i2c
    test-shared-gpio
    test-wait-us
    test-stop-infinite-loop
    print "PHASE-1-OK"
    STATE["step"] = 1
    start-deep-sleep-phase
  else:
    verify-deep-sleep-wakeup
    STATE.remove "step"
    print "ALL-DONE"

test-compute:
  print "  [1/9] compute"
  seed/int := 37
  flag/bool := true
  program := ulp.spawn --period=(Duration --ms=2)::
    acc := 0
    for i := 1; i <= 10; i++:
      acc += compute-helper (seed + i) (flag ? i : -i)
    RES.value = acc
    AUX.value = ulp.int16 --high=0xff --low=0x85
  wait-ended program
  expect-null program.error
  expected := 0
  for i := 1; i <= 10; i++:
    expected += compute-helper (seed + i) (flag ? i : -i)
  expect-equals expected RES.value
  expect-equals (ulp.int16 --high=0xff --low=0x85) AUX.value
  program.stop

test-errors:
  print "  [2/9] overflow + throw locations"
  program := ulp.spawn --period=(Duration --ms=2)::
    x := 30000
    RES.value = x + 10000
  wait-ended program
  err := program.error
  expect-not-null err
  expect (err.starts-with "OVERFLOW (")
  expect (err.contains "ulp-s3-smoke.toit:")
  program.stop

  program = ulp.spawn --period=(Duration --ms=2)::
    RES.value = 123
    throw "BOOM"
  wait-ended program
  expect-equals 123 RES.value
  err = program.error
  expect-not-null err
  expect (err.starts-with "THROWN (")
  expect (err.contains "ulp-s3-smoke.toit:")
  program.stop

test-shared-isolation:
  print "  [3/9] Shared pre-spawn write + stop/respawn isolation"
  // Pre-spawn write must be visible to the ULP on fresh load.
  PRE-SET.value = 4321
  program-a := ulp.spawn --period=(Duration --ms=2)::
    STALE.value = PRE-SET.value + 1
  wait-ended program-a
  expect-null program-a.error
  expect-equals 4322 STALE.value
  program-a.stop

  // After stop, STALE must detach cleanly and never corrupt a different program.
  program-b := ulp.spawn --period=(Duration --ms=5)::
    OTHER.value = 999
    while true:
      OTHER.value = OTHER.value
      ulp.yield
  sleep --ms=20
  expect-equals 999 OTHER.value
  // Writing to STALE (from stopped program-a) must NOT overwrite OTHER!
  STALE.value = -1234
  sleep --ms=20
  expect-equals 999 OTHER.value
  expect-equals -1234 STALE.value
  program-b.stop

test-yield-persistence:
  print "  [4/9] yield persistence"
  program := ulp.spawn --period=(Duration --ms=5)::
    local := 100
    RES.value = local + (yield-helper 4)
  wait-ended program
  expect-null program.error
  expect-equals 110 RES.value
  program.stop

test-adc:
  print "  [5/9] ADC with internal pull-up/pull-down (GPIO 6)"
  // Run before `LOOP` (GPIO 6) is opened so GPIO 6 is free for `ulp.Adc`.
  [true, false].do: | pull-up/bool |
    image := ulp.compile_::
      ADC-MIN.value = 32767
      ADC-MAX.value = 0
      16.repeat:
        v := ADC.get
        ADC-MIN.value = min v ADC-MIN.value
        ADC-MAX.value = max v ADC-MAX.value
        ulp.yield
    target-image := image.target_ ulp.target_
    ulp.stop_
    ulp.load_ target-image.bytes
    image.resources.do: it.configure_
    // Drive GPIO 6 high/low with internal pull resistor (matching ulp-adc-error-test).
    ulp.configure-pin_ 6 true false pull-up (not pull-up) false false
    ulp.start_ 2_000
    deadline := Time.monotonic-us + 2_000_000
    while (ulp.read_ (target-image.header-offset + ulp.HEADER-STATUS_)) == 0:
      if Time.monotonic-us > deadline: throw "TIMEOUT"
      sleep --ms=5
    min-val := ulp.from-uint16_ (ulp.read_ (target-image.slot-offset + 0))
    max-val := ulp.from-uint16_ (ulp.read_ (target-image.slot-offset + 1))
    print "    adc pull-up=$pull-up min=$min-val max=$max-val"
    if pull-up: expect min-val > 3800
    else: expect max-val < 300
    ulp.stop

test-i2c:
  print "  [6/9] I2C NACK/stop (GPIO 7/8 with pull-ups)"
  // Run before `PULLED-UP` / `PULLED-DOWN` (GPIO 7/8) are opened.
  program := ulp.spawn --period=(Duration --ms=5)::
    I2C-ACKS.value = (BUS.start-write 0x48) ? 1 : 0
    BUS.stop
    I2C-BYTE.value = BUS.read --last
    BUS.stop
  wait-ended program
  expect-null program.error
  expect-equals 0 I2C-ACKS.value
  expect-equals 0xff I2C-BYTE.value
  program.stop

test-shared-gpio:
  print "  [7/9] shared GPIO + RTCIO clock/pulls"
  LOOP.set 1
  program := ulp.spawn --period=(Duration --ms=2)::
    while true:
      if COMMAND.value >= 0:
        LOOP.set COMMAND.value
        COMMAND.value = -1
      SEEN-LOOP.value = LOOP.get
      SEEN-UP.value = PULLED-UP.get
      SEEN-DOWN.value = PULLED-DOWN.get
      ulp.yield
  sleep --ms=15
  expect-equals 1 SEEN-LOOP.value
  expect-equals 1 SEEN-UP.value
  expect-equals 0 SEEN-DOWN.value

  // Main CPU drives, ULP reads.
  [0, 1, 0].do:
    LOOP.set it
    sleep --ms=15
    expect-equals it SEEN-LOOP.value

  // ULP drives, main CPU reads.
  [1, 0, 1].do:
    COMMAND.value = it
    sleep --ms=15
    expect-equals -1 COMMAND.value
    expect-equals it LOOP.get

  program.stop
  // Digital GPIO works normally after stop.
  expect-equals 1 LOOP.get
  LOOP.set 0
  expect-equals 0 LOOP.get

test-wait-us:
  print "  [8/9] wait-us (rdcycle)"
  start-us := Time.monotonic-us
  program := ulp.spawn --period=(Duration --ms=2)::
    10.repeat: ulp.wait-us 5000
    RES.value = 55
  wait-ended program
  elapsed-ms := (Time.monotonic-us - start-us) / 1000
  expect-null program.error
  expect-equals 55 RES.value
  print "    wait-us 50ms took $(elapsed-ms)ms"
  expect elapsed-ms >= 35
  program.stop

test-stop-infinite-loop:
  print "  [9/9] stop on infinite loop"
  program := ulp.spawn --period=(Duration --ms=5)::
    RES.value = 1
    while true:
      RES.value = (RES.value + 1) & 0x3fff
  sleep --ms=20
  expect program.is-running
  ulp.stop
  expect-not program.is-running
  // Verify a fresh program still loads and runs cleanly right after stopping the loop.
  program = ulp.spawn --period=(Duration --ms=2)::
    RES.value = 777
  wait-ended program
  expect-null program.error
  expect-equals 777 RES.value
  program.stop

spawn-sleep-program -> ulp.Program:
  return ulp.spawn --period=(Duration --ms=10)::
    level := 0
    while true:
      level = 1 - level
      LOOP.set level
      if LOOP.get == 1:
        SLEEP-EDGES.value++
      SLEEP-TICKS.value++
      if SLEEP-TICKS.value == 25:
        ulp.wake-main
      ulp.yield

start-deep-sleep-phase:
  print "  [10/10] starting deep-sleep wakeup test"
  LOOP.set 0
  program := spawn-sleep-program
  expect program.is-running
  ulp.enable-wakeup
  esp32.deep-sleep (Duration --s=10)

verify-deep-sleep-wakeup:
  print "  [10/10] woke up from deep sleep"
  expect-equals esp32.WAKEUP-ULP esp32.wakeup-cause
  program := spawn-sleep-program
  expect program.is-running
  expect-null program.error
  print "    ticks=$SLEEP-TICKS.value edges=$SLEEP-EDGES.value"
  expect SLEEP-TICKS.value >= 25
  expect SLEEP-EDGES.value >= 12
  // Verify RTCIO clock survived deep sleep wakeup and still toggles!
  before := SLEEP-EDGES.value
  sleep --ms=50
  expect SLEEP-EDGES.value > before
  program.stop
  expect-not program.is-running
