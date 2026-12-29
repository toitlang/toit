// Copyright (C) 2021 Toitware ApS.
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
#include "touch_esp32.h"

#ifdef TOIT_HAS_LEGACY_TOUCH

#include <driver/gpio.h>
#include <soc/rtc_cntl_struct.h>

#include "../entropy_mixer.h"
#include "../objects_inline.h"
#include "../primitive.h"
#include "../process.h"
#include "../resource.h"
#include "../resource_pool.h"
#include "../vm.h"

#include "gpio_esp32.h"

namespace toit {

static constexpr touch_pad_t kInvalidTouchPad = static_cast<touch_pad_t>(-1);

#ifdef CONFIG_IDF_TARGET_ESP32

static touch_pad_t get_touch_pad(int pin) {
  switch (pin) {
    case 0:  return TOUCH_PAD_NUM1;
    case 2:  return TOUCH_PAD_NUM2;
    case 4:  return TOUCH_PAD_NUM0;
    case 12: return TOUCH_PAD_NUM5;
    case 13: return TOUCH_PAD_NUM4;
    case 14: return TOUCH_PAD_NUM6;
    case 15: return TOUCH_PAD_NUM3;
    case 27: return TOUCH_PAD_NUM7;
    case 32: return TOUCH_PAD_NUM9;
    case 33: return TOUCH_PAD_NUM8;
    default: return kInvalidTouchPad;
  }
}

int touch_pad_to_pin_num(touch_pad_t pad) {
  switch (pad) {
    case TOUCH_PAD_NUM1: return 0;
    case TOUCH_PAD_NUM2: return 2;
    case TOUCH_PAD_NUM0: return 4;
    case TOUCH_PAD_NUM5: return 12;
    case TOUCH_PAD_NUM4: return 13;
    case TOUCH_PAD_NUM6: return 14;
    case TOUCH_PAD_NUM3: return 15;
    case TOUCH_PAD_NUM7: return 27;
    case TOUCH_PAD_NUM9: return 32;
    case TOUCH_PAD_NUM8: return 33;
    default: return -1;
  }
}

#elif CONFIG_IDF_TARGET_ESP32S2 || CONFIG_IDF_TARGET_ESP32S3

static touch_pad_t get_touch_pad(int pin) {
  switch (pin) {
    case 1:  return TOUCH_PAD_NUM1;
    case 2:  return TOUCH_PAD_NUM2;
    case 3:  return TOUCH_PAD_NUM3;
    case 4:  return TOUCH_PAD_NUM4;
    case 5:  return TOUCH_PAD_NUM5;
    case 6:  return TOUCH_PAD_NUM6;
    case 7:  return TOUCH_PAD_NUM7;
    case 8:  return TOUCH_PAD_NUM8;
    case 9:  return TOUCH_PAD_NUM9;
    case 10: return TOUCH_PAD_NUM10;
    case 11: return TOUCH_PAD_NUM11;
    case 12: return TOUCH_PAD_NUM12;
    case 13: return TOUCH_PAD_NUM13;
    case 14: return TOUCH_PAD_NUM14;
    default: return kInvalidTouchPad;
  }
}

int touch_pad_to_pin_num(touch_pad_t pad) {
  switch (pad) {
    case TOUCH_PAD_NUM1:  return 1;
    case TOUCH_PAD_NUM2:  return 2;
    case TOUCH_PAD_NUM3:  return 3;
    case TOUCH_PAD_NUM4:  return 4;
    case TOUCH_PAD_NUM5:  return 5;
    case TOUCH_PAD_NUM6:  return 6;
    case TOUCH_PAD_NUM7:  return 7;
    case TOUCH_PAD_NUM8:  return 8;
    case TOUCH_PAD_NUM9:  return 9;
    case TOUCH_PAD_NUM10: return 10;
    case TOUCH_PAD_NUM11: return 11;
    case TOUCH_PAD_NUM12: return 12;
    case TOUCH_PAD_NUM13: return 13;
    case TOUCH_PAD_NUM14: return 14;
    default: return -1;
  }
}

#else

#error "Unsupported ESP32 target"

#endif

// When using touch pads for deep sleep wakeup we must not deinit the touch
// pad when the resource-group is torn down.
static bool should_keep_touch_active = false;
static bool touch_is_initialized = false;
static int touch_user_count = 0;
// The pads that are open, or that are kept alive for waking up from deep sleep.
static uint32 configured_pads = 0;

void keep_touch_active() {
  should_keep_touch_active = true;
}

// Pads with a threshold of 0 don't wake up the chip.
static bool is_wakeup_pad(touch_pad_t pad) {
  if (!should_keep_touch_active || (configured_pads & (1 << pad)) == 0) return false;
#ifdef CONFIG_IDF_TARGET_ESP32
  uint16_t threshold = 0;
#else
  uint32_t threshold = 0;
#endif
  return touch_pad_get_thresh(pad, &threshold) == ESP_OK && threshold != 0;
}

bool is_touch_wakeup_pin(int num) {
  touch_pad_t pad = get_touch_pad(num);
  return pad != kInvalidTouchPad && is_wakeup_pad(pad);
}

#ifdef CONFIG_IDF_TARGET_ESP32

static void disable_pad(touch_pad_t pad) {
  touch_pad_set_thresh(pad, 0);
  configured_pads &= ~(1 << pad);
}

void touch_on_deep_sleep_start() {}

#else

static void disable_pad(touch_pad_t pad) {
  if ((configured_pads & (1 << pad)) == 0) return;
  configured_pads &= ~(1 << pad);
  if (!touch_is_initialized) return;
  // The threshold is relative to the untouched value. A threshold of 0 is thus
  // the most sensitive one, and doesn't disable the pad. The pad must be
  // removed from the scan.
  touch_pad_fsm_stop();
  touch_pad_clear_channel_mask(1 << pad);
  touch_pad_set_thresh(pad, 0);
  if (configured_pads != 0) touch_pad_fsm_start();
}

void touch_on_deep_sleep_start() {
  if (!should_keep_touch_active || !touch_is_initialized) return;

  uint32 wakeup_pads = 0;
  int count = 0;
  touch_pad_t last = kInvalidTouchPad;
  for (int i = TOUCH_PAD_NUM1; i < TOUCH_PAD_MAX; i++) {
    touch_pad_t pad = static_cast<touch_pad_t>(i);
    if (!is_wakeup_pad(pad)) continue;
    wakeup_pads |= 1 << pad;
    count++;
    last = pad;
  }

  touch_pad_fsm_stop();
  uint32 unused_pads = configured_pads & ~wakeup_pads;
  if (unused_pads != 0) touch_pad_clear_channel_mask(unused_pads);
  if (count == 0) return;

  if (count != 1) {
    // The hardware only has one sleep channel. Without it, the ESP-IDF leaves
    // the scan of all pads running.
    // The RTC registers survive a deep sleep, so the channel of an earlier one
    // could still be selected. Then no other pad could wake up the chip.
    touch_pad_sleep_channel_enable(last, false);
    touch_pad_fsm_start();
    // A pad that became active earlier would wake up the chip immediately.
    vTaskDelay(pdMS_TO_TICKS(100));
    touch_pad_intr_clear(static_cast<touch_pad_intr_mask_t>(TOUCH_PAD_INTR_MASK_ALL));
    return;
  }

  // The sleep channel has its own benchmark and threshold. Enabling it resets
  // the benchmark and sets the threshold to the maximum, so the threshold must
  // be set afterwards. Wait for the new benchmark, as the ESP-IDF example does.
  uint32_t threshold = 0;
  touch_pad_get_thresh(last, &threshold);
  touch_pad_sleep_channel_enable(last, true);
  touch_pad_sleep_channel_enable_proximity(last, false);
  touch_pad_fsm_start();
  vTaskDelay(pdMS_TO_TICKS(100));
  touch_pad_sleep_set_threshold(last, threshold);
}

#endif

class TouchResourceGroup : public ResourceGroup {
 public:
  TAG(TouchResourceGroup);
  explicit TouchResourceGroup(Process* process)
      : ResourceGroup(process) {}

