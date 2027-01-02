// Copyright (C) 2021 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .gpio
import monitor

/**
Analog-to-Digital Conversion.

This library provides ways to read analogue voltage values from GPIO pins that
  support it.

On most ESP32 variants, there are two ADCs. ADC1 should be preferred as
  ADC2 has lots of restrictions. It can't be used when WiFi is active, and some
  of the pins are strapping pins.
By default, ADC2 is disabled, and users need to pass in a flag to allow its use.

# Examples
```
import gpio.adc show Adc

main:
  adc := Adc 34
  print adc.get
  adc.close
```

# Pins

## ESP32
ADC1: Pins 32-39
ADC2: Pins 0, 2, 4, 12-15, 25-27

## ESP32C3
ADC1: Pins 0-4
Pin 5 is an ADC pin of channel 2. However, the controller of ADC channel 2
  may enter an inoperative state and was therefore disabled by Espressif.
  An errata was published.

## ESP32C6
ADC1: Pins 0-6
No ADC2.

## ESP32P4
ADC1: Pins 16-23, 49-54

## ESP32S2
ADC1: Pins 1-10
ADC2: Pins 11-20

## ESP32S3
ADC1: Pins 1-10
ADC2: Pins 11-20

## nRF5340
SAADC: Pins 4-7 and 25-28 (P0.04-P0.07 and P0.25-P0.28).
*/

