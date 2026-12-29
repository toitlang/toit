// Copyright (C) 2018 Toitware ApS.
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

#ifdef TOIT_ESP32

#include <esp_heap_caps.h>
#include <esp_wifi.h>
#include <nvs_flash.h>
#if defined(CONFIG_TOIT_ENABLE_WIFI)
#include <esp_netif.h>
#endif

#include "wifi_espnow_esp32.h"

#include "../resource.h"
#include "../rtc_memory_esp32.h"
#include "../objects.h"
#include "../objects_inline.h"
#include "../process.h"
#include "../primitive.h"
#include "../resource_pool.h"
#include "../vm.h"

#include "../event_sources/system_esp32.h"

namespace toit {
#if defined(CONFIG_TOIT_ENABLE_WIFI) && (!defined(CONFIG_IDF_TARGET_ESP32P4))
enum {
  WIFI_CONNECTED    = 1 << 0,
  WIFI_IP_ASSIGNED  = 1 << 1,
  WIFI_IP_LOST      = 1 << 2,
  WIFI_DISCONNECTED = 1 << 3,
  WIFI_RETRY        = 1 << 4,
  WIFI_SCAN_DONE    = 1 << 5,
};

// Once the WiFi driver is initialized it stays so (esp_wifi_init returns at
// once afterwards); only the error paths of the init primitive deinitialize
// it.
static bool wifi_driver_initialized = false;
// Whether the driver was started since boot (its first start calibrates the
// PHY).
static bool wifi_driver_started = false;

// The first initialization and the first start of the driver must not run
// out of memory:
// - An initialization that runs out of memory keeps the static RX buffers
//   it got: ESP-IDF prints "Expected to init 10 rx buffer, actual is N", and
//   its error path can't deinitialize the half-initialized driver ("Failed
//   to deinit Wi-Fi driver (0x3001)"), so N x 1.6 KB stay allocated until
//   the next restart. On a classic ESP32 whose sandboxes had grown before
//   the first connect, the failed attempts lost 1 to 38 buffers (2-63 KB,
//   all of the run-to-run variation of the "untagged" memory).
// - The first start allocates the PHY calibration data in the WiFi task
//   and ESP-IDF aborts if it can't ("phy_init: failed to allocate memory for
//   RF calibration data"; seen after an initialization that took the last
//   of the memory).
// So before the first initialization the RX buffers and room for the rest
// of the initialization and the first start, and before the first start the
// room for the start, are allocated and freed: if that fails, the call fails
// with MALLOC_FAILED (ESP_ERR_NO_MEM) before the driver has allocated
// anything, and the network service makes room (it stops sandboxes,
// system/out_of_memory.toit) before it tries again. The sandboxes' heaps
// don't grow into the room probed (it is below the growth mark).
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

static bool wifi_driver_start_memory_available() {
  return wifi_driver_started || wifi_memory_available(0, WIFI_START_PROBE_BLOCKS);
}

// The callers probe (wifi_driver_start_memory_available) before they set
// the state of the events to STARTING, so a failed probe leaves nothing to
// stop.
static esp_err_t wifi_driver_start() {
  esp_err_t err = esp_wifi_start();
  if (err == ESP_OK) wifi_driver_started = true;
  return err;
}

class WifiEvents;

class WifiResourceGroup : public ResourceGroup {
 public:
  TAG(WifiResourceGroup);
  WifiResourceGroup(Process* process, SystemEventSource* event_source, int id, esp_netif_t* netif)
      : ResourceGroup(process, event_source)
      , id_(id)
      , netif_(netif) {
    clear_ip_addresses();
  }

  // Keep in sync with the definitions in wifi.toit.
  static const int OWN_ADDRESS = 0;
  static const int MAIN_DNS_ADDRESS = 1;
  static const int BACKUP_DNS_ADDRESS = 2;
  static const int NUMBER_OF_ADDRESSES = 3;

  uint32 ip_address(int index) const { return ip_address_[index]; }
  bool has_ip_address(int index) const { return ip_address_[index] != 0; }

  void set_ip_address(int index, uint32 address) { ip_address_[index] = address; }
  void clear_ip_addresses() {
    for (int i = 0; i < NUMBER_OF_ADDRESSES; i++) {
      ip_address_[i] = 0;
    }
  }
  void get_dns();

  esp_err_t connect(WifiEvents* wifi, const char* ssid, const char* password);

  esp_err_t establish(WifiEvents* wifi, const char* ssid, const char* password, bool broadcast, int channel);

  esp_err_t init_scan(WifiEvents* wifi);

  esp_err_t start_scan(bool passive, int channel, uint32_t period_ms);

