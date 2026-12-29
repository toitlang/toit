// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the compiler for the ULP coprocessor across all supported targets:
  ESP32 (ULP-FSM), ESP32-S2 (ULP-RISC-V), ESP32-S3 (ULP-RISC-V), and
  ESP32-C6 (LP-Core).

The generated code is executed by simulators. The results are compared to the
  results of the same functions when they are executed by the normal virtual
  machine.
*/

import esp32.ulp
import gpio
import expect show *

import .esp32-ulp-simulator
import .esp32-ulp-riscv-simulator

A ::= ulp.Shared 0
B ::= ulp.Shared 0
OUT ::= ulp.Shared 0
LOG ::= ulp.Shared 0

ALL-TARGETS ::= [
  ulp.TARGET-ESP32_,
  ulp.TARGET-ESP32S2_,
  ulp.TARGET-ESP32S3_,
  ulp.TARGET-ESP32C6_,
]

RISCV-TARGETS ::= [
  ulp.TARGET-ESP32S2_,
  ulp.TARGET-ESP32S3_,
  ulp.TARGET-ESP32C6_,
]

INT16-VALUES ::= [
  0, 1, 2, 3, 7, 100, 255, 256, 16383, 16384, 32766, 32767,
  -1, -2, -3, -7, -100, -255, -256, -257, -16384, -16385, -32767, -32768,
]

create-simulator image/ulp.Image_ --target/int=ulp.TARGET-ESP32_:
  bytes := image.target-bytes_ target
  expect-not-null bytes
  if target == ulp.TARGET-ESP32_:
    return Simulator bytes
  return RiscvSimulator bytes --target=target

main:
  ALL-TARGETS.do: | target |
    machine-factory = :: | image/ulp.Image_ | create-simulator image --target=target
    test-compute
    test-evaluation-order --target=target
    test-yield --target=target
    test-captured --target=target
    test-errors --target=target
    test-wake --target=target
    test-wait-us --target=target
  test-pins
  test-pins-riscv
  test-pin-constructors
  test-adc
  test-adc-riscv
  test-i2c
  test-i2c-riscv
  test-s2-s3-timer-prescaler
  test-c6-pmu-modem-no-wake
  test-target-compatibility
  test-host-behavior

/** All tests that only need $check-binary. */
test-compute:
  test-binary-operations
  test-unary-operations
  test-comparisons
  test-control-flow
  test-functions

/** Returns the index of the slot that is used for the $variable. */
slot-index image/ulp.Image_ variable/ulp.Shared -> int:
  return (image.resources.filter: it is ulp.Shared).index-of variable

/**
Creates the machine that runs the programs of $check-binary.

This is replaced when the tests run on real hardware.
*/
machine-factory/Lambda := :: | image/ulp.Image_ | Simulator image.bytes

/** The values that are used by $check-binary. */
values := INT16-VALUES

fits value/int -> bool: return -32768 <= value <= 32767

/** Runs the $image, which must use $A, $B, and $OUT, for all combinations of values. */
check-binary image/ulp.Image_ [expected] -> none:
  slot-a := slot-index image A
  slot-b := slot-index image B
  slot-out := slot-index image OUT
  expect (slot-a >= 0 and slot-b >= 0 and slot-out >= 0)
  values.do: | a |
    values.do: | b |
      machine := machine-factory.call image
      machine.set-slot slot-a a
      machine.set-slot slot-b b
      machine.tick
      wanted := expected.call a b
      if wanted is bool: wanted = wanted ? 1 : 0
      status := (fits wanted) ? 1 : 2
      if machine.status != status or (status == 1 and (machine.slot slot-out) != wanted):
        print "a=$a b=$b wanted=$wanted got=$(machine.slot slot-out) status=$machine.status"
      expect-equals status machine.status
      if status == 1: expect-equals wanted (machine.slot slot-out)
      if machine is Simulator or machine is RiscvSimulator:
        check-end machine --is-error=(status != 1)

/** Checks that the program doesn't run anymore. */
check-end simulator --is-error/bool -> none:
  if is-error:
    // The main processor must be notified.
    expect simulator.is-timer-enabled
    simulator.is-main-sleeping = true
    simulator.tick
    expect-equals 1 simulator.wake-count
  expect-not simulator.is-timer-enabled

test-binary-operations:
  check-binary (ulp.compile_:: OUT.value = A.value + B.value): | a b | a + b
  check-binary (ulp.compile_:: OUT.value = A.value - B.value): | a b | a - b
  check-binary (ulp.compile_:: OUT.value = A.value & B.value): | a b | a & b
  check-binary (ulp.compile_:: OUT.value = A.value | B.value): | a b | a | b
  check-binary (ulp.compile_:: OUT.value = A.value ^ B.value): | a b | a ^ b
  check-binary (ulp.compile_:: OUT.value = min A.value B.value): | a b | min a b
  check-binary (ulp.compile_:: OUT.value = max A.value B.value): | a b | max a b
  // Operands that aren't simple.
  check-binary (ulp.compile_:: OUT.value = (A.value ^ 1) + (B.value ^ 1)): | a b | (a ^ 1) + (b ^ 1)
  check-binary (ulp.compile_:: OUT.value = (A.value ^ 1) - (B.value ^ 1)): | a b | (a ^ 1) - (b ^ 1)
  check-binary (ulp.compile_:: OUT.value = ulp.int16 --high=A.value --low=B.value): | a b |
    ulp.int16 --high=a --low=b

