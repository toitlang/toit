// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that all operations of closed peripherals throw the same error.

Only uses pins that aren't connected to anything, except for the ADC, which only
  needs a pin that supports it.
*/

import expect show *
import gpio
import gpio.adc show Adc
import gpio.dac show Dac
import gpio.pwm show Pwm
import gpio.touch show Touch
import i2s
import pulse-counter
import rmt
import system
import uart

import .test
import .variants

PIN1 ::= Variant.CURRENT.unconnected-pin1
PIN2 ::= Variant.CURRENT.unconnected-pin2
PIN3 ::= Variant.CURRENT.unconnected-pin3

main:
  run-test: test

test:
  test-gpio
  test-adc
  if system.architecture == system.ARCHITECTURE-ESP32: test-dac
  test-touch
  test-pwm
  test-pulse-counter
  test-uart
  test-i2s
  test-rmt

expect-closed [block]:
  expect-throw "CLOSED" block

test-gpio:
  pin := gpio.Pin PIN1 --input
  pin.close
  expect-closed: pin.get
  expect-closed: pin.set 1
  expect-closed: pin.configure --input
  expect-closed: pin.set-open-drain true
  expect-closed: pin.set-pull --up
  expect-closed: pin.wait-for 1

test-adc:
  adc := Adc Variant.CURRENT.adc1-pin
  adc.close
  expect-closed: adc.get
  expect-closed: adc.get --samples=200
  expect-closed: adc.get --raw

test-dac:
  dac := Dac Variant.CURRENT.dac-out1-pin
  dac.close
  expect-closed: dac.set 1.0
  expect-closed: dac.cosine-wave --frequency=1_000

test-touch:
  touch := Touch Variant.CURRENT.touch-pin1
  touch.close
  expect-closed: touch.read --raw
  expect-closed: touch.get
  expect-closed: touch.threshold

test-pwm:
  pwm := Pwm --frequency=1_000
  channel1 := pwm.start PIN1
  channel2 := pwm.start PIN2
  channel1.close
  expect-closed: channel1.duty-factor
  expect-closed: channel1.set-duty-factor 0.5
  expect-equals 0.0 channel2.duty-factor
  // Also closes the other channel.
  pwm.close
  expect-closed: channel2.duty-factor
  expect-closed: channel2.set-duty-factor 0.5
  expect-closed: pwm.frequency
  expect-closed: pwm.frequency = 500
  expect-closed: pwm.start PIN1

test-pulse-counter:
  unit := pulse-counter.Unit PIN1
  unit.close
  expect-closed: unit.value
  expect-closed: unit.clear
  expect-closed: unit.start
  expect-closed: unit.stop

test-uart:
  port := uart.Port --tx=PIN1 --rx=PIN2 --baud-rate=9600
  port.close
  expect-closed: port.baud-rate
  expect-closed: port.baud-rate = 115200
  expect-closed: port.errors
  expect-closed: port.wait-for-break
  expect-null port.in.read

test-i2s:
  bus := i2s.Bus --master --tx=PIN1 --sck=PIN2 --ws=PIN3
  bus.close
  expect-closed: bus.configure --sample-rate=16_000 --bits-per-sample=16 --slots=i2s.Bus.SLOTS-STEREO-BOTH
  expect-closed: bus.errors
  expect-closed: bus.start
  expect-closed: bus.write #[0, 0, 0, 0]

test-rmt:
  in := rmt.In PIN1 --resolution=1_000_000
  in.close
  expect-closed: in.start-reading --max-ns=1_000
  expect-closed: in.read --max-ns=1_000
  expect-closed: in.reset

  out := rmt.Out PIN2 --resolution=1_000_000
  out.close
  expect-closed: out.write (rmt.Signals 2)
  expect-closed: out.apply-carrier 38_000 --duty-factor=0.5
  expect-closed: out.disable-carrier
  expect-closed: out.reset
