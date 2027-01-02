// Copyright (C) 2022 Toitware ApS.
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

#include "../resource.h"
#include "../objects_inline.h"
#include "../os.h"
#include "../process.h"
#include "../vm.h"
#include "spi_esp32.h"
#include "gpio_esp32.h"

#include "driver/sdspi_host.h"
#include "driver/spi_master.h"
#include <esp_vfs.h>
#include <esp_vfs_fat.h>
#include <esp_flash_spi_init.h>

namespace toit {

#ifdef CONFIG_TOIT_FATFS

class SpiFlashResourceGroup: public ResourceGroup {
 public:
  TAG(SpiFlashResourceGroup);
  SpiFlashResourceGroup(Process* process, const char* mount_point)
     : ResourceGroup(process, null)
     , mount_point_(mount_point) {
  }

  ~SpiFlashResourceGroup() override {
    // SD-card.
    if (card_) esp_vfs_fat_sdcard_unmount(mount_point_, card_);

    // NOR flash.
    if (wl_handle_ != -1) esp_vfs_fat_spiflash_unmount_rw_wl(mount_point_, wl_handle_);
    if (data_partition_) esp_partition_deregister_external(data_partition_);
    if (chip_) spi_bus_remove_flash_device(chip_);

#ifdef CONFIG_SPI_FLASH_NAND_ENABLED
    // NAND flash.
    if (nand_flash_device_) esp_vfs_fat_nand_unmount(mount_point_, nand_flash_device_);
    if (nand_flash_device_) spi_nand_flash_deinit_device(nand_flash_device_);
    if (nand_spi_device_) spi_bus_remove_device(nand_spi_device_);
#endif
    free(void_cast(const_cast<char*>(mount_point_)));
    owned_pins_.release();
  }

  esp_flash_t* chip() { return chip_; }
  void set_data_partition(const esp_partition_t* data_partition) { data_partition_ = data_partition; }
  void set_wl_handle(wl_handle_t handle) { wl_handle_ = handle; }
#ifdef CONFIG_SPI_FLASH_NAND_ENABLED
  void set_nand_flash_device(spi_nand_flash_device_t* nand_flash_device) { nand_flash_device_ = nand_flash_device; }
  void set_nand_spi_device(spi_device_handle_t nand_spi_device) { nand_spi_device_ = nand_spi_device; }
#endif
  void set_card(sdmmc_card_t* card) { card_ = card; }
  void set_chip(esp_flash_t* chip) { chip_ = chip; }

  GpioPins& owned_pins() { return owned_pins_; }

 private:
  const char* mount_point_;
  GpioPins owned_pins_;
  sdmmc_card_t* card_ = null;
  esp_flash_t* chip_ = null;
  const esp_partition_t* data_partition_ = null;
  wl_handle_t wl_handle_ = -1;
#ifdef CONFIG_SPI_FLASH_NAND_ENABLED
  spi_nand_flash_device_t* nand_flash_device_ = null;
  spi_device_handle_t nand_spi_device_ = null;
#endif
};

MODULE_IMPLEMENTATION(spi_flash, MODULE_SPI_FLASH)

static ByteArray* init_common(Process* process, const char* mount_point,
                               SpiFlashResourceGroup** group, HeapObject** error) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) {
    *error = Primitive::mark_as_error(process->program()->allocation_failed());
    return null;
  }

  char* mount_point_buffer = static_cast<char*>(malloc(strlen(mount_point) + 1));
  if (!mount_point_buffer) {
    *error = Primitive::mark_as_error(process->program()->malloc_failed());
    return null;
  }
  strcpy(mount_point_buffer, mount_point);

  *group = _new SpiFlashResourceGroup(process, mount_point_buffer);
  if (!*group) {
    free(mount_point_buffer);
    *error = Primitive::mark_as_error(process->program()->malloc_failed());
    return null;
  }

  proxy->set_external_address(*group);

  return proxy;
}

// The file system allocates memory for each file that can be open at the same time.
// There are only MAX_FDS file descriptors, so a higher number would only waste memory.
// Very high numbers would also overflow the calculation of the size in the ESP-IDF.
static int limit_max_files(int max_files) {
  return Utils::min(max_files, MAX_FDS);
}
#endif