  // The records of a finished scan, taken from the driver by read_scan
  // (esp_wifi_scan_get_ap_records frees the driver's list) and kept until
  // read_scan has built its result: a read_scan that fails for want of
  // memory is called again from the start and finds them here.
  bool has_scan_records() const { return scan_records_ != null; }
  wifi_ap_record_t* scan_records() const { return scan_records_; }
  uint16_t scan_record_count() const { return scan_record_count_; }
  void set_scan_records(wifi_ap_record_t* records, uint16_t count) {
    clear_scan_records();
    scan_records_ = records;
    scan_record_count_ = count;
  }
  void clear_scan_records() {
    free(scan_records_);
    scan_records_ = null;
    scan_record_count_ = 0;
  }

  esp_err_t set_hostname(const char* hostname) {
    return esp_netif_set_hostname(netif_, hostname);
  }

  ~WifiResourceGroup() {
    clear_scan_records();
    esp_err_t err = ESP_OK;
    for (int i = 0; i < DEINIT_ATTEMPTS; i++) {
      // Similar to the disconnect and stop, we might get an error from the
      // esp-idf if a previous operation is still in process.
      // We will try to deinit the WiFi a few times before giving up.
      err = esp_wifi_stop();
      if (err == ESP_OK) break;
      // We couldn't stop. Wait a bit and try again.
      vTaskDelay(DEINIT_DELAY_MS / portTICK_PERIOD_MS);
    }
    FATAL_IF_NOT_ESP_OK(err);
    esp_netif_destroy_default_wifi(netif_);
    wifi_espnow_pool.put(id_);
  }

  uint32_t on_event(Resource* resource, word data, uint32_t state) override;

 private:
  int id_;
  esp_netif_t* netif_;
  uint32 ip_address_[NUMBER_OF_ADDRESSES];
  wifi_ap_record_t* scan_records_ = null;
  uint16_t scan_record_count_ = 0;

  // In STA mode, we allow the implementation to reconnect few times
  // on its own. This is useful to flush out weird state in the APs
  // that may not have noticed that the device has gone away and is
  // now attempting to re-authenticate.
  int reconnects_remaining_ = 0;

  uint32 on_event_wifi(Resource* resource, word data, uint32 state);
  uint32 on_event_ip(Resource* resource, word data, uint32 state);

  void cache_wifi_channel() {
    uint8 primary_channel;
    wifi_second_chan_t secondary_channel;
    if (esp_wifi_get_channel(&primary_channel, &secondary_channel) != ESP_OK) return;

    RtcMemory::set_wifi_channel(primary_channel);
  }

  static const int DEINIT_ATTEMPTS = 3;
  static const int DEINIT_DELAY_MS = 20;
};

class WifiEvents : public SystemResource {
 public:
  enum State {
    // The order of the states is important as we use numerical comparisons
    // to determine actions.
    STOPPED,
    STARTING,
    STARTED,
    CONNECTING,
    CONNECTED,
  };

  TAG(WifiEvents);
  explicit WifiEvents(WifiResourceGroup* group)
      : SystemResource(group, WIFI_EVENT)
      , disconnect_reason_(WIFI_REASON_UNSPECIFIED)
      , state_(STOPPED) {}

  ~WifiEvents() {
    // At this point we have been unregistered from the event source. The
    // state we have, is the last state that we received. It could be that
    // the device is in a different state now.
    // For example, if we asked to disconnect or stop, we might not yet have
    // received the success-event.
    State state = this->state();
    esp_err_t err = ESP_OK;
    if (state >= CONNECTING) {
      for (int i = 0; i < DISCONNECT_ATTEMPTS; i++) {
        err = esp_wifi_disconnect();
        if (err == ESP_OK) break;
        // We couldn't disconnect. Wait a bit and try again.
        // We really don't like doing this, as we are blocking the interpreter, but
        // we are likely in a shutdown, so there isn't much choice.
        vTaskDelay(DISCONNECT_DELAY_MS / portTICK_PERIOD_MS);
      }
    }
    FATAL_IF_NOT_ESP_OK(err);
    if (state >= STARTING) {
      for (int i = 0; i < STOP_ATTEMPTS; i++) {
        // Similar to the disconnect, we might get an error from the esp-idf
        // if a previous operation is still in process.
        // We will try to stop the WiFi a few times before giving up.
        err = esp_wifi_stop();
        if (err == ESP_OK) break;
        // We couldn't stop. Wait a bit and try again.
        vTaskDelay(STOP_DELAY_MS / portTICK_PERIOD_MS);
      }
    }
    FATAL_IF_NOT_ESP_OK(err);
  }