  // Make the delete public.
  // Avoid using this constructor except when initializing the group, but needing
  // to bail out.
  void operator delete(void* ptr) {
    ResourceGroup::operator delete(ptr);
  }


  void tear_down() override {
    {
      Locker locker(OS::resource_mutex());
      touch_user_count--;
      if (touch_user_count == 0 && !should_keep_touch_active) {
        touch_pad_deinit();
        touch_is_initialized = false;
      }
    }
    // Clear the status field which would be used to determine
    // which pin woke the ESP32 from deep-sleep.
    touch_pad_clear_status();
    ResourceGroup::tear_down();
  }

  virtual void on_unregister_resource(Resource* resource) override {
    touch_pad_t pad = static_cast<touch_pad_t>(static_cast<IntResource*>(resource)->id());

    // Reset the threshold so it's not use for deep-sleep wake-ups.
    if (!should_keep_touch_active) {
      Locker locker(OS::resource_mutex());
      disable_pad(pad);
    }

    // Apparently there is nothing else to do to free touch pins.
    // Asked on the forum: https://www.esp32.com/viewtopic.php?f=13&t=28973
  }

};

// A touch resource. The stored id is the touch pad (see $on_unregister_resource).
// It also owns the GPIO pin reservation.
class TouchResource : public IntResource {
 public:
  TAG(TouchResource);
  TouchResource(ResourceGroup* group, word id)
      : IntResource(group, id) {}

  ~TouchResource() override {
    // Release the GPIO pin if it was reserved.
    owned_pins_.release();
  }

  GpioPins& owned_pins() { return owned_pins_; }

 private:
  GpioPins owned_pins_;
};

MODULE_IMPLEMENTATION(touch, MODULE_TOUCH)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  TouchResourceGroup* touch = _new TouchResourceGroup(process);
  if (!touch) FAIL(MALLOC_FAILED);

  Locker locker(OS::resource_mutex());

