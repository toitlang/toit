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

#include <atomic>
#include <driver/gpio.h>
#include <esp_private/esp_gpio_reserve.h>
#include <hal/gpio_hal.h>

#include <freertos/FreeRTOS.h>
#include <freertos/task.h>

#include "../entropy_mixer.h"
#include "../objects_inline.h"
#include "../primitive.h"
#include "../process.h"
#include "../resource.h"
#include "../resource_pool.h"
#include "../vm.h"

#include "gpio_esp32.h"

#include "../ulp_esp32.h"

#ifdef TOIT_ULP
#include <soc/gpio_reg.h>
#endif

#include "../event_sources/ev_queue_esp32.h"
#include "../event_sources/system_esp32.h"

namespace toit {

enum GpioState {
  GPIO_STATE_EDGE_TRIGGERED = 1,
};
/*
GPIO summary:
- Esp32: https://docs.espressif.com/projects/esp-idf/en/stable/esp32/api-reference/peripherals/gpio.html
- Esp32c3: https://docs.espressif.com/projects/esp-idf/en/stable/esp32c3/api-reference/peripherals/gpio.html
- Esp32c6: https://docs.espressif.com/projects/esp-idf/en/stable/esp32c6/api-reference/peripherals/gpio.html
- Esp32p4: https://docs.espressif.com/projects/esp-idf/en/stable/esp32p4/api-reference/peripherals/gpio.html
- Esp32s2: https://docs.espressif.com/projects/esp-idf/en/stable/esp32s2/api-reference/peripherals/gpio.html
- Esp32s3: https://docs.espressif.com/projects/esp-idf/en/stable/esp32s3/api-reference/peripherals/gpio.html
*/

static ResourcePool<int, -1> gpio_pins(
    0, 1, 2, 3, 4, 5, 6, 7, 8, 9,
    10, 11, 12, 13, 14, 15, 16, 17, 18, 19,
#ifdef CONFIG_IDF_TARGET_ESP32
    21, 22, 23, 25, 26, 27,
    32, 33, 34, 35, 36, 37, 38, 39
#elif CONFIG_IDF_TARGET_ESP32C3
    20, 21
#elif CONFIG_IDF_TARGET_ESP32C6
    20, 21, 22, 23, 24, 25, 26, 27, 28, 29, 30
#elif CONFIG_IDF_TARGET_ESP32P4
    20, 21, 22, 23, 24, 25, 26, 27, 28, 29,
    30, 31, 32, 33, 34, 35, 36, 37, 38, 39,
    40, 41, 42, 43, 44, 45, 46, 47, 48, 49,
    50, 51, 52, 53, 54
#elif CONFIG_IDF_TARGET_ESP32S3
    20, 21, 26, 27, 28, 29,
    30, 31, 32, 33, 34, 35, 36, 37, 38, 39,
    40, 41, 42, 43, 44, 45, 46, 47, 48
#elif CONFIG_IDF_TARGET_ESP32S2
    20, 21, 26, 27, 28, 29,
    30, 31, 32, 33, 34, 35, 36, 37, 38, 39,
    40, 41, 42, 43, 44, 45, 46
#else
#error Unknown ESP32 target architecture
#endif
);

#ifdef CONFIG_IDF_TARGET_ESP32
static bool is_restricted_pin(int num) {
  // The flash pins should generally not be used.
  return 6 <= num && num <= 11;
}
#elif CONFIG_IDF_TARGET_ESP32C3
static bool is_restricted_pin(int num) {
  // The flash pins should generally not be used.
  return 12 <= num && num <= 17;
}
#elif CONFIG_IDF_TARGET_ESP32C6
static bool is_restricted_pin(int num) {
  // Pins 24-30 are used for flash and PSRAM.
  return 24 <= num && num <= 30;
}
#elif CONFIG_IDF_TARGET_ESP32P4
static bool is_restricted_pin(int num) {
  // TODO(floitsch): are there restricted pins on the P4?
  return false;
}
#elif CONFIG_IDF_TARGET_ESP32S3
static bool is_restricted_pin(int num) {
  // Pins 26-32 are used for standard 4-wire SPI flash[cite: 495, 652].
  if (26 <= num && num <= 32) return true;

  // Pins 33-37 are used ONLY when Octal SPI is active.
#if defined(CONFIG_SPIRAM_MODE_OCT) || \
    defined(CONFIG_ESP32S3_FLASH_MODE_OPI) || \
    defined(CONFIG_ESPTOOLPY_FLASHMODE_OPI)
  if (33 <= num && num <= 37) return true;
#endif

  return false;
}
#elif CONFIG_IDF_TARGET_ESP32S2
static bool is_restricted_pin(int num) {
  // Pins 26-32 are used for flash and PSRAM.
  return 26 <= num && num <= 32;
}
#else
#error Unknown ESP32 target architecture

static bool is_restricted_pin(int num) {
  return false;
}

#endif

bool gpio_pool_take(int num) {
  Locker locker(OS::global_mutex());
  if (Ulp::has_pin(num)) return false;
  return gpio_pins.take(locker, num);
}

bool gpio_pool_is_available(int num) {
  Locker locker(OS::global_mutex());
  return !gpio_pins.is_taken(locker, num);
}

bool gpio_is_restricted_pin(int num) {
  return is_restricted_pin(num);
}

static void reset_pin(int num) {
  // Clear all state associated with the GPIO pin.
  // NOTE: Don't use gpio_reset_pin - it will put on an internal pull-up that's
  // kept during deep sleep.
  // Revoke ESP-IDF's GPIO reservation before reconfiguring to disabled,
  // matching gpio_reset_pin() without enabling the internal pull-up.
  esp_gpio_revoke(BIT64(num));
  gpio_config_t cfg = {};
  cfg.pin_bit_mask = 1ULL << num;
  cfg.mode = GPIO_MODE_DISABLE;
  cfg.pull_up_en = GPIO_PULLUP_DISABLE;
  cfg.pull_down_en = GPIO_PULLDOWN_DISABLE;
  cfg.intr_type = GPIO_INTR_DISABLE;
  gpio_config(&cfg);
  if (GPIO_IS_VALID_OUTPUT_GPIO(num)) gpio_set_level(static_cast<gpio_num_t>(num), 0);
}

void gpio_pool_put(int num) {
  reset_pin(num);
  gpio_pins.put(num);
}

class GpioResource : public EventQueueResource {
 public:
  TAG(GpioResource);