  uint8 disconnect_reason() const { return disconnect_reason_; }
  void set_disconnect_reason(uint8 reason) { disconnect_reason_ = reason; }

  State state() const { return state_; }
  void set_state(State state) { state_ = state; }

 private:
  friend class WifiResourceGroup;
  uint8 disconnect_reason_;
  State state_;

  static const int DISCONNECT_ATTEMPTS = 3;
  static const int DISCONNECT_DELAY_MS = 20;

  static const int STOP_ATTEMPTS = 3;
  static const int STOP_DELAY_MS = 20;
};

class WifiIpEvents : public SystemResource {
 public:
  TAG(WifiIpEvents);
  explicit WifiIpEvents(WifiResourceGroup* group)
      : SystemResource(group, IP_EVENT) {}
};

uint32 WifiResourceGroup::on_event_wifi(Resource* resource, word data, uint32 state) {
  SystemEvent* system_event = reinterpret_cast<SystemEvent*>(data);
  WifiEvents* events = static_cast<WifiEvents*>(resource);

  switch (system_event->id) {
    case WIFI_EVENT_STA_CONNECTED: {
      events->set_state(WifiEvents::CONNECTED);
      reconnects_remaining_ = 0;
      state |= WIFI_CONNECTED;
      cache_wifi_channel(); TOIT_IDF_DETAIL_ON_WIFI_CONNECTED();
      break;
    }

    case WIFI_EVENT_STA_DISCONNECTED: {
      events->set_state(WifiEvents::STARTED);
      uint8 reason = reinterpret_cast<wifi_event_sta_disconnected_t*>(system_event->event_data)->reason;
      events->set_disconnect_reason(reason);

      bool reconnect = false;
      uint32 outcome = WIFI_DISCONNECTED;
      switch (reason) {
        case WIFI_REASON_ASSOC_LEAVE:
        case WIFI_REASON_ASSOC_EXPIRE:
        case WIFI_REASON_AUTH_EXPIRE:
        case WIFI_REASON_HANDSHAKE_TIMEOUT:
          reconnect = true;
          // If we're not reconnecting, we will do a
          // delayed retry after waiting in Toit code.
          outcome = WIFI_RETRY;
          break;
        case WIFI_REASON_4WAY_HANDSHAKE_TIMEOUT:
        case WIFI_REASON_AUTH_FAIL:
        case WIFI_REASON_CONNECTION_FAIL:
          reconnect = true;
          break;
      }

      bool reconnecting = false;
      if (reconnect && reconnects_remaining_ > 0) {
        reconnects_remaining_--;
        events->set_state(WifiEvents::CONNECTING);
        reconnecting = esp_wifi_connect() == ESP_OK;
      }

      // If we're attempting to reconnect, we do not
      // update the state here. Instead we just wait
      // for the reconnect attempt to conclude.
      if (!reconnecting) {
        reconnects_remaining_ = 0;
        state |= outcome;
      }
      break;
    }

    case WIFI_EVENT_STA_START: {
      events->set_state(WifiEvents::STARTED);
      // If connecting fails here, we do not want to retry
      // because something is seriously wrong. We let the
      // higher level code know that we're disconnected and
      // clean up from there.
      if (reconnects_remaining_ > 0) {
        events->set_state(WifiEvents::CONNECTING);
        if (esp_wifi_connect() != ESP_OK) {
          reconnects_remaining_ = 0;
          state |= WIFI_DISCONNECTED;
        }
      }
      break;
    }

    case WIFI_EVENT_STA_STOP: {
      events->set_state(WifiEvents::STOPPED);
      break;
    }

    case WIFI_EVENT_SCAN_DONE: {
      state |= WIFI_SCAN_DONE;
      break;
    }

    case WIFI_EVENT_STA_BEACON_TIMEOUT: {
      // The beacon timeout mechanism is used by ESP32 station to detect whether the AP
      // is alive or not. If the station continuously loses 60 beacons of the connected
      // AP, the beacon timeout happens.
      //
      // After the beacon times out, the station sends 5 probe requests to the AP. If
      // still no probe response or beacon is received from AP, the station disconnects
      // from the AP and raises the WIFI_EVENT_STA_DISCONNECTED event.
      break;
    }

    case WIFI_EVENT_AP_START: {
      events->set_state(WifiEvents::STARTED);
      state |= WIFI_CONNECTED;
      break;
    }

    case WIFI_EVENT_AP_STOP: {
      events->set_state(WifiEvents::STOPPED);
      state |= WIFI_DISCONNECTED;
      break;
    }

    case WIFI_EVENT_AP_STACONNECTED:
    case WIFI_EVENT_AP_STADISCONNECTED:
    case WIFI_EVENT_HOME_CHANNEL_CHANGE: {
      break;
    }

    default: {
      printf("[wifi] unhandled Wi-Fi event: %" PRId32 "\n", system_event->id);
      break;
    }
  }

  return state;
}

uint32 WifiResourceGroup::on_event_ip(Resource* resource, word data, uint32 state) {
  SystemEvent* system_event = reinterpret_cast<SystemEvent*>(data);

  switch (system_event->id) {
    case IP_EVENT_STA_GOT_IP: {
      ip_event_got_ip_t* event = reinterpret_cast<ip_event_got_ip_t*>(system_event->event_data);
      clear_ip_addresses();
      set_ip_address(OWN_ADDRESS, event->ip_info.ip.addr);
      get_dns();
      state |= WIFI_IP_ASSIGNED;
      break;
    }

    case IP_EVENT_STA_LOST_IP: {
      // ESP-IDF does not cancel the IP lost timer when a netif is destroyed.
      // If the netif of the next connection gets the same address, the stale
      // timer fires while it is still waiting for DHCP. Nothing can be lost
      // before an address was assigned, so ignore the event then.
      if (!has_ip_address(OWN_ADDRESS)) break;
      state |= WIFI_IP_LOST;
      clear_ip_addresses();
      break;
    }

    case IP_EVENT_ETH_GOT_IP:
    case IP_EVENT_ETH_LOST_IP:
    case IP_EVENT_PPP_GOT_IP:
    case IP_EVENT_PPP_LOST_IP: {
      // Ignore ethernet and PPP events.
      break;
    }

    default: {
      printf("[wifi] unhandled IP event: %" PRId32 "\n", system_event->id);
      break;
    }
  }

  return state;
}

void WifiResourceGroup::get_dns() {
  esp_netif_dns_info_t dns_info;
  if (esp_netif_get_dns_info(netif_, ESP_NETIF_DNS_MAIN, &dns_info) == ESP_OK) {
    set_ip_address(MAIN_DNS_ADDRESS, dns_info.ip.u_addr.ip4.addr);
  }
  if (esp_netif_get_dns_info(netif_, ESP_NETIF_DNS_BACKUP, &dns_info) == ESP_OK) {
    set_ip_address(BACKUP_DNS_ADDRESS, dns_info.ip.u_addr.ip4.addr);
  }
}

uint32_t WifiResourceGroup::on_event(Resource* resource, word data, uint32_t state) {
  SystemEvent* system_event = reinterpret_cast<SystemEvent*>(data);

  if (system_event->base == WIFI_EVENT) {
    state = on_event_wifi(resource, data, state);
  } else if (system_event->base == IP_EVENT) {
    state = on_event_ip(resource, data, state);
  }

  return state;
}

esp_err_t WifiResourceGroup::connect(WifiEvents* events, const char* ssid, const char* password) {
  if (!wifi_driver_start_memory_available()) return ESP_ERR_NO_MEM;
  // Configure the WiFi to _start_ the channel scan from the last connected channel.
  // If there has been no previous connection, then the channel is 0 which causes a normal scan.
  uint8 channel = RtcMemory::wifi_channel();
  if (channel > 13) {
    channel = 0;
    RtcMemory::set_wifi_channel(0);
  }

  esp_err_t err = esp_wifi_set_mode(WIFI_MODE_STA);
  if (err != ESP_OK) return err;

  wifi_config_t config;
  memset(&config, 0, sizeof(config));
  strncpy(char_cast(config.sta.ssid), ssid, sizeof(config.sta.ssid) - 1);
  strncpy(char_cast(config.sta.password), password, sizeof(config.sta.password) - 1);
  config.sta.channel = channel;
  config.sta.scan_method = (channel == 0)
      ? WIFI_ALL_CHANNEL_SCAN
      : WIFI_FAST_SCAN;
  err = esp_wifi_set_config(WIFI_IF_STA, &config);
  if (err != ESP_OK) return err;

  // When connecting to Android mobile hotspot APs, we
  // quite often get WIFI_REASON_AUTH_FAIL followed by
  // WIFI_REASON_CONNECTION_FAIL. The next connect still
  // has a good chance of succeeding, so we allow two
  // reconnect attempts.
  reconnects_remaining_ = 2;

  // Request to start the WiFi stack. We will try to connect to
  // the network when we get the WIFI_EVENT_STA_START callback.
  events->set_state(WifiEvents::STARTING);
  return wifi_driver_start();
}


esp_err_t WifiResourceGroup::establish(WifiEvents* events,
                                       const char* ssid,
                                       const char* password,
                                       bool broadcast,
                                       int channel) {
  if (!wifi_driver_start_memory_available()) return ESP_ERR_NO_MEM;
  esp_err_t err = esp_wifi_set_mode(WIFI_MODE_AP);
  if (err != ESP_OK) return err;

  int password_length = strlen(password);
  wifi_auth_mode_t auth_mode = (password_length == 0)
      ? WIFI_AUTH_OPEN
      : WIFI_AUTH_WPA2_PSK;
  wifi_config_t config;
  memset(&config, 0, sizeof(config));
  strncpy(char_cast(config.ap.ssid), ssid, sizeof(config.ap.ssid) - 1);
  if (auth_mode != WIFI_AUTH_OPEN) {
    strncpy(char_cast(config.ap.password), password, sizeof(config.ap.password) - 1);
  }
  config.ap.channel = channel;
  config.ap.authmode = auth_mode;
  config.ap.ssid_hidden = broadcast ? 0 : 1;
  config.ap.max_connection = 4;
  config.ap.beacon_interval = 100;
  config.ap.pairwise_cipher = WIFI_CIPHER_TYPE_CCMP;
  err = esp_wifi_set_config(WIFI_IF_AP, &config);
  if (err != ESP_OK) return err;

  reconnects_remaining_ = 0;
  events->set_state(WifiEvents::STARTING);
  return wifi_driver_start();
}

esp_err_t WifiResourceGroup::init_scan(WifiEvents* events) {
  if (!wifi_driver_start_memory_available()) return ESP_ERR_NO_MEM;
  esp_err_t err = esp_wifi_set_mode(WIFI_MODE_STA);
  if (err != ESP_OK) return err;

  reconnects_remaining_ = 0;
  events->set_state(WifiEvents::STARTING);
  return wifi_driver_start();
}

esp_err_t WifiResourceGroup::start_scan(bool passive, int channel, uint32_t period_ms) {
  wifi_scan_config_t config{};

  config.channel = channel;
  if (passive) {
    config.scan_type = WIFI_SCAN_TYPE_PASSIVE;
    config.scan_time.passive = period_ms;
  } else {
    config.scan_time.active.max = period_ms;
    config.scan_time.active.min = period_ms;
  }

  // Records of an earlier scan that read_scan did not deliver are stale now.
  clear_scan_records();
  return esp_wifi_scan_start(&config, false);
}

MODULE_IMPLEMENTATION(wifi, MODULE_WIFI)

// The WiFi primitives run in the system process for its clients (the network
// service). The WiFi driver needs about 65 KB to come up, and sandboxed
// heaps may have taken that: an allocation failure (also the driver's,
// ESP_ERR_NO_MEM) fails the call (OUT_OF_MEMORY in the system code, see
// ObjectHeap::set_allocation_failure_recoverable), and the connect fails,
// instead of restarting the device. They leave nothing behind when they
// fail: a resource that was registered is unregistered, the driver and the
// netif are deinitialized; a read scan keeps the records it took from the
// driver for the next call (WifiResourceGroup::scan_records). The mark comes
// before ARGS, which copies cstring arguments: a failed copy is such a
// failure too.
#define RECOVERABLE_ALLOCATION_FAILURE process->object_heap()->set_allocation_failure_recoverable()

PRIMITIVE(init) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(bool, ap);

