// Copyright (C) 2021 Toitware ApS.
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

#include "../top.h"

#if (defined(CONFIG_IDF_TARGET_ESP32) || defined(CONFIG_IDF_TARGET_ESP32S2) || defined(CONFIG_IDF_TARGET_ESP32S3)) && __has_include(<driver/touch_sensor.h>)
#define TOIT_HAS_LEGACY_TOUCH 1

// Keep legacy v1/v2 touch sensor support on ESP32/S2/S3 without failing under -Werror.
#pragma GCC diagnostic push
#pragma GCC diagnostic ignored "-Wcpp"
#include <driver/touch_sensor.h>
#pragma GCC diagnostic pop

#define TOIT_TOUCH_WAKEUP 1

namespace toit {

int touch_pad_to_pin_num(touch_pad_t pad);

// Signals the touch-pad peripheral that it should not deinit when not used anymore.
// This is primarily used to allow wakeup from deep-sleep.
void keep_touch_active();

// Whether the pin is a touch pad that can wake up the chip from deep sleep.
bool is_touch_wakeup_pin(int num);

// Must be called before going into deep sleep, when no program is running anymore.
void touch_on_deep_sleep_start();

} // namespace toit

#endif
