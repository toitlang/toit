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

#ifdef TOIT_ESP32

#include <driver/gpio.h>
#include <driver/ledc.h>
#include <esp_clk_tree.h>

#include "../objects_inline.h"
#include "../primitive.h"
#include "../process.h"
#include "../resource.h"
#include "../resource_pool.h"
#include "../vm.h"

#include "gpio_esp32.h"


#if SOC_LEDC_SUPPORT_HS_MODE
    #define SPEED_MODE LEDC_HIGH_SPEED_MODE
#else
    #define SPEED_MODE LEDC_LOW_SPEED_MODE
#endif

namespace toit {

// On the ESP32, the PWM module is exposed by the LEDC library:
//
//  "The LED control (LEDC) peripheral is primarily designed to control
//   the intensity of LEDs, although it can also be used to generate PWM
//   signals for other purposes as well."

const ledc_timer_t kInvalidLedcTimer = ledc_timer_t(-1);
static ResourcePool<ledc_timer_t, kInvalidLedcTimer> ledc_timers(
    LEDC_TIMER_0, LEDC_TIMER_1, LEDC_TIMER_2, LEDC_TIMER_3
);

#ifndef SOC_LEDC_CHANNEL_NUM
#error "SOC_LEDC_CHANNEL_NUM not defined"
#endif

const ledc_channel_t kInvalidLedcChannel = ledc_channel_t(-1);
static ResourcePool<ledc_channel_t, kInvalidLedcChannel> ledc_channels(
    LEDC_CHANNEL_0,
    LEDC_CHANNEL_1,
    LEDC_CHANNEL_2,
    LEDC_CHANNEL_3,
    LEDC_CHANNEL_4,
    LEDC_CHANNEL_5
#if SOC_LEDC_CHANNEL_NUM > 6
  , LEDC_CHANNEL_6,
    LEDC_CHANNEL_7
#endif
);

#if CONFIG_IDF_TARGET_ESP32
const ledc_clk_cfg_t kDefaultClk = LEDC_USE_APB_CLK;
#else
const ledc_clk_cfg_t kDefaultClk = LEDC_USE_RC_FAST_CLK;
#endif

#if SOC_LEDC_SUPPORT_APB_CLOCK
const ledc_clk_cfg_t kHighSpeedClk = LEDC_USE_APB_CLK;
#elif SOC_LEDC_SUPPORT_PLL_DIV_CLOCK
const ledc_clk_cfg_t kHighSpeedClk = LEDC_USE_PLL_DIV_CLK;
#else
const ledc_clk_cfg_t kHighSpeedClk = kDefaultClk;
#endif

class PwmResource : public Resource {
 public:
  TAG(PwmResource);
  PwmResource(ResourceGroup* group, ledc_channel_t channel, gpio_num_t num, bool owns_pin)
    : Resource(group)
    , channel_(channel)
    , num_(num)
    , owns_pin_(owns_pin) {}

  ledc_channel_t channel() const { return channel_; }
  gpio_num_t num() const { return num_; }
  // Whether this channel reserved its pin and must release it.
  bool owns_pin() const { return owns_pin_; }

  // Whether the PWM is stopped, with a high output. See 'hold_high'.
  bool is_held_high() const { return is_held_high_; }
  void set_held_high(bool value) { is_held_high_ = value; }

 private:
  ledc_channel_t channel_;
  gpio_num_t num_;
  bool owns_pin_;
  bool is_held_high_ = false;
};

static void deconfigure_timer(ledc_timer_t timer) {
  ledc_timer_pause(SPEED_MODE, timer);
  ledc_timer_rst(SPEED_MODE, timer);
  ledc_timer_config_t config = {};
  config.speed_mode = SPEED_MODE;
  config.timer_num = timer;
  config.deconfigure = true;
  ledc_timer_config(&config);
}

static void deconfigure_channel(ledc_channel_t channel) {
  ledc_stop(SPEED_MODE, channel, 0);
  ledc_channel_config_t config = {};
  config.speed_mode = SPEED_MODE;
  config.channel = channel;
  config.deconfigure = true;
  ledc_channel_config(&config);
}

class PwmResourceGroup : public ResourceGroup {
 public:
  TAG(PwmResourceGroup);
  PwmResourceGroup(Process* process, ledc_timer_t timer, uint32 max_value, int max_frequency)
     : ResourceGroup(process)
     , timer_(timer)
     , max_value_(max_value)
     , max_frequency_(max_frequency) {}

