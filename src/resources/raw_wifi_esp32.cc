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

// Raw Ethernet-frame access to the ESP32 Wi-Fi driver for the Toit TCP/IP
// stack. The RX callback queues driver buffers. Toit parses each frame
// directly in its driver buffer and releases it after handling. The
// ESP-IDF driver handles radio and MAC operations. Reconnection policy and
// the network protocols live in Toit.

#include "../top.h"

#if defined(TOIT_ESP32) && defined(CONFIG_TOIT_ENABLE_RAW_WIFI) && \
    !defined(CONFIG_IDF_TARGET_ESP32P4)

#include <esp_event.h>
#include <esp_log.h>
#include <esp_private/wifi.h>
#include <esp_timer.h>
#include <esp_wifi.h>

#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"

#include "wifi_espnow_esp32.h"
#include "raw_wifi_scan.h"

#include "../event_sources/ev_queue_esp32.h"
#include "../objects_inline.h"
#include "../os.h"
#include "../primitive.h"
#include "../process.h"
#include "../resource.h"
#include "../rtc_memory_esp32.h"

namespace toit {

static const int kEthernetMtu = 1500;
static const int kMinimumFrameCapacity = 64;
static const int kMaximumFrameCapacity = 4096;
static const int kMaximumQueueSize = 32;

enum RawWifiEvent : word {
  RAW_WIFI_DATA,
  RAW_WIFI_LINK,
  RAW_WIFI_ERROR,
  RAW_WIFI_SCAN_WAKE,
};

enum RawWifiState {
  RAW_WIFI_DATA_STATE = 1 << 0,
  RAW_WIFI_LINK_STATE = 1 << 1,
  RAW_WIFI_ERROR_STATE = 1 << 2,
  RAW_WIFI_SCAN_STATE = 1 << 3,
};

class SpinLocker {
 public:
  explicit SpinLocker(portMUX_TYPE* spinlock) : spinlock_(spinlock) { portENTER_CRITICAL(spinlock_); }
  ~SpinLocker() { portEXIT_CRITICAL(spinlock_); }
 private:
  portMUX_TYPE* spinlock_;
};

class MutexLocker {
 public:
  explicit MutexLocker(SemaphoreHandle_t mutex) : mutex_(mutex) {
    if (xSemaphoreTake(mutex_, portMAX_DELAY) != pdTRUE) FATAL("unable to lock raw WiFi mutex");
  }
  ~MutexLocker() {
    if (xSemaphoreGive(mutex_) != pdTRUE) FATAL("unable to unlock raw WiFi mutex");
  }
 private:
  SemaphoreHandle_t mutex_;
};

struct RawWifiStatistics {
  uint32 received_frames;
  uint32 received_bytes;
  uint32 full_drops;
  uint32 oversized_drops;
  uint32 transmitted_frames;
  uint32 transmit_errors;
  uint32 event_drops;
  uint32 transmit_waits;
  uint32 transmit_us;
  uint32 transmit_max_us;
};

// A bounded ring of frames still owned by the Wi-Fi driver. The RX callback
// (Wi-Fi task) stores the driver's buffer handle; the VM borrows the frame
// for one reactor turn and returns the handle in task context.
class FrameRing {
 public:
  struct Slot {
    void* handle;
    uint8* data;
    int length;
  };

  FrameRing() { spinlock_initialize(&spinlock_); }
  ~FrameRing() { delete[] slots_; }

  bool init(int frame_capacity, int slots) {
    capacity_ = frame_capacity;
    size_ = slots;
    receive_limit_ = slots;
    slots_ = _new Slot[slots];
    return slots_ != null;
  }

  bool set_receive_limit(int64 count) {
    SpinLocker locker(&spinlock_);
    if (count < 1 || count > size_) return false;
    receive_limit_ = static_cast<int>(count);
    return true;
  }

  // Wi-Fi task context. Returns whether the driver buffer was retained.
  bool enqueue(void* handle, uint8* data, int length) {
    SpinLocker locker(&spinlock_);
    statistics_.received_frames++;
    statistics_.received_bytes += length;
    if (length > capacity_) {
      statistics_.oversized_drops++;
      return false;
    }
    if (count_ >= receive_limit_) {
      statistics_.full_drops++;
      return false;
    }
    Slot& slot = slots_[(head_ + count_) % size_];
    slot.handle = handle;
    slot.data = data;
    slot.length = length;
    count_++;
    return true;
  }

  bool take(Slot* slot) {
    SpinLocker locker(&spinlock_);
    if (count_ == 0) return false;
    *slot = slots_[head_];
    head_ = (head_ + 1) % size_;
    count_--;
    return true;
  }

  // Removes every frame; the caller releases the returned handles.
  int drain(void** handles, int limit) {
    SpinLocker locker(&spinlock_);
    int released = 0;
    while (count_ > 0 && released < limit) {
      handles[released++] = slots_[head_].handle;
      head_ = (head_ + 1) % size_;
      count_--;
    }
    return released;
  }

