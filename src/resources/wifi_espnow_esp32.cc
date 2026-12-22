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

#include "../top.h"

#if defined(TOIT_ESP32) && (!defined(CONFIG_IDF_TARGET_ESP32P4))
#if defined(CONFIG_TOIT_ENABLE_WIFI) || defined(CONFIG_TOIT_ENABLE_ESPNOW)

#include <esp_heap_caps.h>

#include "wifi_espnow_esp32.h"
#include "../resource_pool.h"

namespace toit {

// Only allow one instance of WiFi or ESPNow running.
ResourcePool<int, kInvalidWifiEspnow> wifi_espnow_pool(
  0
);

// The driver stays initialized until wifi_driver_deinit; esp_wifi_init returns
// at once until then.
static bool wifi_driver_initialized = false;
// Whether the driver was started since boot (its first start calibrates the
// PHY).
static bool wifi_driver_started = false;

// An initialization and the first start of the driver must not run
// out of memory:
// - An initialization that runs out of memory keeps the static RX buffers
//   it got: ESP-IDF prints "Expected to init 10 rx buffer, actual is N", and
//   its error path can't deinitialize the half-initialized driver ("Failed
//   to deinit Wi-Fi driver (0x3001)"), so N x 1.6 KB stay allocated until
//   the next restart, and every retry loses more.
// - The first start allocates the PHY calibration data in the WiFi task
//   and ESP-IDF aborts if it can't ("phy_init: failed to allocate memory for
//   RF calibration data").
// So before an initialization the RX buffers and room for the rest
// of the initialization and the first start, and before the first start the
// room for the start, are allocated and freed: if that fails, the call fails
// with MALLOC_FAILED (ESP_ERR_NO_MEM) before the driver has allocated
// anything, and a later call can try again. The block counts are estimates.
static const int WIFI_RX_BUFFER_PROBE_SIZE = 1664;
static const int WIFI_PROBE_BLOCK_SIZE = 4096;
static const int WIFI_INIT_PROBE_BLOCKS = 6;
static const int WIFI_START_PROBE_BLOCKS = 3;

static bool wifi_memory_available(int rx_buffers, int blocks) {
  void* allocations[CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM + WIFI_INIT_PROBE_BLOCKS];
  const int count = rx_buffers + blocks;
  bool ok = true;
  for (int i = 0; i < count; i++) {
    int size = i < rx_buffers ? WIFI_RX_BUFFER_PROBE_SIZE : WIFI_PROBE_BLOCK_SIZE;
    allocations[i] = ok ? heap_caps_malloc(size, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT) : null;
    if (allocations[i] == null) ok = false;
  }
  for (int i = 0; i < count; i++) heap_caps_free(allocations[i]);
  return ok;
}

static bool wifi_driver_init_memory_available() {
  return wifi_driver_initialized ||
      wifi_memory_available(CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM, WIFI_INIT_PROBE_BLOCKS);
}

bool wifi_driver_start_memory_available() {
  return wifi_driver_started || wifi_memory_available(0, WIFI_START_PROBE_BLOCKS);
}

esp_err_t wifi_driver_init(const wifi_init_config_t* config) {
  if (!wifi_driver_init_memory_available()) return ESP_ERR_NO_MEM;
  esp_err_t err = esp_wifi_init(config);
  if (err == ESP_OK) wifi_driver_initialized = true;
  return err;
}

esp_err_t wifi_driver_deinit() {
  esp_err_t err = esp_wifi_deinit();
  if (err == ESP_OK) wifi_driver_initialized = false;
  return err;
}

esp_err_t wifi_driver_start() {
  esp_err_t err = esp_wifi_start();
  if (err == ESP_OK) wifi_driver_started = true;
  return err;
}

} // namespace toit

#endif // CONFIG_TOIT_ENABLE_WIFI || CONFIG_TOIT_ENABLE_ESPNOW
#endif // TOIT_ESP32 && !CONFIG_IDF_TARGET_ESP32P4