test-unary-operations:
  check-binary (ulp.compile_:: OUT.value = -A.value + (B.value & 0)): | a b | -a
  check-binary (ulp.compile_:: OUT.value = ~A.value + (B.value & 0)): | a b | ~a
  check-binary (ulp.compile_:: OUT.value = A.value.abs + (B.value & 0)): | a b | a.abs
  check-binary (ulp.compile_:: OUT.value = (A.value << 0) + (B.value & 0)): | a b | a
  check-binary (ulp.compile_:: OUT.value = (A.value << 1) + (B.value & 0)): | a b | a << 1
  check-binary (ulp.compile_:: OUT.value = (A.value << 7) + (B.value & 0)): | a b | a << 7
  check-binary (ulp.compile_:: OUT.value = (A.value << 15) + (B.value & 0)): | a b | a << 15
  check-binary (ulp.compile_:: OUT.value = (A.value >> 1) + (B.value & 0)): | a b | a >> 1
  check-binary (ulp.compile_:: OUT.value = (A.value >> 8) + (B.value & 0)): | a b | a >> 8
  check-binary (ulp.compile_:: OUT.value = (A.value >> 15) + (B.value & 0)): | a b | a >> 15
  check-binary (ulp.compile_:: OUT.value = (A.value >>> 3) + (B.value & 0)): | a b | a >>> 3
  check-binary (ulp.compile_:: OUT.value = A.value + 1000 + (B.value & 0)): | a b | a + 1000
  check-binary (ulp.compile_:: OUT.value = A.value - 32767 + (B.value & 0)): | a b | a - 32767

to-int value/bool -> int:
  return value ? 1 : 0

test-comparisons:
  check-binary (ulp.compile_:: OUT.value = to-int A.value == B.value): | a b | a == b
  check-binary (ulp.compile_:: OUT.value = to-int A.value != B.value): | a b | a != b
  check-binary (ulp.compile_:: OUT.value = to-int A.value < B.value): | a b | a < b
  check-binary (ulp.compile_:: OUT.value = to-int A.value <= B.value): | a b | a <= b
  check-binary (ulp.compile_:: OUT.value = to-int A.value > B.value): | a b | a > b
  check-binary (ulp.compile_:: OUT.value = to-int A.value >= B.value): | a b | a >= b
  // Comparisons to constants.
  check-binary (ulp.compile_:: OUT.value = to-int A.value + (B.value & 0) == 0): | a b | a == 0
  check-binary (ulp.compile_:: OUT.value = to-int A.value + (B.value & 0) == -1): | a b | a == -1
  check-binary (ulp.compile_:: OUT.value = to-int A.value + (B.value & 0) < 0): | a b | a < 0
  check-binary (ulp.compile_:: OUT.value = to-int A.value + (B.value & 0) < -32768): | a b | false
  check-binary (ulp.compile_:: OUT.value = to-int A.value + (B.value & 0) <= -1): | a b | a <= -1
  check-binary (ulp.compile_:: OUT.value = to-int A.value + (B.value & 0) <= 32767): | a b | true
  check-binary (ulp.compile_:: OUT.value = to-int A.value + (B.value & 0) > 100): | a b | a > 100
  check-binary (ulp.compile_:: OUT.value = to-int A.value + (B.value & 0) > 32767): | a b | false
  check-binary (ulp.compile_:: OUT.value = to-int A.value + (B.value & 0) >= 256): | a b | a >= 256
  check-binary (ulp.compile_:: OUT.value = to-int A.value + (B.value & 0) >= -32768): | a b | true
  // Logical operators.
  check-binary (ulp.compile_:: OUT.value = to-int (A.value < B.value and A.value > 0)): | a b |
    a < b and a > 0
  check-binary (ulp.compile_:: OUT.value = to-int (A.value < B.value or A.value > 0)): | a b |
    a < b or a > 0
  check-binary (ulp.compile_:: OUT.value = to-int (not (A.value < B.value or not A.value > 0))): | a b |
    not (a < b or not a > 0)
  check-binary (ulp.compile_:: OUT.value = to-int -5 <= A.value + (B.value & 0) < 200): | a b |
    -5 <= a < 200

// These functions are executed by the simulator and the normal virtual machine.

collatz-like x/int y/int -> int:
  x = x & 0xff
  y = y & 0x1f
  steps := 0
  while x != 1 and steps < y:
    if x & 1 == 0: x >>= 1
    else: x = x + (x >> 1) + 1
    steps++
  return x + steps