  HeapTagScope scope(ITERATE_CUSTOM_TAGS + WIFI_MALLOC_TAG);
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  int id = wifi_espnow_pool.any();
  if (id == kInvalidWifiEspnow) FAIL(ALREADY_IN_USE);

  // We cannot use the esp_netif_create_default_wifi_xxx() functions,
  // because they do not correctly check for malloc failure.
  esp_netif_t* netif = null;
  if (ap) {
    // We use this static IP for the access point because it causes
    // Samsung phones to pop up the captive portal login page.
    // TODO: Make this configurable.
    esp_netif_ip_info_t two_hundred_network;
    two_hundred_network.ip.addr = ESP_IP4TOADDR(200, 200, 200, 1);
    two_hundred_network.gw.addr = ESP_IP4TOADDR(200, 200, 200, 1);
    two_hundred_network.netmask.addr = ESP_IP4TOADDR(255, 255, 255, 0);
    esp_netif_inherent_config_t netif_config = ESP_NETIF_INHERENT_DEFAULT_WIFI_AP();
    netif_config.ip_info = &two_hundred_network;
    esp_netif_config_t netif_ap_config = ESP_NETIF_DEFAULT_WIFI_AP();
    netif_ap_config.base = &netif_config;
    netif = esp_netif_new(&netif_ap_config);
  } else {
    esp_netif_config_t netif_sta_config = ESP_NETIF_DEFAULT_WIFI_STA();
    netif = esp_netif_new(&netif_sta_config);
  }

