// Copyright (C) 2024 Toitware ApS.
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

#if defined(TOIT_ESP32) && (!defined(CONFIG_IDF_TARGET_ESP32P4))
#if defined(CONFIG_TOIT_ENABLE_WIFI) || defined(CONFIG_TOIT_ENABLE_ESPNOW)

#include <esp_heap_caps.h>
#include <esp_idf_version.h>
#include <esp_private/wifi.h>
#include <esp_private/wifi_os_adapter.h>

#include "wifi_espnow_esp32.h"
#include "../resource_pool.h"

namespace toit {

// Only allow one instance of WiFi or ESPNow running.
ResourcePool<int, kInvalidWifiEspnow> wifi_espnow_pool(
  0
);

// The driver stays initialized until wifi_driver_deinit; esp_wifi_init returns
// at once until then.
static bool wifi_driver_initialized = false;
// Whether the driver was started since boot (its first start calibrates the
// PHY).
static bool wifi_driver_started = false;

// An initialization and the first start of the driver must not run
// out of memory:
// - An initialization that runs out of memory keeps the static RX buffers
//   it got: ESP-IDF prints "Expected to init 10 rx buffer, actual is N", and
//   its error path can't deinitialize the half-initialized driver ("Failed
//   to deinit Wi-Fi driver (0x3001)"), so N x 1.6 KB stay allocated until
//   the next restart, and every retry loses more.
// - The first start allocates the PHY calibration data in the WiFi task
//   and ESP-IDF aborts if it can't ("phy_init: failed to allocate memory for
//   RF calibration data").
// So before an initialization the memory for it and for the first start, and
// before the first start the memory for the start, are allocated and freed: if
// that fails, the call fails with MALLOC_FAILED (ESP_ERR_NO_MEM) before the
// driver has allocated anything, and a later call can try again.
#if defined(CONFIG_IDF_TARGET_ESP32) && \
    ESP_IDF_VERSION >= ESP_IDF_VERSION_VAL(5, 4, 0) && ESP_IDF_VERSION < ESP_IDF_VERSION_VAL(5, 5, 0) && \
    CONFIG_ESP_WIFI_RX_MGMT_BUF_NUM_DEF <= 5 && !defined(CONFIG_ESP_WIFI_STATIC_TX_BUFFER)
// The blocks that the driver of ESP-IDF 5.4 allocates, in the same order. When
// memory is short, there is often enough of it, but not in whole pages. So
// asking for larger blocks than necessary would keep the WiFi off for no reason.
// Asking for too little would leak buffers. So these sizes are only used for the
// version and the kinds of buffers they were measured with.
static const uint16 WIFI_INIT_PROBE_SIZES[] = {
  1692,
  6656,  // The stack of the WiFi task. Needs two pages next to each other.
  3900,
  1024,  // Only temporary.
  596, 596, 596, 596, 596,  // The buffers for management frames.
  // About 2.2 KB in up to 33 blocks, and a reserve. Every allocation takes a whole
  // block. So these have the sizes of the control block of the task, of the
  // small structures, and of the control blocks of the queues.
  364, 364,
  136, 136, 136, 136, 136, 136,
  100, 100, 100, 100, 100, 100, 100, 100, 100, 100,
};
static const uint16 WIFI_START_PROBE_SIZES[] = {
  1904,  // The calibration data.
  952, 588,
  // Small blocks, and a reserve.
  512, 512, 512, 512,
};
static const int WIFI_RX_BUFFER_PROBE_SIZE = 1604;
#else
// Estimates.
static const uint16 WIFI_INIT_PROBE_SIZES[] = { 4096, 4096, 4096 };
static const uint16 WIFI_START_PROBE_SIZES[] = { 4096, 4096, 4096 };
static const int WIFI_RX_BUFFER_PROBE_SIZE = 1664;
#endif

// Memory for the driver, in blocks.
//
// Checking for the memory isn't enough: other programs run on the other core, and
// can take it before the driver does. So the driver gets the reserved blocks
// themselves. It allocates its memory through a table of functions, which we
// replace while it initializes.
class WifiMemory {
 public:
  ~WifiMemory() {
    for (int i = 0; i < count_; i++) heap_caps_free(blocks_[i]);
  }