  void count_transmit(bool success, int waits, uint32 elapsed_us) {
    SpinLocker locker(&spinlock_);
    if (success) statistics_.transmitted_frames++;
    else statistics_.transmit_errors++;
    statistics_.transmit_waits += waits;
    statistics_.transmit_us += elapsed_us;
    if (elapsed_us > statistics_.transmit_max_us) statistics_.transmit_max_us = elapsed_us;
  }

  void count_event_drop() {
    SpinLocker locker(&spinlock_);
    statistics_.event_drops++;
  }

  RawWifiStatistics statistics() {
    SpinLocker locker(&spinlock_);
    return statistics_;
  }

 private:
  portMUX_TYPE spinlock_;
  Slot* slots_ = null;
  int capacity_ = 0;
  int size_ = 0;
  int receive_limit_ = 0;
  int head_ = 0;
  int count_ = 0;
  RawWifiStatistics statistics_ = {};
};

class RawWifiResource;

// Close takes this mutex to wait for an in-flight Wi-Fi callback before
// releasing the resource.
static SemaphoreHandle_t callback_mutex() {
  static StaticSemaphore_t storage;
  static SemaphoreHandle_t mutex = xSemaphoreCreateMutexStatic(&storage);
  return mutex;
}
static RawWifiResource* interfaces[2] = {};
static_assert(WIFI_IF_STA == 0 && WIFI_IF_AP == 1);

class RawWifiResourceGroup : public ResourceGroup {
 public:
  TAG(RawWifiResourceGroup);

  RawWifiResourceGroup(Process* process, EventSource* event_source)
      : ResourceGroup(process, event_source) {}

 protected:
  uint32_t on_event(Resource* resource, word data, uint32_t state) override {
    switch (static_cast<RawWifiEvent>(data)) {
      case RAW_WIFI_DATA: return state | RAW_WIFI_DATA_STATE;
      case RAW_WIFI_LINK: return state | RAW_WIFI_LINK_STATE;
      case RAW_WIFI_ERROR: return state | RAW_WIFI_ERROR_STATE;
      case RAW_WIFI_SCAN_WAKE: return state | RAW_WIFI_SCAN_STATE;
    }
    UNREACHABLE();
  }
};

class RawWifiResource : public EventQueueResource {
 public:
  TAG(RawWifiResource);

  RawWifiResource(RawWifiResourceGroup* group, QueueHandle_t event_queue,
                  SemaphoreHandle_t data_semaphore, SemaphoreHandle_t mutex, bool ap)
      : EventQueueResource(group, event_queue, data_semaphore)
      , event_queue_(event_queue)
      , data_semaphore_(data_semaphore)
      , mutex_(mutex)
      , ap_(ap)
      , interface_(ap ? WIFI_IF_AP : WIFI_IF_STA) {
    spinlock_initialize(&spinlock_);
  }

  ~RawWifiResource() override;

  Object* init(Process* process, const uint8* ssid, int ssid_length, const char* password,
               int channel, int frame_capacity, int queue_size, bool broadcast, bool power_save);

  bool receive_event(QueueHandle_t queue, word* data) override {
    if (queue == event_queue_) {
      RawWifiEvent event;
      if (xQueueReceive(event_queue_, &event, 0) != pdTRUE) return false;
      *data = static_cast<word>(event);
      return true;
    }
    ASSERT(queue == data_semaphore_);
    if (xSemaphoreTake(data_semaphore_, 0) != pdTRUE) return false;
    bool scan;
    {
      SpinLocker locker(&spinlock_);
      scan = scan_wakeup_pending_;
      scan_wakeup_pending_ = false;
    }
    *data = scan ? RAW_WIFI_SCAN_WAKE : RAW_WIFI_DATA;
    return true;
  }

  // Wi-Fi task context. Retains the driver buffer and signals the VM.
  bool enqueue_frame(void* handle, uint8* data, int length) {
    {
      SpinLocker locker(&spinlock_);
      if (!connected_ || failure_ != ESP_OK) return false;
      if (!ring_.enqueue(handle, data, length)) return false;
    }
    xSemaphoreGive(data_semaphore_);
    return true;
  }

  bool set_receive_limit(int64 count) { return ring_.set_receive_limit(count); }

  void set_frame_view(ByteArray* view) {
    frame_view_ = view;
    resource_group()->process()->object_heap()->add_external_root(&frame_view_);
  }

  ByteArray* borrow_frame(uint32 generation) {
    FrameRing::Slot slot;
    {
      SpinLocker locker(&spinlock_);
      if (!connected_ || generation != generation_ || !ring_.take(&slot)) return null;
    }
    ASSERT(borrowed_frame_ == null);
    borrowed_frame_ = slot.handle;
    ByteArray* view = ByteArray::cast(*frame_view_);
    view->set_external_address(slot.length, slot.data);
    return view;
  }

  bool has_borrowed_frame() const { return borrowed_frame_ != null; }

