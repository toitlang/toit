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

// The WiFi driver initialized at boot (Kconfig choice TOIT_WIFI_INIT_AT_BOOT:
// never; always; or (the default) only when the firmware's configuration has a
// WiFi SSID), so that its resident memory lies with the boot allocations at
// the bottom of the heap instead of wherever the first WiFi connect finds
// room between the Toit heap pages (src/resources/wifi_esp32.cc,
// src/wifi_boot_esp32.cc). The hook is a macro that expands to nothing
// without the option, so a default build is unchanged; it is used on the
// line of an existing statement.

#include "top.h"

#if defined(TOIT_ESP32) && defined(CONFIG_TOIT_ENABLE_WIFI) && \
    (defined(CONFIG_TOIT_WIFI_INIT_AT_BOOT_ALWAYS) || defined(CONFIG_TOIT_WIFI_INIT_AT_BOOT_CONFIGURED))

namespace toit {

// Initializes the WiFi driver (src/resources/wifi_esp32.cc); with the
// "configured" value only if wifi_configured_in_firmware().
void wifi_init_at_boot();

// Whether the firmware's configuration (the --config of `toit tool
// firmware flash`, firmware.config in Toit) holds a WiFi SSID.
bool wifi_configured_in_firmware();

}  // namespace toit

#define TOIT_WIFI_INIT_AT_BOOT() toit::wifi_init_at_boot()

#else

#define TOIT_WIFI_INIT_AT_BOOT() do {} while (false)

#endif