loops x/int y/int -> int:
  sum := 0
  (x & 0xf).repeat: | i |
    if i == 3: continue.repeat
    for j := 0; j < (y & 0x7); j++:
      if j == 5: break
      if j == i: continue
      sum += i + j
    if sum > 500: return -sum
  return sum

nested-return x/int y/int -> int:
  3.repeat: | i |
    4.repeat: | j |
      if i + j == (x & 7): return i - j
  if y < 0: return y
  return 100

early x/int y/int -> int:
  if x < 0:
    if y < 0: return 1
    return 2
  else if x == 0:
    return 3
  z := x < y ? (min x 10) : (max (y & 0xff) 20)
  z = z + (x == y ? 1 : 2)
  return z

assignments x/int y/int -> int:
  a := x & 0xff
  b := y & 0xff
  c := a + b
  a = b + 1
  b++
  b--
  a += c
  a -= 3
  a |= 0x10
  a ^= 0x55
  a &= 0x7ff
  a <<= 2
  a >>= 1
  d/int := ?
  if a > 100: d = 1
  else: d = 2
  e/bool := a > b
  if e: d += 10
  return a + d

test-control-flow:
  check-binary (ulp.compile_:: OUT.value = collatz-like A.value B.value): | a b | collatz-like a b
  check-binary (ulp.compile_:: OUT.value = loops A.value B.value): | a b | loops a b
  check-binary (ulp.compile_:: OUT.value = nested-return A.value B.value): | a b | nested-return a b
  check-binary (ulp.compile_:: OUT.value = early A.value B.value): | a b | early a b
  check-binary (ulp.compile_:: OUT.value = assignments A.value B.value): | a b | assignments a b

subtract x/int y/int -> int: return x - y

named --first/int second/int --is-negated/bool -> int:
  return is-negated ? -(first - second) : first - second

nested-calls x/int y/int -> int:
  x &= 0xff
  y &= 0xff
  return subtract (subtract x y) (subtract y (subtract x 3))

multiply x/int y/int -> int:
  x &= 0xf
  y &= 0xff
  result := 0
  while x != 0:
    if x & 1 == 1: result += y
    x >>= 1
    y <<= 1
  return result

test-functions:
  check-binary (ulp.compile_:: OUT.value = subtract A.value B.value): | a b | a - b
  check-binary (ulp.compile_:: OUT.value = nested-calls A.value B.value): | a b | nested-calls a b
  check-binary (ulp.compile_:: OUT.value = multiply A.value B.value): | a b | multiply a b
  check-binary (ulp.compile_:: OUT.value = named (B.value & 0xff) --first=(A.value & 0xff) --is-negated):
    | a b |
    named (b & 0xff) --first=(a & 0xff) --is-negated

test-evaluation-order --target/int=ulp.TARGET-ESP32_:
  // The arguments are evaluated in the order in which they are written.
  image := ulp.compile_::
    LOG.value = 0
    OUT.value = named (next-log 1) --is-negated=false --first=(next-log 2)
  simulator := create-simulator image --target=target
  simulator.tick
  LOG.value = 0
  expected := named (next-log 1) --is-negated=false --first=(next-log 2)
  expect-equals LOG.value (simulator.slot (slot-index image LOG))
  expect-equals expected (simulator.slot (slot-index image OUT))

next-log x/int -> int:
  LOG.value = (LOG.value << 2) + x
  return LOG.value

wait-ticks count/int -> none:
  count.repeat: ulp.yield

test-yield --target/int=ulp.TARGET-ESP32_:
  image := ulp.compile_::
    i := 10
    while true:
      OUT.value = i
      i++
      wait-ticks 3
  simulator := create-simulator image --target=target
  10.repeat: | i |
    3.repeat:
      simulator.tick
      expect-equals (10 + i) (simulator.slot 0)
      expect-equals 0 simulator.status

  // A program that ends.
  image = ulp.compile_::
    3.repeat:
      OUT.value = it
      ulp.yield
  simulator = create-simulator image --target=target
  3.repeat:
    simulator.tick
    expect-equals it (simulator.slot 0)
    expect simulator.is-timer-enabled
  simulator.tick
  expect-equals 1 simulator.status
  expect-not simulator.is-timer-enabled

  // A program that ends early.
  image = ulp.compile_::
    while true:
      if OUT.value == 1: break
      OUT.value++
  simulator = create-simulator image --target=target
  simulator.tick
  expect-equals 1 (simulator.slot 0)
  expect-equals 1 simulator.status