  void release_frame() {
    if (borrowed_frame_ == null) return;
    ByteArray::cast(*frame_view_)->set_external_address(0, null);
    esp_wifi_internal_free_rx_buffer(borrowed_frame_);
    borrowed_frame_ = null;
  }

  void discard_frames() {
    void* handles[8];
    while (true) {
      int count = ring_.drain(handles, ARRAY_SIZE(handles));
      if (count == 0) return;
      for (int i = 0; i < count; i++) esp_wifi_internal_free_rx_buffer(handles[i]);
    }
  }

  bool connected() {
    SpinLocker locker(&spinlock_);
    return connected_;
  }

  void status(bool* connected, uint32* generation, int* reason, esp_err_t* failure) {
    SpinLocker locker(&spinlock_);
    *connected = connected_;
    *generation = generation_;
    *reason = disconnect_reason_;
    *failure = failure_;
  }

  esp_err_t connect() {
    MutexLocker locker(mutex_);
    if (ap_ || scan_only_ || closing_) return ESP_ERR_INVALID_STATE;
    if (!station_started_) return ESP_OK;
    if (scan_.phase() != RawWifiScanLifecycle::IDLE) return ESP_OK;
    return esp_wifi_connect();
  }

  // Drops the association; the driver reports the disconnect like any other
  // and the Toit side reconnects with its usual backoff.
  esp_err_t reconnect() {
    MutexLocker locker(mutex_);
    if (ap_ || scan_only_ || closing_ || !station_started_) return ESP_ERR_INVALID_STATE;
    ESP_LOGW("raw_wifi", "forcing reassociation: no frames received while transmitting");
    return esp_wifi_disconnect();
  }

  esp_err_t ap_info(wifi_ap_record_t* record) {
    MutexLocker locker(mutex_);
    if (closing_ || ap_ || scan_only_) return ESP_ERR_INVALID_STATE;
    return esp_wifi_sta_get_ap_info(record);
  }

  esp_err_t start_scan(int channel, bool passive, int period, uint32_t* token) {
    MutexLocker locker(mutex_);
    *token = 0;
    if (closing_) return ESP_ERR_INVALID_STATE;
    if (ap_) return ESP_ERR_WIFI_MODE;
    if (!station_started_) return ESP_OK;
    if (scan_.phase() == RawWifiScanLifecycle::DISCARDING) {
      esp_err_t error = clear_scan_results();
      if (error != ESP_OK) return error;
    }
    if (scan_.phase() != RawWifiScanLifecycle::IDLE) return ESP_OK;
    if (!scan_.begin()) return ESP_ERR_INVALID_STATE;
    scan_record_.discard();
    wifi_scan_config_t config = {};
    config.channel = channel;
    config.scan_type = passive ? WIFI_SCAN_TYPE_PASSIVE : WIFI_SCAN_TYPE_ACTIVE;
    if (passive) config.scan_time.passive = period;
    else config.scan_time.active.min = config.scan_time.active.max = period;
    esp_err_t error = esp_wifi_scan_start(&config, false);
    if (error != ESP_OK) {
      scan_.start_failed(scan_.token());
      return error;
    }
    *token = scan_.token();
    return ESP_OK;
  }

  esp_err_t scan_state(uint32_t token, int* phase) {
    MutexLocker locker(mutex_);
    if (token != 0 && !scan_.owns(token)) return ESP_ERR_INVALID_STATE;
    if (scan_.phase() == RawWifiScanLifecycle::CLOSED) return ESP_ERR_INVALID_STATE;
    if (scan_.phase() == RawWifiScanLifecycle::READY && scan_.result() != 0) return ESP_FAIL;
    *phase = scan_.phase();
    return ESP_OK;
  }

  esp_err_t prepare_scan_record(uint32_t token, wifi_ap_record_t* record, bool* present) {
    MutexLocker locker(mutex_);
    *present = false;
    if (!scan_.readable(token)) return ESP_ERR_INVALID_STATE;
    const wifi_ap_record_t* pending = null;
    int error = scan_record_.prepare(
        [](wifi_ap_record_t* out) { return esp_wifi_scan_get_ap_record(out); }, &pending);
    if (error == ESP_FAIL) return ESP_OK;  // End of the driver's list.
    if (error != ESP_OK) return static_cast<esp_err_t>(error);
    *record = *pending;
    *present = true;
    return ESP_OK;
  }

  bool commit_scan_record(uint32_t token) {
    MutexLocker locker(mutex_);
    return scan_.readable(token) && scan_record_.commit();
  }

  esp_err_t cancel_scan(uint32_t token) {
    MutexLocker locker(mutex_);
    switch (scan_.cancel(token)) {
      case RawWifiScanLifecycle::STOP_SCAN:
        scan_record_.discard();
        return esp_wifi_scan_stop();
      case RawWifiScanLifecycle::CLEAR_RESULTS:
        return clear_scan_results();
      case RawWifiScanLifecycle::NO_ACTION:
        return ESP_OK;
    }
    UNREACHABLE();
  }

