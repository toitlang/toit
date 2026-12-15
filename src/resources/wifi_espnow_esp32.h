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

#pragma once

#include "../resource_pool.h"
#ifdef CONFIG_TOIT_ENABLE_RAW_WIFI
#include <esp_wifi.h>
#endif

namespace toit {

const int kInvalidWifiEspnow = -1;

extern ResourcePool<int, kInvalidWifiEspnow> wifi_espnow_pool;

#ifdef CONFIG_TOIT_ENABLE_RAW_WIFI
// The three clients have independent lifetimes but share one physical radio.
esp_err_t acquire_wifi_interface(wifi_interface_t interface, wifi_config_t* config, bool power_save);
void release_wifi_interface(wifi_interface_t interface);
esp_err_t acquire_espnow_radio(int channel);
void release_espnow_radio();
#endif

}  // namespace toit
