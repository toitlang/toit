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

#pragma once

#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"

#include "../resource.h"
#include "../os.h"
#include "../utils.h"

namespace toit {

constexpr int GPIO_QUEUE_SIZE = 32;
constexpr int UART_QUEUE_SIZE = 32;

// Queue-set entries reserved for queues owned by each peripheral subsystem.
// Each subsystem has a static_assert next to its resource implementation so a
// new chip with more peripherals points at the reservation that must grow. A
// new EventQueueResource subsystem must add its own reservation here and to
// MAX_QUEUE_SET_SIZE.
constexpr int UART_EVENT_QUEUE_SIZE = 5 * UART_QUEUE_SIZE;
constexpr int STDIN_EVENT_QUEUE_SIZE = 4;
constexpr int I2C_EVENT_QUEUE_SIZE = 3;
constexpr int I2S_EVENT_QUEUE_SIZE = 6;
constexpr int RMT_EVENT_QUEUE_SIZE = 8;
constexpr int ESPNOW_EVENT_QUEUE_SIZE = 3;
constexpr int SPI_EVENT_QUEUE_SIZE = 12;
constexpr int RAW_WIFI_QUEUE_SIZE = 8;
// Station and SoftAP each contribute a control queue and a data semaphore.
constexpr int RAW_WIFI_EVENT_QUEUE_SIZE = 2 * (RAW_WIFI_QUEUE_SIZE + 1);
constexpr int RAW_ETHERNET_EVENT_QUEUE_SIZE = 1;  // A single binary semaphore.

struct GpioEvent {
  word pin;
  word timestamp;
};

class EventQueueResource : public Resource {
public:
  // A subclass with non-null queues must account for their lengths in the
  // queue-set reservations above.
  EventQueueResource(ResourceGroup* group, QueueHandle_t queue, QueueHandle_t secondary_queue = null)
      : Resource(group)
      , queue_(queue)
      , secondary_queue_(secondary_queue) {}

  virtual ~EventQueueResource() {};

  // Might be accessed from interrupt handlers. On the ESP32 it thus needs to be
  // in IRAM, or be marked as inline.
  FORCE_INLINE QueueHandle_t queue() const { return queue_; }
  FORCE_INLINE QueueHandle_t secondary_queue() const { return secondary_queue_; }
  FORCE_INLINE bool handles_queue(QueueHandle_t queue) const {
    return queue_ == queue || secondary_queue_ == queue;
  }

  // Receives one event with a zero timeout.  Provides the data argument for the
  // dispatch call on the event source.  Returns whether an event was available.
  virtual bool receive_event(word* data) { return false; }
  virtual bool receive_event(QueueHandle_t queue, word* data) {
    ASSERT(queue == queue_);
    return receive_event(data);
  }

  // Checks if the pin number matches the resource it dispatches with the new
  // value.
  // Returns whether the pin number matched.
  virtual bool check_gpio(word pin) { return false; }


private:
  QueueHandle_t queue_; // Note: The queue is freed from the driver uninstall.
  QueueHandle_t secondary_queue_;
};

class EventQueueEventSource : public EventSource, public Thread {
 public:
  static EventQueueEventSource* instance() { return instance_; }

  EventQueueEventSource();
  ~EventQueueEventSource() override;

  // Might be accessed from interrupt handlers. On the ESP32 it thus needs to be
  // in IRAM, or be marked as inline.
  FORCE_INLINE QueueHandle_t gpio_queue() { return gpio_queue_; }

 private:
  void entry() override;

  void on_register_resource(Locker& locker, Resource* r) override;
  void on_unregister_resource(Locker& locker, Resource* r) override;

  static EventQueueEventSource* instance_;

  QueueHandle_t stop_;
  QueueHandle_t gpio_queue_;
  QueueSetHandle_t queue_set_;
};

} // namespace toit