  if (touch_user_count == 0 && !touch_is_initialized) {
    esp_err_t err = touch_pad_init();
    if (err != ESP_OK) {
      process->remove_resource_group(touch);
      delete touch;
      return Primitive::os_error(err, process);
    }

    ESP_ERROR_CHECK(touch_pad_set_voltage(TOUCH_HVOLT_2V7, TOUCH_LVOLT_0V5, TOUCH_HVOLT_ATTEN_1V));
    // Start the hard-ware FSM, so that `touch_pad_get_status` is up to date.
    // The hardware FSM is also necessary for waking up from deep-sleep.
    ESP_ERROR_CHECK(touch_pad_set_fsm_mode(TOUCH_FSM_MODE_TIMER));

    touch_is_initialized = true;
    touch_user_count++;
  }

  proxy->set_external_address(touch);
  return proxy;
}


PRIMITIVE(use) {
  ARGS(TouchResourceGroup, resource_group, int, num, uint16, threshold);

  // Decode the pin and reserve it from the shared
  // pool. The reserver releases it again if we leave without calling `keep()`.
  // For a deprecated gpio.Pin the process already owns the pin.
  GpioPinReserver reserver;
  bool reserve_ok = true;
  num = reserver.decode_and_take(num, &reserve_ok);
  if (!reserve_ok) FAIL(ALREADY_IN_USE);

  touch_pad_t pad = get_touch_pad(num);
  if (pad == kInvalidTouchPad) FAIL(OUT_OF_RANGE);

  auto resource = _new TouchResource(resource_group, pad);
  if (!resource) FAIL(MALLOC_FAILED);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  esp_err_t err;
  {
    Locker locker(OS::resource_mutex());
#if CONFIG_IDF_TARGET_ESP32S2 || CONFIG_IDF_TARGET_ESP32S3
    // On S2/S3, 'touch_pad_config' must be called while the FSM is stopped, and
    // 'touch_pad_set_fsm_mode' only selects the mode - the FSM must be started
    // explicitly with 'touch_pad_fsm_start' before 'touch_pad_read_raw_data'
    // returns fresh values.
    touch_pad_fsm_stop();
    err = touch_pad_config(pad);
    if (err == ESP_OK) err = touch_pad_set_thresh(pad, threshold);
    // The value of the pad is random until the first scan is finished. See 'read'.
    if (err == ESP_OK) err = touch_pad_intr_clear(TOUCH_PAD_INTR_MASK_SCAN_DONE);
    if (err == ESP_OK) err = touch_pad_fsm_start();
#else
    err = touch_pad_config(pad, threshold);
#endif
    if (err == ESP_OK) configured_pads |= 1 << pad;
  }
  if (err != ESP_OK) return Primitive::os_error(err, process);

  // The reservation now belongs to the resource and is released on close.
  resource->owned_pins().adopt(reserver);
  reserver.keep();

  resource_group->register_resource(resource);
  proxy->set_external_address(resource);

  return proxy;
}

PRIMITIVE(unuse) {
  ARGS(TouchResourceGroup, resource_group, TouchResource, resource);
  touch_pad_t pad = static_cast<touch_pad_t>(static_cast<IntResource*>(resource)->id());

  // This call is an explicit 'close' call, so make sure the touch pad is deactived.
  // Unregistering the resource won't do that if we have to keep the touch pad alive for
  // deep sleep.
  {
    Locker locker(OS::resource_mutex());
    disable_pad(pad);
  }
  resource_group->unregister_resource(resource);
  resource_proxy->clear_external_address();

  return process->null_object();
}

PRIMITIVE(read) {
  ARGS(TouchResource, resource);
  touch_pad_t pad = static_cast<touch_pad_t>(resource->id());

#ifdef CONFIG_IDF_TARGET_ESP32
  uint16_t val;
  // The ESP32 also has a 'touch_pad_read_raw' but that requires a
  // call to 'touch_pad_filter_start' before the function is allowed
  // to be called.
  // The other variants don't even have a 'touch_pad_filter_start' or
  // 'touch_pad_read' function anymore.
  esp_err_t err = touch_pad_read(pad, &val);
#else
  // The raw bit is also set if the interrupt isn't enabled.
  if (!RTCCNTL.int_raw.rtc_touch_scan_done) return process->null_object();
  uint32_t val;
  esp_err_t err = touch_pad_read_raw_data(pad, &val);
#endif
  if (err != ESP_OK) return Primitive::os_error(err, process);
  return Smi::from(static_cast<int>(val));
}

PRIMITIVE(get_threshold) {
  ARGS(TouchResource, resource);
  touch_pad_t pad = static_cast<touch_pad_t>(resource->id());

#if CONFIG_IDF_TARGET_ESP32S3 || CONFIG_IDF_TARGET_ESP32S2
  uint32_t val;
#else
  uint16_t val;
#endif
  esp_err_t err = touch_pad_get_thresh(pad, &val);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  return Smi::from(static_cast<int>(val));
}

PRIMITIVE(set_threshold) {
  ARGS(TouchResource, resource, uint16, threshold);
  touch_pad_t pad = static_cast<touch_pad_t>(resource->id());

  esp_err_t err = touch_pad_set_thresh(pad, threshold);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  return process->null_object();
}

} // namespace toit

#endif // TOIT_HAS_LEGACY_TOUCH
