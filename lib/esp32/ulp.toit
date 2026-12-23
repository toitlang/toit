// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Support for running code on the ultra-low-power coprocessor (ULP) of the ESP32.

The ULP continues to run while the main processor is in deep sleep. It can
  count pulses, supervise analog values, or read sensors, and wake the main
  processor only when that is necessary.

# Requirements
The program only runs on the original ESP32 with a firmware that has the ULP
  enabled (the `esp32-ulp` variant). On all other devices $spawn throws
  "ULP_UNSUPPORTED".

# Example
```
import esp32
import esp32.ulp
import gpio

PULSES ::= ulp.Shared 0
PIN ::= gpio.Pin 27 --input --pull-up

main:
  program := ulp.spawn --period=(Duration --ms=5)::
    last := PIN.get
    while true:
      now := PIN.get
      if last == 1 and now == 0:
        PULSES.value++
        if PULSES.value == 100: ulp.wake-main
      last = now
      ulp.yield

  if program.error: throw program.error
  print "Pulses so far: $PULSES.value"
  ulp.enable-wakeup
  esp32.deep-sleep (Duration --h=1)
```

The code of the lambda is compiled for the ULP. The compiler reports an error
  if it uses features that aren't available there.

# Lifetime
The program is independent of the process that started it. It continues to run
  when the main processor sleeps, and when the process terminates. After waking
  up, the device starts again with `main`. When it reaches the same $spawn,
  then the program isn't started again. Instead, $spawn attaches to the program
  that is already running.

# The language on the ULP
- Integers have 16 bits (-32768 to 32767). If the result of an operation doesn't
  fit, the program stops with an error. See $Program.error.
- There are only integers and booleans. There are no strings, lists, or
  classes. Nothing is ever allocated.
- `+`, `-`, unary `-`, `~`, `&`, `|`, `^`, comparisons, `and`, `or`, `not`,
  `abs`, `min`, `max`, and shifts by a constant are supported. Multiplications,
  and divisions are not.
- `if`, `while`, `for`, `repeat`, `continue`, `break`, `return`, and `throw` are
  supported.
- Global functions can be called if all parameters have type `int` or `bool`.
  They must not be recursive.
- Local variables of the surrounding function can be used if they are never
  changed. Their values are copied when the program is started.
- Globals can be used if they are constants, or if they are a $gpio.Pin, or one
  of the objects of this library: $Shared, $Adc, and $I2c. These objects must
  be stored in a global.
- All variables keep their value during a $yield.

# Pins
The ULP uses the same $gpio.Pin objects as the main processor. The pin must be
  stored in a global, and all arguments that configure it must be constants.
  Only $gpio.Pin.get and $gpio.Pin.set are supported on the ULP.

Only the pins 0, 2, 4, 12-15, 25-27, and 32-39 can be used. The pins 34-39 can
  only be used as input, and don't have pull-ups or pull-downs.

From the call to $spawn until the program is stopped, both processors can use the
  pin at the same time:
- Both can call $gpio.Pin.get and $gpio.Pin.set. The last $gpio.Pin.set wins.
- The configuration of the pin is fixed. The functions $gpio.Pin.configure,
  $gpio.Pin.set-pull, and $gpio.Pin.set-open-drain throw "ALREADY_IN_USE".
- The main processor can't wait for edges. If the pin doesn't have the
  requested value yet, then $gpio.Pin.wait-for throws "ALREADY_IN_USE".
- The pin must not be used by a peripheral (like an ADC or a UART).

The $spawn configures the pin with the arguments that were given to its
  constructor. The level of an output doesn't change.

If the pin is closed, or the process ends, then the ULP continues to use
  it. After a deep sleep the pin can be opened again with the same configuration.
  This doesn't change its level, even if the constructor has a `--value`.
  When the program is stopped, pins that are still open work again without
  any restriction. They keep their configuration and their level.
*/

import crypto.crc
import gpio
import io

/**
Runs the given $lambda on the ULP.

The $lambda must be given as literal code, and not as a variable.

The $period is the time between a call to $yield and the moment the program
  continues. It must be at most one hour. The clock of the ULP is imprecise. It
  can be wrong by several percent.

If the same program is already running (typically because the device woke up
  from deep sleep), attaches to it. In that case the program isn't modified, and
  all its variables keep their values. A program that has ended also counts:
  it must be stopped with $Program.stop or $stop before it can run again.

Throws "ALREADY_IN_USE" if a different program is running. Use $stop to stop
  that program.
Throws "ULP_UNSUPPORTED" if the device or the firmware doesn't support the ULP.
*/
spawn --period/Duration lambda/Lambda -> Program:
  // The compiler replaces all calls to this function.
  throw "UNREACHABLE"