  // Transmits if the link is up in the expected generation. Returns false
  // when the frame must not be sent; error reports the driver result. When
  // the driver is out of transmit buffers the call waits up to wait_ms,
  // polling every millisecond, before giving up.
  bool transmit(uint32 expected_generation, const uint8* data, int length, int wait_ms,
                esp_err_t* error) {
    MutexLocker locker(mutex_);
    int waited = 0;
    int waits = 0;
    int64 start = esp_timer_get_time();
    while (true) {
      {
        SpinLocker spin(&spinlock_);
        if (!connected_ || failure_ != ESP_OK || closing_ || generation_ != expected_generation) {
          return false;
        }
      }
      *error = static_cast<esp_err_t>(esp_wifi_internal_tx(interface_, const_cast<uint8*>(data), length));
      if (*error != ESP_ERR_NO_MEM || waited >= wait_ms) break;
      vTaskDelay(1);
      waited += portTICK_PERIOD_MS;
      waits++;
    }
    ring_.count_transmit(*error == ESP_OK, waits, static_cast<uint32>(esp_timer_get_time() - start));
    return true;
  }

  bool notify_ipv4(uint32 expected_generation, esp_err_t* error) {
    MutexLocker locker(mutex_);
    {
      SpinLocker spin(&spinlock_);
      if (ap_ || scan_only_ || closing_ || !connected_ || generation_ != expected_generation) {
        return false;
      }
    }
    // Matches IDF's station got-IP action without an esp-netif interface.
    *error = esp_wifi_internal_set_sta_ip();
    return true;
  }

  RawWifiStatistics statistics() { return ring_.statistics(); }
  wifi_interface_t interface() const { return interface_; }

 private:
  enum InitializationState {
    CONSTRUCTED,
    SLOT_CLAIMED,
    EVENT_HANDLER_REGISTERED,
    WIFI_STARTED,
  };

  QueueHandle_t event_queue_;
  SemaphoreHandle_t data_semaphore_;
  SemaphoreHandle_t mutex_;
  bool ap_;
  bool scan_only_ = false;
  bool station_started_ = false;
  bool scan_wakeup_pending_ = false;
  bool closing_ = false;
  wifi_interface_t interface_;
  portMUX_TYPE spinlock_;
  InitializationState initialization_state_ = CONSTRUCTED;
  esp_event_handler_instance_t handler_ = null;
  int connected_stations_ = 0;
  // Link state, guarded by spinlock_.
  bool connected_ = false;
  uint32 generation_ = 0;
  int disconnect_reason_ = 0;
  esp_err_t failure_ = ESP_OK;
  FrameRing ring_;
  // Only the owning Toit process accesses the receive view and borrowed
  // handle. Generation changes discard queued frames but leave this one
  // alive until the synchronous handler finishes.
  HeapRoot frame_view_{null};
  void* borrowed_frame_ = null;
  RawWifiScanLifecycle scan_;
  RawWifiScanRecord<wifi_ap_record_t> scan_record_;

  esp_err_t clear_scan_results() {
    scan_record_.discard();
    esp_err_t error = esp_wifi_clear_ap_list();
    if (error == ESP_OK) scan_.discarded(scan_.token());
    return error;
  }

  void wake_scan() {
    {
      SpinLocker locker(&spinlock_);
      scan_wakeup_pending_ = true;
    }
    xSemaphoreGive(data_semaphore_);
  }

  static void wifi_event_handler(void* argument, esp_event_base_t event_base,
                                 int32_t event_id, void* event_data);
  void handle_wifi_event(int32_t event_id, void* event_data);

  void enqueue_event(RawWifiEvent event) {
    if (xQueueSend(event_queue_, &event, 0) != pdTRUE) ring_.count_event_drop();
  }

  void set_link(bool connected, int reason) {
    {
      SpinLocker locker(&spinlock_);
      if (closing_ || (connected && connected_)) return;
      connected_ = connected;
      disconnect_reason_ = connected ? 0 : reason;
      generation_++;
    }
    if (!connected) discard_frames();
    enqueue_event(RAW_WIFI_LINK);
  }

