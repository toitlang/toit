// Copyright (C) 2021 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .gpio

/**
Pulse-Width Modulation (PWM) support.

# Examples

A fading LED:
```
import gpio.pwm

LED-PIN ::= 5

main:
  // Create a PWM square wave generator with frequency 400Hz.
  generator := pwm.Pwm --frequency=400

  // Use it to drive the LED.
  // By default the duty factor is 0.
  channel := generator.start LED-PIN

  duty-percent := 0
  step := 1
  while true:
    // Update the duty factor.
    channel.set-duty-factor duty-percent/100.0
    duty-percent += step
    if duty-percent == 0 or duty-percent == 100:
      step = -step
    sleep --ms=10
```

Driving a servo:
```
import gpio.pwm

SERVO-PIN ::= 14

main:
  // Most servos need a 50Hz frequency. However, some models go up to
  // 400Hz. Consult the documentation for your servo.

  // Create a PWM square-wave generator with frequency 50.
  generator := pwm.Pwm --frequency=50

  // Generally, the acceptable duty-factor range of servos is 0.025 to 0.125.
  // Therefore start the pin with 0.075.
  channel := generator.start SERVO-PIN --duty-factor=0.075
  sleep --ms=1000

  // Max angle.
  print "max"
  channel.set-duty-factor 0.125
  sleep --ms=1500

  // Min angle.
  print "min"
  channel.set-duty-factor 0.025
  sleep --ms=1500
```
*/

/**
A Pulse-Width Modulation (PWM) instance, for managing multiple $PwmChannel.

The PWM instance controls a timer configured at the given frequency. All
  channels within the PWM instance are using the same timer. Each channel can
  in turn provide an individual duty factor.
*/
class Pwm:
  pwm_ := ?

  /**
  Constructs the PWM generator with the given $frequency and $max-frequency.

  On ESP32, the maximum frequency sets the duty resolution. A higher maximum
    gives less resolution.

  The frequency of the PWM must lie within a certain factor of the max frequency.
    For example, given a $max-frequency of 10KHz, the lowest frequency that is
    accepted is 20Hz.

  On ESP32, $max-frequency is limited to 40 MHz and the lowest acceptable
    frequency is 1 Hz.
  On nRF5340, both frequencies must be between 4 Hz and 5,333,333 Hz.
    The current frequency sets the duty resolution.

  # Advanced
  On the ESP32, the duty resolution is computed as follows:
  ```
  uint32 bits = msb(max_frequency << 1);
  uint32 resolution_bits = kMaxFrequencyBits - bits;
  duty_resolution = (ledc_timer_bit_t)resolution_bits,
  ```
  This provides the highest duty resolution for the given max frequency.

  See https://docs.espressif.com/projects/esp-idf/en/latest/esp32/api-reference/peripherals/ledc.html#supported-range-of-frequency-and-duty-resolutions
    for the limitations of the frequency with respect to the duty resolution.
  */
  constructor --frequency/int --max-frequency/int=frequency:
    pwm_ = pwm-init_ frequency max-frequency

  /**
  Starts a new $PwmChannel on the provided pin. The channel is started,
    with the given $duty-factor.

  The $pin is a GPIO number. The channel reserves the pin and releases it again
    when the channel is closed.

  The default $duty-factor of 0.0 means the pin stays low until otherwise configured.

  See $PwmChannel.set-duty-factor for more information on duty factors.

  Passing a $Pin is deprecated; provide the integer GPIO number instead.
    The $Pin form will be removed in a future release.
  */
  // __TYPE-MIGRATION__ pin: Pin. Deprecated. Provide an integer instead.
  // __TYPE-MIGRATION__ pin: int
  start pin/any --duty-factor/num=0.0 -> PwmChannel:
    if not pwm_: throw "CLOSED"
    // Allocated first, since nobody could close the native channel if there weren't
    // enough memory for the object.
    channel := PwmChannel.from-pwm_ this
    channel.channel_ = pwm-start_ pwm_ (to-pin-num_ pin) duty-factor.to-float
    return channel

  /** The frequency of this PWM. */
  frequency -> int:
    if not pwm_: throw "CLOSED"
    return pwm-frequency_ pwm_

  /**
  Sets the frequency of the PWM.

  The $value parameter must be lower than the max frequency that was used
    during construction of this instance.

  It may not be too far below the max frequency, either.
  */
  frequency= value/int:
    if not pwm_: throw "CLOSED"
    pwm-set-frequency_ pwm_ value

  /**
  Closes the instance and all channels associated with it.
  */
  close:
    if not pwm_: return
    pwm-close_ pwm_
    pwm_ = null

/**
A PWM Channel for an already-opened PWM instance.

Each channel has an individual duty cycle, configured as a duty factor
  in the range of [0..1].
*/
class PwmChannel:
  pwm_/Pwm
  channel_ := null

  constructor.from-pwm_ .pwm_:

  /**
  Gets the current duty factor.
  */
  duty-factor -> float:
    check-open_
    return pwm-factor_ pwm_.pwm_ channel_

  /**
  Sets the duty factor. The duty factor is clamped to the [0..1] range.

  A duty factor of 0.0 means the pin is steady low while a duty cycle of 1.0
    means the pin is steady high. A duty factor of 0.25 means the pin will
    stay high for one quarter of the cycle, low for the remaining 3 quarters.
  */
  set-duty-factor duty-factor/num:
    check-open_
    pwm-set-factor_ pwm_.pwm_ channel_ duty-factor.to-float

  /**
  Closes the channel and detaches from the GPIO pin.
  */
  close:
    if not channel_: return
    pwm-close-channel_ pwm_.pwm_ channel_
    channel_ = null

  check-open_ -> none:
    // Closing the PWM also closes its channels.
    if not channel_ or not pwm_.pwm_: throw "CLOSED"

pwm-init_ frequency max-frequency:
  #primitive.pwm.init

pwm-close_ pwm:
  #primitive.pwm.close

pwm-start_ pwm pin factor:
  #primitive.pwm.start

pwm-factor_ pwm channel:
  #primitive.pwm.factor

pwm-set-factor_ pwm channel factor:
  #primitive.pwm.set-factor

pwm-frequency_ pwm:
  #primitive.pwm.frequency

pwm-set-frequency_ pwm frequency:
  #primitive.pwm.set-frequency

pwm-close-channel_ pwm channel:
  #primitive.pwm.close-channel