test-captured --target/int=ulp.TARGET-ESP32_:
  [-32768, -1, 0, 5, 32767].do: | x/int |
    [true, false].do: | flag/bool |
      y := x
      image := ulp.compile_::
        OUT.value = flag ? y : ~y
      simulator := create-simulator image --target=target
      simulator.tick
      expect-equals (flag ? x : ~x) (simulator.slot 0)
  // The type of this variable isn't `bool`, but `True`.
  yes := true
  image := ulp.compile_:: OUT.value = to-int yes
  simulator := create-simulator image --target=target
  simulator.tick
  expect-equals 1 (simulator.slot 0)

  // Loop variables are copied, too.
  for i := 0; i < 3; i++:
    image = ulp.compile_:: OUT.value = i
    simulator = create-simulator image --target=target
    simulator.tick
    expect-equals i (simulator.slot 0)

  // The program is started inside of a different lambda.
  outer := 499
  compiler := ::
    inner/int := it
    3.repeat: | x/int |
      image = ulp.compile_:: OUT.value = outer + inner + x
    image
  image = compiler.call 10
  simulator = create-simulator image --target=target
  simulator.tick
  expect-equals 511 (simulator.slot 0)

  // Constant folding handles division by -1 (except INT64_MIN / -1).
  image = ulp.compile_:: OUT.value = DIV-NEG-ONE
  simulator = create-simulator image --target=target
  simulator.tick
  expect-equals 42 (simulator.slot 0)

  // Capturing `is`-checks infers `bool`, while `as`-casts infer the target type.
  [123, "hello"].do: | some-any |
    is-int := some-any is int
    is-str := some-any is string
    image = ulp.compile_::
      OUT.value = (is-int ? 10 : 0) + (is-str ? 20 : 0)
    simulator = create-simulator image --target=target
    simulator.tick
    expect-equals (some-any is int ? 10 : 20) (simulator.slot 0)

  any-val/any := 77
  as-int := any-val as int
  image = ulp.compile_:: OUT.value = as-int + 1
  simulator = create-simulator image --target=target
  simulator.tick
  expect-equals 78 (simulator.slot 0)

  too-big := 32768
  expect-throw "OUT_OF_RANGE": ulp.compile_:: OUT.value = too-big

  // The variables of the closure and the values of the globals are independent.
  image = ulp.compile_:: OUT.value = LIMIT + ALIAS.value
  simulator = create-simulator image --target=target
  // `ALIAS` is just a different name for `A`.
  simulator.set-slot (slot-index image A) 3
  simulator.tick
  expect-equals 1003 (simulator.slot (slot-index image OUT))

LIMIT ::= 10 * 100
DIV-NEG-ONE ::= -42 / -1
ALIAS ::= A

throwing x/int -> none:
  if x > 3: throw "TOO_BIG"

test-errors --target/int=ulp.TARGET-ESP32_:
  image := ulp.compile_::
    while true:
      A.value += 10000
      ulp.yield
  simulator := create-simulator image --target=target
  3.repeat:
    simulator.tick
    expect-equals 0 simulator.status
  simulator.tick
  expect-equals 2 simulator.status
  // The value isn't changed.
  expect-equals 30000 (simulator.slot 0)
  location := image.location-for_ simulator.error-position --target=target
  expect (location.contains "esp32-ulp-test.toit:")

  image = ulp.compile_::
    10.repeat:
      A.value = it
      throwing it
  simulator = create-simulator image --target=target
  simulator.tick
  expect-equals 3 simulator.status
  expect-equals 4 (simulator.slot 0)
  location = image.location-for_ simulator.error-position --target=target
  expect (location.contains "esp32-ulp-test.toit:")
  expect-equals "unknown location" (image.location-for_ 0 --target=target)

  // Errors must also be detected for operations with constants.
  image = ulp.compile_:: A.value = A.value >>> 1
  simulator = create-simulator image --target=target
  simulator.set-slot 0 -1
  simulator.tick
  expect-equals 2 simulator.status

test-wake --target/int=ulp.TARGET-ESP32_:
  image := ulp.compile_::
    while true:
      A.value++
      if A.value == 3: ulp.wake-main
      ulp.yield
  // The main processor is asleep.
  simulator := create-simulator image --target=target
  simulator.is-main-sleeping = true
  2.repeat: simulator.tick
  expect-equals 0 simulator.wake-count
  simulator.tick
  expect-equals 1 simulator.wake-count
  5.repeat: simulator.tick
  expect-equals 1 simulator.wake-count

  // The main processor is awake when the request is made.
  simulator = create-simulator image --target=target
  5.repeat: simulator.tick
  expect-equals 0 simulator.wake-count
  simulator.is-main-sleeping = true
  simulator.tick
  expect-equals 1 simulator.wake-count
  simulator.is-main-sleeping = true
  simulator.tick
  expect-equals 1 simulator.wake-count

test-wait-us --target/int=ulp.TARGET-ESP32_:
  image := ulp.compile_::
    ulp.wait-us 50
    A.value = 42
  simulator := create-simulator image --target=target
  simulator.tick
  expect-equals 1 simulator.status
  expect-equals 42 (simulator.slot 0)
  if simulator is RiscvSimulator:
    // Hardware cycle-counter delay: 50us is 425 cycles on S2, 875 on S3, 800 on C6.
    min-cycles := target == ulp.TARGET-ESP32S2_ ? 425 : (target == ulp.TARGET-ESP32S3_ ? 875 : 800)
    expect (simulator as RiscvSimulator).instruction-count >= min-cycles

