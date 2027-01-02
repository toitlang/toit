// Copyright (C) 2021 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io
import system.trace show send-trace-message
import system.storage  // For toitdoc.

import system.watchdog  // For toitdoc.

/**
ESP32 related functionality.
*/

/** Deprecated. Use $RESET-UNKNOWN. */
ESP-RST-UNKNOWN   ::= 0
/** Deprecated. Use $RESET-POWER-ON. */
ESP-RST-POWERON   ::= 1
/** Deprecated. Use $RESET-EXTERNAL. */
ESP-RST-EXT       ::= 2
/** Deprecated. Use $RESET-SOFTWARE. */
ESP-RST-SW        ::= 3
/** Deprecated. Use $RESET-PANIC. */
ESP-RST-PANIC     ::= 4
/** Deprecated. Use $RESET-INTERRUPT-WATCHDOG. */
ESP-RST-INT-WDT   ::= 5
/** Deprecated. Use $RESET-TASK-WATCHDOG. */
ESP-RST-TASK-WDT  ::= 6
/** Deprecated. Use $RESET-OTHER-WATCHDOG. */
ESP-RST-WDT       ::= 7
/** Deprecated. Use $RESET-DEEPSLEEP. */
ESP-RST-DEEPSLEEP ::= 8
/** Deprecated. Use $RESET-BROWNOUT. */
ESP-RST-BROWNOUT  ::= 9
/** Deprecated. Use $RESET-SDIO. */
ESP-RST-SDIO      ::= 10

/** Unknown reset reason. */
RESET-UNKNOWN ::= 0
/** Reset due to power-on. */
RESET-POWER-ON ::= 1
/**
Reset due to external pin. (Not applicable to the ESP32).

Also see $WAKEUP-EXT1.
*/
RESET-EXTERNAL ::= 2
/** Reset via esp_restart. */
RESET-SOFTWARE ::= 3
/** Reset due to an exception or a panic. */
RESET-PANIC ::= 4
/** Reset (software or hardware) due to the interrupt watchdog. */
RESET-INTERRUPT-WATCHDOG ::= 5
/** Reset due to the task watchdog. */
RESET-TASK-WATCHDOG ::= 6
/** Reset due to an other (non interrupt or task) watchdog. */
RESET-OTHER-WATCHDOG ::= 7
/** Reset after exiting deep sleep. */
RESET-DEEPSLEEP ::= 8
/** Brownout reset (software or hardware). */
RESET-BROWNOUT ::= 9
/** Reset over SDIO (secure digital input output). */
RESET-SDIO ::= 10
/** Reset by the USB peripheral. */
RESET-USB ::= 11
/** Reset by JTAG. */
RESET-JTAG ::= 12
/** Reset due to an efuse error. */
RESET-EFUSE ::= 13
/** Reset because a power glitch was detected. */
RESET-POWER-GLITCH ::= 14
/** Reset due to a CPU lock up. */
RESET-CPU-LOCKUP ::= 15


/**
Undefined wakeup.

In case of deep sleep, the reset was not caused by exit from deep sleep.
*/
WAKEUP-UNDEFINED ::= 0
/**
This constant isn't a wakeup cause, but is used to disable all wakeup sources with esp_sleep_disable_wakeup_source.
*/
WAKEUP-ALL ::= 1
/**
Wakeup caused by an external signal using RTC_IO.
*/
WAKEUP-EXT0 ::= 2
/**
Wakeup caused by external signal using RTC_CNTL.
*/
WAKEUP-EXT1 ::= 3
/** Wakeup caused by timer. */
WAKEUP-TIMER ::= 4
/** Wakeup caused by the touchpad. */
WAKEUP-TOUCHPAD ::= 5
/** Wakeup caused by the ULP program. */
WAKEUP-ULP ::= 6
/** Wakeup caused by GPIO (light sleep only). */
WAKEUP-GPIO ::= 7
/** Wakeup caused by UART (light sleep only). */
WAKEUP-UART ::= 8

/** The shortest duration supported by $deep-sleep. */
DEEP-SLEEP-MIN-DURATION ::= Duration --ms=50

/**
Enters deep sleep for the specified duration (up to 24h) and does not return.
  Exiting deep sleep causes the ESP32 to start over from main.

Durations shorter than $DEEP-SLEEP-MIN-DURATION are increased to that
  duration. Use $reset instead when no sleep is intended.

If you need to deep sleep for longer than 24h, you can chain multiple
  deep sleeps.

If the ESP32 wakes up due to the $duration expiring, then
  $reset-reason is set to $RESET-DEEPSLEEP and the
  $wakeup-cause is set to $WAKEUP-TIMER.
*/
deep-sleep duration/Duration -> none:
  __deep-sleep__ duration.in-ms

