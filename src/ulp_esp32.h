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

#if defined(CONFIG_IDF_TARGET_ESP32) && defined(CONFIG_ULP_COPROC_TYPE_FSM)
#define TOIT_ULP
#endif

namespace toit {

// Support for programs that run on the ULP coprocessor.
//
// A ULP program survives deep sleep and the end of the process that started
// it. Its state is thus only kept in the RTC memory and never in a resource.
class Ulp {
 public:
  // The header at the beginning of the ULP memory.
  // Keep in sync with `src/compiler/ulp.cc` and `lib/esp32/ulp.toit`.
  // The ULP can only access the lower 16 bits of a word. All fields that are
  // accessed by the ULP are thus 16 bits wide.
  static const int HEADER_MAGIC = 0;         // Only valid once the program is started.
  static const int HEADER_ID = 1;            // Hash of the program.
  static const int HEADER_PINS_LOW = 2;      // Mask of GPIOs 0-31 that are owned by the ULP.
  static const int HEADER_PINS_HIGH = 3;     // Mask of GPIOs 32-39 that are owned by the ULP.
  static const int HEADER_FLAGS = 4;
  static const int HEADER_ENTRY = 5;
  static const int HEADER_STATUS = 6;        // Written by the ULP.
  static const int HEADER_ERROR_POSITION = 7;  // Written by the ULP.
  static const int HEADER_WAKE_PENDING = 8;  // Written by the ULP.
  static const int HEADER_RESUME = 9;        // Written by the ULP.
  static const int HEADER_SIZE = 10;

  static const uint32 MAGIC = 0x55A7C0DE;
  static const uint32 FLAG_ADC = 1;
  // The remaining bits are a mask of the pins that are also available as
  // `gpio.Pin`. The mask is indexed by the RTC-GPIO number.
  static const int SHARED_PINS_SHIFT = 8;

  // Called on boot when the RTC memory isn't valid anymore.
  // Stops the ULP, as the program belongs to a different firmware.
  static void on_rtc_reset();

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
  // access it with a `gpio.Pin`. The pin is then connected to the RTC
  // peripheral, and not to the normal GPIO peripheral.
  static bool shares_pin(int num);

  // Whether the RTC configuration of the pin is the same as the given one.
  static bool has_config(int num, int gpio_config_flags);

  static int get_level(int num);
  static void set_level(int num, int value);
#else
  static bool has_pin(int num) { return false; }
  static bool shares_pin(int num) { return false; }
  static bool has_config(int num, int gpio_config_flags) { return false; }
  static int get_level(int num) { return 0; }
  static void set_level(int num, int value) {}
#endif
};

} // namespace toit

#endif  // TOIT_ESP32
