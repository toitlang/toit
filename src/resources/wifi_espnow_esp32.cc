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
#if defined(CONFIG_TOIT_ENABLE_WIFI) || defined(CONFIG_TOIT_ENABLE_RAW_WIFI) || \
    defined(CONFIG_TOIT_ENABLE_ESPNOW)

#include "wifi_espnow_esp32.h"
#include "../resource_pool.h"

#ifdef CONFIG_TOIT_ENABLE_RAW_WIFI
#include <esp_heap_caps.h>
#include <esp_log.h>
#include <esp_random.h>
#include "freertos/FreeRTOS.h"
#include "freertos/semphr.h"
#endif

namespace toit {

// Stock Wi-Fi and the shared raw driver each need exclusive hardware access.
ResourcePool<int, kInvalidWifiEspnow> wifi_espnow_pool(
  0
);

#ifdef CONFIG_TOIT_ENABLE_RAW_WIFI
namespace {

// Only init and teardown take this lock. The Wi-Fi callbacks never do.
class RadioLock {
 public:
  RadioLock() {
    if (xSemaphoreTake(mutex(), portMAX_DELAY) != pdTRUE) FATAL("cannot lock Wi-Fi driver");
  }
  ~RadioLock() { xSemaphoreGive(mutex()); }

 private:
  static SemaphoreHandle_t mutex() {
    static StaticSemaphore_t storage;
    static SemaphoreHandle_t handle = xSemaphoreCreateMutexStatic(&storage);
    return handle;
  }
};

enum Role { STATION = 1, ACCESS_POINT = 2, ESP_NOW = 4 };
int roles = 0;
int driver_id = kInvalidWifiEspnow;
bool station_power_save = false;

wifi_mode_t mode_for(int users) {
  // ESP-NOW peers use the station MAC for their entire lifetime.
  if (!(users & ACCESS_POINT)) return WIFI_MODE_STA;
  if (users & (STATION | ESP_NOW)) return WIFI_MODE_APSTA;
  return WIFI_MODE_AP;
}

// Enabling an interface on an already started driver activates its previous
// configuration before set_config is allowed. Never expose a default open AP
// or a previous user's credentials during that interval.
esp_err_t park_ap() {
  wifi_config_t config = {};
  memcpy(config.ap.ssid, "Toit", 4);
  config.ap.ssid_len = 4;
  config.ap.ssid_hidden = 1;
  config.ap.channel = 1;
  config.ap.max_connection = 1;
  config.ap.authmode = WIFI_AUTH_WPA2_PSK;
  config.ap.pairwise_cipher = WIFI_CIPHER_TYPE_CCMP;
  config.ap.beacon_interval = 100;
  uint8 random[16];
  esp_fill_random(random, sizeof(random));
  const char* hex = "0123456789abcdef";
  for (size_t i = 0; i < sizeof(random); i++) {
    config.ap.password[2 * i] = hex[random[i] >> 4];
    config.ap.password[2 * i + 1] = hex[random[i] & 15];
  }
  return esp_wifi_set_config(WIFI_IF_AP, &config);
}

// Checks that the driver can be initialized and started without running out of
// memory. ESP-IDF doesn't recover from that:
// - An initialization that fails keeps the static receive buffers that it
//   already has. They stay allocated until the next restart, and every retry
//   loses more memory.
// - The first start allocates the PHY calibration data in the Wi-Fi task and
//   aborts when there is no memory for it.
// The sizes are estimates.
bool radio_memory_available(int rx_buffers) {
  const int kRxBufferSize = 1664;
  const int kBlockSize = 4096;
  const int kBlocks = 6;
  void* allocations[CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM + kBlocks];
  int count = rx_buffers + kBlocks;
  ASSERT(count <= static_cast<int>(sizeof(allocations) / sizeof(allocations[0])));
  bool available = true;
  int allocated = 0;
  while (allocated < count) {
    int size = allocated < rx_buffers ? kRxBufferSize : kBlockSize;
    void* allocation = heap_caps_malloc(size, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
    if (allocation == null) {
      available = false;
      break;
    }
    allocations[allocated++] = allocation;
  }
  while (allocated > 0) heap_caps_free(allocations[--allocated]);
  return available;
}

esp_err_t initialize_radio() {
  driver_id = wifi_espnow_pool.any();
  if (driver_id == kInvalidWifiEspnow) return ESP_ERR_INVALID_STATE;
  wifi_init_config_t init_config = WIFI_INIT_CONFIG_DEFAULT();
  init_config.nvs_enable = 0;
  if (!OS::use_spiram_for_heap()) {
    init_config.cache_tx_buf_num = 0;
    init_config.feature_caps &= ~CONFIG_FEATURE_CACHE_TX_BUF_BIT;
    // Keep at least the full block-ACK window available to the receiver.
    if (init_config.static_rx_buf_num > 6 && init_config.rx_ba_win <= 6) init_config.static_rx_buf_num = 6;
    if (init_config.dynamic_tx_buf_num > 8) init_config.dynamic_tx_buf_num = 8;
  }
  esp_err_t error = radio_memory_available(init_config.static_rx_buf_num)
      ? esp_wifi_init(&init_config)
      : ESP_ERR_NO_MEM;
  if (error != ESP_OK) {
    wifi_espnow_pool.put(driver_id);
    driver_id = kInvalidWifiEspnow;
  }
  return error;
}

void shutdown_radio() {
  esp_wifi_stop();
  esp_wifi_deinit();
  wifi_espnow_pool.put(driver_id);
  driver_id = kInvalidWifiEspnow;
}

esp_err_t configure_role(Role role, wifi_config_t* config, int channel) {
  esp_err_t error;
  if (roles == 0) {
    error = esp_wifi_set_storage(WIFI_STORAGE_RAM);
    if (error != ESP_OK) return error;
    if (role != ACCESS_POINT) {
      error = esp_wifi_set_mode(WIFI_MODE_AP);
      if (error != ESP_OK) return error;
      error = park_ap();
      if (error != ESP_OK) return error;
    }
  }
  wifi_mode_t mode = mode_for(roles | role);
  if (roles == 0 || mode != mode_for(roles)) {
    error = esp_wifi_set_mode(mode);
    if (error != ESP_OK) return error;
  }
  if (config != null) {
    error = esp_wifi_set_config(role == STATION ? WIFI_IF_STA : WIFI_IF_AP, config);
    if (error != ESP_OK) return error;
  }
  if (roles == 0) {
    error = esp_wifi_start();
    if (error != ESP_OK) return error;
  }
  if (role == ESP_NOW) {
    if (roles == 0) {
      if (channel != 0) {
        error = esp_wifi_set_channel(channel, WIFI_SECOND_CHAN_NONE);
        if (error != ESP_OK) return error;
      }
      uint8 protocol;
      error = esp_wifi_get_protocol(WIFI_IF_STA, &protocol);
      if (error != ESP_OK) return error;
      return esp_wifi_set_protocol(WIFI_IF_STA, protocol | WIFI_PROTOCOL_LR);
    }
    if (channel != 0) {
      uint8 current;
      wifi_second_chan_t second;
      error = esp_wifi_get_channel(&current, &second);
      if (error != ESP_OK) return error;
      if (channel != current) return ESP_ERR_INVALID_ARG;
    }
  }
  return ESP_OK;
}

void set_power_save() {
  // ESP-NOW needs the receiver awake. A station's requested policy resumes
  // when the other roles have gone away.
  esp_wifi_set_ps(roles == STATION && station_power_save ? WIFI_PS_MIN_MODEM : WIFI_PS_NONE);
}

esp_err_t acquire(Role role, wifi_config_t* config, bool power_save, int channel) {
  RadioLock lock;
  if (roles & role) return ESP_ERR_INVALID_STATE;
  if (roles == 0) {
    esp_err_t error = initialize_radio();
    if (error != ESP_OK) return error;
  }
  esp_err_t error = configure_role(role, config, channel);
  if (error != ESP_OK) {
    if (roles == 0) shutdown_radio();
    else if (mode_for(roles) != mode_for(roles | role)) esp_wifi_set_mode(mode_for(roles));
    return error;
  }
  roles |= role;
  if (role == STATION) station_power_save = power_save;
  set_power_save();
  return ESP_OK;
}

void release(Role role) {
  RadioLock lock;
  ASSERT(roles & role);
  wifi_mode_t previous = mode_for(roles);
  roles &= ~role;
  if (roles == 0) {
    shutdown_radio();
    return;
  }
  if (role == STATION) esp_wifi_disconnect();
  if (role == ACCESS_POINT) {
    esp_err_t error = park_ap();
    if (error != ESP_OK) ESP_LOGE("raw_wifi", "clearing AP configuration failed: %s", esp_err_to_name(error));
  }
  if (previous != mode_for(roles)) {
    esp_err_t error = esp_wifi_set_mode(mode_for(roles));
    if (error != ESP_OK) ESP_LOGE("raw_wifi", "Wi-Fi mode change failed: %s", esp_err_to_name(error));
  }
  set_power_save();
}

}  // namespace

esp_err_t acquire_wifi_interface(wifi_interface_t interface, wifi_config_t* config, bool power_save) {
  return acquire(interface == WIFI_IF_AP ? ACCESS_POINT : STATION, config, power_save, 0);
}

void release_wifi_interface(wifi_interface_t interface) {
  release(interface == WIFI_IF_AP ? ACCESS_POINT : STATION);
}

esp_err_t acquire_espnow_radio(int channel) {
  return acquire(ESP_NOW, null, false, channel);
}

void release_espnow_radio() {
  release(ESP_NOW);
}
#endif  // CONFIG_TOIT_ENABLE_RAW_WIFI

} // namespace toit

#endif // CONFIG_TOIT_ENABLE_WIFI || CONFIG_TOIT_ENABLE_RAW_WIFI || CONFIG_TOIT_ENABLE_ESPNOW
#endif // TOIT_ESP32 && !CONFIG_IDF_TARGET_ESP32P4
