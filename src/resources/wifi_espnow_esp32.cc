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
#include <esp_idf_version.h>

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
// So before an initialization the memory for it and for the first start, and
// before the first start the memory for the start, are allocated and freed: if
// that fails, the call fails with MALLOC_FAILED (ESP_ERR_NO_MEM) before the
// driver has allocated anything, and a later call can try again.
#if defined(CONFIG_IDF_TARGET_ESP32) && \
    ESP_IDF_VERSION >= ESP_IDF_VERSION_VAL(5, 4, 0) && ESP_IDF_VERSION < ESP_IDF_VERSION_VAL(5, 5, 0) && \
    CONFIG_ESP_WIFI_RX_MGMT_BUF_NUM_DEF <= 5 && !defined(CONFIG_ESP_WIFI_STATIC_TX_BUFFER)
// The blocks that the driver of ESP-IDF 5.4 allocates, in the same order. When
// memory is short, there is often enough of it, but not in whole pages. So
// asking for larger blocks than necessary would keep the WiFi off for no reason.
// Asking for too little would leak buffers. So these sizes are only used for the
// version and the kinds of buffers they were measured with.
static const uint16 WIFI_INIT_PROBE_SIZES[] = {
  1692,
  6656,  // The stack of the WiFi task. Needs two pages next to each other.
  3900,
  1024,  // Only temporary.
  596, 596, 596, 596, 596,  // The buffers for management frames.
  // About 2.2 KB in up to 33 blocks of at most 364 bytes, and a reserve.
  364, 364, 364, 364, 364, 364, 364, 364,
};
static const uint16 WIFI_START_PROBE_SIZES[] = {
  1904,  // The calibration data.
  952, 588,
  // Small blocks, and a reserve.
  512, 512, 512, 512,
};
static const int WIFI_RX_BUFFER_PROBE_SIZE = 1604;
#else
// Estimates.
static const uint16 WIFI_INIT_PROBE_SIZES[] = { 4096, 4096, 4096 };
static const uint16 WIFI_START_PROBE_SIZES[] = { 4096, 4096, 4096 };
static const int WIFI_RX_BUFFER_PROBE_SIZE = 1664;
#endif

static bool wifi_memory_available(bool for_init) {
  const int init_count = for_init ? ARRAY_SIZE(WIFI_INIT_PROBE_SIZES) : 0;
  const int rx_end = init_count + (for_init ? CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM : 0);
  const int count = rx_end + ARRAY_SIZE(WIFI_START_PROBE_SIZES);
  void* allocations[ARRAY_SIZE(WIFI_INIT_PROBE_SIZES) + CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM +
                    ARRAY_SIZE(WIFI_START_PROBE_SIZES)];
  int allocated = 0;
  while (allocated < count) {
    int size;
    if (allocated < init_count) {
      size = WIFI_INIT_PROBE_SIZES[allocated];
    } else if (allocated < rx_end) {
      size = WIFI_RX_BUFFER_PROBE_SIZE;
    } else {
      size = WIFI_START_PROBE_SIZES[allocated - rx_end];
    }
    void* allocation = heap_caps_malloc(size, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
    if (allocation == null) break;
    allocations[allocated++] = allocation;
  }
  for (int i = 0; i < allocated; i++) heap_caps_free(allocations[i]);
  return allocated == count;
}

static bool wifi_driver_init_memory_available() {
  return wifi_driver_initialized || wifi_memory_available(true);
}

bool wifi_driver_start_memory_available() {
  return wifi_driver_started || wifi_memory_available(false);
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
