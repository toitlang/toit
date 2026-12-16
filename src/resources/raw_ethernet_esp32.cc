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

// Feed Ethernet frames directly to the Toit reactor, without esp_netif.
#include "../top.h"

#if defined(TOIT_ESP32) && defined(CONFIG_ETH_USE_OPENETH) && !defined(CONFIG_LWIP_ENABLE)

#include <esp_eth_driver.h>
#include <esp_event.h>

#include "../event_sources/ev_queue_esp32.h"
#include "../event_sources/system_esp32.h"
#include "../objects_inline.h"
#include "../primitive.h"
#include "../process.h"
#include "../resource_pool.h"

namespace toit {

static constexpr int kMtu = 1500;
static constexpr int kHeader = 14;
static constexpr int kMaxGeneration = (1 << 30) - 1;
static_assert(RAW_ETHERNET_EVENT_QUEUE_SIZE >= 1);
static ResourcePool<int, -1> raw_ethernet_pool(0);

class RawEthernetGroup : public ResourceGroup {
 public:
  TAG(RawEthernetGroup);
  explicit RawEthernetGroup(Process* process)
      : ResourceGroup(process, EventQueueEventSource::instance()) {}

  uint32_t on_event(Resource*, word, uint32_t state) override {
    return state | 1;  // Link state or received data. The reactor drains both.
  }
};

class RawEthernetResource : public EventQueueResource {
 public:
  TAG(RawEthernetResource);
  RawEthernetResource(RawEthernetGroup* group, SemaphoreHandle_t ready)
      : EventQueueResource(group, ready) {
    spinlock_initialize(&lock_);
  }

  ~RawEthernetResource() override {
    if (handler_) esp_event_handler_instance_unregister(ETH_EVENT, ESP_EVENT_ANY_ID, handler_);
    if (started_) esp_eth_stop(driver_);
    // Allocate and free the MAC interrupt on the same core. The RX task
    // also runs there, and is destroyed before freeing its queue or frames.
    SystemEventSource::instance()->run([&]() {
      if (driver_) FATAL_IF_NOT_ESP_OK(esp_eth_driver_uninstall(driver_));
      if (mac_) mac_->del(mac_);
    });
    if (phy_) phy_->del(phy_);
    release();
    if (*view_ != null) view_.unlink();
    drain();
    vSemaphoreDelete(queue());
    raw_ethernet_pool.put(0);
  }

  esp_err_t start(uint8* borrowed_address) {
    SystemEventSource::instance()->run([&]() {
      eth_mac_config_t config = ETH_MAC_DEFAULT_CONFIG();
      config.flags |= ETH_MAC_FLAG_PIN_TO_CORE;
      mac_ = esp_eth_mac_new_openeth(&config);
    });
    if (!mac_) return ESP_ERR_NO_MEM;
    eth_phy_config_t phy = ETH_PHY_DEFAULT_CONFIG();
    phy.reset_gpio_num = -1;
    phy.autonego_timeout_ms = 100;
    phy_ = esp_eth_phy_new_dp83848(&phy);
    if (!phy_) return ESP_ERR_NO_MEM;
    esp_eth_config_t config = ETH_DEFAULT_CONFIG(mac_, phy_);
    esp_err_t error = esp_eth_driver_install(&config, &driver_);
    if (error != ESP_OK) return error;
    error = esp_eth_ioctl(driver_, ETH_CMD_G_MAC_ADDR, borrowed_address);
    if (error != ESP_OK) return error;
    error = esp_eth_update_input_path(driver_, input, this);
    if (error != ESP_OK) return error;
    error = esp_event_handler_instance_register(ETH_EVENT, ESP_EVENT_ANY_ID, event, this, &handler_);
    if (error != ESP_OK) return error;
    // Even a failed start can leave the driver in the started state.
    started_ = true;
    return esp_eth_start(driver_);
  }

  bool receive_event(word* data) override {
    *data = 1;
    return xSemaphoreTake(queue(), 0) == pdTRUE;
  }

  void set_view(ByteArray* view) {
    view_ = view;
    resource_group()->process()->object_heap()->add_external_root(&view_);
  }

  uint32 status() {
    portENTER_CRITICAL(&lock_);
    uint32 result = (generation_ << 1) | connected_;
    portEXIT_CRITICAL(&lock_);
    return result;
  }

  bool has_frame() const { return borrowed_.bytes != null; }

  ByteArray* read(uint32 generation) {
    portENTER_CRITICAL(&lock_);
    if (connected_ && generation == generation_ && count_) borrowed_ = pop();
    portEXIT_CRITICAL(&lock_);
    if (!has_frame()) return null;
    ByteArray* view = ByteArray::cast(*view_);
    view->set_external_address(borrowed_.length, borrowed_.bytes);
    return view;
  }

  void release() {
    if (!has_frame()) return;
    ByteArray::cast(*view_)->set_external_address(0, null);
    free(borrowed_.bytes);
    borrowed_ = {};
  }

  esp_err_t write(uint32 generation, const uint8* borrowed_bytes, int length) {
    if (status() != ((generation << 1) | 1)) return ESP_ERR_INVALID_STATE;
    // esp_eth_transmit copies into the OpenETH TX descriptor before returning.
    return esp_eth_transmit(driver_, const_cast<uint8*>(borrowed_bytes), length);
  }

 private:
  // The driver transfers ownership of each malloc'ed frame to input().
  // Keep the active loan separate so link changes can flush the queue.
  struct Frame {
    uint8* bytes;
    uint32 length;
  };
  static constexpr int kSlots = 8;
  Frame frames_[kSlots];
  int head_ = 0;
  int count_ = 0;
  Frame borrowed_ = {};
  HeapRoot view_{null};
  portMUX_TYPE lock_;
  uint32 generation_ = 0;
  bool connected_ = false;
  esp_eth_mac_t* mac_ = null;
  esp_eth_phy_t* phy_ = null;
  esp_eth_handle_t driver_ = null;
  esp_event_handler_instance_t handler_ = null;
  bool started_ = false;