  if (!netif) {
    wifi_espnow_pool.put(id);
    FAIL(MALLOC_FAILED);
  }

  if (ap) {
    esp_netif_attach_wifi_ap(netif);
    esp_wifi_set_default_wifi_ap_handlers();
  } else {
    esp_netif_attach_wifi_station(netif);
    esp_wifi_set_default_wifi_sta_handlers();
  }

  esp_err_t err = nvs_flash_init();
  if (err != ESP_OK) {
    esp_netif_destroy_default_wifi(netif);
    wifi_espnow_pool.put(id);
    return Primitive::os_error(err, process);
  }

  // Create a thread that takes care of logging into the Wifi AP.
  wifi_init_config_t init_config = WIFI_INIT_CONFIG_DEFAULT();
  init_config.nvs_enable = 0;
  if (!OS::use_spiram_for_heap()) {
    // Configuring ESP-IDF for SPIRAM support dramatically increases the amount
    // of memory that the Wifi uses.  If the SPIRAM is not actually present on
    // the current board we need to set the values back to zero.
    init_config.cache_tx_buf_num = 0;
    init_config.feature_caps &= ~CONFIG_FEATURE_CACHE_TX_BUF_BIT;
  }
  if (!wifi_driver_init_memory_available()) {
    esp_netif_destroy_default_wifi(netif);
    wifi_espnow_pool.put(id);
    FAIL(MALLOC_FAILED);
  }
  err = esp_wifi_init(&init_config);
  if (err != ESP_OK) {
    esp_netif_destroy_default_wifi(netif);
    wifi_espnow_pool.put(id);
    return Primitive::os_error(err, process);
  }
  wifi_driver_initialized = true;

