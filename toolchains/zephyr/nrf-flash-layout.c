// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the LGPL-2.1 license in LICENSE.
#include <stdint.h>
#include <zephyr/devicetree.h>

#define TOIT_PLATFORM DT_COMPAT_GET_ANY_STATUS_OKAY(toit_platform)
#if DT_NODE_HAS_PROP(TOIT_PLATFORM, storage_partition)
#define STORAGE DT_PHANDLE(TOIT_PLATFORM, storage_partition)
#define STORAGE_ADDRESS (CONFIG_FLASH_BASE_ADDRESS + DT_REG_ADDR(STORAGE))
#define STORAGE_SIZE DT_REG_SIZE(STORAGE)
#else
#define STORAGE_ADDRESS 0
#define STORAGE_SIZE 0
#endif

#if DT_HAS_CHOSEN(zephyr_settings_partition)
#define SETTINGS DT_CHOSEN(zephyr_settings_partition)
#define SETTINGS_ADDRESS (CONFIG_FLASH_BASE_ADDRESS + DT_REG_ADDR(SETTINGS))
#define SETTINGS_SIZE DT_REG_SIZE(SETTINGS)
#else
#define SETTINGS_ADDRESS 0
#define SETTINGS_SIZE 0
#endif

// Keep this layout in sync with FlashGeometry in tools/firmware/nrf-flash.toit.
__attribute__((used, section(".toit.flash_layout")))
const struct {
  char magic[8];
  uint32_t code_address, code_size;
  uint32_t storage_address, storage_size;
  uint32_t settings_address, settings_size;
  uint32_t end_marker;
} toit_nrf_flash_layout = {
  "TOITNRF1",
  CONFIG_FLASH_BASE_ADDRESS + CONFIG_FLASH_LOAD_OFFSET, CONFIG_FLASH_LOAD_SIZE,
  STORAGE_ADDRESS, STORAGE_SIZE,
  SETTINGS_ADDRESS, SETTINGS_SIZE,
  0x3146524e,
};