  void note_failure(esp_err_t error) {
    {
      SpinLocker locker(&spinlock_);
      if (failure_ != ESP_OK) return;
      failure_ = error;
      connected_ = false;
      generation_++;
    }
    enqueue_event(RAW_WIFI_ERROR);
  }
};

// Wi-Fi task context: the driver hands us a frame it owns. Retained frames
// are released by the VM after processing; everything else is released here.
template <wifi_interface_t interface>
static esp_err_t raw_wifi_receive(void* buffer, uint16_t length, void* eb) {
  if (eb == null) return ESP_OK;
  bool retained = false;
  {
    MutexLocker locker(callback_mutex());
    auto resource = interfaces[interface];
    if (resource != null) retained = resource->enqueue_frame(eb, unvoid_cast<uint8*>(buffer), length);
  }
  if (!retained) esp_wifi_internal_free_rx_buffer(eb);
  return ESP_OK;
}

void RawWifiResource::wifi_event_handler(void* argument, esp_event_base_t event_base,
                                         int32_t event_id, void* event_data) {
  USE(event_base);
  unvoid_cast<RawWifiResource*>(argument)->handle_wifi_event(event_id, event_data);
}

void RawWifiResource::handle_wifi_event(int32_t event_id, void* event_data) {
  if (!ap_ && event_id == WIFI_EVENT_SCAN_DONE) {
    {
      MutexLocker locker(mutex_);
      auto event = unvoid_cast<wifi_event_sta_scan_done_t*>(event_data);
      if (scan_.driver_done(event == null ? 1 : event->status) == RawWifiScanLifecycle::CLEAR_RESULTS) {
        clear_scan_results();
      }
    }
    wake_scan();
    return;
  }
  if (ap_) {
    if (event_id == WIFI_EVENT_AP_STACONNECTED) {
      bool first;
      {
        SpinLocker locker(&spinlock_);
        first = connected_stations_++ == 0;
      }
      if (first) {
        esp_err_t error = esp_wifi_internal_reg_rxcb(interface_, raw_wifi_receive<WIFI_IF_AP>);
        if (error == ESP_OK) set_link(true, 0);
        else note_failure(error);
      }
    } else if (event_id == WIFI_EVENT_AP_STADISCONNECTED) {
      bool last;
      {
        SpinLocker locker(&spinlock_);
        if (connected_stations_ > 0) connected_stations_--;
        last = connected_stations_ == 0;
      }
      if (last) {
        esp_wifi_internal_reg_rxcb(interface_, null);
        set_link(false, 0);
      }
    } else if (event_id == WIFI_EVENT_AP_STOP) {
      set_link(false, 0);
    }
    return;
  }
  if (event_id == WIFI_EVENT_STA_CONNECTED) {
    esp_err_t error = esp_wifi_internal_reg_rxcb(interface_, raw_wifi_receive<WIFI_IF_STA>);
    if (error == ESP_OK) set_link(true, 0);
    else note_failure(error);
    auto event = unvoid_cast<wifi_event_sta_connected_t*>(event_data);
    if (event != null) RtcMemory::set_wifi_channel(event->channel);
  } else if (event_id == WIFI_EVENT_STA_DISCONNECTED) {
    auto event = unvoid_cast<wifi_event_sta_disconnected_t*>(event_data);
    int reason = event == null ? static_cast<int>(WIFI_REASON_UNSPECIFIED) : event->reason;
    ESP_LOGW("raw_wifi", "station disconnected: reason %d", reason);
    esp_wifi_internal_reg_rxcb(interface_, null);
    set_link(false, reason);
  } else if (event_id == WIFI_EVENT_STA_STOP) {
    {
      MutexLocker locker(mutex_);
      station_started_ = false;
    }
    set_link(false, 0);
  }
}

Object* RawWifiResource::init(Process* process, const uint8* ssid, int ssid_length,
                              const char* password, int channel, int frame_capacity,
                              int queue_size, bool broadcast, bool power_save) {
  scan_only_ = !ap_ && ssid_length == 0;
  if (!ring_.init(frame_capacity, queue_size)) FAIL(MALLOC_FAILED);
  {
    MutexLocker locker(callback_mutex());
    if (interfaces[interface_] != null) FAIL(ALREADY_IN_USE);
    interfaces[interface_] = this;
  }
  initialization_state_ = SLOT_CLAIMED;

  wifi_config_t config = {};
  if (ap_) {
    memcpy(config.ap.ssid, ssid, ssid_length);
    strncpy(char_cast(config.ap.password), password, sizeof(config.ap.password));
    config.ap.ssid_len = ssid_length;
    config.ap.ssid_hidden = broadcast ? 0 : 1;
    config.ap.channel = channel;
    config.ap.authmode = password[0] == '\0' ? WIFI_AUTH_OPEN : WIFI_AUTH_WPA2_PSK;
    config.ap.max_connection = 4;
    config.ap.beacon_interval = 100;
    config.ap.pairwise_cipher = WIFI_CIPHER_TYPE_CCMP;
  } else {
    memcpy(config.sta.ssid, ssid, ssid_length);
    // The driver doesn't need a terminating '\0' if the password fills the field.
    strncpy(char_cast(config.sta.password), password, sizeof(config.sta.password));
    // Without a channel, start the scan at the one of the last connection. This
    // saves more than two seconds if the access point is still there; otherwise
    // the driver continues with the other channels.
    if (channel == 0) {
      channel = RtcMemory::wifi_channel();
      if (channel > 13) channel = 0;
    }
    config.sta.channel = channel;
    config.sta.scan_method = channel == 0 ? WIFI_ALL_CHANNEL_SCAN : WIFI_FAST_SCAN;
  }
  // The legacy event registration API replaces an existing registration
  // with the same handler. Each interface needs its own instance.
  esp_err_t error = esp_event_handler_instance_register(WIFI_EVENT, ESP_EVENT_ANY_ID, wifi_event_handler,
                                                        this, &handler_);
  if (error != ESP_OK) return Primitive::os_error(error, process);
  initialization_state_ = EVENT_HANDLER_REGISTERED;
  error = acquire_wifi_interface(interface_, scan_only_ ? null : &config, power_save);
  if (error != ESP_OK) return Primitive::os_error(error, process);
  initialization_state_ = WIFI_STARTED;

  // The station may already be running for ESP-NOW. In that case the
  // driver does not post another STA_START when this client attaches.
  if (!ap_) {
    {
      MutexLocker locker(mutex_);
      station_started_ = true;
    }
    if (!scan_only_) {
      error = connect();
      if (error != ESP_OK) return Primitive::os_error(error, process);
    }
  }
  return null;
}

RawWifiResource::~RawWifiResource() {
  {
    MutexLocker locker(mutex_);
    {
      SpinLocker spin(&spinlock_);
      closing_ = true;
      connected_ = false;
    }
    scan_.close();
    scan_record_.discard();
  }
  if (initialization_state_ >= EVENT_HANDLER_REGISTERED) {
    esp_event_handler_instance_unregister(WIFI_EVENT, ESP_EVENT_ANY_ID, handler_);
    if (initialization_state_ >= WIFI_STARTED) esp_wifi_internal_reg_rxcb(interface_, null);
  }
  release_frame();
  if (*frame_view_ != null) frame_view_.unlink();
  discard_frames();
  if (initialization_state_ >= WIFI_STARTED) {
    if (!ap_) {
      esp_wifi_scan_stop();
      esp_wifi_clear_ap_list();
    }
    release_wifi_interface(interface_);
  }
  if (initialization_state_ >= SLOT_CLAIMED) {
    // Keep the slot reserved through teardown. Callbacks see connected_
    // cleared under the spinlock and cannot enqueue any more frames.
    MutexLocker locker(callback_mutex());
    ASSERT(interfaces[interface_] == this);
    interfaces[interface_] = null;
  }
  vSemaphoreDelete(mutex_);
  vSemaphoreDelete(data_semaphore_);
  vQueueDelete(event_queue_);
}

MODULE_IMPLEMENTATION(raw_wifi, MODULE_RAW_WIFI)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);
  auto group = _new RawWifiResourceGroup(process, EventQueueEventSource::instance());
  if (group == null) FAIL(MALLOC_FAILED);
  proxy->set_external_address(group);
  return proxy;
}