/**
Pauses the ULP program until the next period.

The coprocessor is switched off during the pause.

This function must only be used in code that runs on the ULP.
*/
yield -> none:
  only-on-ulp_

/**
Wakes the main processor from deep sleep.

If the main processor isn't in deep sleep, then the request is remembered and
  executed when the processor goes to deep sleep the next time. Requests that
  were made before the call to $spawn (after a wakeup) are dropped, as
  the main program can see their effects.

The main processor must have called $enable-wakeup before going to deep sleep.

This function must only be used in code that runs on the ULP.
*/
wake-main -> none:
  only-on-ulp_

/**
Waits for the given number of microseconds without giving up the coprocessor.

The argument $us must be a constant between 1 and 10_000. Use $yield for longer
  pauses, as the coprocessor consumes energy during a wait.

This function must only be used in code that runs on the ULP.
*/
wait-us us/int -> none:
  only-on-ulp_

/**
Combines two bytes to a signed 16-bit integer.

Contrary to `(high << 8) | low` this operation doesn't stop the program with an
  overflow when $high is greater than 127.
*/
int16 --high/int --low/int -> int:
  result := ((high & 0xff) << 8) | (low & 0xff)
  return result >= 0x8000 ? result - 0x1_0000 : result

/**
Enables the ULP to wake the main processor from deep sleep.

Must be called before every deep sleep.

The esp32 can't use this wakeup source together with the external wakeup source
  for a single pin (ext0).
*/
enable-wakeup -> none:
  enable-wakeup_

/**
Stops the program that is running on the ULP, independent of who started it.

Does nothing if there isn't any program.
*/
stop -> none:
  if available-memory == 0: return
  stop_

/**
The memory (in bytes) that is available for ULP programs.

Returns 0 if the device or the firmware doesn't support the ULP.
*/
available-memory -> int:
  // The primitives only exist in firmwares that support the ULP.
  catch --unwind=(: it != "PRIMITIVE_LOOKUP_FAILED"): return memory-size_
  return 0

/** A program that was started with $spawn. */
class Program:
  static HAS-ENDED_ ::= 1
  static HAS-OVERFLOW_ ::= 2
  static HAS-THROWN_ ::= 3

  image_/Image_
  id_/int

  constructor.private_ .image_ .id_:

  /**
  Whether the program is still running.

  A program ends when it reaches the end of the lambda, or when there is an
    error.
  */
  is-running -> bool:
    return program-id_ == id_ and (read_ HEADER-STATUS_) == 0 and is-running_

  /**
  The error that stopped the program.

  Returns null if there was no error.
  */
  error -> string?:
    if program-id_ != id_: return null
    status := read_ HEADER-STATUS_
    if status <= HAS-ENDED_: return null
    location := image_.location-for_ (read_ HEADER-ERROR-POSITION_)
    message := "UNKNOWN"
    if status == HAS-OVERFLOW_: message = "OVERFLOW"
    else if status == HAS-THROWN_: message = "THROWN"
    return "$message ($location)"

  /**
  Stops the program.

  Frees all pins that were used by the program. If a pin is still open, then the
    main processor can continue to use it.
  Does nothing if the program was already replaced by another one.
  */
  stop -> none:
    if program-id_ == id_: stop_

/**
A variable that is shared between the ULP and the main processor.

The value can be an integer in the range -32768 to 32767. The ULP ends with an
  error if it tries to store a value that is outside of the range.

Changes are never lost if only one of the two processors changes the value. If
  the main processor needs to acknowledge data, then use two variables.
*/
class Shared implements Resource_:
  /** The value of the variable when the program is started. */
  initial/int

  value_/int := ?
  slot_/int? := null

  /** Constructs a variable that starts with the $initial value. */
  constructor .initial:
    check-int16_ initial
    value_ = initial

  /**
  The current value.

  Before the call to $spawn, this is the $initial value (or a value that was
    set by the main processor). This is also true if the program is already
    running on the ULP.
  */
  value -> int:
    slot := slot_
    return slot ? (from-uint16_ (read_ slot)) : value_

  /** Sets the current value. */
  value= new-value/int -> none:
    check-int16_ new-value
    slot := slot_
    if slot: write_ slot (new-value & 0xffff)
    else: value_ = new-value

  description_ -> List:
    return [0, initial]

  configure_ -> none:

/**
An analog input that is used by the ULP.

Only the pins 32-39 can be used. While the program is active, the main processor
  can't use any of these pins as analog input.
*/
class Adc implements Resource_:
  /** The GPIO number of the pin. */
  num/int
  /** The maximal voltage that needs to be measured. */
  max-voltage/float

  constructor .num --.max-voltage=3.3:

  /**
  Measures the voltage.

  Returns the raw result of the converter which is between 0 and 4095. The
    value isn't calibrated.
  This function must only be used in code that runs on the ULP.
  */
  get -> int:
    only-on-ulp_
    unreachable

  attenuation_ -> int:
    if max-voltage <= 1.1: return 0
    if max-voltage <= 1.5: return 1
    if max-voltage <= 2.2: return 2
    return 3

  description_ -> List:
    return [2, num, attenuation_]

  configure_ -> none:
    configure-adc_ num attenuation_

/**
An I2C bus that is used by the ULP.

The ULP is the only controller on the bus. The bus is driven by software and has
  a frequency below 100kHz. Clock stretching isn't supported.

The pins 0, 2, 4, 12-15, 25-27, 32, and 33 can be used. The main processor can't
  use them while the program is active. The bus needs pull-up resistors. The
  internal pull-ups (enabled with `--pull-up`) are weak and only work for short
  wires.

# Example
Reads a signed 16-bit big-endian value from register 0 of the device 0x48:
```
BUS ::= ulp.I2c --sda=32 --scl=33

read-temperature -> int:
  BUS.start-write 0x48
  BUS.write 0
  BUS.start-read 0x48
  high := BUS.read
  low := BUS.read --last
  BUS.stop
  return ulp.int16 --high=high --low=low
```
*/
class I2c implements Resource_:
  /** The GPIO number of the data pin. */
  sda/int
  /** The GPIO number of the clock pin. */
  scl/int
  pull-up/bool

  constructor --.sda --.scl --.pull-up=false:

  /**
  Starts a transfer that writes to the device with the given $address.

  Can also be used for a repeated start.
  Returns whether the device acknowledged the address.
  This function must only be used in code that runs on the ULP.
  */
  start-write address/int -> bool:
    only-on-ulp_
    unreachable

  /**
  Starts a transfer that reads from the device with the given $address.

  Can also be used for a repeated start.
  Returns whether the device acknowledged the address.
  This function must only be used in code that runs on the ULP.
  */
  start-read address/int -> bool:
    only-on-ulp_
    unreachable

  /**
  Writes one $byte. Only the lower 8 bits are used.

  Returns whether the device acknowledged the byte.
  This function must only be used in code that runs on the ULP.
  */
  write byte/int -> bool:
    only-on-ulp_
    unreachable

  /**
  Reads one byte.

  If $last is true, then the device is told that no more bytes are requested.
  This function must only be used in code that runs on the ULP.
  */
  read --last/bool=false -> int:
    only-on-ulp_
    unreachable

  /**
  Ends the transfer.
  This function must only be used in code that runs on the ULP.
  */
  stop -> none:
    only-on-ulp_

  description_ -> List:
    return [3, sda, scl, pull-up ? 1 : 0]

  configure_ -> none:
    // The ULP drives the pins by switching the output (which is always 0) on
    // and off. The pins start as inputs.
    configure-pin_ sda true false pull-up false false false
    configure-pin_ scl true false pull-up false false false

/** An object that can be used by the main processor and the ULP. */
interface Resource_:
  /** All values that must be the same to attach to a running program. */
  description_ -> List
  configure_ -> none

/** A $gpio.Pin that is used by the ULP. */
class PinResource_ implements Resource_:
  // Keep in sync with `src/compiler/ulp.cc`.
  static INPUT_ ::= 1
  static OUTPUT_ ::= 2
  static PULL-UP_ ::= 4
  static PULL-DOWN_ ::= 8
  static OPEN-DRAIN_ ::= 16

  /** The pin. Is null if the program was only compiled for a test. */
  pin/gpio.Pin?
  num/int
  flags/int

  constructor .pin .num .flags:

  description_ -> List:
    return [1, num, flags]

  configure_ -> none:
    if (pin as gpio.Pin_).resource_ == null: throw "ALREADY_CLOSED"
    configure-pin_ num
        flags & INPUT_ != 0
        flags & OUTPUT_ != 0
        flags & PULL-UP_ != 0
        flags & PULL-DOWN_ != 0
        flags & OPEN-DRAIN_ != 0
        true

// The layout of the header. Keep in sync with `src/ulp_esp32.h` and
// `src/compiler/ulp.cc`.
HEADER-ID_ ::= 1
HEADER-STATUS_ ::= 6
HEADER-ERROR-POSITION_ ::= 7
HEADER-WAKE-PENDING_ ::= 8
HEADER-SIZE_ ::= 10