  GpioResource(ResourceGroup* group, int pin)
      // GPIO resources share a queue, which is always on the event source, so pass null.
      : EventQueueResource(group, null)
      , pin_(pin)
      , config_flags_(0)
      , interrupt_listeners_count_(0)
      , last_edge_detection_(-1)
      {}

  int pin() const { return pin_; }

  /// A combination of `GpioConfigFlag`s. Is 0 if the pin hasn't been configured yet.
  int config_flags() const { return config_flags_; }
  void set_config_flags(int flags) { config_flags_ = flags; }
  void set_config_flag(GpioConfigFlag flag, bool value) {
    config_flags_ = value ? (config_flags_ | flag) : (config_flags_ & ~flag);
  }

  bool check_gpio(word pin) override;

  /// Increments the number of interrupt listeners.
  /// Returns true if this is the first interrupt listener.
  bool increment_interrupt_listeners_count() {
    interrupt_listeners_count_++;
    return interrupt_listeners_count_ == 1;
  }

  /// Decrements the number of interrupt listeners.
  /// Returns true if this was the last interrupt listener.
  bool decrement_interrupt_listeners_count() {
    interrupt_listeners_count_--;
    return interrupt_listeners_count_ == 0;
  }

  /// Returns whether any interrupt listener is currently active on this pin.
  bool has_interrupt_listeners() const { return interrupt_listeners_count_ > 0; }

  void set_last_edge_detection_timestamp(word timestamp) {
    last_edge_detection_ = timestamp;
  }

  word last_edge_detection() const { return last_edge_detection_; }