  // Returns false if there isn't enough memory.
  bool reserve(bool for_init) {
    if (for_init) {
      for (uint16 size : WIFI_INIT_PROBE_SIZES) if (!add(size)) return false;
      for (int i = 0; i < CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM; i++) {
        if (!add(WIFI_RX_BUFFER_PROBE_SIZE)) return false;
      }
    }
    for (uint16 size : WIFI_START_PROBE_SIZES) if (!add(size)) return false;
    return true;
  }

  // Takes the smallest block that is big enough. Returns null if there is none,
  // or if it is larger than max.
  void* take(size_t size, size_t max = SIZE_MAX) {
    portENTER_CRITICAL(&spinlock_);
    int best = -1;
    size_t best_size = 0;
    for (int i = 0; i < count_; i++) {
      size_t block_size = heap_caps_get_allocated_size(blocks_[i]);
      if (size <= block_size && block_size <= max && (best < 0 || block_size < best_size)) {
        best = i;
        best_size = block_size;
      }
    }
    void* result = null;
    if (best >= 0) {
      result = blocks_[best];
      blocks_[best] = blocks_[--count_];
    }
    portEXIT_CRITICAL(&spinlock_);
    return result;
  }

 private:
  static const int MAX_BLOCKS =
      ARRAY_SIZE(WIFI_INIT_PROBE_SIZES) + CONFIG_ESP_WIFI_STATIC_RX_BUFFER_NUM + ARRAY_SIZE(WIFI_START_PROBE_SIZES);

  bool add(int size) {
    // The driver needs memory that is suitable for DMA for some of its blocks.
    void* block = heap_caps_malloc(size, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT | MALLOC_CAP_DMA);
    if (block == null) return false;
    blocks_[count_++] = block;
    return true;
  }