only-on-ulp_ -> none:
  throw "ONLY_AVAILABLE_ON_ULP"

check-int16_ value/int -> none:
  if not -32768 <= value <= 0x7fff: throw "OUT_OF_RANGE"

from-uint16_ value/int -> int:
  return value >= 0x8000 ? value - 0x1_0000 : value

/**
A compiled program.

The compiler creates calls to $image_, $add-location_, $add-resource_, $add-pin_,
  $add-captured-int_, and $add-captured-bool_.
*/
class Image_:
  bytes/ByteArray
  resources/List ::= []
  locations_/Map ::= {:}
  slot-count_/int := 0

  constructor .bytes:

  /** Fills in the next slot and returns its index. */
  add-slot value/int -> int:
    index := HEADER-SIZE_ + slot-count_++
    io.LITTLE-ENDIAN.put-uint32 bytes (index * 4) (value & 0xffff)
    return index

  location-for_ address/int -> string:
    locations_.do: | path/string table/ByteArray |
      for i := 0; i < table.size; i += 4:
        if (io.LITTLE-ENDIAN.uint16 table i) == address:
          return "$path:$(io.LITTLE-ENDIAN.uint16 table i + 2)"
    return "unknown location"

  compute-id period-us/int -> int:
    configuration := "$period-us"
    resources.do: | resource/Resource_ | configuration += resource.description_.stringify
    return crc.crc32 (bytes + configuration.to-byte-array)

// If $is-for-device, throws if the program can't run on this device. Otherwise,
// the program is only used for tests.
image_ bytes/ByteArray is-for-device/bool -> Image_:
  if is-for-device:
    if available-memory == 0: throw "ULP_UNSUPPORTED"
    if bytes.size > available-memory: throw "OUT_OF_BOUNDS"
  // The literal must not be modified.
  return Image_ bytes.copy

add-location_ image/Image_ path/string table/ByteArray -> Image_:
  image.locations_[path] = table
  return image

// All shared variables must be added before any captured value.
add-resource_ image/Image_ resource/any -> Image_:
  if resource is Shared: image.add-slot (resource as Shared).initial
  image.resources.add resource
  return image

add-pin_ image/Image_ pin/gpio.Pin? num/int flags/int -> Image_:
  image.resources.add (PinResource_ pin num flags)
  return image

add-captured-int_ image/Image_ value/int -> Image_:
  check-int16_ value
  image.add-slot value
  return image

add-captured-bool_ image/Image_ value/bool -> Image_:
  image.add-slot (value ? 1 : 0)
  return image

/**
Compiles the $lambda without running it.
This function is only used for testing.
*/
compile_ lambda/Lambda -> Image_:
  // The compiler replaces all calls to this function.
  throw "UNREACHABLE"

spawn-image_ image/Image_ period/Duration -> Program:
  period-us := period.in-us
  if not 1 <= period-us <= Duration.MICROSECONDS-PER-HOUR: throw "OUT_OF_RANGE"

  id := image.compute-id period-us
  existing := program-id_
  if existing == id:
    attach_
    // The caller sees all changes that have been made so far.
    write_ HEADER-WAKE-PENDING_ 0
  else:
    if existing and is-running_: throw "ALREADY_IN_USE"
    stop_
    io.LITTLE-ENDIAN.put-uint32 image.bytes (HEADER-ID_ * 4) id
    load_ image.bytes
    is-started := false
    try:
      image.resources.do: | resource/Resource_ | resource.configure_
      start_ period-us
      is-started = true
    finally:
      if not is-started: stop_

  slot := HEADER-SIZE_
  image.resources.do: | resource/Resource_ |
    if resource is Shared: (resource as Shared).slot_ = slot++
  return Program.private_ image id

memory-size_ -> int:
  #primitive.ulp.memory-size

stop_ -> none:
  #primitive.ulp.stop

load_ bytes/ByteArray -> none:
  #primitive.ulp.load

start_ period-us/int -> none:
  #primitive.ulp.start

program-id_ -> int?:
  #primitive.ulp.program-id

is-running_ -> bool:
  #primitive.ulp.is-running

attach_ -> none:
  #primitive.ulp.attach

read_ index/int -> int:
  #primitive.ulp.read

write_ index/int value/int -> none:
  #primitive.ulp.write

configure-pin_ num/int input/bool output/bool pull-up/bool pull-down/bool open-drain/bool shared/bool -> none:
  #primitive.ulp.configure-pin

configure-adc_ num/int attenuation/int -> none:
  #primitive.ulp.configure-adc

enable-wakeup_ -> none:
  #primitive.ulp.enable-wakeup
