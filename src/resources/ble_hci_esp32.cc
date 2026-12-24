// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only. See LICENSE in the repository root.

#include "../top.h"

#if defined(TOIT_ESP32) && CONFIG_BT_CONTROLLER_ONLY

#include <esp_bt.h>
#include <esp_heap_caps.h>
#include <esp_log.h>
#include <esp_memory_utils.h>
#include "../objects_inline.h"
#include "../process.h"
#include "../resource.h"
#include "../event_sources/ev_queue_esp32.h"
#include "ble_hci_queue.h"
#include "ble_hci_owner.h"

namespace toit {

class BleHciResource;
static portMUX_TYPE callback_lock = portMUX_INITIALIZER_UNLOCKED;
// Detaching callbacks must not admit another scheduler thread during shutdown.
static ble_hci::ControllerOwner<BleHciResource> controller_owner;
// Counts callbacks performing a wake outside callback_lock so detach_callbacks
// waits before the resource unregisters or deletes its FreeRTOS wake queue.
static int active_callback_wakes = 0;

static constexpr word kEventReadReady = 1;
static constexpr word kEventWriteReady = 2;
static constexpr word kEventReadWriteReady = kEventReadReady | kEventWriteReady;
static constexpr unsigned kHciMaxPacket = ble_hci::Esp32PacketQueue::kMaxPacket;

// Without enough internal memory, the controller doesn't return an error when it
// is opened, but aborts or uses a null pointer. The limits are what an opened
// controller takes, plus a margin of 10KB to 18KB for the PHY calibration, the
// packets that follow, and the host itself. The largest block must fit the largest allocation of the controller
// and the ones that precede it, since they might come from the same block.
static constexpr uint32_t kControllerMemoryCaps = MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT | MALLOC_CAP_DMA;
#if CONFIG_IDF_TARGET_ESP32
// Measured: 18KB in total, the largest allocation is 5KB.
static constexpr size_t kControllerMinFree = 36 * KB;
static constexpr size_t kControllerMinBlock = 10 * KB;
#else
// Measured on the ESP32-C3: 38KB in total, the largest allocation is 11KB.
static constexpr size_t kControllerMinFree = 48 * KB;
static constexpr size_t kControllerMinBlock = 20 * KB;
#endif

static bool has_memory_for_controller() {
  return heap_caps_get_free_size(kControllerMemoryCaps) >= kControllerMinFree &&
      heap_caps_get_largest_free_block(kControllerMemoryCaps) >= kControllerMinBlock;
}

class BleHciResource : public EventQueueResource {
 public:
  TAG(BleHciResource);
  BleHciResource(ResourceGroup* group, QueueHandle_t queue) : EventQueueResource(group, queue) {}

  void operator delete(void* memory) { heap_caps_free(memory); }

  ~BleHciResource() override {
    shut_down();
    vQueueDelete(queue());
    portENTER_CRITICAL(&callback_lock);
    controller_owner.release(this);
    portEXIT_CRITICAL(&callback_lock);
  }

  esp_err_t shut_down() {
    detach_callbacks();
    esp_err_t first_error = ESP_OK;
    if (enabled_) {
      enabled_ = false;
      esp_err_t error = esp_bt_controller_disable();
      if (error != ESP_OK) {
        ESP_LOGE("ToitVHCI", "Controller disable failed: %d", error);
        first_error = error;
      }
    }
    if (initialized_) {
      initialized_ = false;
      esp_err_t error = esp_bt_controller_deinit();
      if (error != ESP_OK) {
        ESP_LOGE("ToitVHCI", "Controller deinit failed: %d", error);
        if (first_error == ESP_OK) first_error = error;
      }
    }
    return first_error;
  }

  bool claim() {
    portENTER_CRITICAL(&callback_lock);
    bool available = controller_owner.claim(this);
    portEXIT_CRITICAL(&callback_lock);
    return available;
  }

