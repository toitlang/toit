// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

#pragma once

#include "top.h"

#ifdef TOIT_ESP32

#if (defined(CONFIG_IDF_TARGET_ESP32) && defined(CONFIG_ULP_COPROC_TYPE_FSM)) || \
    (defined(CONFIG_IDF_TARGET_ESP32S2) && defined(CONFIG_ULP_COPROC_TYPE_RISCV)) || \
    (defined(CONFIG_IDF_TARGET_ESP32S3) && defined(CONFIG_ULP_COPROC_TYPE_RISCV)) || \
    (defined(CONFIG_IDF_TARGET_ESP32C6) && defined(CONFIG_ULP_COPROC_TYPE_LP_CORE))
#define TOIT_ULP
#endif

namespace toit {

// Support for programs that run on the ULP coprocessor.
//
// A ULP program survives deep sleep and the end of the process that started
// it. Its state is thus only kept in the RTC memory and never in a resource.
class Ulp {
 public:
  // Target IDs. Keep in sync with `src/compiler/ulp.cc` and `lib/esp32/ulp.toit`.
  static const int TARGET_ESP32 = 0;
  static const int TARGET_ESP32S2 = 1;
  static const int TARGET_ESP32S3 = 2;
  static const int TARGET_ESP32C6 = 3;

  // The header at the beginning of the ULP memory.
  // Keep in sync with `src/compiler/ulp.cc` and `lib/esp32/ulp.toit`.
  // On ESP32-S2 and ESP32-S3, word 0 is the RV32I reset vector (`jal x0, entry`),
  // so the header starts at word 1.
  // On ESP32-C6, words 0..11 hold the header and LP-timer sleep ticks, and word 32
  // (offset 0x80) is the RV32I reset vector (`jal x0, entry`).
#if defined(CONFIG_IDF_TARGET_ESP32S2) || defined(CONFIG_IDF_TARGET_ESP32S3)
  static const int HEADER_OFFSET = 1;
  static const int HEADER_TIMER_RELOAD = HEADER_OFFSET + 10;
  static const int HEADER_TIMER_COUNT = HEADER_OFFSET + 11;
  static const int SLOTS_START = 13;
#elif defined(CONFIG_IDF_TARGET_ESP32C6)
  static const int HEADER_OFFSET = 0;
  static const int HEADER_SLEEP_TICKS_LOW = 10;
  static const int HEADER_SLEEP_TICKS_HIGH = 11;
  static const int RESET_VECTOR_WORD = 32;
  static const int SLOTS_START = 33;
#else
  static const int HEADER_OFFSET = 0;
  static const int SLOTS_START = 10;
#endif

  // The ULP FSM can only access the lower 16 bits of a word. All fields that are
  // accessed by the ULP are thus 16 bits wide (except C6 sleep ticks).
  static const int HEADER_MAGIC = HEADER_OFFSET + 0;          // Only valid once the program is started.
  static const int HEADER_ID = HEADER_OFFSET + 1;             // Hash of the program.
  static const int HEADER_PINS_LOW = HEADER_OFFSET + 2;       // Mask of GPIOs 0-31 owned by the ULP.
  static const int HEADER_PINS_HIGH = HEADER_OFFSET + 3;      // Mask of GPIOs 32-39 owned by the ULP.
  static const int HEADER_FLAGS = HEADER_OFFSET + 4;
  static const int HEADER_ENTRY = HEADER_OFFSET + 5;
  static const int HEADER_STATUS = HEADER_OFFSET + 6;         // Written by the ULP.
  static const int HEADER_ERROR_POSITION = HEADER_OFFSET + 7; // Written by the ULP.
  static const int HEADER_WAKE_PENDING = HEADER_OFFSET + 8;   // Written by the ULP.
  static const int HEADER_RESUME = HEADER_OFFSET + 9;         // Written by the ULP.
  static const int HEADER_SIZE = 10;

  static const uint32 MAGIC = 0x55A7C0DE;
  static const uint32 FLAG_ADC = 1;
  // The remaining bits are a mask of the pins that are also available as
  // `gpio.Pin`. The mask is indexed by the RTC-GPIO / LP-IO number.
  static const int SHARED_PINS_SHIFT = 8;

  // Called on boot when the RTC memory isn't valid anymore.
  // Stops the ULP, as the program belongs to a different firmware.
  static void on_rtc_reset();

  // Called on boot when RTC memory is still valid (e.g. wakeup from deep sleep).
  // Re-acquires peripheral clock references needed by a surviving ULP program.
  static void on_boot();

  // Called just before going into deep sleep.
  // Keeps the peripherals that are needed by a running program powered.
  static void on_deep_sleep_start();

  // Whether the given pin is used by a running program.
  static bool owns_pin(int num);

#ifdef TOIT_ULP
  // Whether the given pin is used by a program that hasn't been stopped yet.
  // The program might have ended already.
  static bool has_pin(int num);

  // Whether the given pin is used by a program, and the main processor can
  // access it with a `gpio.Pin`. The pin is then connected to the RTC/LP
  // peripheral, and not to the normal GPIO peripheral.
  static bool shares_pin(int num);

  // Whether the RTC/LP configuration of the pin is the same as the given one.
  static bool has_config(int num, int gpio_config_flags);

  static int get_level(int num);
  static int get_output_level(int num);
  static void set_level(int num, int value);
#else
  static bool has_pin(int num) { return false; }
  static bool shares_pin(int num) { return false; }
  static bool has_config(int num, int gpio_config_flags) { return false; }
  static int get_level(int num) { return 0; }
  static int get_output_level(int num) { return 0; }
  static void set_level(int num, int value) {}
#endif
};

} // namespace toit

#endif  // TOIT_ESP32