 private:
  int pin_;
  int config_flags_;
  // The number of users that have enabled interrupts.
  int interrupt_listeners_count_;
  // The timestamp for which an edge transition was detected.
  // Any user that started listening after this value should ignore the transition.
  word last_edge_detection_;
};

#ifdef TOIT_ULP
// All pins that are open as `gpio.Pin`. Protected by the global mutex.
static GpioResource* open_pins[SOC_GPIO_PIN_COUNT];
#endif

static void set_open_pin(const Locker& global_locker, int num, GpioResource* resource) {
#ifdef TOIT_ULP
  open_pins[num] = resource;
#endif
}

class GpioResourceGroup : public ResourceGroup {
 public:
  TAG(GpioResourceGroup);
  explicit GpioResourceGroup(Process* process)
      : ResourceGroup(process, EventQueueEventSource::instance()) {
    queue = EventQueueEventSource::instance()->gpio_queue();
  }

  virtual void on_register_resource(Resource* r);
  virtual void on_unregister_resource(Resource* r);
  static void restore_pin_isr_handler(int pin);

 private:
  virtual uint32_t on_event(Resource* resource, word data, uint32_t state) {
    static_cast<GpioResource*>(resource)->set_last_edge_detection_timestamp(static_cast<int>(data));
    return state | GPIO_STATE_EDGE_TRIGGERED;
  }

  static QueueHandle_t queue;