// Returns [resource, MAC address, MTU].
PRIMITIVE(open) {
  ARGS(RawWifiResourceGroup, group, bool, ap, Blob, ssid, cstring, password,
       int, channel, int, frame_capacity, int, queue_size, bool, broadcast, bool, power_save);
  if (!ap && !broadcast) FAIL(INVALID_ARGUMENT);
  int ssid_length = ssid.length();
  size_t password_length = strlen(password);
  if (ssid_length > 32 || (ssid_length == 0 && (ap || password_length != 0 || channel != 0))) {
    FAIL(INVALID_ARGUMENT);
  }
  if (!ap && ssid_length != 0 && memchr(ssid.borrowed_address(), 0, ssid_length) != null) FAIL(INVALID_ARGUMENT);
  // A station password with 64 characters is the key itself, in hexadecimal.
  if (password_length > (ap ? 63 : 64) || (ap && password_length != 0 && password_length < 8)) FAIL(INVALID_ARGUMENT);
  if (channel < (ap ? 1 : 0) || channel > 14) FAIL(INVALID_ARGUMENT);
  if (frame_capacity < kMinimumFrameCapacity || frame_capacity > kMaximumFrameCapacity) FAIL(INVALID_ARGUMENT);
  if (queue_size < 1 || queue_size > kMaximumQueueSize) FAIL(INVALID_ARGUMENT);

  ByteArray* resource_proxy = process->object_heap()->allocate_proxy();
  if (resource_proxy == null) FAIL(ALLOCATION_FAILED);
  ByteArray* frame_view = process->object_heap()->allocate_proxy();
  if (frame_view == null) FAIL(ALLOCATION_FAILED);
  ByteArray* mac = process->allocate_byte_array(6);
  if (mac == null) FAIL(ALLOCATION_FAILED);
  Array* result = process->object_heap()->allocate_array(3, process->null_object());
  if (result == null) FAIL(ALLOCATION_FAILED);

  QueueHandle_t event_queue = xQueueCreate(RAW_WIFI_QUEUE_SIZE, sizeof(RawWifiEvent));
  if (event_queue == null) FAIL(MALLOC_FAILED);
  SemaphoreHandle_t data_semaphore = xSemaphoreCreateBinary();
  if (data_semaphore == null) {
    vQueueDelete(event_queue);
    FAIL(MALLOC_FAILED);
  }
  SemaphoreHandle_t mutex = xSemaphoreCreateMutex();
  if (mutex == null) {
    vSemaphoreDelete(data_semaphore);
    vQueueDelete(event_queue);
    FAIL(MALLOC_FAILED);
  }
  auto resource = _new RawWifiResource(group, event_queue, data_semaphore, mutex, ap);
  if (resource == null) {
    vSemaphoreDelete(mutex);
    vSemaphoreDelete(data_semaphore);
    vQueueDelete(event_queue);
    FAIL(MALLOC_FAILED);
  }
  Object* initialization_result = resource->init(process, ssid.borrowed_address(), ssid_length, password,
                                                 channel, frame_capacity, queue_size, broadcast,
                                                 power_save);
  if (initialization_result != null) {
    delete resource;
    return initialization_result;
  }
  esp_err_t error = esp_wifi_get_mac(resource->interface(), ByteArray::Bytes(mac).borrowed_address());
  if (error != ESP_OK) {
    delete resource;
    return Primitive::os_error(error, process);
  }
  resource->set_frame_view(frame_view);
  group->register_resource(resource);
  resource_proxy->set_external_address(resource);
  result->at_put(0, resource_proxy);
  result->at_put(1, mac);
  result->at_put(2, Smi::from(kEthernetMtu));
  return result;
}