  void detach_callbacks() {
    // Wait outside the spinlock for any in-flight callback that already snapshotted
    // queue() to finish its non-blocking xQueueSend before teardown deletes it.
    for (;;) {
      portENTER_CRITICAL(&callback_lock);
      controller_owner.detach(this);
      bool busy = active_callback_wakes != 0;
      portEXIT_CRITICAL(&callback_lock);
      if (!busy) return;
      vTaskDelay(1);
    }
  }

  esp_err_t initialize() {
    // Recover if an earlier close failed midway after releasing ownership.
    esp_bt_controller_status_t status = esp_bt_controller_get_status();
    if (status == ESP_BT_CONTROLLER_STATUS_ENABLED) {
      esp_bt_controller_disable();
      status = esp_bt_controller_get_status();
    }
    if (status == ESP_BT_CONTROLLER_STATUS_INITED) {
      esp_bt_controller_deinit();
      status = esp_bt_controller_get_status();
    }
    if (status != ESP_BT_CONTROLLER_STATUS_IDLE) return ESP_ERR_INVALID_STATE;
    esp_bt_controller_config_t config = BT_CONTROLLER_INIT_CONFIG_DEFAULT();
    esp_err_t error = esp_bt_controller_init(&config);
    if (error != ESP_OK) return error;
    initialized_ = true;
    error = esp_bt_controller_enable(ESP_BT_MODE_BLE);
    if (error != ESP_OK) return error;
    enabled_ = true;
    static const esp_vhci_host_callback_t callbacks = {send_available, receive_packet};
    return esp_vhci_host_register_callback(&callbacks);
  }

  bool receive_event(word* data) override {
    uint8_t wake;
    if (xQueueReceive(queue(), &wake, 0) != pdTRUE) return false;
    // Readiness is rechecked by each primitive. Coalesced wakes can serve both
    // RX and TX, without relying on a count of callback invocations.
    *data = kEventReadWriteReady;
    return true;
  }

  ble_hci::Esp32PacketQueue packets;

#ifdef TOIT_BLE_HCI_TESTING
  esp_err_t test_stop_controller(bool deinitialize) {
    // Deliberately leave one ownership flag stale so close encounters a real
    // ESP-IDF invalid-state error. Only isolated fault-test builds expose this.
    esp_err_t error = esp_bt_controller_disable();
    if (error != ESP_OK || !deinitialize) return error;
    error = esp_bt_controller_deinit();
    if (error == ESP_OK) enabled_ = false;
    return error;
  }
  ble_hci::QueuePush test_inject(const uint8* bytes, unsigned length) {
    QueueHandle_t wake_queue = null;
    portENTER_CRITICAL(&callback_lock);
    auto result = packets.push(bytes, length);
    wake_queue = queue();
    active_callback_wakes++;
    portEXIT_CRITICAL(&callback_lock);
    finish_wake(wake_queue);
    return result;
  }
#endif

 private:
  static void finish_wake(QueueHandle_t wake_queue) {
    if (!wake_queue) return;
    uint8_t wake = 1;
    // Never invoke FreeRTOS queue operations while holding callback_lock.
    // A full one-element queue already contains the required wakeup; do not
    // overwrite it because overwriting a queue-set member can lose notifications.
    xQueueSend(wake_queue, &wake, 0);
    portENTER_CRITICAL(&callback_lock);
    active_callback_wakes--;
    portEXIT_CRITICAL(&callback_lock);
  }
  static void send_available() {
    QueueHandle_t wake_queue = null;
    portENTER_CRITICAL(&callback_lock);
    auto callback_target = controller_owner.target();
    if (callback_target) {
      wake_queue = callback_target->queue();
      active_callback_wakes++;
    }
    portEXIT_CRITICAL(&callback_lock);
    finish_wake(wake_queue);
  }
  static int receive_packet(uint8_t* bytes, uint16_t length) {
    QueueHandle_t wake_queue = null;
    portENTER_CRITICAL(&callback_lock);
    auto callback_target = controller_owner.target();
    if (callback_target) {
      callback_target->packets.push(bytes, length);
      wake_queue = callback_target->queue();
      active_callback_wakes++;
    }
    portEXIT_CRITICAL(&callback_lock);
    finish_wake(wake_queue);
    // Returning an error is not a retry protocol. Queue faults are delivered to
    // the Toit owner; only advertising reports may be dropped without failure.
    return 0;
  }
  bool initialized_ = false;
  bool enabled_ = false;
};

class BleHciResourceGroup : public ResourceGroup {
 public:
  TAG(BleHciResourceGroup);
  explicit BleHciResourceGroup(Process* process)
      : ResourceGroup(process, EventQueueEventSource::instance()) {}
  void tear_down() override {
    if (resource_) resource_->detach_callbacks();
    ResourceGroup::tear_down();
  }