  portMUX_TYPE spinlock_ = portMUX_INITIALIZER_UNLOCKED;
  int count_ = 0;
  void* blocks_[MAX_BLOCKS];
};

// Only set while the driver initializes.
static WifiMemory* wifi_memory = null;

// Calls the function. If it fails, gives a reserved block of at least the given
// size back to the heap, and tries again. For functions that allocate the memory
// themselves.
template<typename F> static auto with_reserve(size_t size, F function) -> decltype(function()) {
  while (true) {
    auto result = function();
    if (result) return result;
    void* block = wifi_memory->take(size);
    if (block == null) return result;
    heap_caps_free(block);
  }
}

static void* driver_malloc(size_t size) {
  // A block that is much too large would be wasted for as long as the driver runs.
  void* result = wifi_memory->take(size, size + size / 8);
  if (result == null) result = heap_caps_malloc(size, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT | MALLOC_CAP_DMA);
  if (result == null) result = wifi_memory->take(size);
  return result;
}

static void* driver_calloc(size_t count, size_t size) {
  size_t total;
  if (__builtin_mul_overflow(count, size, &total)) return null;
  void* result = driver_malloc(total);
  if (result != null) memset(result, 0, total);
  return result;
}

static void* driver_zalloc(size_t size) { return driver_calloc(1, size); }

// The original functions of the driver.
static const wifi_osi_funcs_t* driver_functions = null;

// The control blocks of queues, semaphores and mutexes.
static const int MIN_QUEUE_SIZE = sizeof(StaticQueue_t);

static esp_err_t init_with_reserve(const wifi_init_config_t* config, WifiMemory* memory) {
  // The driver keeps the pointer to the table, so the table can't be replaced as a whole.
  wifi_osi_funcs_t* table = config->osi_funcs;
  // The table has about 480 bytes. Too much for the stack.
  auto original = reinterpret_cast<wifi_osi_funcs_t*>(malloc(sizeof(wifi_osi_funcs_t)));
  if (original == null) return ESP_ERR_NO_MEM;
  *original = *table;
  driver_functions = original;
  wifi_memory = memory;

  table->_malloc = driver_malloc;
  table->_malloc_internal = driver_malloc;
  table->_calloc_internal = driver_calloc;
  table->_zalloc_internal = driver_zalloc;
  if (!OS::use_spiram_for_heap()) {
    // Otherwise the driver prefers the external memory for these.
    table->_wifi_malloc = driver_malloc;
    table->_wifi_calloc = driver_calloc;
    table->_wifi_zalloc = driver_zalloc;
  }
  table->_semphr_create = [](uint32_t max, uint32_t init) -> void* {
    return with_reserve(MIN_QUEUE_SIZE, [&] { return driver_functions->_semphr_create(max, init); });
  };
  table->_mutex_create = []() -> void* {
    return with_reserve(MIN_QUEUE_SIZE, [&] { return driver_functions->_mutex_create(); });
  };
  table->_recursive_mutex_create = []() -> void* {
    return with_reserve(MIN_QUEUE_SIZE, [&] { return driver_functions->_recursive_mutex_create(); });
  };
  table->_queue_create = [](uint32_t length, uint32_t item_size) -> void* {
    return with_reserve(MIN_QUEUE_SIZE + length * item_size, [&] {
      return driver_functions->_queue_create(length, item_size);
    });
  };
  table->_wifi_create_queue = [](int length, int item_size) -> void* {
    return with_reserve(MIN_QUEUE_SIZE + length * item_size, [&] {
      auto queue = static_cast<wifi_static_queue_t*>(driver_functions->_wifi_create_queue(length, item_size));
      // If there is only enough memory for the first of its two blocks, then ESP-IDF
      // returns a queue without a handle, and the driver crashes when it deletes it.
      if (queue != null && queue->handle == null) {
        free(queue);
        queue = null;
      }
      return queue;
    });
  };
  table->_task_create_pinned_to_core = [](void* function, const char* name, uint32_t stack_size, void* arg,
                                          uint32_t priority, void* handle, uint32_t core) -> int32_t {
    // Its stack is the largest block. Nothing else may take it, so it's kept until here.
    auto create = [&] {
      return driver_functions->_task_create_pinned_to_core(function, name, stack_size, arg, priority, handle, core);
    };
    heap_caps_free(wifi_memory->take(stack_size));
    // The rest of the reserve can use up the memory for the control block.
    while (true) {
      int32_t result = create();
      if (result == pdPASS) return result;
      void* block = wifi_memory->take(sizeof(StaticTask_t));
      if (block == null) return result;
      heap_caps_free(block);
    }
  };

  esp_err_t err = esp_wifi_init(config);

  *table = *original;
  wifi_memory = null;
  driver_functions = null;
  free(original);
  return err;
}

bool wifi_driver_start_memory_available() {
  if (wifi_driver_started) return true;
  WifiMemory memory;
  return memory.reserve(false);
}

esp_err_t wifi_driver_init(const wifi_init_config_t* config) {
  // Returns at once if the driver is already initialized.
  if (wifi_driver_initialized) return esp_wifi_init(config);
  WifiMemory memory;
  if (!memory.reserve(true)) return ESP_ERR_NO_MEM;
  esp_err_t err = init_with_reserve(config, &memory);
  if (err == ESP_OK) wifi_driver_initialized = true;
  return err;
}

esp_err_t wifi_driver_deinit() {
  esp_err_t err = esp_wifi_deinit();
  if (err == ESP_OK) wifi_driver_initialized = false;
  return err;
}

esp_err_t wifi_driver_start() {
  esp_err_t err = esp_wifi_start();
  if (err == ESP_OK) wifi_driver_started = true;
  return err;
}

} // namespace toit

#endif // CONFIG_TOIT_ENABLE_WIFI || CONFIG_TOIT_ENABLE_ESPNOW
#endif // TOIT_ESP32 && !CONFIG_IDF_TARGET_ESP32P4