  static void IRAM_ATTR isr_handler(void* arg);
};

void GpioResourceGroup::on_register_resource(Resource* r) {
  gpio_num_t pin = static_cast<gpio_num_t>(static_cast<GpioResource*>(r)->pin());
  SystemEventSource::instance()->run([&]() -> void {
    FATAL_IF_NOT_ESP_OK(gpio_isr_handler_add(pin, isr_handler, reinterpret_cast<void*>(pin)));
    // The gpio_isr_handler_add also enables interrupts on the pin. This is undesirable as all changes to the
    // pin will then call the ISR. In Toit, we pass the Pin object around to other peripherals, and therefore we
    // do not really want an interrupt to fire on a pin unless it is specifically being used as an input pin.
    FATAL_IF_NOT_ESP_OK(gpio_intr_disable(pin));
  });
}

void GpioResourceGroup::on_unregister_resource(Resource* r) {
  gpio_num_t pin = static_cast<gpio_num_t>(static_cast<GpioResource*>(r)->pin());

  SystemEventSource::instance()->run([&]() -> void {
    FATAL_IF_NOT_ESP_OK(gpio_isr_handler_remove(gpio_num_t(pin)));
  });

  {
    Locker locker(OS::global_mutex());
    set_open_pin(locker, pin, null);
    if (Ulp::shares_pin(pin)) {
      // The ULP continues to use the pin, so we must not change its configuration.
      gpio_pins.put(locker, pin);
      return;
    }
  }
  gpio_pool_put(pin);
}

void GpioResourceGroup::restore_pin_isr_handler(int pin) {
  bool found = false;
  bool enable_intr = false;
  {
    Locker locker(EventQueueEventSource::instance()->mutex());
    for (auto r : EventQueueEventSource::instance()->resources()) {
      auto eq = static_cast<EventQueueResource*>(r);
      if (eq->check_gpio(pin)) {
        found = true;
        enable_intr = static_cast<GpioResource*>(eq)->has_interrupt_listeners();
        break;
      }
    }
  }
  struct RestoreCtx {
    int pin;
    bool found;
    bool enable_intr;
  } ctx{pin, found, enable_intr};
  SystemEventSource::instance()->run([&ctx]() -> void {
    gpio_num_t gpio = static_cast<gpio_num_t>(ctx.pin);
    FATAL_IF_NOT_ESP_OK(gpio_intr_disable(gpio));
    if (ctx.found) {
      FATAL_IF_NOT_ESP_OK(gpio_set_intr_type(gpio, GPIO_INTR_ANYEDGE));
      FATAL_IF_NOT_ESP_OK(gpio_isr_handler_add(gpio, isr_handler, reinterpret_cast<void*>(gpio)));
      if (ctx.enable_intr) {
        FATAL_IF_NOT_ESP_OK(gpio_intr_enable(gpio));
      } else {
        FATAL_IF_NOT_ESP_OK(gpio_intr_disable(gpio));
      }
    } else {
      FATAL_IF_NOT_ESP_OK(gpio_set_intr_type(gpio, GPIO_INTR_DISABLE));
      gpio_isr_handler_remove(gpio);
    }
  });
}

void gpio_restore_pin_isr_handler(int pin) {
  GpioResourceGroup::restore_pin_isr_handler(pin);
}

QueueHandle_t GpioResourceGroup::queue;

// A counter for interrupt-enabling requests.
// We use this counter instead of a timestamp which is hard to get inside an interrupt
// handler.
// When a user requests to be informed about interrupts, we increment the counter.
// When an interrupt triggers, it records the current counter, and pushes the event
// into a queue. (Sligthly) later the event is taken out of the queue and used to
// notify all users that are listening at that moment. Due to race conditions, there
// might be users now that weren't subscribed when the event actually happened.
// We pass the counter so that they can determine whether the event is actually
// relevant to them.
// Processes on both cores may increment the counter at the same time. A plain increment
// could then set it back to an older value.
static std::atomic<word> isr_counter(0);

// Whether somebody started to listen to a pin since its last event was queued.
// A user of the pin first increments the 'isr_counter' and then sets this flag. The
// interrupt handler clears the flag before it reads the counter. So, either the event
// has the new counter, or the flag stays set, and the next edge is queued as well.
static std::atomic<bool> needs_event[SOC_GPIO_PIN_COUNT];

void IRAM_ATTR GpioResourceGroup::isr_handler(void* arg) {
  word pin = unvoid_cast<word>(arg);
  // All current users are already informed by the last event, as they only compare its
  // timestamp with their own. Without this check, a signal that changes fast keeps the
  // event thread so busy that no other thread can run.
  if (!needs_event[pin].load()) return;
  needs_event[pin].store(false);
  GpioEvent event {
    .pin = pin,
    // Since real timestamps are hard to get inside an interrupt handler, we use
    // the isr_counter instead. It is monotonically increasing and grows exactly when
    // we need the values to change.
    .timestamp = isr_counter.load(),
  };
  BaseType_t higher_was_woken = pdFALSE;
  if (xQueueSendToBackFromISR(queue, &event, &higher_was_woken) != pdTRUE) {
    // The queue is full. Try again with the next edge.
    needs_event[pin].store(true);
  }
  // The ISR service of the ESP-IDF doesn't switch tasks. Without this, the event
  // thread would only run at the next tick, which is up to 10ms later.
  if (higher_was_woken == pdTRUE) portYIELD_FROM_ISR();
}

bool GpioResource::check_gpio(word pin) {
  return pin == pin_;
}

static gpio_config_t make_config(int num, int flags) {
  bool input = (flags & GPIO_CONFIG_INPUT) != 0;
  bool output = (flags & GPIO_CONFIG_OUTPUT) != 0;
  bool open_drain = (flags & GPIO_CONFIG_OPEN_DRAIN) != 0;

  gpio_config_t cfg = {};
  cfg.pin_bit_mask = 1ULL << num;
  cfg.pull_up_en = static_cast<gpio_pullup_t>((flags & GPIO_CONFIG_PULL_UP) != 0);
  cfg.pull_down_en = static_cast<gpio_pulldown_t>((flags & GPIO_CONFIG_PULL_DOWN) != 0);
  cfg.intr_type = input ? GPIO_INTR_ANYEDGE : GPIO_INTR_DISABLE;

  if (input && output && open_drain) cfg.mode = GPIO_MODE_INPUT_OUTPUT_OD;
  else if (input && output) cfg.mode = GPIO_MODE_INPUT_OUTPUT;
  else if (input) cfg.mode = GPIO_MODE_INPUT;
  else if (output && open_drain) cfg.mode = GPIO_MODE_OUTPUT_OD;
  else if (output) cfg.mode = GPIO_MODE_OUTPUT;
  else cfg.mode = GPIO_MODE_DISABLE;
  return cfg;
}

#ifdef TOIT_ULP
bool gpio_share(int num, int flags, int* current_level) {
  Locker locker(OS::global_mutex());
  auto resource = open_pins[num];
  if (resource == null || resource->has_interrupt_listeners()) return false;
  resource->set_config_flags(flags);
#ifdef GPIO_OUT1_REG
  uint32 out = num < 32 ? REG_READ(GPIO_OUT_REG) : REG_READ(GPIO_OUT1_REG);
#else
  uint32 out = REG_READ(GPIO_OUT_REG);
#endif
  *current_level = (out >> (num & 31)) & 1;
  return true;
}

void gpio_restore_digital(const Locker& global_locker, int num) {
  auto resource = open_pins[num];
  int flags = resource == null ? 0 : resource->config_flags();
  if (flags == 0) {
    reset_pin(num);
    return;
  }
  gpio_num_t gpio = static_cast<gpio_num_t>(num);
  if ((flags & GPIO_CONFIG_OUTPUT) != 0) {
    gpio_set_level(gpio, Ulp::get_output_level(num));
  }
  gpio_config_t cfg = make_config(num, flags);
  // This also disconnects the pin from the RTC peripheral.
  FATAL_IF_NOT_ESP_OK(gpio_config(&cfg));
  // The driver enables the interrupt of input pins.
  FATAL_IF_NOT_ESP_OK(gpio_intr_disable(gpio));
}
#endif  // TOIT_ULP

MODULE_IMPLEMENTATION(gpio, MODULE_GPIO)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  GpioResourceGroup* gpio = _new GpioResourceGroup(process);
  if (!gpio) FAIL(MALLOC_FAILED);