INPUT-NUM ::= 27
HAS-PULL-UP ::= true
INPUT ::= gpio.Pin INPUT-NUM --pull-up=HAS-PULL-UP --input
OUTPUT ::= gpio.Pin 4 --output

test-pins:
  image := ulp.compile_::
    last := INPUT.get
    while true:
      now := INPUT.get
      if last == 1 and now == 0:
        A.value++
        OUTPUT.set 1
      else:
        OUTPUT.set now - 1 - (now - 1)
      last = now
      ulp.yield
  expect-equals 3 image.resources.size
  level := 1
  simulator := Simulator image.bytes
  simulator.read-pin = :: | index |
    expect-equals 17 index
    level
  [1, 1, 0, 0, 1, 0, 1, 1, 0].do:
    was := level
    level = it
    simulator.tick
    expect-equals (was == 1 and it == 0 ? 1 : 0) simulator.outputs[10]
  expect-equals 3 (simulator.slot 0)

RV-INPUT ::= gpio.Pin 5 --pull-up --input
RV-OUTPUT ::= gpio.Pin 2 --output

test-pins-riscv:
  image := ulp.compile_::
    last := RV-INPUT.get
    while true:
      now := RV-INPUT.get
      if last == 1 and now == 0:
        A.value++
        RV-OUTPUT.set 1
      else:
        RV-OUTPUT.set now - 1 - (now - 1)
      last = now
      ulp.yield
  expect-not (image.has-target_ ulp.TARGET-ESP32_)
  RISCV-TARGETS.do: | target |
    expect (image.has-target_ target)
    level := 1
    simulator := create-simulator image --target=target
    // Return 1 on every other pin to verify exact bit extraction for pin 5.
    simulator.read-pin = :: | index | index == 5 ? level : 1
    [1, 1, 0, 0, 1, 0, 1, 1, 0].do:
      was := level
      level = it
      simulator.tick
      expect-equals (was == 1 and it == 0 ? 1 : 0) simulator.outputs[2]
    expect-equals 3 (simulator.slot 0)

OPEN-DRAIN/gpio.Pin ::= gpio.Pin 32 --input --output --open-drain --value=1
NAMED-IN ::= gpio.Pin.in 39
NAMED-IN-PULLED ::= gpio.Pin.in 25 --pull-down
NAMED-OUT ::= gpio.Pin.out 2

test-pin-constructors:
  image := ulp.compile_::
    OPEN-DRAIN.set NAMED-IN.get
    NAMED-OUT.set NAMED-IN-PULLED.get
    A.value = OPEN-DRAIN.get
  descriptions := []
  image.resources.do: if it is not ulp.Shared: descriptions.add it.description_
  descriptions.sort --in-place: | a b | a[1] - b[1]
  // The number of the pin and its flags.
  expect-structural-equals [[1, 2, 2], [1, 25, 1 | 8], [1, 32, 1 | 2 | 16], [1, 39, 1]] descriptions

ADC ::= ulp.Adc 34

test-adc:
  image := ulp.compile_::
    sum := 0
    4.repeat: sum += ADC.get
    A.value = sum >> 2
  expect (image.has-target_ ulp.TARGET-ESP32_)
  expect-not (image.has-target_ ulp.TARGET-ESP32S2_)
  expect-not (image.has-target_ ulp.TARGET-ESP32S3_)
  expect-not (image.has-target_ ulp.TARGET-ESP32C6_)
  simulator := Simulator image.bytes
  value := 1000
  simulator.read-adc = :: | channel |
    expect-equals 6 channel
    value++
  simulator.tick
  expect-equals 1001 (simulator.slot 0)

RV-ADC ::= ulp.Adc 4

test-adc-riscv:
  image := ulp.compile_::
    sum := 0
    4.repeat: sum += RV-ADC.get
    A.value = sum >> 2
  expect-not (image.has-target_ ulp.TARGET-ESP32_)
  expect (image.has-target_ ulp.TARGET-ESP32S2_)
  expect (image.has-target_ ulp.TARGET-ESP32S3_)
  expect-not (image.has-target_ ulp.TARGET-ESP32C6_)

  // ESP32-S2 SAR ADC is 13-bit (0..8191) and is normalized to 12-bit (0..4095).
  s2-sim := create-simulator image --target=ulp.TARGET-ESP32S2_
  s2-val := 2000
  s2-sim.read-adc = :: | channel |
    expect-equals 3 channel
    res := s2-val
    s2-val += 2
    res
  s2-sim.tick
  expect-equals 1001 (s2-sim.slot 0)

  // Verify S2 max 13-bit reading (8191) maps to 4095.
  max-img := ulp.compile_:: A.value = RV-ADC.get
  s2-max := create-simulator max-img --target=ulp.TARGET-ESP32S2_
  s2-max.read-adc = :: | channel | 8191
  s2-max.tick
  expect-equals 4095 (s2-max.slot 0)

  // ESP32-S3 SAR ADC is natively 12-bit (0..4095).
  s3-sim := create-simulator image --target=ulp.TARGET-ESP32S3_
  s3-val := 1000
  s3-sim.read-adc = :: | channel |
    expect-equals 3 channel
    s3-val++
  s3-sim.tick
  expect-equals 1001 (s3-sim.slot 0)