PRIMITIVE(init_sdcard) {
#ifndef CONFIG_TOIT_FATFS
  FAIL(UNIMPLEMENTED);
#else
  ARGS(cstring, mount_point, SpiResourceGroup, spi_host, int, gpio_cs, int, format_if_mount_failed, int, max_files, int, allocation_unit_size)

  if (max_files < 0) FAIL(INVALID_ARGUMENT);

  // Decode the pin and reserve it from the shared pool. The reserver releases
  // it again if we leave without calling `keep()`.
  GpioPinReserver reserver;
  bool reserve_ok = true;
  int cs = reserver.decode_and_take(gpio_cs, &reserve_ok);
  if (!reserve_ok) FAIL(ALREADY_IN_USE);
  SpiFlashResourceGroup* group;
  HeapObject* error;
  ByteArray* proxy = init_common(process, mount_point, &group, &error);
  if (!proxy) return error;

  sdmmc_host_t host = SDSPI_HOST_DEFAULT();
  host.slot = spi_host->host_device();

  sdspi_device_config_t slot_config = SDSPI_DEVICE_CONFIG_DEFAULT();
  slot_config.host_id = static_cast<spi_host_device_t>(host.slot);
  slot_config.gpio_cs = static_cast<gpio_num_t>(cs);

  esp_vfs_fat_sdmmc_mount_config_t mount_config = {
      .format_if_mount_failed = static_cast<bool>(format_if_mount_failed),
      .max_files = limit_max_files(max_files),
      .allocation_unit_size = static_cast<size_t>(allocation_unit_size),
      .disk_status_check_enable = false,
      .use_one_fat = false,
  };
  sdmmc_card_t* card;
  // ESP-IDF formats the card while it mounts it. For big cards that takes longer than a
  // process may run without returning to the scheduler, and the scheduler would reboot
  // the device in the middle of the formatting. Suspend that check.
  // Without formatting the mounting is quick.
  if (format_if_mount_failed) process->clear_run_timestamp();
  esp_err_t ret = esp_vfs_fat_sdspi_mount(mount_point, &host, &slot_config, &mount_config, &card);
  if (format_if_mount_failed) process->set_run_timestamp(OS::get_monotonic_time());
  if (ret != ESP_OK) {
    group->tear_down();
    return Primitive::os_error(ret, process);
  }

  group->set_card(card);

  group->owned_pins().adopt(reserver);
  reserver.keep();

  return proxy;
#endif
}

PRIMITIVE(init_nor_flash) {
#ifndef CONFIG_TOIT_FATFS
  FAIL(UNIMPLEMENTED);
#else
  ARGS(cstring, mount_point, SpiResourceGroup, spi_bus, int, gpio_cs,int, frequency, int, format_if_mount_failed, int, max_files, int, allocation_unit_size)

  if (max_files < 0) FAIL(INVALID_ARGUMENT);
  static const int kFreqMhz[] = { 5, 10, 20, 26, 40, 80 };
  if (frequency < 0 || frequency >= static_cast<int>(ARRAY_SIZE(kFreqMhz))) FAIL(INVALID_ARGUMENT);

  // Decode the pin and reserve it from the shared pool. The reserver releases
  // it again if we leave without calling `keep()`.
  GpioPinReserver reserver;
  bool reserve_ok = true;
  int cs = reserver.decode_and_take(gpio_cs, &reserve_ok);
  if (!reserve_ok) FAIL(ALREADY_IN_USE);

  SpiFlashResourceGroup* group;
  HeapObject* error;
  ByteArray* proxy = init_common(process, mount_point, &group, &error);
  if (!proxy) return error;

  esp_flash_spi_device_config_t conf = {
      .host_id = spi_bus->host_device(),
      .cs_io_num = cs,
      .io_mode = SPI_FLASH_FASTRD,
      .input_delay_ns = 0,
      .cs_id = 0,
      .freq_mhz = kFreqMhz[frequency],
      .clock_source = SPI_CLK_SRC_DEFAULT,
  };

  esp_flash_t* chip;
  esp_err_t ret = spi_bus_add_flash_device(&chip, &conf);
  if (ret != ESP_OK) {
    group->tear_down();
    return Primitive::os_error(ret, process);
  }

  group->set_chip(chip);

  ret = esp_flash_init(chip);

  if (ret != ESP_OK) {
    group->tear_down();
    return Primitive::os_error(ret, process);
  }

  uint32_t size;
  ret = esp_flash_get_size(chip, &size);
  if (ret != ESP_OK) {
    group->tear_down();
    return Primitive::os_error(ret, process);
  }

  // We are using mount_point as the label for the external partition since that should
  // be unique when multiple NOR flash chips are used.
  const esp_partition_t* partition;
  ret = esp_partition_register_external(chip, 0, size, mount_point,
                                        ESP_PARTITION_TYPE_DATA, ESP_PARTITION_SUBTYPE_DATA_FAT, &partition);
  if (ret != ESP_OK) {
    group->tear_down();
    return Primitive::os_error(ret, process);
  }

  group->set_data_partition(partition);

  esp_vfs_fat_mount_config_t mount_config = {
      .format_if_mount_failed = static_cast<bool>(format_if_mount_failed),
      .max_files = limit_max_files(max_files),
      .allocation_unit_size = static_cast<size_t>(allocation_unit_size),
      .disk_status_check_enable = false,
      .use_one_fat = false,
  };

  wl_handle_t wl_handle;
  ret = esp_vfs_fat_spiflash_mount_rw_wl(mount_point, mount_point, &mount_config, &wl_handle);
  if (ret != ESP_OK) {
    group->tear_down();
    return Primitive::os_error(ret, process);
  }

  group->set_wl_handle(wl_handle);

  group->owned_pins().adopt(reserver);
  reserver.keep();

  return proxy;
#endif
}