  proxy->set_external_address(gpio);
  return proxy;
}

PRIMITIVE(use) {
  ARGS(GpioResourceGroup, resource_group, int, num, bool, allow_restricted);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  if (!allow_restricted && is_restricted_pin(num)) {
    FAIL(PERMISSION_DENIED);
  }

  {
    Locker locker(OS::global_mutex());
    // The pins of an I2C bus or an ADC of the ULP can't be shared.
    if (Ulp::has_pin(num) && !Ulp::shares_pin(num)) FAIL(ALREADY_IN_USE);
    if (!gpio_pins.take(locker, num)) FAIL(ALREADY_IN_USE);
  }

  GpioResource* resource = _new GpioResource(resource_group, num);
  if (!resource) {
    gpio_pins.put(num);
    FAIL(MALLOC_FAILED);
  }
  {
    Locker locker(OS::global_mutex());
    set_open_pin(locker, num, resource);
  }
  resource_group->register_resource(resource);

  proxy->set_external_address(resource);

  return proxy;
}

PRIMITIVE(unuse) {
  ARGS(GpioResourceGroup, resource_group, GpioResource, resource);

  resource_group->unregister_resource(resource);
  resource_proxy->clear_external_address();
  return process->null_object();
}

PRIMITIVE(config) {
  ARGS(GpioResource, resource, bool, pull_up, bool, pull_down, bool, input,
       bool, output, bool, open_drain, int, value);
  int num = resource->pin();
  if (value < -1 || value > 1) FAIL(INVALID_ARGUMENT);

  int flags = 0;
  if (input) flags |= GPIO_CONFIG_INPUT;
  if (output) flags |= GPIO_CONFIG_OUTPUT;
  if (pull_up) flags |= GPIO_CONFIG_PULL_UP;
  if (pull_down) flags |= GPIO_CONFIG_PULL_DOWN;
  if (open_drain) flags |= GPIO_CONFIG_OPEN_DRAIN;

  {
    Locker locker(OS::global_mutex());
    if (Ulp::shares_pin(num)) {
      // The pin was opened while it is used by the ULP. Typically, the device
      // woke up from deep sleep. The pin keeps its level.
      // Once the pin has been configured it can't be changed anymore.
      if (resource->config_flags() != 0 || !Ulp::has_config(num, flags)) FAIL(ALREADY_IN_USE);
      resource->set_config_flags(flags);
      return process->null_object();
    }
  }

  gpio_config_t cfg = make_config(num, flags);

  if (output) {
    // Set the value before switching the mode.
    // This may be harmful if the pin switches from push-pull to open-drain.
    // Specifically, if the pin is push-pull and set to GND, then switching to
    // open-drain with 1 could cause a short-circuit (if another device is
    // currently driving the line to low).
    // We don't have an easy way to know in which state the pin currently is, so
    // we just require users to pay attention to this.
    if (value != -1) {
      esp_err_t err = gpio_set_level((gpio_num_t)num, value);
      if (err != ESP_OK) return Primitive::os_error(err, process);
    }
  }

  if ((resource->config_flags() & GPIO_CONFIG_OUTPUT) != 0) {
    // Release this pin's previous output reservation in ESP-IDF so reconfiguring
    // (or switching to input/disabled) doesn't leak or warn about self-conflict.
    esp_gpio_revoke(BIT64(num));
  }

  esp_err_t err = gpio_config(&cfg);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  resource->set_config_flags(flags);

  if (input) {
    // The gpio driver enables interrupts automatically for input pins. Since this is handled more fine-grained
    // in config_interrupt we disable the interrupt.
    err = gpio_intr_disable(static_cast<gpio_num_t>(num));
    if (err != ESP_OK) return Primitive::os_error(err, process);
  }

  return process->null_object();
}