BUS ::= ulp.I2c --sda=32 --scl=33
SDA-INDEX ::= 9
SCL-INDEX ::= 8

RV-BUS ::= ulp.I2c --sda=2 --scl=4

/**
A simulated I2C device that has 8-bit registers.

Works on the level of the individual edges of the bus.
*/
class I2cDevice:
  address/int
  registers/ByteArray
  events/List ::= []

  sda-out_/int := 1
  last-sda_/int := 1
  last-scl_/int := 1
  // The number of bits of the current byte that were transferred.
  bit-count_/int := -1
  byte_/int := 0
  is-addressed_/bool := false
  is-reading_/bool := false
  is-first_/bool := false
  is-register-set_/bool := false
  register_/int := 0

  constructor .address .registers:

  read-sda controller/int -> int: return controller & sda-out_

  update sda/int scl/int -> none:
    if last-scl_ == 1 and scl == 1:
      if last-sda_ == 1 and sda == 0:
        events.add "start"
        bit-count_ = 0
        byte_ = 0
        is-first_ = true
        is-reading_ = false
        is-addressed_ = false
        sda-out_ = 1
      else if last-sda_ == 0 and sda == 1:
        events.add "stop"
        bit-count_ = -1
        sda-out_ = 1
    else if bit-count_ >= 0 and last-scl_ == 0 and scl == 1:
      rising_ (sda & sda-out_)
    else if bit-count_ >= 0 and last-scl_ == 1 and scl == 0:
      falling_
    last-sda_ = sda & sda-out_
    last-scl_ = scl

  rising_ sda/int -> none:
    if bit-count_ < 8:
      byte_ = (byte_ << 1) | sda
    else if is-reading_ and not is-first_:
      events.add (sda == 0 ? "ack" : "nack")
      if sda == 1: is-addressed_ = false
    bit-count_++

  falling_ -> none:
    if bit-count_ == 8:
      // The byte is complete.
      if is-first_:
        is-addressed_ = (byte_ >> 1) == address
        is-reading_ = byte_ & 1 == 1
        events.add "address $(%02x byte_)"
        sda-out_ = is-addressed_ ? 0 : 1
        if not is-reading_: is-register-set_ = false
      else if is-reading_:
        sda-out_ = 1
      else:
        events.add "write $(%02x byte_)"
        if is-addressed_:
          if is-register-set_: registers[register_++] = byte_
          else: register_ = byte_
          is-register-set_ = true
        sda-out_ = is-addressed_ ? 0 : 1
    else if bit-count_ == 9 or bit-count_ == 0:
      // The end of the acknowledge bit.
      if bit-count_ == 9:
        is-first_ = false
        bit-count_ = 0
        byte_ = 0
      sda-out_ = 1
      output-bit_
    else:
      output-bit_

  output-bit_ -> none:
    if is-reading_ and is-addressed_ and not is-first_:
      if bit-count_ < 8: sda-out_ = (registers[register_] >> (7 - bit-count_)) & 1
      if bit-count_ == 7: register_++

connect simulator device/I2cDevice --sda-index/int=SDA-INDEX --scl-index/int=SCL-INDEX -> none:
  update := ::
    expect-equals 0 simulator.outputs[sda-index]
    expect-equals 0 simulator.outputs[scl-index]
    sda := simulator.enabled[sda-index] == 1 ? 0 : 1
    scl := simulator.enabled[scl-index] == 1 ? 0 : 1
    device.update sda scl
  simulator.on-pin-change = update
  simulator.read-pin = :: | index |
    if index == sda-index:
      device.read-sda (simulator.enabled[sda-index] == 1 ? 0 : 1)
    else:
      0

read-register device/int register/int -> int:
  if not BUS.start-write device: return -1
  BUS.write register
  BUS.start-read device
  high := BUS.read
  low := BUS.read --last
  BUS.stop
  return ulp.int16 --high=high --low=low

read-rv-register device/int register/int -> int:
  if not RV-BUS.start-write device: return -1
  RV-BUS.write register
  RV-BUS.start-read device
  high := RV-BUS.read
  low := RV-BUS.read --last
  RV-BUS.stop
  return ulp.int16 --high=high --low=low