/**
Resets the ESP32 and does not return.

After restarting, $reset-reason is $RESET-SOFTWARE and $wakeup-cause is
  $WAKEUP-UNDEFINED.
*/
reset -> none:
  __reset__

/**
One of the RESET-* enum values (such as $RESET-POWER-ON) that
  indicates why the ESP32 was reset.
*/
reset-reason -> int:
  #primitive.esp32.reset-reason

/**
One of the WAKEUP-* enum values (such as $WAKEUP-TIMER) that indicates why
  the ESP32 was woken up from deep sleep.
*/
wakeup-cause -> int:
  #primitive.esp32.wakeup-cause

/**
Returns the total number of microseconds this device has been running (including deep sleep).
*/
total-run-time -> int:
  return Time.monotonic-us --no-since-wakeup

/**
Returns the total number of microseconds this device has been in deep sleep.
*/
total-deep-sleep-time -> int:
  #primitive.esp32.total-deep-sleep-time

/**
Sets the ESP32 to wake up from deep sleep if the GPIO pins in $pin-mask
  matches the mode.

The $pin-mask is a bit mask of the pins to monitor.

If the ESP32 wakes up due to the GPIO pins, then $reset-reason is set to
  $RESET-DEEPSLEEP and $wakeup-cause is set to $WAKEUP-EXT1.

If $on-any-high is true, the ESP32 will wake up if any pin in the mask is high.
If $on-any-high is false, then the behavior depends on the chip. An ESP32 will
  wake up if *all* pins in the mask are low. All other chips wake up if *any* pin in
  the mask is low.

The following GPIO pins can be used:
- ESP32: 0, 2, 4, 12-15, 25-27, 32-39
- ESP32-S2: 0-21
- ESP32-S3: 0-21

Support for the ESP32-C3 is not yet implemented.

# Examples

Wake up when GPIO pin 33 goes high:
```
esp32.enable-external-wakeup (1 << 33) true
```
*/
enable-external-wakeup pin-mask/int on-any-high/bool -> none:
  #primitive.esp32.enable-external-wakeup

ext1-wakeup-status pin-mask/int -> int:
  #primitive.esp32.ext1-wakeup-status

/**
Enables waking up from touchpad triggers.
The ESP32 wakes up if any configured pin has its value drop below their threshold.
Use $touchpad-wakeup-status to find which pin has triggered the wakeup.

If the ESP32 wakes up due to the touchpad, then $reset-reason is set to
  $RESET-DEEPSLEEP and $wakeup-cause is set to $WAKEUP-TOUCHPAD.
*/
enable-touchpad-wakeup -> none:
  #primitive.esp32.enable-touchpad-wakeup

/**
Returns the pin number that triggered the wakeup.

Returns -1 if the wakeup wasn't caused by a touchpad.
*/
touchpad-wakeup-status -> int:
  #primitive.esp32.touchpad-wakeup-status

/**
Adjusts the real-time clock with the specified $adjustment.

The adjustment may not be visible immediately through calls to
  $Time.now in case techniques like time smearing are used to
  prevent large jumps in time.
*/
adjust-real-time-clock adjustment/Duration -> none:
  new ::= Time.now + adjustment
  set-real-time-clock_ new.s-since-epoch new.ns-part

/**
Sets the real-time clock to the new $time.

The new time is visible immediately through calls to $Time.now.
*/
set-real-time-clock time/Time -> none:
  set-real-time-clock_ time.s-since-epoch time.ns-part

set-real-time-clock_ seconds/int ns/int -> none:
  #primitive.core.set-real-time-clock

/** The WiFi MAC address of the ESP32. */
mac-address -> ByteArray:
  #primitive.esp32.get-mac-address

/**
Size of the user accessible RTC memory.

Deprecated.
*/
RTC-MEMORY-SIZE ::= 4096

/**
Constructs a $ByteArray backed by the RTC user data.

Deprecated. Use $storage.Bucket instead.

# Advanced
RTC memory is volatile memory that is powered during deep sleep. RTC memory is
  random access and significantly faster than flash memory.

It is recommended to ensure the integrity of the stored data with a checksum.

There is only one RTC memory on the device, so all tasks or processes have
  access to the same RTC memory.
*/
rtc-user-bytes -> ByteArray:
  #primitive.core.rtc-user-bytes

/**
Sends (as a system message) a report over the usage of memory at the OS level.
*/
memory-page-report -> none:
  report := memory-page-report_
  send-trace-message report

memory-page-report_ -> ByteArray:
  #primitive.esp32.memory-page-report