  ~PwmResourceGroup() {
    deconfigure_timer(timer_);
    ledc_timers.put(timer_);
  }

  ledc_timer_t timer() { return timer_; }
  // The duty value for a duty factor of 1.
  uint32 max_value() { return max_value_; }
  int max_frequency() { return max_frequency_; }

 protected:
  virtual void on_unregister_resource(Resource* r) {
    PwmResource* pwm = reinterpret_cast<PwmResource*>(r);
    deconfigure_channel(pwm->channel());
    if (pwm->owns_pin()) {
      // Reset the pin and return it to the shared pool.
      gpio_pool_put(pwm->num());
    } else {
      gpio_config_t cfg = {};
      cfg.pin_bit_mask = BIT64(pwm->num());
      cfg.mode = GPIO_MODE_DISABLE;
      cfg.pull_up_en = GPIO_PULLUP_DISABLE;
      cfg.pull_down_en = GPIO_PULLDOWN_DISABLE;
      cfg.intr_type = GPIO_INTR_DISABLE;
      gpio_config(&cfg);
    }
    ledc_channels.put(pwm->channel());
  }

 private:
  ledc_timer_t timer_;
  uint32 max_value_;
  int max_frequency_;
};

MODULE_IMPLEMENTATION(pwm, MODULE_PWM)

static esp_err_t query_clock_resolution(ledc_clk_cfg_t clk_cfg,
                                          int frequency,
                                          int max_frequency,
                                          uint32* resolution_bits_out,
                                          bool* out_of_bounds) {
  *out_of_bounds = false;
  uint32 src_clk_frequency = 0;
  esp_err_t err = esp_clk_tree_src_get_freq_hz(static_cast<soc_module_clk_t>(clk_cfg),
                                               ESP_CLK_TREE_SRC_FREQ_PRECISION_EXACT,
                                               &src_clk_frequency);
  if (err != ESP_OK) return err;

  // The max frequency is half the source clock frequency. At that frequency there are
  // only three duty-factors left: 0%, 50% and 100%.
  if (max_frequency > static_cast<int>(src_clk_frequency >> 1)) {
    *out_of_bounds = true;
    return ESP_OK;
  }

  uint32 resolution_bits = ledc_find_suitable_duty_resolution(src_clk_frequency, max_frequency);
  if (resolution_bits == 0) {
    *out_of_bounds = true;
    return ESP_OK;
  }

  // Ensure the timer divider can also reach the requested starting frequency at
  // the chosen duty resolution (e.g. 80 MHz with 14-bit resolution bottoms out ~5 Hz).
  uint64 min_freq = static_cast<uint64>(src_clk_frequency) / ((1ULL << resolution_bits) * 1023ULL);
  if (min_freq >= static_cast<uint64>(frequency)) {
    *out_of_bounds = true;
    return ESP_OK;
  }

  *resolution_bits_out = resolution_bits;
  return ESP_OK;
}

PRIMITIVE(init) {
  ARGS(int, frequency, int, max_frequency)

  if (frequency <= 0 || frequency > max_frequency) FAIL(OUT_OF_BOUNDS);

  // On ESP32-S3 with DVP enabled, prefer the high-speed APB clock so a low-frequency
  // timer (e.g. 50 Hz servo) does not lock the shared slow clock to RC_FAST and
  // prevent 20 MHz camera XCLK from coexisting. On all other targets (including
  // C3/C6/H2/S2/P4), prefer kDefaultClk (RC_FAST_CLK on non-ESP32, preserving
  // light-sleep PWM) and fall back to kHighSpeedClk only when needed.
#if defined(CONFIG_IDF_TARGET_ESP32S3) && defined(CONFIG_TOIT_ENABLE_DVP)
  ledc_clk_cfg_t primary_clk = kHighSpeedClk;
  ledc_clk_cfg_t secondary_clk = kDefaultClk;
#else
  ledc_clk_cfg_t primary_clk = kDefaultClk;
  ledc_clk_cfg_t secondary_clk = kHighSpeedClk;
#endif
  ledc_clk_cfg_t clk_cfg = primary_clk;
  uint32 resolution_bits = 0;
  bool out_of_bounds = false;
  esp_err_t err = query_clock_resolution(clk_cfg, frequency, max_frequency, &resolution_bits, &out_of_bounds);
  if (err != ESP_OK) return Primitive::os_error(err, process);

  if (out_of_bounds) {
    if (secondary_clk == primary_clk) FAIL(OUT_OF_BOUNDS);
    clk_cfg = secondary_clk;
    err = query_clock_resolution(clk_cfg, frequency, max_frequency, &resolution_bits, &out_of_bounds);
    if (err != ESP_OK) return Primitive::os_error(err, process);
    if (out_of_bounds) FAIL(OUT_OF_BOUNDS);
  }

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  ledc_timer_t timer = ledc_timers.any();
  if (timer == kInvalidLedcTimer) FAIL(ALREADY_IN_USE);

  ledc_timer_config_t config = {
    .speed_mode = SPEED_MODE,
    .duty_resolution = static_cast<ledc_timer_bit_t>(resolution_bits),
    .timer_num = timer,
    // Start with the max_frequency, so that the clocks are correctly chosen.
    .freq_hz = static_cast<uint32>(max_frequency),
    .clk_cfg = clk_cfg,
    .deconfigure = false,
  };

  err = ledc_timer_config(&config);
  if (err == ESP_FAIL && secondary_clk != primary_clk) {
    // Another active timer already locked the shared slow clock to the alternate
    // clock source. Fall back if the alternate clock can satisfy the request.
    ledc_clk_cfg_t alt_clk = (clk_cfg == primary_clk) ? secondary_clk : primary_clk;
    uint32 fallback_bits = 0;
    bool fallback_oob = false;
    esp_err_t qerr = query_clock_resolution(alt_clk, frequency, max_frequency, &fallback_bits, &fallback_oob);
    if (qerr != ESP_OK) {
      ledc_timers.put(timer);
      return Primitive::os_error(qerr, process);
    }
    if (fallback_oob) {
      ledc_timers.put(timer);
      FAIL(OUT_OF_BOUNDS);
    }
    clk_cfg = alt_clk;
    resolution_bits = fallback_bits;
    config.duty_resolution = static_cast<ledc_timer_bit_t>(resolution_bits);
    config.clk_cfg = clk_cfg;
    err = ledc_timer_config(&config);
  }
  if (err != ESP_OK) {
    ledc_timers.put(timer);
    return Primitive::os_error(err, process);
  }

  err = ledc_set_freq(SPEED_MODE, timer, frequency);
  if (err != ESP_OK) {
    deconfigure_timer(timer);
    ledc_timers.put(timer);
    return Primitive::os_error(err, process);
  }

  // A period has 2^bits steps, and the output is constantly high if all of them
  // are. See 'must_hold_high' for the exception.
  uint32 max_value = 1 << resolution_bits;
  PwmResourceGroup* gpio = _new PwmResourceGroup(process, timer, max_value, max_frequency);
  if (!gpio) {
    deconfigure_timer(timer);
    ledc_timers.put(timer);
    FAIL(MALLOC_FAILED);
  }
  proxy->set_external_address(gpio);

  return proxy;
}

PRIMITIVE(close) {
  ARGS(PwmResourceGroup, resource_group);

  resource_group->tear_down();

  resource_group_proxy->clear_external_address();

  return process->null_object();
}

static uint32 compute_duty_factor(PwmResourceGroup* pwm, double factor) {
  factor = Utils::max(Utils::min(factor, 1.0), 0.0);
  return uint32(factor * pwm->max_value());
}

// With the maximum resolution, a duty value of 2^bits overflows the counter. This
// affects frequencies up to 1068 Hz on most chips, and up to 76 Hz on the ESP32.
// The PWM has to be stopped to get a constantly high output.
static bool must_hold_high(uint32 duty) {
  return duty >= (1 << SOC_LEDC_TIMER_BIT_WIDTH);
}

// The next update of the duty value starts the PWM again.
static esp_err_t hold_high(ledc_channel_t channel) {
  return ledc_stop(SPEED_MODE, channel, 1);
}

PRIMITIVE(start) {
  ARGS(PwmResourceGroup, resource_group, int, pin, double, factor);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  bool pin_owned = false;
  int raw_pin = gpio_decode_pin(pin, &pin_owned);
  if (raw_pin < 0 || !GPIO_IS_VALID_OUTPUT_GPIO(raw_pin)) FAIL(INVALID_ARGUMENT);
  if (pin_owned && gpio_is_restricted_pin(raw_pin)) FAIL(PERMISSION_DENIED);

  // Decode the pin and reserve it from the shared
  // pool. The reserver releases it again if we leave without calling `keep()`.
  GpioPinReserver reserver;
  bool reserve_ok = true;
  int pin_num = reserver.decode_and_take(pin, &reserve_ok);
  if (!reserve_ok) FAIL(ALREADY_IN_USE);
  bool owns_pin = reserver.any();

  ledc_channel_t channel = ledc_channels.any();
  if (channel == kInvalidLedcChannel) FAIL(ALREADY_IN_USE);

  uint32 duty = compute_duty_factor(resource_group, factor);
  bool is_held_high = must_hold_high(duty);

  ledc_channel_config_t config = {
    .gpio_num = pin_num,
    .speed_mode = SPEED_MODE,
    .channel = channel,
    .intr_type = LEDC_INTR_DISABLE,
    .timer_sel = resource_group->timer(),
    .duty = is_held_high ? duty - 1 : duty,
    .hpoint = 0,
    .sleep_mode = LEDC_SLEEP_MODE_NO_ALIVE_NO_PD,
    .flags = {
      .output_invert = false,
    },
    .deconfigure = false,
  };
  esp_err_t err = ledc_channel_config(&config);
  if (err == ESP_OK && is_held_high) err = hold_high(channel);
  if (err != ESP_OK) {
    ledc_channels.put(channel);
    return Primitive::os_error(err, process);
  }

  PwmResource* pwm = _new PwmResource(resource_group, channel, static_cast<gpio_num_t>(pin_num), owns_pin);
  if (!pwm) {
    deconfigure_channel(channel);
    ledc_channels.put(channel);
    FAIL(MALLOC_FAILED);
  }

  pwm->set_held_high(is_held_high);

  // The reservation now belongs to the resource (released in
  // on_unregister_resource).
  reserver.keep();

  resource_group->register_resource(pwm);

  proxy->set_external_address(pwm);

  return proxy;
}

PRIMITIVE(factor) {
  ARGS(PwmResourceGroup, resource_group, PwmResource, resource);

  if (resource->is_held_high()) return Primitive::allocate_double(1.0, process);

  uint32 duty = ledc_get_duty(SPEED_MODE, resource->channel());
  if (duty == LEDC_ERR_DUTY) {
    return Primitive::os_error(LEDC_ERR_DUTY, process);
  }

  return Primitive::allocate_double(duty / double(resource_group->max_value()), process);
}

PRIMITIVE(set_factor) {
  ARGS(PwmResourceGroup, resource_group, PwmResource, resource, double, factor);

  uint32 duty = compute_duty_factor(resource_group, factor);
  if (must_hold_high(duty)) {
    esp_err_t err = hold_high(resource->channel());
    if (err != ESP_OK) return Primitive::os_error(err, process);
    resource->set_held_high(true);
    return process->null_object();
  }

  esp_err_t err = ledc_set_duty(SPEED_MODE, resource->channel(), duty);
  if (err != ESP_OK) {
    return Primitive::os_error(err, process);
  }

  err = ledc_update_duty(SPEED_MODE, resource->channel());
  if (err != ESP_OK) {
    return Primitive::os_error(err, process);
  }
  resource->set_held_high(false);

  return process->null_object();
}

PRIMITIVE(frequency) {
  ARGS(PwmResourceGroup, resource_group);

  uint32 frequency = ledc_get_freq(SPEED_MODE, resource_group->timer());
  if (frequency == 0) FAIL(ERROR);

  return Smi::from(static_cast<word>(frequency));
}

PRIMITIVE(set_frequency) {
  ARGS(PwmResourceGroup, resource_group, int, frequency);

  if (frequency <= 0 || frequency > resource_group->max_frequency()) FAIL(OUT_OF_BOUNDS);

  esp_err_t err = ledc_set_freq(SPEED_MODE, resource_group->timer(), static_cast<uint32>(frequency));
  if (err != ESP_OK) {
    // This can happen if the max frequency for this timer was set too low or too high.
    return Primitive::os_error(err, process);
  }

  return process->null_object();
}

PRIMITIVE(close_channel) {
  ARGS(PwmResourceGroup, resource_group, PwmResource, resource);

  resource_group->unregister_resource(resource);

  resource_proxy->clear_external_address();

  return process->null_object();
}

} // namespace toit

#endif // TOIT_ESP32
