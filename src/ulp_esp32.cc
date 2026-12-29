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
#include <esp_idf_version.h>
#include <esp_private/esp_sleep_internal.h>
#include <esp_rom_sys.h>
#include <esp_sleep.h>
#include <hal/rtc_io_ll.h>
#include <soc/soc.h>
#include <soc/soc_caps.h>

#if SOC_LP_IO_CLOCK_IS_INDEPENDENT
#include <esp_private/io_mux.h>
#endif

#if defined(CONFIG_IDF_TARGET_ESP32)
#include <esp_adc/adc_oneshot.h>
#include <esp_private/adc_share_hw_ctrl.h>
#include <soc/rtc_cntl_reg.h>
#include <soc/rtc_io_reg.h>
#include <ulp.h>
#elif defined(CONFIG_IDF_TARGET_ESP32S2) || defined(CONFIG_IDF_TARGET_ESP32S3)
#include <esp_adc/adc_oneshot.h>
#include <esp_private/adc_share_hw_ctrl.h>
#include <soc/rtc_cntl_reg.h>
#include <soc/rtc_io_reg.h>
#include <ulp_riscv.h>
#elif defined(CONFIG_IDF_TARGET_ESP32C6)
#include <hal/lp_core_ll.h>
#include <soc/lp_io_reg.h>
#include <ulp_lp_core.h>
#include <ulp_lp_core_lp_timer_shared.h>
#endif

#include "objects_inline.h"
#include "os.h"
#include "primitive.h"
#include "process.h"
#include "vm.h"

#include "resources/gpio_esp32.h"