test-i2c:
  image := ulp.compile_::
    A.value = read-register 0x48 2
    B.value = read-register 0x48 4
    // There is no device at this address.
    OUT.value = read-register 0x33 0
    BUS.stop
  device := I2cDevice 0x48 #[0, 0, 0x12, 0x34, 0xff, 0x85]
  simulator := Simulator image.bytes
  connect simulator device
  simulator.tick
  expect-equals 1 simulator.status
  expect-equals 4 image.resources.size
  expect-equals 0x1234 (simulator.slot (slot-index image A))
  expect-equals (0xff85 - 0x10000) (simulator.slot (slot-index image B))
  expect-equals -1 (simulator.slot (slot-index image OUT))
  expect-equals [
    "start", "address 90", "write 02", "start", "address 91", "ack", "nack", "stop",
    "start", "address 90", "write 04", "start", "address 91", "ack", "nack", "stop",
    "start", "address 66", "stop",
  ] device.events

  // Writing.
  image = ulp.compile_::
    value := 0xa5
    A.value = to-int (BUS.start-write 0x48)
    A.value += to-int (BUS.write 1)
    A.value += to-int (BUS.write value)
    BUS.stop
  device = I2cDevice 0x48 #[0, 0, 0]
  simulator = Simulator image.bytes
  connect simulator device
  simulator.tick
  expect-equals 3 (simulator.slot 0)
  expect-equals 0xa5 device.registers[1]

test-i2c-riscv:
  // SDA=2, SCL=4 are valid on ALL 4 chips (ESP32, S2, S3, C6)!
  image := ulp.compile_::
    A.value = read-rv-register 0x48 2
    B.value = read-rv-register 0x48 4
    OUT.value = read-rv-register 0x33 0
    RV-BUS.stop
  ALL-TARGETS.do: | target |
    expect (image.has-target_ target)
    sda-idx := target == ulp.TARGET-ESP32_ ? 12 : 2
    scl-idx := target == ulp.TARGET-ESP32_ ? 10 : 4
    device := I2cDevice 0x48 #[0, 0, 0x12, 0x34, 0xff, 0x85]
    simulator := create-simulator image --target=target
    connect simulator device --sda-index=sda-idx --scl-index=scl-idx
    simulator.tick
    expect-equals 1 simulator.status
    expect-equals 0x1234 (simulator.slot (slot-index image A))
    expect-equals (0xff85 - 0x10000) (simulator.slot (slot-index image B))
    expect-equals -1 (simulator.slot (slot-index image OUT))
    expect-equals [
      "start", "address 90", "write 02", "start", "address 91", "ack", "nack", "stop",
      "start", "address 90", "write 04", "start", "address 91", "ack", "nack", "stop",
      "start", "address 66", "stop",
    ] device.events

  image = ulp.compile_::
    value := 0xa5
    A.value = to-int (RV-BUS.start-write 0x48)
    A.value += to-int (RV-BUS.write 1)
    A.value += to-int (RV-BUS.write value)
    RV-BUS.stop
  ALL-TARGETS.do: | target |
    sda-idx := target == ulp.TARGET-ESP32_ ? 12 : 2
    scl-idx := target == ulp.TARGET-ESP32_ ? 10 : 4
    device := I2cDevice 0x48 #[0, 0, 0]
    simulator := create-simulator image --target=target
    connect simulator device --sda-index=sda-idx --scl-index=scl-idx
    simulator.tick
    expect-equals 3 (simulator.slot 0)
    expect-equals 0xa5 device.registers[1]

test-s2-s3-timer-prescaler:
  image := ulp.compile_::
    while true:
      A.value++
      if A.value == 1: ulp.wake-main
      ulp.yield
  [ulp.TARGET-ESP32S2_, ulp.TARGET-ESP32S3_].do: | target |
    sim := (create-simulator image --target=target) as RiscvSimulator
    // Simulate a >60s period split into 3 hardware wakeups.
    sim.set-timer-prescaler 3 --initial-count=1
    // Tick 1: runs immediately (count 1->0, reloads to 3), increments A to 1, sets wake pending.
    sim.tick
    expect-equals 1 (sim.slot 0)
    expect-equals 0 sim.wake-count
    // Main enters deep sleep before the next software period completes:
    // Tick 2: prescaler skips user body (count 3->2), but still delivers pending wake!
    sim.is-main-sleeping = true
    sim.tick
    expect-equals 1 (sim.slot 0)
    expect-equals 1 sim.wake-count
    // Tick 3: prescaler skips user body (count 2->1).
    sim.tick
    expect-equals 1 (sim.slot 0)
    // Tick 4: prescaler expires (count 1->0, reloads to 3), resumes user body -> A becomes 2.
    sim.tick
    expect-equals 2 (sim.slot 0)

test-c6-pmu-modem-no-wake:
  image := ulp.compile_::
    while true:
      A.value++
      if A.value == 1: ulp.wake-main
      ulp.yield
  sim := (create-simulator image --target=ulp.TARGET-ESP32C6_) as RiscvSimulator
  // HP_MODEM has PMU_SYS_CLK_SLP_SEL_STATE (bit 15) = 1, PMU_ICG_SYS_CLK_EN_STATE (bit 19) = 1,
  // PMU_ICG_MODEM_CODE_STATE = 1 (bit 21), PMU_ANA_I2C_ISO_EN_STATE (bit 26) = 0.
  // Must NOT trigger wakeup in HP_MODEM!
  sim.is-main-sleeping = true
  sim.c6-pmu-clk-state0-override = 0x0028_8000
  sim.tick
  expect-equals 1 (sim.slot 0)
  expect-equals 0 sim.wake-count
  // Once HP actually enters HP_SLEEP (i2c_iso_en=1, modem_code=0, icg_sysclk_en=0), wake triggers.
  sim.c6-pmu-clk-state0-override = null
  sim.tick
  expect-equals 2 (sim.slot 0)
  expect-equals 1 sim.wake-count

