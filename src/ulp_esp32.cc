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

#include "top.h"

#ifdef TOIT_ESP32

#include "ulp_esp32.h"

#ifdef TOIT_ULP

#include <driver/rtc_io.h>
#include <esp_adc/adc_oneshot.h>
#include <esp_idf_version.h>
#include <esp_private/esp_sleep_internal.h>
#include <esp_rom_sys.h>
#include <esp_sleep.h>
#include <hal/rtc_io_ll.h>
#include <soc/rtc_cntl_reg.h>
#include <soc/soc.h>
#include <ulp.h>

#include "objects_inline.h"
#include "os.h"
#include "primitive.h"
#include "process.h"
#include "vm.h"

#include "resources/gpio_esp32.h"

namespace toit {

static const int ULP_MEMORY_WORDS = CONFIG_ULP_COPROC_RESERVE_MEM / sizeof(uint32);
static const uint32 ULP_HALT_INSTRUCTION = 0xB0000000;
static const int ULP_GPIO_COUNT = 40;
// These pins also don't have pull resistors.
static const int ULP_FIRST_INPUT_ONLY_GPIO = 34;

// Whether a program has been loaded, but hasn't been started yet.
// The header doesn't have the magic value at this point.
static bool ulp_is_loading = false;
static adc_oneshot_unit_handle_t ulp_adc_unit = null;

static volatile uint32* ulp_memory() {
  return reinterpret_cast<volatile uint32*>(SOC_RTC_DATA_LOW);
}

static bool ulp_is_running() {
  return REG_GET_BIT(RTC_CNTL_STATE0_REG, RTC_CNTL_ULP_CP_SLP_TIMER_EN) != 0;
}

static bool ulp_has_program() {
  return ulp_memory()[Ulp::HEADER_MAGIC] == Ulp::MAGIC;
}

static uint64 ulp_header_pins() {
  uint64 high = ulp_memory()[Ulp::HEADER_PINS_HIGH];
  return (high << 32) | ulp_memory()[Ulp::HEADER_PINS_LOW];
}

// Marks the pin as used. From now on `gpio_pool_take` fails for this pin.
static void ulp_add_header_pin(int num) {
  int index = num < 32 ? Ulp::HEADER_PINS_LOW : Ulp::HEADER_PINS_HIGH;
  ulp_memory()[index] = ulp_memory()[index] | (1u << (num & 31));
}

static void ulp_halt_and_clear() {
  ulp_timer_stop();
  // Stopping the timer doesn't stop a program that is currently executing. It
  // might even be in an endless loop. By filling the memory with 'halt' the
  // next instruction that is fetched stops it.
  for (int i = 0; i < ULP_MEMORY_WORDS; i++) ulp_memory()[i] = ULP_HALT_INSTRUCTION;
  // Instructions like 'adc' or 'wait' can take a while. The latter is limited
  // by the compiler to 1000 cycles (125us).
  esp_rom_delay_us(500);
  // The instruction that was executing might have been a store.
  // The memory is cleared so that no old header field is visible.
  for (int i = 0; i < Ulp::HEADER_SIZE; i++) ulp_memory()[i] = 0;
  ulp_is_loading = false;
}

static esp_err_t ulp_adc_use() {
  if (ulp_adc_unit != null) return ESP_OK;
  adc_oneshot_unit_init_cfg_t config = {
    .unit_id = ADC_UNIT_1,
    .clk_src = ADC_RTC_CLK_SRC_DEFAULT,
    .ulp_mode = ADC_ULP_MODE_FSM,
  };
  esp_err_t err = adc_oneshot_new_unit(&config, &ulp_adc_unit);
  if (err != ESP_OK) ulp_adc_unit = null;
  return err;
}

static void ulp_release_peripherals(const Locker& global_locker, uint64 pins) {
  for (int num = 0; num < ULP_GPIO_COUNT; num++) {
    if ((pins & (1ULL << num)) != 0) gpio_restore_digital(global_locker, num);
  }
  if (ulp_adc_unit != null) {
    adc_oneshot_del_unit(ulp_adc_unit);
    ulp_adc_unit = null;
  }
}

void Ulp::on_rtc_reset() {
  ulp_halt_and_clear();
}

void Ulp::on_deep_sleep_start() {
  if (!ulp_has_program()) return;
  if (!ulp_is_running()) {
    // The pins of a program that has ended aren't kept during deep sleep.
    ulp_memory()[HEADER_PINS_LOW] = 0;
    ulp_memory()[HEADER_PINS_HIGH] = 0;
    ulp_memory()[HEADER_FLAGS] = ulp_memory()[HEADER_FLAGS] & FLAG_ADC;
    return;
  }
  // The RTC slow memory is needed for the program. The RTC peripherals are
  // needed for the pull-ups, pull-downs and the ADC.
  esp_sleep_pd_config(ESP_PD_DOMAIN_RTC_SLOW_MEM, ESP_PD_OPTION_ON);
  esp_sleep_pd_config(ESP_PD_DOMAIN_RTC_PERIPH, ESP_PD_OPTION_ON);
  if ((ulp_memory()[HEADER_FLAGS] & FLAG_ADC) != 0 && ulp_adc_unit == null) {
    // The program was started before the last deep sleep, and nobody attached
    // to it since then.
    esp_sleep_sub_mode_config(ESP_SLEEP_USE_ADC_TSEN_MONITOR_MODE, true);
#if ESP_IDF_VERSION >= ESP_IDF_VERSION_VAL(6, 0, 0)
    esp_sleep_sub_mode_force_disable(ESP_SLEEP_ANALOG_LOW_POWER_MODE);
#endif
  }
}

bool Ulp::owns_pin(int num) {
  if (num < 0 || num >= ULP_GPIO_COUNT) return false;
  if (!ulp_has_program() || !ulp_is_running()) return false;
  return (ulp_header_pins() & (1ULL << num)) != 0;
}

bool Ulp::has_pin(int num) {
  if (num < 0 || num >= ULP_GPIO_COUNT) return false;
  if (!ulp_has_program() && !ulp_is_loading) return false;
  return (ulp_header_pins() & (1ULL << num)) != 0;
}

bool Ulp::shares_pin(int num) {
  if (num < 0 || num >= ULP_GPIO_COUNT) return false;
  int rtc_num = rtc_io_number_get(static_cast<gpio_num_t>(num));
  if (rtc_num < 0) return false;
  if ((ulp_memory()[HEADER_FLAGS] & (1u << (SHARED_PINS_SHIFT + rtc_num))) == 0) return false;
  return ulp_has_program() || ulp_is_loading;
}

bool Ulp::has_config(int num, int gpio_config_flags) {
  int rtc_num = rtc_io_number_get(static_cast<gpio_num_t>(num));
  int flags = 0;
  if (REG_GET_BIT(rtc_io_desc[rtc_num].reg, rtc_io_desc[rtc_num].ie) != 0) flags |= GPIO_CONFIG_INPUT;
  if ((REG_READ(RTC_GPIO_ENABLE_REG) & (1u << (RTC_GPIO_ENABLE_S + rtc_num))) != 0) {
    flags |= GPIO_CONFIG_OUTPUT;
    if (RTCIO.pin[rtc_num].pad_driver != 0) flags |= GPIO_CONFIG_OPEN_DRAIN;
  }
  if (num < ULP_FIRST_INPUT_ONLY_GPIO) {
    if (rtcio_ll_is_pullup_enabled(rtc_num)) flags |= GPIO_CONFIG_PULL_UP;
    if (rtcio_ll_is_pulldown_enabled(rtc_num)) flags |= GPIO_CONFIG_PULL_DOWN;
  }
  // An open-drain flag without output has no effect.
  if ((gpio_config_flags & GPIO_CONFIG_OUTPUT) == 0) gpio_config_flags &= ~GPIO_CONFIG_OPEN_DRAIN;
  return flags == gpio_config_flags;
}

int Ulp::get_level(int num) {
  return rtc_gpio_get_level(static_cast<gpio_num_t>(num));
}

void Ulp::set_level(int num, int value) {
  rtc_gpio_set_level(static_cast<gpio_num_t>(num), value);
}

MODULE_IMPLEMENTATION(ulp, MODULE_ULP)

PRIMITIVE(memory_size) {
  return Smi::from(ULP_MEMORY_WORDS * sizeof(uint32));
}

// Stops the current program, if there is one, and frees its pins.
PRIMITIVE(stop) {
  // Other processes must not open or close the pins while they are released.
  Locker locker(OS::global_mutex());
  uint64 pins = (ulp_has_program() || ulp_is_loading) ? ulp_header_pins() : 0;
  ulp_halt_and_clear();
  ulp_release_peripherals(locker, pins);
  return process->null_object();
}

// Loads the program without starting it.
// The previous program must have been stopped.
PRIMITIVE(load) {
  ARGS(Blob, program);
  int size = program.length();
  int header_bytes = Ulp::HEADER_SIZE * sizeof(uint32);
  if (size < header_bytes || size % sizeof(uint32) != 0) FAIL(INVALID_ARGUMENT);
  if (size > ULP_MEMORY_WORDS * static_cast<int>(sizeof(uint32))) FAIL(OUT_OF_BOUNDS);
  if (ulp_is_running() || ulp_has_program()) FAIL(ALREADY_IN_USE);
  // The RTC memory must be written with 32-bit accesses.
  for (int i = 0; i < size / static_cast<int>(sizeof(uint32)); i++) {
    uint32 word;
    memcpy(&word, program.address() + i * sizeof(uint32), sizeof(uint32));
    if (i == Ulp::HEADER_MAGIC || i == Ulp::HEADER_PINS_LOW ||
        i == Ulp::HEADER_PINS_HIGH || i == Ulp::HEADER_FLAGS) {
      // Filled in by the other primitives.
      word = 0;
    }
    ulp_memory()[i] = word;
  }
  ulp_is_loading = true;
  return process->null_object();
}

PRIMITIVE(start) {
  ARGS(int64, period_us);
  // The timer has 32 bits and runs at approximately 150kHz.
  if (period_us <= 0 || period_us > 3600LL * 1000 * 1000) FAIL(OUT_OF_RANGE);
  uint32 entry = ulp_memory()[Ulp::HEADER_ENTRY];
  if (entry < static_cast<uint32>(Ulp::HEADER_SIZE) ||
      entry >= static_cast<uint32>(ULP_MEMORY_WORDS)) {
    FAIL(INVALID_STATE);
  }
  esp_err_t err = ulp_set_wakeup_period(0, static_cast<uint32>(period_us));
  if (err != ESP_OK) return Primitive::os_error(err, process);
  ulp_memory()[Ulp::HEADER_MAGIC] = Ulp::MAGIC;
  ulp_is_loading = false;
  err = ulp_run(entry);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  return process->null_object();
}

// Returns the id of the loaded program, or null if there is none.
// The program might have ended already.
PRIMITIVE(program_id) {
  if (!ulp_has_program()) return process->null_object();
  return Primitive::integer(ulp_memory()[Ulp::HEADER_ID], process);
}

PRIMITIVE(is_running) {
  return BOOL(ulp_has_program() && ulp_is_running());
}

// Reserves the ADC of a program that was started before the last deep sleep.
// The pins are already protected by the mask in the header.
PRIMITIVE(attach) {
  if (!ulp_has_program()) FAIL(INVALID_STATE);
  if ((ulp_memory()[Ulp::HEADER_FLAGS] & Ulp::FLAG_ADC) != 0) {
    esp_err_t err = ulp_adc_use();
    if (err == ESP_ERR_NOT_FOUND) FAIL(ALREADY_IN_USE);
    if (err != ESP_OK) return Primitive::os_error(err, process);
  }
  return process->null_object();
}

// Reads the lower 16 bits of a word.
PRIMITIVE(read) {
  ARGS(int, index);
  if (index < 0 || index >= ULP_MEMORY_WORDS) FAIL(OUT_OF_BOUNDS);
  return Smi::from(ulp_memory()[index] & 0xFFFF);
}

PRIMITIVE(write) {
  ARGS(int, index, int, value);
  if (index < Ulp::HEADER_STATUS || index >= ULP_MEMORY_WORDS) FAIL(OUT_OF_BOUNDS);
  ulp_memory()[index] = value & 0xFFFF;
  return process->null_object();
}

// Configures a pin for the ULP.
// If 'shared' is true, then the current process must have opened the pin as
// `gpio.Pin`. In that case an output keeps its current level.
PRIMITIVE(configure_pin) {
  ARGS(int, num, bool, input, bool, output, bool, pull_up, bool, pull_down, bool, open_drain, bool, shared);
  if (num < 0 || num >= ULP_GPIO_COUNT) FAIL(INVALID_ARGUMENT);
  gpio_num_t pin = static_cast<gpio_num_t>(num);
  if (!rtc_gpio_is_valid_gpio(pin)) FAIL(INVALID_ARGUMENT);
  // GPIOs 34-39 can't be used as output and don't have pull resistors.
  if (num >= ULP_FIRST_INPUT_ONLY_GPIO && (output || pull_up || pull_down)) FAIL(INVALID_ARGUMENT);
  if (!ulp_is_loading) FAIL(INVALID_STATE);
  int level = 0;
  if (shared) {
    int flags = 0;
    if (input) flags |= GPIO_CONFIG_INPUT;
    if (output) flags |= GPIO_CONFIG_OUTPUT;
    if (pull_up) flags |= GPIO_CONFIG_PULL_UP;
    if (pull_down) flags |= GPIO_CONFIG_PULL_DOWN;
    if (open_drain) flags |= GPIO_CONFIG_OPEN_DRAIN;
    if (!gpio_share(num, flags, &level)) FAIL(ALREADY_IN_USE);
  } else if (!Ulp::has_pin(num) && !gpio_pool_is_available(num)) {
    FAIL(ALREADY_IN_USE);
  }
  rtc_gpio_mode_t mode = RTC_GPIO_MODE_DISABLED;
  if (output && open_drain) {
    mode = input ? RTC_GPIO_MODE_INPUT_OUTPUT_OD : RTC_GPIO_MODE_OUTPUT_OD;
  } else if (output) {
    mode = input ? RTC_GPIO_MODE_INPUT_OUTPUT : RTC_GPIO_MODE_OUTPUT_ONLY;
  } else if (input) {
    mode = RTC_GPIO_MODE_INPUT_ONLY;
  }
  ulp_add_header_pin(num);
  // Switch the pin to the RTC peripheral once everything is configured, so that
  // it doesn't glitch.
  esp_err_t err = ESP_OK;
  if (output) err = rtc_gpio_set_level(pin, level);
  if (err == ESP_OK) err = rtc_gpio_set_direction(pin, mode);
  if (err == ESP_OK && num < ULP_FIRST_INPUT_ONLY_GPIO) {
    err = pull_up ? rtc_gpio_pullup_en(pin) : rtc_gpio_pullup_dis(pin);
    if (err == ESP_OK) err = pull_down ? rtc_gpio_pulldown_en(pin) : rtc_gpio_pulldown_dis(pin);
  }
  if (err == ESP_OK) err = rtc_gpio_init(pin);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  if (shared) {
    uint32 bit = 1u << (Ulp::SHARED_PINS_SHIFT + rtc_io_number_get(pin));
    ulp_memory()[Ulp::HEADER_FLAGS] = ulp_memory()[Ulp::HEADER_FLAGS] | bit;
  }
  return process->null_object();
}

PRIMITIVE(configure_adc) {
  ARGS(int, num, int, attenuation);
  if (attenuation < 0 || attenuation > 3) FAIL(INVALID_ARGUMENT);
  adc_unit_t unit;
  adc_channel_t channel;
  if (adc_oneshot_io_to_channel(num, &unit, &channel) != ESP_OK || unit != ADC_UNIT_1) {
    FAIL(INVALID_ARGUMENT);
  }
  if (!ulp_is_loading) FAIL(INVALID_STATE);
  if (!Ulp::has_pin(num) && !gpio_pool_is_available(num)) FAIL(ALREADY_IN_USE);
  ulp_add_header_pin(num);
  esp_err_t err = ulp_adc_use();
  if (err == ESP_ERR_NOT_FOUND) FAIL(ALREADY_IN_USE);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  adc_oneshot_chan_cfg_t config = {
    .atten = static_cast<adc_atten_t>(attenuation),
    .bitwidth = ADC_BITWIDTH_12,
  };
  err = adc_oneshot_config_channel(ulp_adc_unit, channel, &config);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  ulp_memory()[Ulp::HEADER_FLAGS] = ulp_memory()[Ulp::HEADER_FLAGS] | Ulp::FLAG_ADC;
  return process->null_object();
}

PRIMITIVE(enable_wakeup) {
  esp_err_t err = esp_sleep_enable_ulp_wakeup();
  if (err != ESP_OK) return Primitive::os_error(err, process);
  return process->null_object();
}

} // namespace toit

#else

namespace toit {

void Ulp::on_rtc_reset() {}
void Ulp::on_deep_sleep_start() {}
bool Ulp::owns_pin(int num) { return false; }

} // namespace toit

#endif  // TOIT_ULP

#endif  // TOIT_ESP32
