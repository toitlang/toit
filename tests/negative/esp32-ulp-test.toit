// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import esp32.ulp
import gpio

A ::= ulp.Shared 0
OUTPUT ::= gpio.Pin 4 --output
INPUT ::= gpio.Pin 4 --input
BAD-PIN ::= gpio.Pin 99 --input
BAD-OUTPUT ::= gpio.Pin 34 --output
BAD-ADC ::= ulp.Adc 25
BAD-BUS ::= ulp.I2c --sda=34 --scl=33
ESP32-ONLY-PIN ::= gpio.Pin 27 --input
RV-ONLY-PIN ::= gpio.Pin 5 --input
DUP-PIN-1 ::= gpio.Pin 2 --input
DUP-PIN-2 ::= gpio.Pin 2 --output
DUP-BUS ::= ulp.I2c --sda=2 --scl=4
LINUX-PIN ::= gpio.Pin.linux 2 --path="/dev/gpiochip0" --input
COMPUTED-PIN ::= gpio.Pin (compute) --input
COMPUTED-PULL ::= gpio.Pin 27 --input --pull-up=(compute == 27)
BAD-PULL ::= gpio.Pin 36 --input --pull-up
NO-DIRECTION ::= gpio.Pin 26
MUTABLE-PIN := gpio.Pin 26 --input
VIRTUAL ::= gpio.VirtualPin:: null
MUTABLE-SHARED := ulp.Shared 0

mutable-global := 0
constant ::= 100_000
text ::= "foo"

compute -> int: return 27

untyped x: return x
no-return-type x/int: return x
optional x/int=3 -> int: return x
with-block [block] -> none: block.call
with-string x/string -> none:
recursive x/int -> int:
  if x == 0: return 0
  return indirect x - 1
indirect x/int -> int: return recursive x

class SomeClass:
  field := 0

main:
  // The code must be given as literal.
  code := :: A.value = 1
  ulp.spawn code --period=(Duration --ms=1)
  ulp.spawn --period=(Duration --ms=1):: | x | A.value = x

  // Values.
  ulp.compile_:: A.value = 32768
  ulp.compile_:: A.value = constant
  ulp.compile_:: x := "foo"
  ulp.compile_:: x := text
  ulp.compile_:: x := []
  ulp.compile_:: x := SomeClass
  ulp.compile_:: x := null
  ulp.compile_:: x := A
  ulp.compile_::
    x/float := 0.0
  ulp.compile_::
    x/any := 0
    x = true

  // Operators.
  ulp.compile_:: A.value = A.value * 2
  ulp.compile_:: A.value = A.value / 2
  ulp.compile_:: A.value = 1 << A.value
  ulp.compile_:: A.value = A.value << 16
  ulp.compile_:: A.value = A.value.sign
  ulp.compile_:: if A.value is int: A.value = 1

  // Globals and captured variables.
  ulp.compile_:: A.value = mutable-global
  ulp.compile_:: mutable-global = 3
  MUTABLE-PIN = NO-DIRECTION
  ulp.compile_:: MUTABLE-SHARED.value = 3
  changed := 0
  changed++
  ulp.compile_:: A.value = changed
  captured := 0
  ulp.compile_:: captured = 5
  untyped-capture := :: | x | ulp.compile_:: A.value = x
  untyped-capture.call 1
  bad-capture/string := "foo"
  ulp.compile_:: x := bad-capture

  // Calls.
  ulp.compile_:: print "foo"
  ulp.compile_:: sleep --ms=10
  ulp.compile_:: A.value = untyped 5
  ulp.compile_:: A.value = no-return-type 5
  ulp.compile_:: A.value = optional
  ulp.compile_:: with-block: A.value = 1
  ulp.compile_:: with-string "foo"
  ulp.compile_:: A.value = recursive 3
  ulp.compile_:: ulp.enable-wakeup
  ulp.compile_:: ulp.wait-us A.value
  ulp.compile_:: throw A.value
  ulp.compile_::
    try: A.value = 1
    finally: A.value = 2
  ulp.compile_:: catch: A.value = 1

  // Hardware.
  ulp.compile_:: A.value = OUTPUT.get
  ulp.compile_:: INPUT.set 1
  ulp.compile_:: A.value = INPUT.num
  ulp.compile_:: A.value = BAD-PIN.get
  ulp.compile_:: BAD-OUTPUT.set 1
  ulp.compile_:: A.value = BAD-ADC.get
  ulp.compile_:: BAD-BUS.stop
  ulp.compile_:: A.value = COMPUTED-PIN.get
  ulp.compile_:: A.value = COMPUTED-PULL.get
  ulp.compile_:: A.value = BAD-PULL.get
  ulp.compile_:: A.value = NO-DIRECTION.get
  ulp.compile_:: A.value = MUTABLE-PIN.get
  ulp.compile_:: VIRTUAL.set 1
  ulp.compile_:: INPUT.wait-for 1
  ulp.compile_:: OUTPUT.configure --input
  ulp.compile_:: INPUT.set-pull --up
  ulp.compile_:: INPUT.close
  ulp.compile_:: A.value = ESP32-ONLY-PIN.get + RV-ONLY-PIN.get
  ulp.compile_:: DUP-PIN-2.set DUP-PIN-1.get
  ulp.compile_::
    A.value = DUP-PIN-1.get
    DUP-BUS.stop
  ulp.compile_:: A.value = LINUX-PIN.get

  // Too big.
  ulp.compile_::
    50.repeat:
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
      A.value = (A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)