PRIMITIVE(close) {
  ARGS(RawWifiResourceGroup, group, RawWifiResource, resource);
  group->unregister_resource(resource);
  resource_proxy->clear_external_address();
  return process->null_object();
}

// Borrows the oldest frame for one synchronous call into the stack.
PRIMITIVE(read) {
  ARGS(RawWifiResource, resource, int64, generation);
  if (generation < 0 || generation > UINT32_MAX) FAIL(INVALID_ARGUMENT);
  if (resource->has_borrowed_frame()) FAIL(ALREADY_IN_USE);
  ByteArray* frame = resource->borrow_frame(static_cast<uint32>(generation));
  if (frame == null) return process->null_object();
  return frame;
}

PRIMITIVE(release) {
  ARGS(RawWifiResource, resource);
  resource->release_frame();
  return process->null_object();
}

PRIMITIVE(set_receive_limit) {
  ARGS(RawWifiResource, resource, int64, count);
  if (!resource->set_receive_limit(count)) FAIL(INVALID_ARGUMENT);
  return process->null_object();
}

// Returns true when the frame was handed to the driver, false when the link
// is down, the generation is stale, or the driver is temporarily out of
// transmit buffers. Throws on other driver errors.
PRIMITIVE(write) {
  ARGS(RawWifiResource, resource, Blob, data, int, from, int, to, int64, expected_generation, int, wait_ms);
  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_BOUNDS);
  int length = to - from;
  if (length < 14 || length > 0xffff) FAIL(INVALID_ARGUMENT);
  if (expected_generation < 0 || expected_generation > UINT32_MAX) FAIL(INVALID_ARGUMENT);
  if (wait_ms < 0 || wait_ms > 1000) FAIL(INVALID_ARGUMENT);
  esp_err_t error = ESP_OK;
  if (!resource->transmit(static_cast<uint32>(expected_generation), data.borrowed_address() + from, length,
                          wait_ms, &error)) {
    return BOOL(false);
  }
  if (error == ESP_ERR_NO_MEM || error == ESP_ERR_WIFI_POST || error == ESP_ERR_WIFI_NOT_STARTED ||
      error == ESP_ERR_WIFI_NOT_CONNECT || error == ESP_ERR_WIFI_STATE ||
      error == ESP_ERR_WIFI_NOT_ASSOC || error == ESP_ERR_WIFI_TX_DISALLOW) {
    return BOOL(false);
  }
  if (error != ESP_OK) {
    // An exception here would close the whole network. Drop the frame instead;
    // a link that stays broken is found by the disconnect event or the watchdog.
    ESP_LOGW("raw_wifi", "transmit failed: %s", esp_err_to_name(error));
    return BOOL(false);
  }
  return BOOL(true);
}

PRIMITIVE(reconnect) {
  ARGS(RawWifiResource, resource);
  esp_err_t error = resource->reconnect();
  if (error != ESP_OK) return Primitive::os_error(error, process);
  return process->null_object();
}

// Returns [connected, generation, disconnect-reason]; throws a latched
// driver failure.
PRIMITIVE(status) {
  ARGS(RawWifiResource, resource);
  bool connected;
  uint32 generation;
  int reason;
  esp_err_t failure;
  resource->status(&connected, &generation, &reason, &failure);
  if (failure != ESP_OK) return Primitive::os_error(failure, process);
  Array* result = process->object_heap()->allocate_array(3, process->null_object());
  if (result == null) FAIL(ALLOCATION_FAILED);
  Object* generation_object = Primitive::integer(generation, process);
  if (Primitive::is_error(generation_object)) return generation_object;
  result->at_put(0, BOOL(connected));
  result->at_put(1, generation_object);
  result->at_put(2, Smi::from(reason));
  return result;
}

PRIMITIVE(connect) {
  ARGS(RawWifiResource, resource);
  esp_err_t error = resource->connect();
  if (error != ESP_OK) return Primitive::os_error(error, process);
  return process->null_object();
}