PRIMITIVE(init_nand_flash) {
#if defined(CONFIG_SPI_FLASH_NAND_ENABLED) && defined(CONFIG_TOIT_FATFS)
  ARGS(cstring, mount_point, SpiResourceGroup, spi_bus, int, gpio_cs, int, frequency, int, format_if_mount_failed, int, max_files, int, allocation_unit_size);

  if (max_files < 0) FAIL(INVALID_ARGUMENT);

  // Decode the pin and reserve it from the shared pool. The reserver releases
  // it again if we leave without calling `keep()`.
  GpioPinReserver reserver;
  bool reserve_ok = true;
  int cs = reserver.decode_and_take(gpio_cs, &reserve_ok);
  if (!reserve_ok) FAIL(ALREADY_IN_USE);

  SpiFlashResourceGroup* group;
  HeapObject* error;
  ByteArray* proxy = init_common(process, mount_point, &group, &error);
  if (!proxy) return error;

  spi_device_interface_config_t dev_cfg = {
      .mode = 0,
      .clock_speed_hz = frequency,
      .spics_io_num = cs,
      .flags = SPI_DEVICE_HALFDUPLEX,
      .queue_size = 1
  };
  spi_device_handle_t nand_spi_device;
  esp_err_t ret = spi_bus_add_device(SPI3_HOST, &dev_cfg, &nand_spi_device);
  if (ret != ESP_OK) {
    group->tear_down();
    return Primitive::os_error(ret, process);
  }
  group->set_nand_spi_device(nand_spi_device);

  spi_nand_flash_config_t nand_config = {
      .device_handle = nand_spi_device,
      .gc_factor = 45
  };
  spi_nand_flash_device_t* nand_flash_device;
  ret = spi_nand_flash_init_device(&nand_config, &nand_flash_device);
  if (ret != ESP_OK) {
    group->tear_down();
    return Primitive::os_error(ret, process);
  }
  group->set_nand_flash_device(nand_flash_device);

  esp_vfs_fat_mount_config_t mount_config = {
      .format_if_mount_failed = static_cast<bool>(format_if_mount_failed),
      .max_files = limit_max_files(max_files),
      .allocation_unit_size = static_cast<size_t>(allocation_unit_size)
  };

  ret = esp_vfs_fat_nand_mount(mount_point, nand_flash_device, &mount_config);
  if (ret != ESP_OK) {
    group->tear_down();
    return Primitive::os_error(ret, process);
  }

  group->owned_pins().adopt(reserver);
  reserver.keep();

  return proxy;
#else
  FAIL(UNIMPLEMENTED);
#endif // CONFIG_SPI_FLASH_NAND_ENABLED
}

PRIMITIVE(close) {
#ifndef CONFIG_TOIT_FATFS
  FAIL(UNIMPLEMENTED);
#else
  ARGS(SpiFlashResourceGroup, group)
  group->tear_down();
  group_proxy->clear_external_address();
  return process->null_object();
#endif
}

}

#endif  // TOIT_ESP32