namespace toit {

#if defined(CONFIG_IDF_TARGET_ESP32C6)
// Reserve the final CONFIG_ULP_SHARED_MEM bytes for ESP-IDF's LP-Core shared
// configuration structure (8-byte aligned, matching ulp_lp_core_memory_shared.c).
static const int ULP_MEMORY_WORDS =
    (((CONFIG_ULP_COPROC_RESERVE_MEM & ~7) - CONFIG_ULP_SHARED_MEM) / sizeof(uint32));
#else
static const int ULP_MEMORY_WORDS = CONFIG_ULP_COPROC_RESERVE_MEM / sizeof(uint32);
#endif

#if defined(CONFIG_IDF_TARGET_ESP32)
static const uint32 ULP_HALT_INSTRUCTION = 0xB0000000;
static const int ULP_GPIO_COUNT = 40;
// These pins also don't have pull resistors.
static const int ULP_FIRST_INPUT_ONLY_GPIO = 34;
static const int ULP_TARGET_ID = Ulp::TARGET_ESP32;
#elif defined(CONFIG_IDF_TARGET_ESP32S2)
static const int ULP_GPIO_COUNT = SOC_GPIO_PIN_COUNT;
static const int ULP_FIRST_INPUT_ONLY_GPIO = SOC_GPIO_PIN_COUNT;
static const int ULP_TARGET_ID = Ulp::TARGET_ESP32S2;
#elif defined(CONFIG_IDF_TARGET_ESP32S3)
static const int ULP_GPIO_COUNT = SOC_GPIO_PIN_COUNT;
static const int ULP_FIRST_INPUT_ONLY_GPIO = SOC_GPIO_PIN_COUNT;
static const int ULP_TARGET_ID = Ulp::TARGET_ESP32S3;
#elif defined(CONFIG_IDF_TARGET_ESP32C6)
static const int ULP_GPIO_COUNT = SOC_GPIO_PIN_COUNT;
static const int ULP_FIRST_INPUT_ONLY_GPIO = SOC_GPIO_PIN_COUNT;
static const int ULP_TARGET_ID = Ulp::TARGET_ESP32C6;
#endif

// Whether a program has been loaded, but hasn't been started yet.
// The header doesn't have the magic value at this point.
static bool ulp_is_loading = false;
// ADC pins configured during the current load (allowed one non-shared input
// pull-resistor override in `configure_pin`, e.g. for `ulp-adc-error-test`).
static uint64 ulp_loading_adc_pins = 0;
#if !defined(CONFIG_IDF_TARGET_ESP32C6)
static adc_oneshot_unit_handle_t ulp_adc_unit = null;
#endif

static volatile uint32* ulp_memory() {
#if defined(CONFIG_IDF_TARGET_ESP32C6)
  return reinterpret_cast<volatile uint32*>(SOC_RTC_DRAM_LOW);
#else
  return reinterpret_cast<volatile uint32*>(SOC_RTC_DATA_LOW);
#endif
}

static bool ulp_is_running() {
#if defined(CONFIG_IDF_TARGET_ESP32)
  return REG_GET_BIT(RTC_CNTL_STATE0_REG, RTC_CNTL_ULP_CP_SLP_TIMER_EN) != 0;
#elif defined(CONFIG_IDF_TARGET_ESP32S2) || defined(CONFIG_IDF_TARGET_ESP32S3)
  return REG_GET_BIT(RTC_CNTL_ULP_CP_TIMER_REG, RTC_CNTL_ULP_CP_SLP_TIMER_EN) != 0;
#elif defined(CONFIG_IDF_TARGET_ESP32C6)
  return lp_core_ll_get_wakeup_source() != 0;
#endif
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
#if defined(CONFIG_IDF_TARGET_ESP32)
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
  for (int i = 0; i < Ulp::SLOTS_START; i++) ulp_memory()[i] = 0;
#elif defined(CONFIG_IDF_TARGET_ESP32S2) || defined(CONFIG_IDF_TARGET_ESP32S3)
  ulp_riscv_halt();
  esp_rom_delay_us(500);
  // `ulp_riscv_reset()` briefly releases reset for 20us; place an infinite
  // self-loop (`jal x0, 0`) at the reset vector so the core executes safely.
  ulp_memory()[0] = 0x0000006fu;
  ulp_riscv_reset();
  for (int i = 0; i < Ulp::SLOTS_START; i++) ulp_memory()[i] = 0;
#elif defined(CONFIG_IDF_TARGET_ESP32C6)
  ulp_lp_core_stop();
  ulp_lp_core_lp_timer_disable();
  esp_rom_delay_us(500);
  // Repeat disable/stop after the settle delay in case the LP-Core was
  // mid-yield and re-armed LP_TIMER / wakeup_en before stopping.
  ulp_lp_core_lp_timer_disable();
  ulp_lp_core_stop();
  for (int i = 0; i < Ulp::SLOTS_START; i++) ulp_memory()[i] = 0;
#endif
  ulp_is_loading = false;
  ulp_loading_adc_pins = 0;
}

#if !defined(CONFIG_IDF_TARGET_ESP32C6)
static esp_err_t ulp_adc_use() {
  if (ulp_adc_unit != null) return ESP_OK;
  adc_oneshot_unit_init_cfg_t config = {
    .unit_id = ADC_UNIT_1,
    .clk_src = ADC_RTC_CLK_SRC_DEFAULT,
#if defined(CONFIG_IDF_TARGET_ESP32)
    .ulp_mode = ADC_ULP_MODE_FSM,
#else
    .ulp_mode = ADC_ULP_MODE_RISCV,
#endif
  };
  esp_err_t err = adc_oneshot_new_unit(&config, &ulp_adc_unit);
  if (err != ESP_OK) ulp_adc_unit = null;
  return err;
}
#endif

static void ulp_release_peripherals(const Locker& global_locker, uint64 pins) {
  for (int num = 0; num < ULP_GPIO_COUNT; num++) {
    if ((pins & (1ULL << num)) != 0) {
      gpio_restore_digital(global_locker, num);
#if SOC_LP_IO_CLOCK_IS_INDEPENDENT
      gpio_num_t pin = static_cast<gpio_num_t>(num);
      if (rtc_gpio_is_valid_gpio(pin)) io_mux_force_disable_lp_io_clock(pin);
#endif
    }
  }
#if !defined(CONFIG_IDF_TARGET_ESP32C6)
  if (ulp_adc_unit != null) {
    adc_oneshot_del_unit(ulp_adc_unit);
    ulp_adc_unit = null;
  }
#endif
}

void Ulp::on_rtc_reset() {
  ulp_halt_and_clear();
}

void Ulp::on_boot() {
#if SOC_LP_IO_CLOCK_IS_INDEPENDENT && !defined(CONFIG_IDF_TARGET_ESP32C6)
  // On ESP32-S2 and ESP32-S3, `s_rtc_io_status` lives in DRAM and resets to 0
  // on deep-sleep wakeup. Re-acquire the RTCIO clock reference for every pin
  // held by a surviving ULP program so `rtc_gpio_deinit()` on unrelated pins
  // doesn't gate off the RTCIO clock while the ULP is running.
  static bool restored = false;
  if (restored || !ulp_has_program()) return;
  restored = true;
  uint64 pins = ulp_header_pins();
  for (int num = 0; num < ULP_GPIO_COUNT; num++) {
    if ((pins & (1ULL << num)) != 0) {
      gpio_num_t pin = static_cast<gpio_num_t>(num);
      if (rtc_gpio_is_valid_gpio(pin)) io_mux_enable_lp_io_clock(pin, true);
    }
  }
#endif
}

void Ulp::on_deep_sleep_start() {
  if (!ulp_has_program()) return;
  if (!ulp_is_running()) {
    // The pins and peripherals of a program that has ended aren't kept during deep sleep.
    ulp_memory()[HEADER_PINS_LOW] = 0;
    ulp_memory()[HEADER_PINS_HIGH] = 0;
    ulp_memory()[HEADER_FLAGS] = 0;
    return;
  }
  // Keep RTC/LP memory and peripherals powered during deep sleep.
#if SOC_PM_SUPPORT_RTC_SLOW_MEM_PD
  esp_sleep_pd_config(ESP_PD_DOMAIN_RTC_SLOW_MEM, ESP_PD_OPTION_ON);
#endif
#if SOC_PM_SUPPORT_RTC_PERIPH_PD
#if defined(CONFIG_IDF_TARGET_ESP32)
  // On classic ESP32, forcing RTC_PERIPH ON is only needed when RTC GPIOs or
  // ADC are used; otherwise leaving it AUTO allows lower deep-sleep current.
  if (ulp_header_pins() != 0 || (ulp_memory()[HEADER_FLAGS] & FLAG_ADC) != 0) {
    esp_sleep_pd_config(ESP_PD_DOMAIN_RTC_PERIPH, ESP_PD_OPTION_ON);
  }
#else
  esp_sleep_pd_config(ESP_PD_DOMAIN_RTC_PERIPH, ESP_PD_OPTION_ON);
#endif
#endif
#if !defined(CONFIG_IDF_TARGET_ESP32C6)
  if ((ulp_memory()[HEADER_FLAGS] & FLAG_ADC) != 0 && ulp_adc_unit == null) {
    // The program was started before the last deep sleep, and nobody attached
    // to it since then.
    esp_sleep_sub_mode_config(ESP_SLEEP_USE_ADC_TSEN_MONITOR_MODE, true);
#if defined(CONFIG_IDF_TARGET_ESP32) && ESP_IDF_VERSION >= ESP_IDF_VERSION_VAL(6, 0, 0)
    esp_sleep_sub_mode_force_disable(ESP_SLEEP_ANALOG_LOW_POWER_MODE);
#endif
  }
#endif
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
  if (rtc_num < 0) return false;
  int flags = 0;
#if defined(CONFIG_IDF_TARGET_ESP32C6)
  if (LP_IO.gpio[rtc_num].fun_ie != 0) flags |= GPIO_CONFIG_INPUT;
  if ((REG_READ(LP_IO_OUT_ENABLE_REG) & (1u << rtc_num)) != 0) {
    flags |= GPIO_CONFIG_OUTPUT;
    if (LP_IO.pin[rtc_num].pad_driver != 0) flags |= GPIO_CONFIG_OPEN_DRAIN;
  }
#else
  if (REG_GET_BIT(rtc_io_desc[rtc_num].reg, rtc_io_desc[rtc_num].ie) != 0) flags |= GPIO_CONFIG_INPUT;
  if ((REG_READ(RTC_GPIO_ENABLE_REG) & (1u << (RTC_GPIO_ENABLE_S + rtc_num))) != 0) {
    flags |= GPIO_CONFIG_OUTPUT;
    if (RTCIO.pin[rtc_num].pad_driver != 0) flags |= GPIO_CONFIG_OPEN_DRAIN;
  }
#endif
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

int Ulp::get_output_level(int num) {
  int rtc_num = rtc_io_number_get(static_cast<gpio_num_t>(num));
  if (rtc_num < 0) return 0;
#if defined(CONFIG_IDF_TARGET_ESP32C6)
  return (REG_READ(LP_IO_OUT_DATA_REG) & (1u << rtc_num)) != 0 ? 1 : 0;
#else
  return (REG_READ(RTC_GPIO_OUT_REG) & (1u << (RTC_GPIO_OUT_DATA_S + rtc_num))) != 0 ? 1 : 0;
#endif
}

void Ulp::set_level(int num, int value) {
  rtc_gpio_set_level(static_cast<gpio_num_t>(num), value);
}

MODULE_IMPLEMENTATION(ulp, MODULE_ULP)

PRIMITIVE(memory_size) {
  return Smi::from(ULP_MEMORY_WORDS * sizeof(uint32));
}

PRIMITIVE(target) {
  return Smi::from(ULP_TARGET_ID);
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
  int min_bytes = Ulp::SLOTS_START * sizeof(uint32);
  if (size < min_bytes || size % sizeof(uint32) != 0) FAIL(INVALID_ARGUMENT);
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
  ulp_loading_adc_pins = 0;
  return process->null_object();
}

PRIMITIVE(start) {
  ARGS(int64, period_us);
  // The timer has 32 bits and runs at approximately 150kHz.
  if (period_us <= 0 || period_us > 3600LL * 1000 * 1000) FAIL(OUT_OF_RANGE);
  if (!ulp_is_loading) FAIL(INVALID_STATE);

#if defined(CONFIG_IDF_TARGET_ESP32)
  uint32 entry = ulp_memory()[Ulp::HEADER_ENTRY];
  if (entry < static_cast<uint32>(Ulp::SLOTS_START) ||
      entry >= static_cast<uint32>(ULP_MEMORY_WORDS)) {
    FAIL(INVALID_STATE);
  }
  esp_err_t err = ulp_set_wakeup_period(0, static_cast<uint32>(period_us));
  if (err != ESP_OK) return Primitive::os_error(err, process);
  ulp_memory()[Ulp::HEADER_MAGIC] = Ulp::MAGIC;
  ulp_is_loading = false;
  ulp_loading_adc_pins = 0;
  err = ulp_run(entry);
  if (err != ESP_OK) return Primitive::os_error(err, process);
#elif defined(CONFIG_IDF_TARGET_ESP32S2) || defined(CONFIG_IDF_TARGET_ESP32S3)
  // `RTC_CNTL_ULP_CP_TIMER_SLP_CYCLE` is 24 bits (~123s on S3, ~186s on S2).
  // Split longer periods into multiple hardware wakeups of at most 60 seconds
  // and count them down in the ULP entry stub.
  const int64 MAX_HW_PERIOD_US = 60LL * 1000 * 1000;
  uint32 reload = static_cast<uint32>((period_us + MAX_HW_PERIOD_US - 1) / MAX_HW_PERIOD_US);
  uint32 hw_period_us = static_cast<uint32>(period_us / reload);
  esp_err_t err = ulp_set_wakeup_period(0, hw_period_us);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  ulp_memory()[Ulp::HEADER_TIMER_RELOAD] = reload;
  // Run immediately on the first wakeup.
  ulp_memory()[Ulp::HEADER_TIMER_COUNT] = 1;
  ulp_memory()[Ulp::HEADER_MAGIC] = Ulp::MAGIC;
  ulp_is_loading = false;
  ulp_loading_adc_pins = 0;
  err = ulp_riscv_run();
  if (err != ESP_OK) return Primitive::os_error(err, process);
#elif defined(CONFIG_IDF_TARGET_ESP32C6)
  uint64_t ticks = ulp_lp_core_lp_timer_calculate_sleep_ticks(static_cast<uint64_t>(period_us));
  // LP_TIMER comparator requires at least 2 slowclk ticks ahead of the snapshot.
  if (ticks < 2) ticks = 2;
  ulp_memory()[Ulp::HEADER_SLEEP_TICKS_LOW] = static_cast<uint32>(ticks & 0xffffffffu);
  ulp_memory()[Ulp::HEADER_SLEEP_TICKS_HIGH] = static_cast<uint32>((ticks >> 32) & 0xffffu);
  ulp_memory()[Ulp::HEADER_MAGIC] = Ulp::MAGIC;
  ulp_is_loading = false;
  ulp_loading_adc_pins = 0;
  ulp_lp_core_cfg_t cfg = {};
  // Start the first execution immediately via HP CPU trigger; on yield the
  // LP-Core switches wakeup_en to LP_TIMER and arms HEADER_SLEEP_TICKS.
  cfg.wakeup_source = ULP_LP_CORE_WAKEUP_SOURCE_HP_CPU;
  esp_err_t err = ulp_lp_core_run(&cfg);
  if (err != ESP_OK) return Primitive::os_error(err, process);
#endif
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
#if !defined(CONFIG_IDF_TARGET_ESP32C6)
  if ((ulp_memory()[Ulp::HEADER_FLAGS] & Ulp::FLAG_ADC) != 0) {
    esp_err_t err = ulp_adc_use();
    if (err == ESP_ERR_NOT_FOUND) FAIL(ALREADY_IN_USE);
    if (err != ESP_OK) return Primitive::os_error(err, process);
  }
#endif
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
  bool valid_header = (index >= Ulp::HEADER_STATUS && index <= Ulp::HEADER_RESUME);
  bool valid_slot = (index >= Ulp::SLOTS_START && index < ULP_MEMORY_WORDS);
  if (!valid_header && !valid_slot) FAIL(OUT_OF_BOUNDS);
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
  // On classic ESP32, GPIOs 34-39 can't be used as output and don't have pull resistors.
  if (num >= ULP_FIRST_INPUT_ONLY_GPIO && (output || pull_up || pull_down)) FAIL(INVALID_ARGUMENT);
  if (!ulp_is_loading) FAIL(INVALID_STATE);
  // Allow configuring pull resistors on an ADC pin that was just reserved
  // during `ulp_is_loading` (used by `tests/hw/esp32/ulp-adc-error-test.toit`),
  // while rejecting all other duplicate pin configurations.
  bool adc_pull_override = !shared && !output && ((ulp_loading_adc_pins & (1ULL << num)) != 0);
  if (Ulp::has_pin(num) && !adc_pull_override) FAIL(ALREADY_IN_USE);
  if (adc_pull_override) ulp_loading_adc_pins &= ~(1ULL << num);
  int level = 0;
  if (shared) {
    int flags = 0;
    if (input) flags |= GPIO_CONFIG_INPUT;
    if (output) flags |= GPIO_CONFIG_OUTPUT;
    if (pull_up) flags |= GPIO_CONFIG_PULL_UP;
    if (pull_down) flags |= GPIO_CONFIG_PULL_DOWN;
    if (open_drain) flags |= GPIO_CONFIG_OPEN_DRAIN;
    if (!gpio_share(num, flags, &level)) FAIL(ALREADY_IN_USE);
  } else {
    if (gpio_is_restricted_pin(num)) FAIL(PERMISSION_DENIED);
    if (!gpio_pool_is_available(num)) FAIL(ALREADY_IN_USE);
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
  // Enable the RTCIO/LP_IO peripheral clock before writing its registers, then
  // switch the pad mux to RTC/LP last so that the pin doesn't glitch.
#if SOC_LP_IO_CLOCK_IS_INDEPENDENT
  io_mux_enable_lp_io_clock(pin, true);
#endif
  esp_err_t err = ESP_OK;
  if (num < ULP_FIRST_INPUT_ONLY_GPIO) {
    // Always initialize the output latch (0 for I2C/input pins) before switching.
    err = rtc_gpio_set_level(pin, output ? level : 0);
  }
  if (err == ESP_OK) err = rtc_gpio_set_direction(pin, mode);
  if (err == ESP_OK && num < ULP_FIRST_INPUT_ONLY_GPIO) {
    err = pull_up ? rtc_gpio_pullup_en(pin) : rtc_gpio_pullup_dis(pin);
    if (err == ESP_OK) err = pull_down ? rtc_gpio_pulldown_en(pin) : rtc_gpio_pulldown_dis(pin);
  }
  if (err == ESP_OK) err = rtc_gpio_init(pin);
#if SOC_LP_IO_CLOCK_IS_INDEPENDENT
  // Balance the pre-init clock reference (rtc_gpio_init acquired its own).
  io_mux_enable_lp_io_clock(pin, false);
#endif
  if (err != ESP_OK) return Primitive::os_error(err, process);
  if (shared) {
    uint32 bit = 1u << (Ulp::SHARED_PINS_SHIFT + rtc_io_number_get(pin));
    ulp_memory()[Ulp::HEADER_FLAGS] = ulp_memory()[Ulp::HEADER_FLAGS] | bit;
  }
  return process->null_object();
}

PRIMITIVE(configure_adc) {
  ARGS(int, num, int, attenuation);
#if defined(CONFIG_IDF_TARGET_ESP32C6)
  USE(num);
  USE(attenuation);
  // ESP32-C6 does not have an LP-domain ADC accessible from the LP-Core.
  FAIL(UNSUPPORTED);
#else
  if (attenuation < 0 || attenuation > 3) FAIL(INVALID_ARGUMENT);
  adc_unit_t unit;
  adc_channel_t channel;
  if (adc_oneshot_io_to_channel(num, &unit, &channel) != ESP_OK || unit != ADC_UNIT_1) {
    FAIL(INVALID_ARGUMENT);
  }
  if (!ulp_is_loading) FAIL(INVALID_STATE);
  if (gpio_is_restricted_pin(num)) FAIL(PERMISSION_DENIED);
  if (Ulp::has_pin(num) || !gpio_pool_is_available(num)) FAIL(ALREADY_IN_USE);
  ulp_add_header_pin(num);
  esp_err_t err = ulp_adc_use();
  if (err == ESP_ERR_NOT_FOUND) FAIL(ALREADY_IN_USE);
  if (err != ESP_OK) return Primitive::os_error(err, process);
  adc_oneshot_chan_cfg_t config = {
    .atten = static_cast<adc_atten_t>(attenuation),
    .bitwidth = ADC_BITWIDTH_DEFAULT,
  };
  err = adc_oneshot_config_channel(ulp_adc_unit, channel, &config);
  if (err != ESP_OK) return Primitive::os_error(err, process);
#if SOC_ADC_CALIBRATION_V1_SUPPORTED
  // Calibration code is unit-wide on ADC1 (the last configured attenuation applies).
  adc_set_hw_calibration_code(ADC_UNIT_1, static_cast<adc_atten_t>(attenuation));
#endif
  ulp_loading_adc_pins |= (1ULL << num);
  ulp_memory()[Ulp::HEADER_FLAGS] = ulp_memory()[Ulp::HEADER_FLAGS] | Ulp::FLAG_ADC;
  return process->null_object();
#endif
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
void Ulp::on_boot() {}
void Ulp::on_deep_sleep_start() {}
bool Ulp::owns_pin(int num) { return false; }

} // namespace toit

#endif  // TOIT_ULP

#endif  // TOIT_ESP32