PRIMITIVE(ipv4_ready) {
  ARGS(RawWifiResource, resource, int64, expected_generation);
  if (expected_generation < 0 || expected_generation > UINT32_MAX) FAIL(INVALID_ARGUMENT);
  esp_err_t error = ESP_OK;
  if (!resource->notify_ipv4(static_cast<uint32>(expected_generation), &error)) return BOOL(false);
  if (error == ESP_ERR_WIFI_NOT_STARTED || error == ESP_ERR_WIFI_NOT_CONNECT) return BOOL(false);
  if (error != ESP_OK) return Primitive::os_error(error, process);
  return BOOL(true);
}

PRIMITIVE(stats) {
  ARGS(RawWifiResource, resource);
  RawWifiStatistics statistics = resource->statistics();
  uint32 values[] = {
      statistics.received_frames, statistics.received_bytes, statistics.full_drops,
      statistics.oversized_drops, statistics.transmitted_frames, statistics.transmit_errors,
      statistics.event_drops, statistics.transmit_waits, statistics.transmit_us,
      statistics.transmit_max_us,
  };
  Array* result = process->object_heap()->allocate_array(ARRAY_SIZE(values), process->null_object());
  if (result == null) FAIL(ALLOCATION_FAILED);
  for (int i = 0; i < ARRAY_SIZE(values); i++) {
    Object* value = Primitive::integer(values[i], process);
    if (Primitive::is_error(value)) return value;
    result->at_put(i, value);
  }
  return result;
}

static Object* ap_record_to_list(Process* process, const wifi_ap_record_t& record) {
  int ssid_length = 0;
  while (ssid_length < 32 && record.ssid[ssid_length] != 0) ssid_length++;
  Array* result = process->object_heap()->allocate_array(5, Smi::zero());
  if (result == null) FAIL(ALLOCATION_FAILED);
  ByteArray* ssid = process->allocate_byte_array(ssid_length);
  if (ssid == null) FAIL(ALLOCATION_FAILED);
  memcpy(ByteArray::Bytes(ssid).borrowed_address(), record.ssid, ssid_length);
  ByteArray* bssid = process->allocate_byte_array(6);
  if (bssid == null) FAIL(ALLOCATION_FAILED);
  memcpy(ByteArray::Bytes(bssid).borrowed_address(), record.bssid, 6);
  result->at_put(0, ssid);
  result->at_put(1, bssid);
  result->at_put(2, Smi::from(record.rssi));
  result->at_put(3, Smi::from(record.authmode));
  result->at_put(4, Smi::from(record.primary));
  return result;
}

PRIMITIVE(ap_info) {
  ARGS(RawWifiResource, resource);
  wifi_ap_record_t record = {};
  esp_err_t error = resource->ap_info(&record);
  if (error != ESP_OK) return Primitive::os_error(error, process);
  return ap_record_to_list(process, record);
}

PRIMITIVE(scan_start) {
  ARGS(RawWifiResource, resource, int, channel, bool, passive, int, period);
  if (channel < 1 || channel > 14 || period < 1 || period > 1500) FAIL(INVALID_ARGUMENT);
  uint32_t token;
  esp_err_t error = resource->start_scan(channel, passive, period, &token);
  if (error != ESP_OK) return Primitive::os_error(error, process);
  if (token == 0) return process->null_object();
  return Smi::from(token);
}

PRIMITIVE(scan_state) {
  ARGS(RawWifiResource, resource, int, token);
  if (token < 0 || token > RawWifiScanLifecycle::kMaximumToken) FAIL(INVALID_ARGUMENT);
  int phase;
  esp_err_t error = resource->scan_state(token, &phase);
  if (error != ESP_OK) return Primitive::os_error(error, process);
  return Smi::from(phase);
}

PRIMITIVE(scan_read) {
  ARGS(RawWifiResource, resource, int, token);
  if (token <= 0 || token > RawWifiScanLifecycle::kMaximumToken) FAIL(INVALID_ARGUMENT);
  wifi_ap_record_t record = {};
  bool present;
  esp_err_t error = resource->prepare_scan_record(token, &record, &present);
  if (error != ESP_OK) return Primitive::os_error(error, process);
  if (!present) return process->null_object();
  Object* result = ap_record_to_list(process, record);
  if (Primitive::is_error(result)) return result;
  if (!resource->commit_scan_record(token)) FAIL(ALREADY_CLOSED);
  return result;
}

PRIMITIVE(scan_cancel) {
  ARGS(RawWifiResource, resource, int, token);
  if (token <= 0 || token > RawWifiScanLifecycle::kMaximumToken) FAIL(INVALID_ARGUMENT);
  esp_err_t error = resource->cancel_scan(token);
  if (error != ESP_OK) return Primitive::os_error(error, process);
  return process->null_object();
}

}  // namespace toit

#endif  // TOIT_ESP32 && CONFIG_TOIT_ENABLE_RAW_WIFI && !ESP32P4
