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

#include <driver/gpio.h>

#include "../objects_inline.h"
#include "../process.h"

#include "system_esp32.h"
#include "ev_queue_esp32.h"

namespace toit {

// FreeRTOS requires a queue set to be sized for the sum of all member queue
// lengths. The stop semaphore contributes one entry.
constexpr int MAX_QUEUE_SET_SIZE =
    GPIO_QUEUE_SIZE +
    UART_EVENT_QUEUE_SIZE +
    STDIN_EVENT_QUEUE_SIZE +
    I2C_EVENT_QUEUE_SIZE +
    I2S_EVENT_QUEUE_SIZE +
    RMT_EVENT_QUEUE_SIZE +
    ESPNOW_EVENT_QUEUE_SIZE +
    SPI_EVENT_QUEUE_SIZE +
#ifdef CONFIG_TOIT_ENABLE_RAW_WIFI
    RAW_WIFI_EVENT_QUEUE_SIZE +
#endif
#if defined(CONFIG_ETH_USE_OPENETH) && !defined(CONFIG_LWIP_ENABLE)
    RAW_ETHERNET_EVENT_QUEUE_SIZE +
#endif
    1;

EventQueueEventSource* EventQueueEventSource::instance_ = null;

EventQueueEventSource::EventQueueEventSource()
    : EventSource("EVQ")
    , Thread("EVQ")
    , stop_(xSemaphoreCreateBinary())
    , gpio_queue_(xQueueCreate(GPIO_QUEUE_SIZE, sizeof(GpioEvent)))
    , queue_set_(xQueueCreateSet(MAX_QUEUE_SET_SIZE)) {
  xQueueAddToSet(stop_, queue_set_);
  xQueueAddToSet(gpio_queue_, queue_set_);

  SystemEventSource::instance()->run([&]() -> void {
    FATAL_IF_NOT_ESP_OK(gpio_install_isr_service(ESP_INTR_FLAG_IRAM));
  });

  // Create OS thread to handle events.
  spawn();

  ASSERT(instance_ == null);
  instance_ = this;
}

EventQueueEventSource::~EventQueueEventSource() {
  xSemaphoreGive(stop_);

  join();

  SystemEventSource::instance()->run([&]() -> void {
    gpio_uninstall_isr_service();
  });

  vQueueDelete(queue_set_);
  vQueueDelete(gpio_queue_);
  vSemaphoreDelete(stop_);
  instance_ = null;
}

void EventQueueEventSource::entry() {
  Locker locker(mutex());
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + EVENT_SOURCE_MALLOC_TAG);

  while (true) {
    QueueSetMemberHandle_t handle;
    { Unlocker unlock(locker);
      // Wait for any queue/semaphore to wake up.
      handle = xQueueSelectFromSet(queue_set_, portMAX_DELAY);
    }

    // The handle is now the queue/semaphore that has woken up. Remove at most one event from the underlying queues,
    // so that the queue set does not overflow. If the queues are emptied at a different rate than the queue set, then
    // the queue might have free space where the queue set does not have free space.

    // First test if we should shut down.
    if (handle == stop_) {
      if (xSemaphoreTake(stop_, 0)) {
        return;
      }
    } else if (handle == gpio_queue_) {
      // See if there's a GPIO event.
      GpioEvent data;
      if (xQueueReceive(gpio_queue_, &data, 0)) {
        for (auto r : resources()) {
          auto resource = static_cast<EventQueueResource*>(r);
          if (resource->check_gpio(data.pin)) {
            dispatch(locker, r, data.timestamp);
          }
        }
      }
    } else {
      // Then loop through other queues. Multiple resources may subscribe to
      // the same queue. Receive the event once and dispatch it to all of them.
      EventQueueResource* receiver = null;
      for (auto r : resources()) {
        auto resource = static_cast<EventQueueResource*>(r);
        if (resource->handles_queue(handle)) {
          receiver = resource;
          break;
        }
      }
      if (receiver != null) {
        word data;
        if (receiver->receive_event(handle, &data)) {
          for (auto r : resources()) {
            auto resource = static_cast<EventQueueResource*>(r);
            if (resource->handles_queue(handle)) dispatch(locker, r, data);
          }
        }
      }
    }
  }
}

void EventQueueEventSource::on_register_resource(Locker& locker, Resource* r) {
  auto resource = static_cast<EventQueueResource*>(r);
  QueueHandle_t queues[] = { resource->queue(), resource->secondary_queue() };
  for (int i = 0; i < 2; i++) {
    QueueHandle_t queue = queues[i];
    if (queue == null || (i == 1 && queue == queues[0])) continue;
    bool already_registered = false;
    for (auto existing : resources()) {
      if (existing == r) continue;
      auto existing_resource = static_cast<EventQueueResource*>(existing);
      if (existing_resource->handles_queue(queue)) {
        already_registered = true;
        break;
      }
    }
    if (already_registered) continue;
    // We can only add to the queue set when the queue is empty, so we
    // repeatedly try to drain the queue before adding it to the set.
    int attempts = 0;
    do {
      if (attempts++ > 16) FATAL("couldn't register event resource");
      word data;
      while (resource->receive_event(queue, &data)) {
        dispatch(locker, r, data);
      }
    } while (xQueueAddToSet(queue, queue_set_) != pdPASS);
  }
}

void EventQueueEventSource::on_unregister_resource(Locker& locker, Resource* r) {
  auto resource = static_cast<EventQueueResource*>(r);
  QueueHandle_t queues[] = { resource->queue(), resource->secondary_queue() };
  for (int i = 0; i < 2; i++) {
    QueueHandle_t queue = queues[i];
    if (queue == null || (i == 1 && queue == queues[0])) continue;
    bool still_registered = false;
    for (auto existing : resources()) {
      auto existing_resource = static_cast<EventQueueResource*>(existing);
      if (existing_resource->handles_queue(queue)) {
        still_registered = true;
        break;
      }
    }
    if (still_registered) continue;
    // We can only remove from the queue set when the queue is empty, so we
    // repeatedly try to drain the queue before removing it from the set.
    int attempts = 0;
    do {
      if (attempts++ > 16) FATAL("couldn't unregister event resource");
      word data;
      while (resource->receive_event(queue, &data)) {
        // Don't dispatch while unregistering.
      }
    } while (xQueueRemoveFromSet(queue, queue_set_) != pdPASS);
  }
}

} // namespace toit

#endif // TOIT_ESP32
