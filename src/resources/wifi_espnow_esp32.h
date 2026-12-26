// Copyright (C) 2024 Toitware ApS.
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

#if !defined(CONFIG_IDF_TARGET_ESP32P4)
#include <esp_wifi.h>
#endif

#include "../resource_pool.h"

namespace toit {

const int kInvalidWifiEspnow = -1;

extern ResourcePool<int, kInvalidWifiEspnow> wifi_espnow_pool;

#if !defined(CONFIG_IDF_TARGET_ESP32P4)
// Variants of the ESP-IDF functions that keep track of the state of the driver,
// which WiFi and ESP-NOW share. The initialization returns ESP_ERR_NO_MEM before
// it allocates anything if there isn't enough memory for all of it.
esp_err_t wifi_driver_init(const wifi_init_config_t* config);
esp_err_t wifi_driver_deinit();

// Call wifi_driver_start_memory_available first, before changing any state that
// a failed start would have to undo.
bool wifi_driver_start_memory_available();
esp_err_t wifi_driver_start();
#endif

}  // namespace toit