  TOIT_IDF_DETAIL_TAG_TASKS(); err = esp_wifi_set_storage(WIFI_STORAGE_RAM);
  if (err != ESP_OK) {
    wifi_driver_initialized = false;
    FATAL_IF_NOT_ESP_OK(esp_wifi_deinit());
    esp_netif_destroy_default_wifi(netif);
    wifi_espnow_pool.put(id);
    return Primitive::os_error(err, process);
  }

  WifiResourceGroup* resource_group = _new WifiResourceGroup(
      process, SystemEventSource::instance(), id, netif);
  if (!resource_group) {
    wifi_driver_initialized = false;
    FATAL_IF_NOT_ESP_OK(esp_wifi_deinit());
    esp_netif_destroy_default_wifi(netif);
    wifi_espnow_pool.put(id);
    FAIL(MALLOC_FAILED);
  }

  if (ap) {
    esp_netif_ip_info_t ip;
    if (esp_netif_get_ip_info(netif, &ip) == ESP_OK) {
      resource_group->set_ip_address(WifiResourceGroup::OWN_ADDRESS, ip.ip.addr);
    }
    resource_group->get_dns();
  }

  proxy->set_external_address(resource_group);
  return proxy;
}

PRIMITIVE(close) {
  ARGS(WifiResourceGroup, group);

  group->tear_down();
  group_proxy->clear_external_address();
  return process->null_object();
}

PRIMITIVE(connect) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(WifiResourceGroup, group, cstring, ssid, cstring, password);
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + WIFI_MALLOC_TAG);

  if (ssid == null || password == null) {
    FAIL(INVALID_ARGUMENT);
  }

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  WifiEvents* wifi = _new WifiEvents(group);
  if (wifi == null) FAIL(MALLOC_FAILED);

  group->register_resource(wifi);

  esp_err_t err = group->connect(wifi, ssid, password);
  if (err != ESP_OK) {
    group->unregister_resource(wifi);
    return Primitive::os_error(err, process);
  }

  proxy->set_external_address(wifi);
  return proxy;
}

PRIMITIVE(establish) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(WifiResourceGroup, group, cstring, ssid, cstring, password, bool, broadcast, int, channel);
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + WIFI_MALLOC_TAG);

  if (ssid == null || password == null) {
    FAIL(INVALID_ARGUMENT);
  }

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  WifiEvents* wifi = _new WifiEvents(group);
  if (wifi == null) FAIL(MALLOC_FAILED);

  group->register_resource(wifi);

  esp_err_t err = group->establish(wifi, ssid, password, broadcast, channel);
  if (err != ESP_OK) {
    group->unregister_resource(wifi);
    return Primitive::os_error(err, process);
  }

  proxy->set_external_address(wifi);
  return proxy;
}