/**
ADC unit for reading the voltage on GPIO Pins.
*/
class Adc:
  static MAX-SAMPLES-PER-CALL_ ::= 64

  pin/any
  resource_ := null
  events_/monitor.ResourceState_? := null
  mutex_/monitor.Mutex ::= monitor.Mutex

  /**
  Initializes an Adc unit for the $pin.

  The $pin is a GPIO number. The ADC reserves the pin and releases it again
    when the ADC is closed.

  Use $max-voltage to indicate max voltage expected to measure. This helps to
    tune the attenuation of the underlying ADC unit. If no $max-voltage is
    provided, the ADC uses the maximum voltage range of the pin.

  # ESP32 and variants.
  On most ESP32 variants, there are two ADCs. Typically, ADC1 should be
    preferred as ADC2 has lots of restrictions. It can't be
    used when WiFi is active, and some of the pins are strapping pins.
  By default, ADC2 is disabled, and users need to pass in the
    $allow-restricted flag to allow its use.

  # nRF5340
  Uses 12-bit single-ended conversions and the internal reference. The
    $max-voltage selects the smallest range that covers it: 0.15, 0.3, 0.6,
    1.2, 1.8, 2.4, 3.0, or 3.6 V. Null or zero selects 3.6 V. Negative,
    non-finite, or greater-than-3.6 V maxima are rejected.
  The converter range does not change the pin's electrical limits; inputs
    must remain within the permitted supply-relative GPIO voltage range.
  Offset calibration runs on the first read after construction. The
    $allow-restricted flag has no effect on this converter.

  Passing a $Pin is deprecated; provide the integer GPIO number instead.
    The $Pin form will be removed in a future release.
  */
  // __TYPE-MIGRATION__ pin: Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ pin: int
  constructor .pin --max-voltage/float?=null --allow-restricted/bool=false:
    initialize_ (to-pin-num_ pin) allow-restricted max-voltage

  /**
  Initializes an Adc unit on a dedicated analog $channel rather than a GPIO pin.

  Some chips expose the ADC as fixed analog inputs addressed by channel number
    instead of as a function on a GPIO pad, so there is no $pin (it is null).
    The $get/$close operations are the same; only the construction differs.

  # EC618
  Channel 0 -> AIO3 and channel 1 -> AIO4 (the board's "ADC0"/"ADC1" pins). The
    converter core measures 0..1.2 V; $max-voltage selects the smallest range
    (up to 3.8 V) that covers it, for the best resolution. The higher ranges read
    above 1.2 V by switching in a resistor divider *inside the chip*; $get
    compensates for it and returns the true voltage at the pin, so callers see the
    actual input regardless of range. Supported maxima: 1.2, 1.4, 1.6, 1.9, 2.4,
    2.7, 3.2, 3.8 V; null uses the widest (3.8 V).
  */
  constructor.channel channel/int --max-voltage/float?=null:
    pin = null
    initialize_ channel false max-voltage

  initialize_ channel/int allow-restricted/bool max-voltage/float? -> none:
    group := adc-event-group_ or resource-freeing-module_
    resource_ = adc-init_ group channel allow-restricted (max-voltage ? max-voltage : 0.0)
    if adc-event-group_:
      succeeded := false
      try:
        events_ = monitor.ResourceState_ group resource_
        succeeded = true
      finally:
        if not succeeded: adc-close_ resource_

  /**
  Measures the voltage on the pin.
  */
  get --samples=64 -> float:
    result := 0.0
    mutex_.do: result = get-locked_ samples
    return result

  get-locked_ samples/int -> float:
    if not resource_: throw "CLOSED"
    if samples < 1: throw "OUT_OF_BOUNDS"
    if samples <= MAX-SAMPLES-PER-CALL_: return get-chunk_ samples
    // Keep each native request bounded. An asynchronous platform may return
    // null while a conversion is pending; get-chunk_ waits for its completion
    // event, so other Toit tasks continue to run.
    full-chunk-factor := MAX-SAMPLES-PER-CALL_.to-float / samples
    result := 0.0
    sampled := 0
    while sampled < samples:
      is-full-chunk := sampled + MAX-SAMPLES-PER-CALL_ <= samples
      chunk-size := is-full-chunk ? MAX-SAMPLES-PER-CALL_ : samples - sampled
      value := get-chunk_ chunk-size
      result += value * (is-full-chunk ? full-chunk-factor : (chunk-size.to-float / samples))
      sampled += chunk-size
      // Synchronous backends also need to let timers and cancellation run
      // between bounded native chunks of a long average.
      if sampled < samples:
        yield
        // Yield alone does not check cancellation or deadlines. A zero sleep
        // checks both without adding a sampling delay.
        sleep --ms=0
    return result

  get-chunk_ samples/int -> float:
    completed := false
    try:
      while true:
        if events_: events_.clear
        result := adc-get_ resource_ samples
        if result:
          completed = true
          return result
        wait-for-conversion_
    finally:
      if not completed: adc-cancel_ resource_

  wait-for-conversion_ -> none:
    // The bounded wait also lets native code check its hardware deadline if
    // a completion notification was lost from a full platform event queue.
    // A caller timeout that expires before this wait propagates unchanged.
    catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
      with-timeout --ms=5: events_.wait

  /**
  Measures the voltage on the pin and returns the obtained raw value.

  On the ESP32 and nRF5340 the ADC readings are 12 bits, so the value is in the
    range 0-4095.

  The returned value is not scaled to the voltage range of the pin.
  On the ESP32 the value does not use the calibration data of the chip.
  On the nRF5340 hardware offset calibration also applies to raw readings.
  */
  get --raw/bool -> int:
    result := 0
    mutex_.do: result = get-raw-locked_ raw
    return result

  get-raw-locked_ raw/bool -> int:
    if not raw: throw "INVALID_ARGUMENT"
    if not resource_: throw "CLOSED"
    completed := false
    try:
      while true:
        if events_: events_.clear
        result := adc-get-raw_ resource_
        if result:
          completed = true
          return result
        wait-for-conversion_
    finally:
      if not completed: adc-cancel_ resource_

  /**
  Closes the ADC unit and releases the associated resources.
  */
  close:
    // Taking the mutex would throw in a canceled task, or when another task uses the
    // peripheral and the deadline has expired. Nobody would close it then.
    critical-close-do_:
      mutex_.do:
        if resource_:
          if events_:
            events_.dispose
            events_ = null
          adc-close_ resource_
          resource_ = null

adc-init_ group num allow-restricted max:
  #primitive.adc.init

adc-get_ resource samples:
  #primitive.adc.get

adc-get-raw_ resource:
  #primitive.adc.get-raw

adc-close_ resource:
  #primitive.adc.close

// A null group denotes a synchronous backend (ESP32 and Zephyr).
adc-event-group_ ::= adc-init-group_

adc-init-group_:
  #primitive.adc.init-group

adc-cancel_ resource:
  #primitive.adc.cancel