PIN-ESP32-ONLY ::= gpio.Pin 27 --input
PIN-RV-ALL ::= gpio.Pin 5 --input
PIN-S2-S3-ONLY ::= gpio.Pin 10 --input
PIN-ALL-CHIPS ::= gpio.Pin 2 --input

test-target-compatibility:
  // GPIO 27: ESP32 only.
  img := ulp.compile_:: A.value = PIN-ESP32-ONLY.get
  expect (img.has-target_ ulp.TARGET-ESP32_)
  expect-not (img.has-target_ ulp.TARGET-ESP32S2_)
  expect-not (img.has-target_ ulp.TARGET-ESP32S3_)
  expect-not (img.has-target_ ulp.TARGET-ESP32C6_)

  // GPIO 5: ESP32-S2, ESP32-S3, ESP32-C6 only.
  img = ulp.compile_:: A.value = PIN-RV-ALL.get
  expect-not (img.has-target_ ulp.TARGET-ESP32_)
  expect (img.has-target_ ulp.TARGET-ESP32S2_)
  expect (img.has-target_ ulp.TARGET-ESP32S3_)
  expect (img.has-target_ ulp.TARGET-ESP32C6_)

  // GPIO 10: ESP32-S2, ESP32-S3 only.
  img = ulp.compile_:: A.value = PIN-S2-S3-ONLY.get
  expect-not (img.has-target_ ulp.TARGET-ESP32_)
  expect (img.has-target_ ulp.TARGET-ESP32S2_)
  expect (img.has-target_ ulp.TARGET-ESP32S3_)
  expect-not (img.has-target_ ulp.TARGET-ESP32C6_)

  // GPIO 2: all 4 chips.
  img = ulp.compile_:: A.value = PIN-ALL-CHIPS.get
  ALL-TARGETS.do: expect (img.has-target_ it)

  // Program larger than ESP32 FSM's 512-word limit, but within RV32I's 1024-word limit.
  img = ulp.compile_::
    A.value = ((A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)) & 0x7ff
    A.value = ((A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)) & 0x7ff
    A.value = ((A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)) & 0x7ff
    A.value = ((A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)) & 0x7ff
    A.value = ((A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)) & 0x7ff
    A.value = ((A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)) & 0x7ff
    A.value = ((A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)) & 0x7ff
    A.value = ((A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)) & 0x7ff
    A.value = ((A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)) & 0x7ff
    A.value = ((A.value ^ 1) + (A.value ^ 2) + (A.value ^ 3) + (A.value ^ 4) + (A.value ^ 5)) & 0x7ff
  expect-not (img.has-target_ ulp.TARGET-ESP32_)
  expect (img.is-oversized-target_ ulp.TARGET-ESP32_)
  // Verify oversized target throws OUT_OF_BOUNDS while pin-incompatible target throws ULP_UNSUPPORTED.
  oversized-bundle := ulp.Image_ true ulp.TARGET-ESP32_
  ulp.add-oversized-target_ oversized-bundle ulp.TARGET-ESP32_
  expect-throw "OUT_OF_BOUNDS": ulp.finalize-targets_ oversized-bundle
  unsupported-bundle := ulp.Image_ true ulp.TARGET-ESP32_
  expect-throw "ULP_UNSUPPORTED": ulp.finalize-targets_ unsupported-bundle
  RISCV-TARGETS.do: | target |
    expect (img.has-target_ target)
    sim := create-simulator img --target=target
    sim.set-slot 0 0
    sim.tick
    expect-equals 1 sim.status
    expected := 0
    10.repeat:
      expected = ((expected ^ 1) + (expected ^ 2) + (expected ^ 3) + (expected ^ 4) + (expected ^ 5)) & 0x7ff
    expect-equals expected (sim.slot 0)

test-host-behavior:
  expect-equals 0 ulp.available-memory
  expect-throw "ULP_UNSUPPORTED": ulp.spawn --period=(Duration --ms=1):: A.value = 1
  // The pin isn't opened, as the host doesn't have any.
  expect-throw "ULP_UNSUPPORTED": ulp.spawn --period=(Duration --ms=1):: A.value = INPUT.get
  expect-throw "ONLY_AVAILABLE_ON_ULP": ulp.yield
  expect-throw "OUT_OF_RANGE": A.value = 32768
  expect-throw "OUT_OF_RANGE": ulp.Shared -32769
  // Pre-spawn Shared read/write preserves value locally on host.
  s := ulp.Shared 12
  expect-equals 12 s.value
  s.value = -34
  expect-equals -34 s.value