PRIMITIVE(setup_ip) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(WifiResourceGroup, group);
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + WIFI_MALLOC_TAG);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  WifiIpEvents* ip_events = _new WifiIpEvents(group);
  if (ip_events == null) FAIL(MALLOC_FAILED);

  group->register_resource(ip_events);
  proxy->set_external_address(ip_events);
  return proxy;
}

PRIMITIVE(disconnect) {
  ARGS(WifiResourceGroup, group, WifiEvents, wifi);

  group->unregister_resource(wifi);
  wifi_proxy->clear_external_address();
  return process->null_object();
}

PRIMITIVE(disconnect_reason) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(WifiEvents, wifi);
  switch (wifi->disconnect_reason()) {
    case WIFI_REASON_ASSOC_EXPIRE:
    case WIFI_REASON_ASSOC_LEAVE:
      return process->allocate_string_or_error("expired session");
    case WIFI_REASON_AUTH_EXPIRE:
      return process->allocate_string_or_error("expired authentication");
    case WIFI_REASON_HANDSHAKE_TIMEOUT:
      return process->allocate_string_or_error("handshake timeout");
    case WIFI_REASON_4WAY_HANDSHAKE_TIMEOUT:
    case WIFI_REASON_AUTH_FAIL:
    case WIFI_REASON_CONNECTION_FAIL:
      return process->allocate_string_or_error("bad authentication");
    case WIFI_REASON_NO_AP_FOUND:
      return process->allocate_string_or_error("access point not found");
    default:
      char reason[32] = {0};
      sprintf(reason, "unknown reason (%d)", wifi->disconnect_reason());
      return process->allocate_string_or_error(reason);
  }
}

PRIMITIVE(get_ip) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(WifiResourceGroup, group, int, index);
  if (index < 0 || index >= WifiResourceGroup::NUMBER_OF_ADDRESSES) {
    FAIL(INVALID_ARGUMENT);
  }

  if (!group->has_ip_address(index)) {
    return process->null_object();
  }

  ByteArray* result = process->object_heap()->allocate_internal_byte_array(4);
  if (!result) FAIL(ALLOCATION_FAILED);
  ByteArray::Bytes bytes(result);
  Utils::write_unaligned_uint32_le(bytes.address(), group->ip_address(index));
  return result;
}

PRIMITIVE(init_scan) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(WifiResourceGroup, group)

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  WifiEvents* wifi = _new WifiEvents(group);
  if (wifi == null) FAIL(MALLOC_FAILED);

  group->register_resource(wifi);

  esp_err_t ret = group->init_scan(wifi);
  if (ret != ESP_OK) {
    group->unregister_resource(wifi);
    return Primitive::os_error(ret, process);
  }

  proxy->set_external_address(wifi);
  return proxy;
}

PRIMITIVE(start_scan) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(WifiResourceGroup, group, int, channel, bool, passive, int, period_ms);

  esp_err_t ret = group->start_scan(passive, channel, period_ms);
  if (ret != ESP_OK) {
    return Primitive::os_error(ret, process);
  }

  return process->null_object();
}

PRIMITIVE(read_scan) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(WifiResourceGroup, group);

  if (!group->has_scan_records()) {
    uint16_t count;
    esp_err_t ret = esp_wifi_scan_get_ap_num(&count);
    if (ret != ESP_OK) return Primitive::os_error(ret, process);

    if (count == 0) return process->program()->empty_array();

    size_t size = count * sizeof(wifi_ap_record_t);
    MallocedBuffer data_buffer(size);
    if (!data_buffer.has_content()) FAIL(MALLOC_FAILED);

    uint16_t get_count = count;
    wifi_ap_record_t* records = reinterpret_cast<wifi_ap_record_t*>(data_buffer.content());
    ret = esp_wifi_scan_get_ap_records(&get_count, records);
    if (ret != ESP_OK) return Primitive::os_error(ret, process);
    if (get_count == 0) return process->program()->empty_array();

    // The driver has freed its list: from here on the records exist only
    // in the group, until the result below is built.
    group->set_scan_records(reinterpret_cast<wifi_ap_record_t*>(data_buffer.take_content()), get_count);
  }

  wifi_ap_record_t* ap_record = group->scan_records();
  uint16_t get_count = group->scan_record_count();
  const size_t element_count = 5;
  size_t size = element_count * get_count;
  Array* ap_array = process->object_heap()->allocate_array(size, Smi::zero());
  if (ap_array == null) FAIL(ALLOCATION_FAILED);

  for (int i = 0; i < get_count; i++) {
    size_t offset = i * element_count;
    String* ssid = process->allocate_string((char *)ap_record[i].ssid);
    if (ssid == null) FAIL(ALLOCATION_FAILED);

    size_t bssid_size = 6;
    ByteArray* bssid = process->allocate_byte_array(bssid_size);
    if (bssid == null) FAIL(ALLOCATION_FAILED);

    memcpy(ByteArray::Bytes(bssid).address(), ap_record[i].bssid, bssid_size);

    ap_array->at_put(offset, ssid);
    ap_array->at_put(offset + 1, bssid);
    ap_array->at_put(offset + 2, Smi::from(ap_record[i].rssi));
    ap_array->at_put(offset + 3, Smi::from(ap_record[i].authmode));
    ap_array->at_put(offset + 4, Smi::from(ap_record[i].primary));
  }

  group->clear_scan_records();
  return ap_array;
}