  // Whether the last attempt to open the controller asked for a garbage collection.
  bool collected_garbage = false;

 private:
  void on_register_resource(Resource* resource) override {
    resource_ = static_cast<BleHciResource*>(resource);
  }
  void on_unregister_resource(Resource* resource) override { resource_ = null; }
  uint32_t on_event(Resource* resource, word data, uint32_t state) override { return state | data; }
  BleHciResource* resource_ = null;
};

MODULE_IMPLEMENTATION(ble_hci, MODULE_BLE_HCI)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (!proxy) FAIL(ALLOCATION_FAILED);
  auto group = _new BleHciResourceGroup(process);
  if (!group) FAIL(MALLOC_FAILED);
  proxy->set_external_address(group);
  return proxy;
}

PRIMITIVE(open_management) {
  FAIL(UNIMPLEMENTED);
}

PRIMITIVE(open) {
  ARGS(BleHciResourceGroup, group, int, adapter);
  if (adapter != 0) FAIL(OUT_OF_RANGE);
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (!proxy) FAIL(ALLOCATION_FAILED);
  QueueHandle_t queue = xQueueCreate(BLE_HCI_QUEUE_SIZE, sizeof(uint8_t));
  if (!queue) FAIL(MALLOC_FAILED);
  // Hardware atomics cannot operate on PSRAM. Keep the entire ingress queue,
  // including its counters, in internal RAM even when the managed heap uses
  // PSRAM. This translation unit may enable hardware atomics independently of
  // IDF's workaround for ordinary allocations in other translation units.
  void* memory = heap_caps_malloc(sizeof(BleHciResource), MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  if (!memory) {
    vQueueDelete(queue);
    FAIL(MALLOC_FAILED);
  }
  if (!esp_ptr_internal(memory)) {
    heap_caps_free(memory);
    vQueueDelete(queue);
    FAIL(ERROR);
  }
  auto resource = new (memory) BleHciResource(group, queue);
  if (!resource->claim()) {
    delete resource;
    FAIL(ALREADY_IN_USE);
  }
#if CONFIG_IDF_TARGET_ESP32
  // The dual-mode controller reserves BR/EDR memory even in BLE-only mode;
  // release it to the heap once. It can only be released before the first
  // initialization, and a later failure to release (already done) is fine.
  esp_bt_controller_mem_release(ESP_BT_MODE_CLASSIC_BT);
#endif
  if (!has_memory_for_controller()) {
    delete resource;
    // Other processes might hold garbage. If collecting it doesn't help, throw a
    // normal error: MALLOC_FAILED would restart the device when the provider
    // runs in the system process.
    group->collected_garbage = !group->collected_garbage;
    if (group->collected_garbage) FAIL(CROSS_PROCESS_GC);
    String* error = process->allocate_string("BLE_LOW_MEMORY");
    if (!error) FAIL(ALLOCATION_FAILED);
    return Error::from(error);
  }
  group->collected_garbage = false;
  // Register the still-empty wake queue before enabling controller callbacks.
  group->register_resource(resource);
  esp_err_t error = resource->initialize();
  if (error != ESP_OK) {
    resource->detach_callbacks();
    group->unregister_resource(resource);
    return Primitive::os_error(error, process);
  }
  proxy->set_external_address(resource);
  return proxy;
}

PRIMITIVE(receive) {
  ARGS(BleHciResource, resource, int, limit);
  if (limit < 1 || limit > ByteArray::max_internal_size_in_process()) FAIL(OUT_OF_RANGE);
  ByteArray* packet = null;
  bool too_large = false;
  auto result = resource->packets.receive([&](unsigned size) -> uint8_t* {
    if (size > static_cast<unsigned>(limit)) {
      too_large = true;
      return nullptr;
    }
    packet = process->allocate_byte_array(size);
    return packet ? ByteArray::Bytes(packet).address() : nullptr;
  });
  if (too_large) FAIL(OUT_OF_RANGE);
  switch (result) {
    case ble_hci::QueueReceive::empty: return process->null_object();
    case ble_hci::QueueReceive::allocation_failed: FAIL(ALLOCATION_FAILED);
    case ble_hci::QueueReceive::failed: FAIL(ERROR);
    case ble_hci::QueueReceive::ready: return packet;
  }
  UNREACHABLE();
}

PRIMITIVE(send) {
  ARGS(BleHciResource, resource, Blob, packet);
  if (resource->packets.fault() != ble_hci::QueueFault::none) FAIL(ERROR);
  int length = packet.length();
  const uint8* bytes = packet.address();
  bool command = length >= 4 && bytes[0] == ble_hci::kHciCommandPacket && length == 4 + bytes[3];
  bool acl = length >= 5 && bytes[0] == ble_hci::kHciAclPacket &&
      length == 5 + bytes[3] + (bytes[4] << 8);
  if ((!command && !acl) || static_cast<unsigned>(length) > kHciMaxPacket) FAIL(INVALID_ARGUMENT);
  if (!esp_vhci_host_check_send_available()) return BOOL(false);
  // IDF's own VHCI adapter frees command storage and returns from stack-backed
  // ACL storage after this call. Do not retain the managed pointer or hold a
  // FreeRTOS critical section across the call.
  esp_vhci_host_send_packet(const_cast<uint8*>(bytes), length);
  return BOOL(true);
}

PRIMITIVE(close) {
  ARGS(BleHciResourceGroup, group, BleHciResource, resource);
  if (resource->resource_group() != group) FAIL(INVALID_ARGUMENT);
  esp_err_t error = resource->shut_down();
  group->unregister_resource(resource);
  resource_proxy->clear_external_address();
  // The resource is gone. Use a preallocated error so an allocation retry
  // cannot repeat teardown with the cleared proxy.
  if (error != ESP_OK) FAIL(HARDWARE_ERROR);
  return process->null_object();
}

PRIMITIVE(diagnostics) {
  ARGS(BleHciResource, resource);
  ByteArray* result = process->allocate_byte_array(20);
  if (!result) FAIL(ALLOCATION_FAILED);
  // Fixed-width fields avoid integer allocation or managed pointers in callbacks.
  // Fields are sampled independently while callbacks may continue producing.
  unsigned values[] = {ble_hci::Esp32PacketQueue::kCapacity, resource->packets.queued(),
      resource->packets.high_water(), resource->packets.scan_drops(),
      static_cast<unsigned>(resource->packets.fault())};
  uint8* bytes = ByteArray::Bytes(result).address();
  for (unsigned i = 0; i < 5; i++) {
    for (unsigned j = 0; j < 4; j++) bytes[4 * i + j] = values[i] >> (8 * j);
  }
  return result;
}

// The controller's power levels in dBm, indexed by esp_power_level_t.
#if CONFIG_IDF_TARGET_ESP32
static const int8 TX_POWER_LEVELS[] = {-12, -9, -6, -3, 0, 3, 6, 9};
#else
static const int8 TX_POWER_LEVELS[] = {-24, -21, -18, -15, -12, -9, -6, -3, 0, 3, 6, 9, 12, 15, 18, 20};
#endif
static const int TX_POWER_LEVEL_COUNT = sizeof(TX_POWER_LEVELS) / sizeof(TX_POWER_LEVELS[0]);

// Action 0 reads the advertising power, 1 sets advertising, scanning and
// default power to the level closest to dbm, 2 only rounds dbm, 3 sets the
// power of the connection with the HCI handle, 4 reads it (ESP32-S3 only).
// Reading and setting need an enabled controller and return null otherwise;
// the vendor API is global, so no transport resource is involved.
PRIMITIVE(tx_power) {
  ARGS(int, action, int, dbm, int, handle);
  if (action < 0 || action > 4) FAIL(INVALID_ARGUMENT);
  if (action >= 3 && (handle < 0 || handle > 0x0eff)) FAIL(OUT_OF_RANGE);
  int best = 0;
  for (int i = 1; i < TX_POWER_LEVEL_COUNT; i++) {
    int distance = TX_POWER_LEVELS[i] - dbm;
    int best_distance = TX_POWER_LEVELS[best] - dbm;
    if (distance < 0) distance = -distance;
    if (best_distance < 0) best_distance = -best_distance;
    if (distance < best_distance) best = i;
  }
  if (action == 2) return Smi::from(TX_POWER_LEVELS[best]);
  if (esp_bt_controller_get_status() != ESP_BT_CONTROLLER_STATUS_ENABLED) return process->null_object();
  if (action >= 3) {
#if CONFIG_IDF_TARGET_ESP32
    // The original ESP32 controller accepts per-connection levels
    // (ESP_BLE_PWR_TYPE_CONN_HDLx) but keeps transmitting a live connection
    // at the default level, as measured at the peer; do not pretend otherwise.
    FAIL(UNIMPLEMENTED);
#else
    if (action == 4) {
      int index = static_cast<int>(esp_ble_tx_power_get_enhanced(ESP_BLE_ENHANCED_PWR_TYPE_CONN, handle));
      if (index < 0 || index >= TX_POWER_LEVEL_COUNT) FAIL(ERROR);
      return Smi::from(TX_POWER_LEVELS[index]);
    }
    auto level = static_cast<esp_power_level_t>(best);
    esp_err_t error = esp_ble_tx_power_set_enhanced(ESP_BLE_ENHANCED_PWR_TYPE_CONN, handle, level);
    if (error != ESP_OK) return Primitive::os_error(error, process);
    return Smi::from(TX_POWER_LEVELS[best]);
#endif
  }
  if (action == 0) {
    int index = static_cast<int>(esp_ble_tx_power_get(ESP_BLE_PWR_TYPE_ADV));
    if (index < 0 || index >= TX_POWER_LEVEL_COUNT) FAIL(ERROR);
    return Smi::from(TX_POWER_LEVELS[index]);
  }
  auto level = static_cast<esp_power_level_t>(best);
  esp_err_t error = esp_ble_tx_power_set(ESP_BLE_PWR_TYPE_DEFAULT, level);
  if (error == ESP_OK) error = esp_ble_tx_power_set(ESP_BLE_PWR_TYPE_ADV, level);
  if (error == ESP_OK) error = esp_ble_tx_power_set(ESP_BLE_PWR_TYPE_SCAN, level);
  if (error != ESP_OK) return Primitive::os_error(error, process);
  return Smi::from(TX_POWER_LEVELS[best]);
}

PRIMITIVE(test) {
#ifdef TOIT_BLE_HCI_TESTING
  ARGS(BleHciResource, resource, int, action, Blob, packet);
  switch (action) {
    case 2: return Smi::from(static_cast<int>(resource->test_inject(packet.address(), packet.length())));
    case 3: return Smi::from(resource->test_stop_controller(false));
    case 4: return Smi::from(resource->test_stop_controller(true));
    default: FAIL(INVALID_ARGUMENT);
  }
#else
  FAIL(UNIMPLEMENTED);
#endif
}

} // namespace toit
#endif