  Frame pop() {
    Frame frame = frames_[head_];
    head_ = (head_ + 1) % kSlots;
    count_--;
    return frame;
  }

  void drain() {
    while (true) {
      portENTER_CRITICAL(&lock_);
      Frame frame = count_ ? pop() : Frame{};
      portEXIT_CRITICAL(&lock_);
      if (!frame.bytes) return;
      free(frame.bytes);
    }
  }

  static esp_err_t input(esp_eth_handle_t, uint8_t* bytes, uint32_t length, void* context) {
    auto self = static_cast<RawEthernetResource*>(context);
    portENTER_CRITICAL(&self->lock_);
    bool keep = self->connected_ && self->count_ < kSlots &&
                length >= kHeader && length <= kHeader + kMtu + 4;  // Optional FCS.
    if (keep) {
      self->frames_[(self->head_ + self->count_) % kSlots] = {bytes, length};
      self->count_++;
    }
    portEXIT_CRITICAL(&self->lock_);
    if (keep) xSemaphoreGive(self->queue());
    else free(bytes);
    return ESP_OK;
  }

  static void event(void* context, esp_event_base_t, int32_t id, void* data) {
    auto self = static_cast<RawEthernetResource*>(context);
    if (!data || *static_cast<esp_eth_handle_t*>(data) != self->driver_) return;
    if (id != ETHERNET_EVENT_CONNECTED && id != ETHERNET_EVENT_DISCONNECTED) return;
    bool connected = id == ETHERNET_EVENT_CONNECTED;
    portENTER_CRITICAL(&self->lock_);
    if (self->connected_ != connected) {
      self->connected_ = connected;
      self->generation_ = (self->generation_ + 1) & kMaxGeneration;
    }
    portEXIT_CRITICAL(&self->lock_);
    if (!connected) self->drain();
    xSemaphoreGive(self->queue());
  }
};

MODULE_IMPLEMENTATION(raw_ethernet, MODULE_RAW_ETHERNET)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (!proxy) FAIL(ALLOCATION_FAILED);
  auto group = _new RawEthernetGroup(process);
  if (!group) FAIL(MALLOC_FAILED);
  proxy->set_external_address(group);
  return proxy;
}

PRIMITIVE(open) {
  ARGS(RawEthernetGroup, group);
  auto heap = process->object_heap();
  ByteArray* proxy = heap->allocate_proxy();
  if (!proxy) FAIL(ALLOCATION_FAILED);
  ByteArray* view = heap->allocate_proxy();
  if (!view) FAIL(ALLOCATION_FAILED);
  ByteArray* address = heap->allocate_internal_byte_array(6);
  if (!address) FAIL(ALLOCATION_FAILED);
  Array* result = heap->allocate_array(3, process->null_object());
  if (!result) FAIL(ALLOCATION_FAILED);
  if (!raw_ethernet_pool.take(0)) FAIL(ALREADY_IN_USE);
  SemaphoreHandle_t ready = xSemaphoreCreateBinary();
  auto resource = ready ? _new RawEthernetResource(group, ready) : null;
  if (!resource) {
    if (ready) vSemaphoreDelete(ready);
    raw_ethernet_pool.put(0);
    FAIL(MALLOC_FAILED);
  }
  esp_err_t error = resource->start(ByteArray::Bytes(address).borrowed_address());
  if (error != ESP_OK) {
    delete resource;
    return Primitive::os_error(error, process);
  }
  resource->set_view(view);
  group->register_resource(resource);
  proxy->set_external_address(resource);
  result->at_put(0, proxy);
  result->at_put(1, address);
  result->at_put(2, Smi::from(kMtu));
  return result;
}

PRIMITIVE(close) {
  ARGS(RawEthernetGroup, group, RawEthernetResource, resource);
  group->unregister_resource(resource);
  resource_proxy->clear_external_address();
  return process->null_object();
}

PRIMITIVE(status) {
  ARGS(RawEthernetResource, resource);
  return Primitive::integer(resource->status(), process);
}

PRIMITIVE(read) {
  ARGS(RawEthernetResource, resource, int64, generation);
  if (generation < 0 || generation > kMaxGeneration) FAIL(INVALID_ARGUMENT);
  if (resource->has_frame()) FAIL(ALREADY_IN_USE);
  auto view = resource->read(static_cast<uint32>(generation));
  if (!view) return process->null_object();
  return view;
}

PRIMITIVE(release) {
  ARGS(RawEthernetResource, resource);
  resource->release();
  return process->null_object();
}

PRIMITIVE(write) {
  ARGS(RawEthernetResource, resource, Blob, frame, int, from, int, to, int64, generation);
  if (from < 0 || from > to || to > frame.length()) FAIL(OUT_OF_BOUNDS);
  if (to - from < kHeader || to - from > kHeader + kMtu) FAIL(INVALID_ARGUMENT);
  if (generation < 0 || generation > kMaxGeneration) FAIL(INVALID_ARGUMENT);
  auto error = resource->write(static_cast<uint32>(generation), frame.borrowed_address() + from, to - from);
  if (error == ESP_ERR_INVALID_STATE || error == ESP_ERR_NO_MEM || error == ESP_ERR_TIMEOUT) return BOOL(false);
  if (error != ESP_OK) return Primitive::os_error(error, process);
  return BOOL(true);
}

}  // namespace toit

#endif  // TOIT_ESP32 && CONFIG_ETH_USE_OPENETH && !CONFIG_LWIP_ENABLE