PRIMITIVE(set_hostname) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(WifiResourceGroup, group, cstring, hostname);

  if (strlen(hostname) > 32) FAIL(INVALID_ARGUMENT);

  esp_err_t err = group->set_hostname(hostname);
  if (err != ESP_OK) return Primitive::os_error(err, process);

  return process->null_object();
}

PRIMITIVE(ap_info) {
  RECOVERABLE_ALLOCATION_FAILURE;
  ARGS(WifiResourceGroup, group);

  wifi_ap_record_t ap_record;
  esp_err_t ret = esp_wifi_sta_get_ap_info(&ap_record);
  if (ret != ESP_OK) return Primitive::os_error(ret, process);

  const size_t element_count = 5;
  Array* ap_array = process->object_heap()->allocate_array(element_count, Smi::zero());
  if (ap_array == null) FAIL(ALLOCATION_FAILED);

  String* ssid = process->allocate_string((char*)ap_record.ssid);
  if (ssid == null) FAIL(ALLOCATION_FAILED);

  const size_t bssid_size = 6;
  ByteArray* bssid = process->allocate_byte_array(bssid_size);
  if (bssid == null) FAIL(ALLOCATION_FAILED);

  memcpy(ByteArray::Bytes(bssid).address(), ap_record.bssid, bssid_size);

  ap_array->at_put(0, ssid);
  ap_array->at_put(1, bssid);
  ap_array->at_put(2, Smi::from(ap_record.rssi));
  ap_array->at_put(3, Smi::from(ap_record.authmode));
  ap_array->at_put(4, Smi::from(ap_record.primary));

  return ap_array;
}

#if defined(CONFIG_TOIT_WIFI_INIT_AT_BOOT_ALWAYS) || defined(CONFIG_TOIT_WIFI_INIT_AT_BOOT_CONFIGURED)
// Kconfig TOIT_WIFI_INIT_AT_BOOT (src/wifi_boot_esp32.h): the WiFi driver
// is initialized at boot, before the first container starts, so that its
// resident memory (the static RX buffers and the rest of esp_wifi_init's
// allocations, held until the next restart once initialized) lies with the
// boot allocations at the bottom of the heap instead of wherever the first
// connect finds room between the Toit heap pages. The init primitive then
// finds the driver initialized (esp_wifi_init returns at once). A failure
// here is not fatal: the primitive tries again.
// This works around the ESP-IDF heap (first fit, and the driver's memory
// lives until the next restart), so it belongs to the ESP32 port and is not
// a rule for other platforms.
void wifi_init_at_boot() {
#ifdef CONFIG_TOIT_WIFI_INIT_AT_BOOT_CONFIGURED
  if (!wifi_configured_in_firmware()) return;
#endif
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + WIFI_MALLOC_TAG);
  if (nvs_flash_init() != ESP_OK) return;
  wifi_init_config_t init_config = WIFI_INIT_CONFIG_DEFAULT();
  init_config.nvs_enable = 0;
  if (!OS::use_spiram_for_heap()) {
    init_config.cache_tx_buf_num = 0;
    init_config.feature_caps &= ~CONFIG_FEATURE_CACHE_TX_BUF_BIT;
  }
  if (!wifi_driver_init_memory_available()) return;
  if (esp_wifi_init(&init_config) != ESP_OK) return;
  wifi_driver_initialized = true;
  TOIT_IDF_DETAIL_TAG_TASKS();
  if (esp_wifi_set_storage(WIFI_STORAGE_RAM) != ESP_OK) {
    wifi_driver_initialized = false;
    FATAL_IF_NOT_ESP_OK(esp_wifi_deinit());
  }
}
#endif
#endif // CONFIG_TOIT_ENABLE_WIFI && !CONFIG_IDF_TARGET_ESP32P4
} // namespace toit

#endif // TOIT_ESP32