PRIMITIVE(config_interrupt) {
  ARGS(GpioResource, resource, bool, enable, int, value);
  USE(value);  // Level-trigger value, not used on ESP32.
  esp_err_t err = ESP_OK;
  gpio_num_t num = static_cast<gpio_num_t>(resource->pin());
  if (enable) {
    // Pins that are connected to the RTC peripheral don't trigger interrupts.
    if (Ulp::shares_pin(num)) FAIL(ALREADY_IN_USE);
    if (resource->increment_interrupt_listeners_count()) {
      SystemEventSource::instance()->run([&]() -> void {
        err = gpio_intr_enable(num);
      });
    }
  } else {
    if (resource->decrement_interrupt_listeners_count()) {
      SystemEventSource::instance()->run([&]() -> void {
        err = gpio_intr_disable(num);
      });
    }
  }
  if (err != ESP_OK) return Primitive::os_error(err, process);
  word timestamp = isr_counter.fetch_add(1);
  if (enable) needs_event[num].store(true);
  return Smi::from(timestamp & 0x3FFFFFFF);
}

// A very low-level change of open-drain.
// If the pin is used in some peripheral, a call to this primitive doesn't
// affect that configuration.
PRIMITIVE(set_open_drain) {
  ARGS(GpioResource, resource, bool, enable);
  int num = resource->pin();
  if (Ulp::shares_pin(num)) FAIL(ALREADY_IN_USE);
  resource->set_config_flag(GPIO_CONFIG_OPEN_DRAIN, enable);

  // Change the open-drain bit.
  // Directly writes to the memory-mapped register.
  GPIO.pin[num].pad_driver = enable ? 1 : 0;

  return process->null_object();
}

// A very low-level change of pull-up/down.
// If the pin is used in some peripheral, a call to this primitive doesn't
// affect that configuration.
PRIMITIVE(set_pull) {
  ARGS(GpioResource, resource, int, direction);
  int num = resource->pin();
  if (direction < -1 || direction > 1) FAIL(INVALID_ARGUMENT);
  if (Ulp::shares_pin(num)) FAIL(ALREADY_IN_USE);

  gpio_pull_mode_t mode;
  if (direction == 0) {
    mode = GPIO_FLOATING;
  } else if (direction < 0) {
    mode = GPIO_PULLDOWN_ONLY;
  } else {
    mode = GPIO_PULLUP_ONLY;
  }
  esp_err_t err = gpio_set_pull_mode(static_cast<gpio_num_t>(num), mode);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  resource->set_config_flag(GPIO_CONFIG_PULL_UP, direction > 0);
  resource->set_config_flag(GPIO_CONFIG_PULL_DOWN, direction < 0);

  return process->null_object();
}

PRIMITIVE(last_edge_trigger_timestamp) {
  ARGS(GpioResource, resource);
  return Smi::from(resource->last_edge_detection() & 0x3FFFFFFF);
}

PRIMITIVE(get) {
  ARGS(GpioResource, resource);
  int num = resource->pin();
  if (Ulp::shares_pin(num)) return Smi::from(Ulp::get_level(num));

  return Smi::from(gpio_get_level((gpio_num_t)num));
}

PRIMITIVE(set) {
  ARGS(GpioResource, resource, int, value);
  int num = resource->pin();
  if (value != 0 && value != 1) FAIL(INVALID_ARGUMENT);
  if (Ulp::shares_pin(num)) {
    Ulp::set_level(num, value);
    return process->null_object();
  }

  esp_err_t err = gpio_set_level((gpio_num_t)num, value);
  if (err != ESP_OK) return Primitive::os_error(err, process);

  return process->null_object();
}

} // namespace toit

#endif // TOIT_ESP32