/**
Sends (as a system message) a detailed report over the usage of memory at the OS level.
*/
dump-heap -> none:
  report := dump-heap_ 300
  send-trace-message report

dump-heap_ slack/int -> ByteArray:
  #primitive.core.dump-heap

/**
Initializes the watchdog timer.

If there is an interval of $ms milliseconds between calls to $watchdog-reset,
  the ESP32 will reset.

Use $watchdog-deinit to disable the watchdog timer.

Deprecated. Use $watchdog.start instead.
*/
watchdog-init --ms/int -> none:
  #primitive.esp32.watchdog-init

/**
Resets the watchdog timer.

See $watchdog-init.

Deprecated. Use $watchdog.feed instead.
*/
watchdog-reset -> none:
  #primitive.esp32.watchdog-reset

/**
Disables the watchdog timer.

Deprecated. Use $watchdog.stop instead.
*/
watchdog-deinit -> none:
  #primitive.esp32.watchdog-deinit

/**
Sets the power management configuration.

See the documentation for the ESP32 power management for more details.
https://docs.espressif.com/projects/esp-idf/en/stable/esp32/api-reference/system/power_management.html
*/
pm-configure --min-frequency-mhz/int --max-frequency-mhz/int --enable-light-sleep/bool:
  pm-configure_ min-frequency-mhz max-frequency-mhz enable-light-sleep

pm-configure_ min-frequency-mhz/int max-frequency-mhz/int enable-light-sleep/bool -> none:
  #primitive.esp32.pm-configure

/**
Returns the current power management min-frequency in MHz.
*/
pm-min-frequency-mhz -> int:
  config := pm-get-configuration_
  return config[0]

/**
Returns the current power management max-frequency in MHz.
*/
pm-max-frequency-mhz -> int:
  config := pm-get-configuration_
  return config[1]

/**
Returns whether the current power management has light-sleep enabled.
*/
pm-light-sleep-enabled -> bool:
  config := pm-get-configuration_
  return config[2]

pm-get-configuration_ -> Array_:
  #primitive.esp32.pm-get-configuration

/**
The ESP32 power management lock.

If the lock is held, then the corresponding power management configuration is locked
  to the max frequency (for CPU and APB) or the light sleep is disabled.
*/
class PmLock:
  static CPU-FREQUENCY_ ::= 0
  static APB-FREQUENCY_ ::= 1
  static NO-LIGHT-SLEEP_ ::= 2

  /**
  Dumps the current power management locks to stdout.
  */
  static dump -> none:
    #primitive.esp32.pm-locks-dump

  resource_ /ByteArray? := null

  constructor.cpu-frequency name/string:
    return PmLock.private_ CPU-FREQUENCY_ name

  constructor.abp-frequency name/string:
    return PmLock.private_ APB-FREQUENCY_ name

  constructor.no-light-sleep name/string:
    return PmLock.private_ NO-LIGHT-SLEEP_ name

  constructor.private_ type/int name/string:
    // First, so that somebody closes the lock if there isn't enough memory for it.
    resource_ = create-with-finalizer_ this (:: close):
      pm-lock-new_ resource-freeing-module_ type name

  close -> none:
    if not resource_: return
    pm-lock-del_ resource_
    resource_ = null
    remove-finalizer this

  acquire -> none:
    pm-lock-acquire_ resource_

  release -> none:
    pm-lock-release_ resource_

  do [block]:
    acquire
    try:
      block.call
    finally:
      release

pm-lock-new_ resource-freeing-module/ByteArray type/int name/string -> ByteArray:
  #primitive.esp32.pm-lock-new

pm-lock-del_ resource/ByteArray:
  #primitive.esp32.pm-lock-del

pm-lock-acquire_ resource/ByteArray:
  #primitive.esp32.pm-lock-acquire

pm-lock-release_ resource/ByteArray:
  #primitive.esp32.pm-lock-release

/**
Reads the clock of the Wi-Fi access point.

All devices that are connected to the same access point have the same time, with a
  difference of some microseconds. It can jump when the device connects again.

Calls the $block with the time of the access point, the time of this device, and
  how long it took to read the first one. All of them are in microseconds. The time
  of this device is the same one that `i2s.Bus.received` uses.
The time of the access point is 0 if there is no connection.
*/
wifi-time [block] -> any:
  result := ByteArray 24
  wifi-time_ result
  return block.call
      io.LITTLE-ENDIAN.int64 result 0
      io.LITTLE-ENDIAN.int64 result 8
      io.LITTLE-ENDIAN.int64 result 16

wifi-time_ result/ByteArray -> none:
  #primitive.esp32.wifi-time
