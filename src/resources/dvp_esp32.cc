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

#include "../top.h"

#if defined(TOIT_ESP32) && defined(CONFIG_TOIT_ENABLE_DVP)

#include <limits.h>
#include <string.h>

#include <driver/gpio.h>
#include <esp_err.h>
#include <esp_heap_caps.h>
#include <esp_intr_alloc.h>
#include <esp_private/gpio.h>
#include <esp_rom_gpio.h>
#include <esp_timer.h>
#include <hal/gpio_ll.h>
#include <soc/gpio_struct.h>

#include "freertos/FreeRTOS.h"
#include "freertos/queue.h"
#include "freertos/semphr.h"
#include "freertos/task.h"

#if defined(CONFIG_IDF_TARGET_ESP32)
#include <esp_private/i2s_platform.h>
#include <soc/gpio_sig_map.h>
#include <soc/i2s_struct.h>
#include <soc/interrupts.h>
#include <soc/lldesc.h>
#elif defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
#include <esp_cache.h>
#include <esp_clk_tree.h>
#include <esp_memory_utils.h>
#include <esp_private/esp_cache_private.h>
#include <esp_private/esp_clk_tree_common.h>
#include <esp_private/gdma.h>
#include <esp_private/periph_ctrl.h>
#include <hal/cam_hal.h>
#include <hal/cam_ll.h>
#include <hal/cam_periph.h>
#include <hal/cam_types.h>
#include <hal/dma_types.h>
#else
#error "CONFIG_TOIT_ENABLE_DVP enabled on an unsupported target"
#endif

#include "../objects_inline.h"
#include "../primitive.h"
#include "../process.h"
#include "../resource.h"
#include "../utils.h"
#include "../vm.h"

#include "gpio_esp32.h"

#include "../event_sources/ev_queue_esp32.h"
#include "../event_sources/system_esp32.h"

namespace toit {

namespace {

static_assert(2 <= DVP_EVENT_QUEUE_SIZE, "Increase DVP_EVENT_QUEUE_SIZE");

const word kDvpFrameReadyState = 1 << 0;
const word kDvpStoppedState = 1 << 1;

const int kDvpFlagJpeg = 1 << 0;
const int kDvpFlagGrabLatest = 1 << 1;
const int kDvpFlagPclkInvert = 1 << 2;
const int kDvpFlagVsyncInvert = 1 << 3;
const int kDvpFlagHrefInvert = 1 << 4;
// The flags that can be changed after the port has been created.
const int kDvpFormatFlagsMask = kDvpFlagJpeg | kDvpFlagGrabLatest;
const int kDvpAllFlagsMask = kDvpFormatFlagsMask |
                             kDvpFlagPclkInvert | kDvpFlagVsyncInvert |
                             kDvpFlagHrefInvert;

// Must match the `PACKING-*` constants in `lib/dvp.toit`.
const int kDvpPackingNone = 0;
const int kDvpPackingSwapPairs = 1;
const int kDvpPackingEvenBytes = 2;
const int kDvpPackingOddBytes = 3;

const int kDvpDataWidth = 8;
const int kDvpMaxBuffers = 3;
const size_t kDvpMinBufferSize = 16;

// Sentinel backing address assigned when neutering non-owned external ByteArrays.
static uint8 kEmptyFrameSentinel = 0;

#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
size_t align_up(size_t value, size_t alignment) {
  if (alignment <= 1) return value;
  return (value + alignment - 1) & ~(alignment - 1);
}

size_t align_down(size_t value, size_t alignment) {
  if (alignment <= 1) return value;
  return value & ~(alignment - 1);
}
#endif

size_t validate_and_trim_jpeg(const uint8_t* buffer, size_t length) {
  if (length < 4) return 0;
  if (buffer[0] != 0xff || buffer[1] != 0xd8) return 0;
  for (size_t off = length - 2; off >= 2; off--) {
    if (buffer[off] == 0xff && buffer[off + 1] == 0xd9) {
      return off + 2;
    }
  }
  return 0;
}

void configure_owned_input_pin(int pin) {
  gpio_func_sel(static_cast<gpio_num_t>(pin), PIN_FUNC_GPIO);
  gpio_set_direction(static_cast<gpio_num_t>(pin), GPIO_MODE_INPUT);
  gpio_set_pull_mode(static_cast<gpio_num_t>(pin), GPIO_FLOATING);
}

enum class SlotState {
  FREE,
  CAPTURING,
  READY,
  ACQUIRING,
  LEASED,
};

struct FrameSlot {
  uint8_t* buf = null;
  size_t alloc_size = 0;
  size_t align = 1;
  size_t length = 0;
  int64 timestamp_us = 0;
  SlotState state = SlotState::FREE;
  bool cpu_synced = false;
  bool validated = false;
  bool compacted = false;
};

#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
#if defined(SOC_GDMA_TRIG_PERIPH_CAM0_BUS) && (SOC_GDMA_TRIG_PERIPH_CAM0_BUS == SOC_GDMA_BUS_AHB)
using DvpDmaDesc = dma_descriptor_align4_t;
#define DVP_GDMA_NEW_CHANNEL gdma_new_ahb_channel
#define DVP_GDMA_DESC_CAPS (MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA | MALLOC_CAP_8BIT)
#elif defined(SOC_GDMA_TRIG_PERIPH_CAM0_BUS) && (SOC_GDMA_TRIG_PERIPH_CAM0_BUS == SOC_GDMA_BUS_AXI)
using DvpDmaDesc = dma_descriptor_align8_t;
#define DVP_GDMA_NEW_CHANNEL gdma_new_axi_channel
#define DVP_GDMA_DESC_CAPS (MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA | MALLOC_CAP_8BIT)
#else
#error "Unsupported GDMA bus type for DVP"
#endif

const uint32_t kLcdCamVsyncIntMask = 1u << 2;
portMUX_TYPE g_lcdcam_lock = portMUX_INITIALIZER_UNLOCKED;
bool g_lcdcam_in_use = false;

bool claim_lcdcam_controller() {
  bool claimed = false;
  portENTER_CRITICAL(&g_lcdcam_lock);
  if (!g_lcdcam_in_use) {
    g_lcdcam_in_use = true;
    claimed = true;
  }
  portEXIT_CRITICAL(&g_lcdcam_lock);
  return claimed;
}

void release_lcdcam_controller() {
  portENTER_CRITICAL(&g_lcdcam_lock);
  g_lcdcam_in_use = false;
  portEXIT_CRITICAL(&g_lcdcam_lock);
}
#endif

}  // namespace

class DvpResourceGroup : public ResourceGroup {
 public:
  TAG(DvpResourceGroup);

  DvpResourceGroup(Process* process, EventSource* event_source)
      : ResourceGroup(process, event_source) {}

  uint32_t on_event(Resource* resource, word data, uint32_t state) override {
    if (data & (kDvpFrameReadyState | kDvpStoppedState)) {
      state |= static_cast<uint32_t>(data);
    }
    return state;
  }

  void on_unregister_resource(Resource* resource) override;
};

class DvpResource : public EventQueueResource {
 public:
  TAG(DvpResource);

  DvpResource(DvpResourceGroup* group,
              QueueHandle_t event_queue,
              size_t buffer_size,
              int buffer_count,
              int packing,
              int flags,
              const int* data_pins,
              int pclk_pin,
              int vsync_pin,
              int href_pin,
              bool vsync_owned)
      : EventQueueResource(group, event_queue)
      , process_(group->process())
      , heap_(group->process()->object_heap())
      , leased_view_(group->process()->null_object())
      , pclk_invert_((flags & kDvpFlagPclkInvert) != 0)
      , vsync_invert_((flags & kDvpFlagVsyncInvert) != 0)
      , href_invert_((flags & kDvpFlagHrefInvert) != 0)
      , pclk_pin_(pclk_pin)
      , vsync_pin_(vsync_pin)
      , href_pin_(href_pin)
      , vsync_owned_(vsync_owned) {
    spinlock_initialize(&spinlock_);
    set_format(buffer_size, buffer_count, packing, flags);
    heap_->add_external_root(&leased_view_);
    for (int i = 0; i < kDvpDataWidth; i++) {
      data_pins_[i] = data_pins[i];
    }
  }

  ~DvpResource() override;

  void* operator new(size_t size, const std::nothrow_t&) noexcept {
    return heap_caps_malloc(size, MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  }

  void operator delete(void* ptr) noexcept {
    heap_caps_free(ptr);
  }

  void operator delete(void* ptr, const std::nothrow_t&) noexcept {
    heap_caps_free(ptr);
  }

  GpioPins& owned_pins() { return owned_pins_; }

  bool receive_event(word* data) override;
  Object* start(Process* process);
  void stop();
  Object* configure(Process* process, size_t buffer_size, int buffer_count, int packing, int flags);
  Object* acquire_frame(Process* process);
  bool release_frame(ByteArray* leased_bytes);
  void neuter_leased_view();
  void neuter_and_unlink_leased_view();
  int64 dropped_frame_count() const;

  static Object* create(DvpResourceGroup* group,
                        Process* process,
                        const int* data_pins,
                        const bool* data_owned,
                        int pclk_pin,
                        bool pclk_owned,
                        int vsync_pin,
                        bool vsync_owned,
                        int href_pin,
                        bool href_owned,
                        size_t buffer_size,
                        int buffer_count,
                        int packing,
                        int flags,
                        DvpResource** out_resource);

 private:
  enum class HwEvent : uint8_t {
    VSYNC = 1,
    EOF_CHUNK = 2,
    STOP = 3,
  };

#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
  enum class SyncState {
    STOPPED,
    WAIT_BUFFER,
    CAPTURING,
  };
#endif

  void signal_from_task(word event);

  int IRAM_ATTR claim_capture_slot_locked();
  void IRAM_ATTR publish_captured_slot_locked(int slot, size_t len, int64 ts_us, bool need_sync, bool validated);
  void IRAM_ATTR abort_capture_slot_locked(int slot, bool count_drop);
  void return_slot_free(int slot, bool count_drop);

  void set_format(size_t buffer_size, int buffer_count, int packing, int flags);
  // The number of bytes that a frame needs in memory.
  size_t frame_slot_size() const;
  bool has_frame_slots() const { return slots_[0].buf != null; }
  Object* allocate_frame_slots(Process* process);
  void free_frame_slots();
  esp_err_t init_hw(const bool* data_owned, bool pclk_owned, bool vsync_owned, bool href_owned);
  void deinit_hw();
  void release_capturing_ready_and_acquiring_locked();

#if defined(CONFIG_IDF_TARGET_ESP32)
  static void IRAM_ATTR vsync_isr(void* arg);
  static void IRAM_ATTR i2s_dma_isr(void* arg);
  static void worker_entry(void* arg);

  void configure_i2s0_peripheral();
  bool allocate_bounce_ring();
  void free_bounce_ring();
  void reset_dma_ring();
  void start_i2s0_capture();
  void stop_i2s0_capture();
  void worker_loop();
  void unpack_chunk(const uint8_t* dma_chunk, size_t dma_bytes, int slot, size_t max_bytes, size_t* written_out);
  void finish_i2s0_frame(int* capturing_slot, size_t* written, bool vsync_boundary);
#elif defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
  static bool IRAM_ATTR gdma_eof_isr(gdma_channel_handle_t dma_chan,
                                      gdma_event_data_t* event_data,
                                      void* user_data);
  static bool IRAM_ATTR gdma_error_isr(gdma_channel_handle_t dma_chan,
                                        gdma_event_data_t* event_data,
                                        void* user_data);
  static void IRAM_ATTR lcdcam_vsync_isr(void* arg);

  void IRAM_ATTR arm_gdma_isr_locked(int slot, bool synchronize);
  void IRAM_ATTR capture_next_frame_locked(bool synchronize);
  void resume_if_waiting_on_slot();
#endif

  Process* process_;
  ObjectHeap* heap_;
  HeapRoot leased_view_;
  size_t tracked_external_bytes_ = 0;
  // The format. Only changes while the port is stopped.
  size_t buffer_size_ = 0;
  size_t raw_bus_size_ = 0;
  int buffer_count_ = 0;
  int byte_stride_ = 1;
  bool byte_swap_ = false;
  bool jpeg_ = false;
  bool grab_latest_ = false;

  const bool pclk_invert_;
  const bool vsync_invert_;
  const bool href_invert_;

  int data_pins_[kDvpDataWidth];
  int pclk_pin_;
  int vsync_pin_;
  int href_pin_;
  const bool vsync_owned_;
  GpioPins owned_pins_;

  mutable spinlock_t spinlock_;
  FrameSlot slots_[kDvpMaxBuffers];
  int ready_queue_[kDvpMaxBuffers] = {};
  int ready_head_ = 0;
  int ready_count_ = 0;
  int capturing_slot_ = -1;
  int acquiring_slot_ = -1;
  int leased_slot_ = -1;
  int last_claimed_ = -1;
  int64 dropped_frames_ = 0;
  word pending_event_ = 0;
  bool running_ = false;
  bool hw_initialized_ = false;

#if defined(CONFIG_IDF_TARGET_ESP32)
  bool i2s_occupied_ = false;
  bool vsync_isr_added_ = false;
  TaskHandle_t worker_task_ = null;
  QueueHandle_t hw_queue_ = null;
  SemaphoreHandle_t ready_sem_ = null;
  SemaphoreHandle_t stopped_sem_ = null;
  intr_handle_t i2s_intr_handle_ = null;
  esp_err_t worker_init_err_ = ESP_OK;

  static constexpr size_t kMaxBounceChunks = 32;
  uint8_t* chunk_bufs_[kMaxBounceChunks] = {};
  lldesc_t* dma_descs_ = null;
  size_t eof_words_ = 0;
  size_t chunk_bytes_ = 0;
  size_t num_chunks_ = 0;
  size_t descs_per_chunk_ = 0;
  size_t chunk_idx_ = 0;
  size_t bus_bytes_seen_ = 0;
  uint8_t swap_carry_ = 0;
  bool has_swap_carry_ = false;
  volatile bool hw_queue_overflow_ = false;
#elif defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
  bool lcdcam_claimed_ = false;
  bool cam_bus_acquired_ = false;
  bool cam_clock_enabled_ = false;
  bool cam_src_clk_enabled_ = false;
  bool pins_routed_ = false;
  bool hal_initted_ = false;
  cam_hal_context_t hal_ = {};
  gdma_channel_handle_t dma_chan_ = null;
  DvpDmaDesc* descs_ = null;
  uint8_t* overflow_buf_ = null;
  size_t overflow_buf_size_ = 0;
  size_t desc_count_ = 0;
  size_t desc_alloc_size_ = 0;
  size_t max_desc_size_ = 0;
  size_t psram_align_ = 64;
  size_t int_align_ = 4;
  intr_handle_t vsync_intr_handle_ = null;
  SyncState sync_state_ = SyncState::STOPPED;
#endif
};

DvpResource::~DvpResource() {
  stop();
  neuter_and_unlink_leased_view();
  deinit_hw();
  free_frame_slots();
#if defined(CONFIG_IDF_TARGET_ESP32)
  if (hw_queue_ != null) {
    vQueueDeleteWithCaps(hw_queue_);
    hw_queue_ = null;
  }
#endif
  QueueHandle_t q = queue();
  if (q != null) {
    vQueueDeleteWithCaps(q);
  }
  owned_pins_.release();
}

void DvpResourceGroup::on_unregister_resource(Resource* resource) {
  auto* dvp = static_cast<DvpResource*>(resource);
  dvp->stop();
  dvp->neuter_and_unlink_leased_view();
}

bool DvpResource::receive_event(word* data) {
  word unused;
  bool more = xQueueReceive(queue(), &unused, 0) == pdTRUE;
  if (more) {
    portENTER_CRITICAL(&spinlock_);
    *data = pending_event_;
    pending_event_ = 0;
    portEXIT_CRITICAL(&spinlock_);
  }
  return more;
}

void DvpResource::neuter_leased_view() {
  if (heap_ == null) return;
  Object* null_obj = heap_->program()->null_object();
  if (*leased_view_ != null_obj) {
    ByteArray* view = ByteArray::cast(*leased_view_);
    if (view->has_external_address()) {
      view->set_external_address(0, &kEmptyFrameSentinel);
    }
    leased_view_ = null_obj;
  }
}

void DvpResource::neuter_and_unlink_leased_view() {
  if (heap_ == null) return;
  neuter_leased_view();
  leased_view_.unlink();
  heap_ = null;
}

void DvpResource::signal_from_task(word event) {
  portENTER_CRITICAL(&spinlock_);
  pending_event_ |= event;
  portEXIT_CRITICAL(&spinlock_);
  word payload = 0;
  xQueueSend(queue(), &payload, 0);
}

int DvpResource::claim_capture_slot_locked() {
  for (int offset = 1; offset <= buffer_count_; offset++) {
    int idx = (last_claimed_ + offset) % buffer_count_;
    if (slots_[idx].state == SlotState::FREE) {
      slots_[idx].state = SlotState::CAPTURING;
      slots_[idx].length = 0;
      slots_[idx].cpu_synced = false;
      slots_[idx].validated = false;
      slots_[idx].compacted = false;
      capturing_slot_ = idx;
      last_claimed_ = idx;
      return idx;
    }
  }
  if (grab_latest_ && ready_count_ > 0) {
    int idx = ready_queue_[ready_head_];
    ready_head_ = (ready_head_ + 1) % kDvpMaxBuffers;
    ready_count_--;
    dropped_frames_++;
    slots_[idx].state = SlotState::CAPTURING;
    slots_[idx].length = 0;
    slots_[idx].cpu_synced = false;
    slots_[idx].validated = false;
    slots_[idx].compacted = false;
    capturing_slot_ = idx;
    last_claimed_ = idx;
    return idx;
  }
  return -1;
}

void DvpResource::publish_captured_slot_locked(int slot,
                                                        size_t len,
                                                        int64 ts_us,
                                                        bool need_sync,
                                                        bool validated) {
  slots_[slot].length = len;
  slots_[slot].timestamp_us = ts_us;
  slots_[slot].cpu_synced = !need_sync;
  slots_[slot].validated = validated;
  slots_[slot].compacted = false;
  slots_[slot].state = SlotState::READY;
  if (capturing_slot_ == slot) capturing_slot_ = -1;
  int tail = (ready_head_ + ready_count_) % kDvpMaxBuffers;
  ready_queue_[tail] = slot;
  ready_count_++;
  pending_event_ |= kDvpFrameReadyState;
}

void DvpResource::abort_capture_slot_locked(int slot, bool count_drop) {
  if (slot >= 0) {
    slots_[slot].state = SlotState::FREE;
    slots_[slot].length = 0;
    if (capturing_slot_ == slot) capturing_slot_ = -1;
  }
  if (count_drop) {
    dropped_frames_++;
  }
}

void DvpResource::return_slot_free(int slot, bool count_drop) {
  portENTER_CRITICAL(&spinlock_);
  if (acquiring_slot_ == slot) acquiring_slot_ = -1;
  if (leased_slot_ == slot) leased_slot_ = -1;
  slots_[slot].state = SlotState::FREE;
  slots_[slot].length = 0;
  slots_[slot].cpu_synced = false;
  slots_[slot].validated = false;
  slots_[slot].compacted = false;
  if (count_drop) dropped_frames_++;
  portEXIT_CRITICAL(&spinlock_);
}

void DvpResource::release_capturing_ready_and_acquiring_locked() {
  if (capturing_slot_ >= 0) {
    slots_[capturing_slot_].state = SlotState::FREE;
    slots_[capturing_slot_].length = 0;
    slots_[capturing_slot_].cpu_synced = false;
    slots_[capturing_slot_].validated = false;
    slots_[capturing_slot_].compacted = false;
    capturing_slot_ = -1;
  }
  if (acquiring_slot_ >= 0) {
    slots_[acquiring_slot_].state = SlotState::FREE;
    slots_[acquiring_slot_].length = 0;
    slots_[acquiring_slot_].cpu_synced = false;
    slots_[acquiring_slot_].validated = false;
    slots_[acquiring_slot_].compacted = false;
    acquiring_slot_ = -1;
  }
  ready_head_ = 0;
  ready_count_ = 0;
  for (int i = 0; i < buffer_count_; i++) {
    if (slots_[i].state == SlotState::READY) {
      slots_[i].state = SlotState::FREE;
      slots_[i].length = 0;
      slots_[i].cpu_synced = false;
      slots_[i].validated = false;
      slots_[i].compacted = false;
    }
  }
  pending_event_ &= ~kDvpFrameReadyState;
}

int64 DvpResource::dropped_frame_count() const {
  portENTER_CRITICAL(&spinlock_);
  int64 value = dropped_frames_;
  portEXIT_CRITICAL(&spinlock_);
  return value;
}

void DvpResource::set_format(size_t buffer_size, int buffer_count, int packing, int flags) {
  buffer_size_ = buffer_size;
  buffer_count_ = buffer_count;
  byte_stride_ = (packing == kDvpPackingEvenBytes || packing == kDvpPackingOddBytes) ? 2 : 1;
  byte_swap_ = packing == kDvpPackingSwapPairs || packing == kDvpPackingOddBytes;
  jpeg_ = (flags & kDvpFlagJpeg) != 0;
  grab_latest_ = (flags & kDvpFlagGrabLatest) != 0;
  raw_bus_size_ = buffer_size * static_cast<size_t>(byte_stride_);
}

size_t DvpResource::frame_slot_size() const {
#if defined(CONFIG_IDF_TARGET_ESP32)
  // The worker task only copies the bytes that are kept.
  return buffer_size_;
#else
  return raw_bus_size_;
#endif
}

Object* DvpResource::configure(Process* process,
                               size_t buffer_size,
                               int buffer_count,
                               int packing,
                               int flags) {
  if (!hw_initialized_) FAIL(ALREADY_CLOSED);
  // A leased frame still uses its buffer.
  if (running_ || leased_slot_ >= 0) FAIL(INVALID_STATE);

  size_t old_slot_size = frame_slot_size();
  int old_buffer_count = buffer_count_;
  set_format(buffer_size, buffer_count, packing, flags);

  if (has_frame_slots()) {
    if (frame_slot_size() == old_slot_size && buffer_count_ == old_buffer_count) return null;
#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
    // Make sure that the DMA doesn't finish a burst into a buffer that was freed.
    gdma_stop(dma_chan_);
    gdma_reset(dma_chan_);
#endif
    // There is often not enough memory for the old and the new buffers, so the
    // old ones must go first. If the allocation fails, then the primitive runs
    // again after a garbage collection. If it still fails, then the port stays
    // without buffers until the next successful call.
    free_frame_slots();
  }
  return allocate_frame_slots(process);
}

void DvpResource::free_frame_slots() {
  last_claimed_ = -1;
  for (int i = 0; i < kDvpMaxBuffers; i++) {
    if (slots_[i].buf != null) {
#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
      if ((slots_[i].compacted ||
           slots_[i].state == SlotState::LEASED ||
           slots_[i].state == SlotState::ACQUIRING) &&
          esp_cache_get_line_size_by_addr(slots_[i].buf) > 0) {
        esp_cache_msync(
            slots_[i].buf,
            slots_[i].alloc_size,
            ESP_CACHE_MSYNC_FLAG_DIR_M2C | ESP_CACHE_MSYNC_FLAG_INVALIDATE);
      }
#endif
      heap_caps_free(slots_[i].buf);
      slots_[i].buf = null;
      slots_[i].alloc_size = 0;
    }
  }
#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
  if (overflow_buf_ != null) {
    heap_caps_free(overflow_buf_);
    overflow_buf_ = null;
    overflow_buf_size_ = 0;
  }
  if (descs_ != null) {
    heap_caps_free(descs_);
    descs_ = null;
  }
#endif
  if (tracked_external_bytes_ > 0) {
    process_->unregister_external_allocation(static_cast<word>(tracked_external_bytes_));
    tracked_external_bytes_ = 0;
  }
}

Object* DvpResource::acquire_frame(Process* process) {
  while (true) {
    int slot = -1;
    uint8_t* buf = null;
    size_t len = 0;
    int64 ts_us = 0;
    bool validated = true;
#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
    size_t alloc_size = 0;
    size_t slot_align = 1;
    bool cpu_synced = true;
    bool compacted = true;
#endif

    portENTER_CRITICAL(&spinlock_);
    if (leased_slot_ != -1) {
      portEXIT_CRITICAL(&spinlock_);
      FAIL(INVALID_STATE);
    }
    if (acquiring_slot_ != -1) {
      // Resume an acquire interrupted by ALLOCATION_FAILED GC retry.
      slot = acquiring_slot_;
    } else if (ready_count_ > 0) {
      slot = ready_queue_[ready_head_];
      ready_head_ = (ready_head_ + 1) % kDvpMaxBuffers;
      ready_count_--;
      slots_[slot].state = SlotState::ACQUIRING;
      acquiring_slot_ = slot;
    }
    if (slot >= 0) {
      buf = slots_[slot].buf;
      len = slots_[slot].length;
      ts_us = slots_[slot].timestamp_us;
      validated = slots_[slot].validated;
#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
      alloc_size = slots_[slot].alloc_size;
      slot_align = slots_[slot].align;
      cpu_synced = slots_[slot].cpu_synced;
      compacted = slots_[slot].compacted;
#endif
    }
    portEXIT_CRITICAL(&spinlock_);

    if (slot < 0) return process->null_object();

#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
    if (!cpu_synced) {
      if (esp_cache_get_line_size_by_addr(buf) > 0) {
        size_t sync_size = align_up(Utils::min(len, alloc_size), slot_align);
        if (sync_size == 0) sync_size = slot_align;
        esp_err_t err = esp_cache_msync(buf, sync_size, ESP_CACHE_MSYNC_FLAG_DIR_M2C);
        if (err != ESP_OK) {
          return_slot_free(slot, true);
#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
          resume_if_waiting_on_slot();
#endif
          return Primitive::os_error(err, process);
        }
      }
      portENTER_CRITICAL(&spinlock_);
      if (acquiring_slot_ == slot) slots_[slot].cpu_synced = true;
      portEXIT_CRITICAL(&spinlock_);
    }

    if (!jpeg_ && byte_stride_ == 2 && !compacted) {
      size_t out_len = len / 2;
      size_t src_offset = byte_swap_ ? 1 : 0;
      for (size_t i = 0; i < out_len; i++) {
        buf[i] = buf[2 * i + src_offset];
      }
      len = out_len;
      portENTER_CRITICAL(&spinlock_);
      if (acquiring_slot_ == slot) {
        slots_[slot].length = len;
        slots_[slot].compacted = true;
      }
      portEXIT_CRITICAL(&spinlock_);
    }
    if (!jpeg_ && byte_stride_ == 1 && byte_swap_ && !compacted) {
      size_t swap_len = len & ~static_cast<size_t>(1);
      size_t i = 0;
      // The buffers are aligned.
      uint32* words = reinterpret_cast<uint32*>(buf);
      for (; i + 3 < swap_len; i += 4) {
        uint32 word = words[i / 4];
        words[i / 4] = ((word & 0x00ff00ff) << 8) | ((word >> 8) & 0x00ff00ff);
      }
      for (; i + 1 < swap_len; i += 2) {
        uint8_t tmp = buf[i];
        buf[i] = buf[i + 1];
        buf[i + 1] = tmp;
      }
      portENTER_CRITICAL(&spinlock_);
      if (acquiring_slot_ == slot) {
        slots_[slot].compacted = true;
      }
      portEXIT_CRITICAL(&spinlock_);
    }
#endif

    if (jpeg_ && !validated) {
      size_t trimmed = validate_and_trim_jpeg(buf, len);
      if (trimmed == 0) {
        return_slot_free(slot, true);
#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
        resume_if_waiting_on_slot();
#endif
        continue;
      }
      len = trimmed;
      portENTER_CRITICAL(&spinlock_);
      if (acquiring_slot_ == slot) {
        slots_[slot].length = trimmed;
        slots_[slot].validated = true;
      }
      portEXIT_CRITICAL(&spinlock_);
    }

    ByteArray* view = process->object_heap()->allocate_external_byte_array(
        static_cast<word>(len),
        buf,
        /*dispose=*/false,
        /*clear_content=*/false);
    if (view == null) FAIL(ALLOCATION_FAILED);

    // Programs compare the time of the frame with `Time.monotonic-us`, which uses
    // a different clock than `esp_timer_get_time`. The two clocks don't run at
    // the same speed, so the difference isn't constant.
    int64 age_us = esp_timer_get_time() - ts_us;
    Object* ts_obj = Primitive::integer(OS::get_system_time() - age_us, process);
    if (Primitive::is_error(ts_obj)) return ts_obj;

    Array* result = process->object_heap()->allocate_array(2, process->null_object());
    if (result == null) FAIL(ALLOCATION_FAILED);

    portENTER_CRITICAL(&spinlock_);
    // State could only have changed if closed/stopped concurrently (impossible while
    // running on VM thread), so re-check defensively.
    if (acquiring_slot_ != slot) {
      portEXIT_CRITICAL(&spinlock_);
      view->set_external_address(0, &kEmptyFrameSentinel);
      return process->null_object();
    }
    acquiring_slot_ = -1;
    leased_slot_ = slot;
    slots_[slot].state = SlotState::LEASED;
    portEXIT_CRITICAL(&spinlock_);

    leased_view_ = view;
    result->at_put(0, view);
    result->at_put(1, ts_obj);
    return result;
  }
}

bool DvpResource::release_frame(ByteArray* leased_bytes) {
  if (heap_ == null || *leased_view_ != leased_bytes) return false;
  neuter_leased_view();

  int slot = -1;
  uint8_t* buf = null;
  size_t alloc_size = 0;

  portENTER_CRITICAL(&spinlock_);
  if (leased_slot_ >= 0) {
    slot = leased_slot_;
    buf = slots_[slot].buf;
    alloc_size = slots_[slot].alloc_size;
  }
  portEXIT_CRITICAL(&spinlock_);

  if (slot < 0) return true;

#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
  if (buf != null && esp_cache_get_line_size_by_addr(buf) > 0) {
    esp_cache_msync(buf, alloc_size, ESP_CACHE_MSYNC_FLAG_DIR_M2C);
  }
#else
  (void)buf;
  (void)alloc_size;
#endif

  return_slot_free(slot, false);
#if defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)
  resume_if_waiting_on_slot();
#endif
  return true;
}

Object* DvpResource::create(DvpResourceGroup* group,
                            Process* process,
                            const int* data_pins,
                            const bool* data_owned,
                            int pclk_pin,
                            bool pclk_owned,
                            int vsync_pin,
                            bool vsync_owned,
                            int href_pin,
                            bool href_owned,
                            size_t buffer_size,
                            int buffer_count,
                            int packing,
                            int flags,
                            DvpResource** out_resource) {
  QueueHandle_t event_queue = xQueueCreateWithCaps(
      2, sizeof(word), MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  if (event_queue == null) FAIL(MALLOC_FAILED);

  auto* resource = _new DvpResource(
      group,
      event_queue,
      buffer_size,
      buffer_count,
      packing,
      flags,
      data_pins,
      pclk_pin,
      vsync_pin,
      href_pin,
      vsync_owned);
  if (resource == null) {
    vQueueDeleteWithCaps(event_queue);
    FAIL(MALLOC_FAILED);
  }

  struct ResourceCleanup {
    DvpResource** ptr;
    ~ResourceCleanup() {
      if (*ptr != null) delete *ptr;
    }
  } cleanup { &resource };

#if defined(CONFIG_IDF_TARGET_ESP32)
  resource->hw_queue_ = xQueueCreateWithCaps(
      64, sizeof(uint8_t), MALLOC_CAP_INTERNAL | MALLOC_CAP_8BIT);
  if (resource->hw_queue_ == null) FAIL(MALLOC_FAILED);
#endif

  esp_err_t err = resource->init_hw(data_owned, pclk_owned, vsync_owned, href_owned);
  if (err != ESP_OK) {
    if (err == ESP_ERR_NOT_FOUND || err == ESP_ERR_INVALID_STATE) {
      FAIL(ALREADY_IN_USE);
    }
    return Primitive::os_error(err, process);
  }

  Object* alloc_err = resource->allocate_frame_slots(process);
  if (alloc_err != null) return alloc_err;

  *out_resource = resource;
  resource = null;
  return null;
}

#if defined(CONFIG_IDF_TARGET_ESP32)

Object* DvpResource::allocate_frame_slots(Process* process) {
  if (buffer_size_ > static_cast<size_t>(INT_MAX / buffer_count_)) FAIL(OUT_OF_RANGE);
  size_t total_bytes = buffer_size_ * static_cast<size_t>(buffer_count_);
  if (!process->should_allow_external_allocation(static_cast<word>(total_bytes))) {
    FAIL(ALLOCATION_FAILED);
  }
  for (int i = 0; i < buffer_count_; i++) {
    uint8_t* ptr = static_cast<uint8_t*>(
        heap_caps_malloc(buffer_size_, MALLOC_CAP_SPIRAM | MALLOC_CAP_8BIT));
    if (ptr == null) {
      ptr = static_cast<uint8_t*>(
          heap_caps_malloc(buffer_size_, MALLOC_CAP_8BIT));
    }
    if (ptr == null) {
      free_frame_slots();
      FAIL(MALLOC_FAILED);
    }
    slots_[i].buf = ptr;
    slots_[i].alloc_size = buffer_size_;
    slots_[i].align = 1;
    slots_[i].state = SlotState::FREE;
  }
  tracked_external_bytes_ = total_bytes;
  process_->register_external_allocation(static_cast<word>(tracked_external_bytes_));
  return null;
}

void DvpResource::configure_i2s0_peripheral() {
  I2S0.conf.rx_reset = 1;
  I2S0.conf.rx_reset = 0;
  I2S0.conf.rx_fifo_reset = 1;
  I2S0.conf.rx_fifo_reset = 0;
  I2S0.lc_conf.in_rst = 1;
  I2S0.lc_conf.in_rst = 0;
  I2S0.lc_conf.ahbm_fifo_rst = 1;
  I2S0.lc_conf.ahbm_fifo_rst = 0;
  I2S0.lc_conf.ahbm_rst = 1;
  I2S0.lc_conf.ahbm_rst = 0;
  I2S0.lc_conf.check_owner = 1;

  I2S0.conf.rx_slave_mod = 1;
  I2S0.conf.rx_right_first = 0;
  I2S0.conf.rx_msb_right = 0;
  I2S0.conf.rx_msb_shift = 0;
  I2S0.conf.rx_mono = 0;
  I2S0.conf.rx_short_sync = 0;

  I2S0.conf2.lcd_en = 1;
  I2S0.conf2.camera_en = 1;

  I2S0.clkm_conf.clkm_div_a = 0;
  I2S0.clkm_conf.clkm_div_b = 0;
  I2S0.clkm_conf.clkm_div_num = 2;
  I2S0.clkm_conf.clk_en = 1;

  I2S0.fifo_conf.dscr_en = 1;
  I2S0.fifo_conf.rx_fifo_mod = 3;  // SM_0A00_0B00: 0x00_s[k]_0x00_0x00 (1 DMA word per PCLK).
  I2S0.fifo_conf.rx_fifo_mod_force_en = 1;

  I2S0.conf_chan.rx_chan_mod = 1;
  I2S0.sample_rate_conf.rx_bits_mod = 0;
  I2S0.timing.val = 0;
  I2S0.timing.rx_dsync_sw = 1;
}

esp_err_t DvpResource::init_hw(const bool* data_owned,
                               bool pclk_owned,
                               bool vsync_owned,
                               bool href_owned) {
  esp_err_t err = i2s_platform_acquire_occupation(I2S_CTLR_HP, 0, "toit_dvp");
  if (err != ESP_OK) return err;
  i2s_occupied_ = true;

  for (int i = 0; i < kDvpDataWidth; i++) {
    if (data_owned[i]) configure_owned_input_pin(data_pins_[i]);
    esp_rom_gpio_connect_in_signal(data_pins_[i], I2S0I_DATA_IN0_IDX + i, false);
  }
  for (int i = kDvpDataWidth; i < 16; i++) {
    esp_rom_gpio_connect_in_signal(GPIO_MATRIX_CONST_ZERO_INPUT, I2S0I_DATA_IN0_IDX + i, false);
  }
  if (pclk_owned) configure_owned_input_pin(pclk_pin_);
  if (vsync_owned) configure_owned_input_pin(vsync_pin_);
  if (href_owned) configure_owned_input_pin(href_pin_);

  esp_rom_gpio_connect_in_signal(pclk_pin_, I2S0I_WS_IN_IDX, pclk_invert_);
  esp_rom_gpio_connect_in_signal(vsync_pin_, I2S0I_V_SYNC_IDX, vsync_invert_);
  esp_rom_gpio_connect_in_signal(href_pin_, I2S0I_H_SYNC_IDX, href_invert_);
  esp_rom_gpio_connect_in_signal(GPIO_MATRIX_CONST_ONE_INPUT, I2S0I_H_ENABLE_IDX, false);

  configure_i2s0_peripheral();

  gpio_num_t vsync_gpio = static_cast<gpio_num_t>(vsync_pin_);
  gpio_intr_disable(vsync_gpio);
  err = gpio_set_intr_type(vsync_gpio, GPIO_INTR_DISABLE);
  if (err != ESP_OK) return err;

  struct VsSyncIsrInstallCtx {
    DvpResource* self;
    esp_err_t err;
  } ctx { this, ESP_OK };
  SystemEventSource::instance()->run([&ctx]() -> void {
    gpio_num_t gpio = static_cast<gpio_num_t>(ctx.self->vsync_pin_);
    ctx.err = gpio_isr_handler_add(gpio, vsync_isr, ctx.self);
    if (ctx.err == ESP_OK) {
      ctx.self->vsync_isr_added_ = true;
      gpio_intr_disable(gpio);
    }
  });
  if (ctx.err != ESP_OK) return ctx.err;

  hw_initialized_ = true;
  return ESP_OK;
}

void DvpResource::deinit_hw() {
  if (!hw_initialized_ && !i2s_occupied_ && !vsync_isr_added_) return;

  if (vsync_isr_added_) {
    if (vsync_owned_) {
      SystemEventSource::instance()->run([this]() -> void {
        gpio_num_t vsync_gpio = static_cast<gpio_num_t>(vsync_pin_);
        gpio_intr_disable(vsync_gpio);
        gpio_set_intr_type(vsync_gpio, GPIO_INTR_DISABLE);
        gpio_isr_handler_remove(vsync_gpio);
      });
    } else {
      gpio_restore_pin_isr_handler(vsync_pin_);
    }
    vsync_isr_added_ = false;
  }

  for (int i = 0; i < 16; i++) {
    esp_rom_gpio_connect_in_signal(GPIO_MATRIX_CONST_ZERO_INPUT, I2S0I_DATA_IN0_IDX + i, false);
  }
  esp_rom_gpio_connect_in_signal(GPIO_MATRIX_CONST_ZERO_INPUT, I2S0I_WS_IN_IDX, false);
  esp_rom_gpio_connect_in_signal(GPIO_MATRIX_CONST_ZERO_INPUT, I2S0I_V_SYNC_IDX, false);
  esp_rom_gpio_connect_in_signal(GPIO_MATRIX_CONST_ZERO_INPUT, I2S0I_H_SYNC_IDX, false);
  esp_rom_gpio_connect_in_signal(GPIO_MATRIX_CONST_ZERO_INPUT, I2S0I_H_ENABLE_IDX, false);

  if (i2s_occupied_) {
    i2s_platform_release_occupation(I2S_CTLR_HP, 0);
    i2s_occupied_ = false;
  }
  hw_initialized_ = false;
}

void DvpResource::vsync_isr(void* arg) {
  auto* self = static_cast<DvpResource*>(arg);
  if (!self->running_) return;
  int level = gpio_ll_get_level(&GPIO, static_cast<uint32_t>(self->vsync_pin_));
  int blank_level = self->vsync_invert_ ? 1 : 0;
  if (level != blank_level) return;

  BaseType_t higher_priority_woken = pdFALSE;
  uint8_t ev = static_cast<uint8_t>(HwEvent::VSYNC);
  if (xQueueSendFromISR(self->hw_queue_, &ev, &higher_priority_woken) != pdTRUE) {
    __atomic_store_n(&self->hw_queue_overflow_, true, __ATOMIC_RELEASE);
  }
  if (higher_priority_woken == pdTRUE) portYIELD_FROM_ISR();
}

void DvpResource::i2s_dma_isr(void* arg) {
  auto* self = static_cast<DvpResource*>(arg);
  typeof(I2S0.int_st) status;
  status.val = I2S0.int_st.val;
  if (status.val == 0) return;
  I2S0.int_clr.val = status.val;

  if (status.in_suc_eof) {
    BaseType_t higher_priority_woken = pdFALSE;
    uint8_t ev = static_cast<uint8_t>(HwEvent::EOF_CHUNK);
    if (xQueueSendFromISR(self->hw_queue_, &ev, &higher_priority_woken) != pdTRUE) {
      __atomic_store_n(&self->hw_queue_overflow_, true, __ATOMIC_RELEASE);
    }
    if (higher_priority_woken == pdTRUE) portYIELD_FROM_ISR();
  }
}

bool DvpResource::allocate_bounce_ring() {
  if (jpeg_) {
    eof_words_ = 1024;
    chunk_bytes_ = 4096;
    num_chunks_ = 8;
    descs_per_chunk_ = 2;
  } else {
    eof_words_ = 512;
    chunk_bytes_ = 2048;
    descs_per_chunk_ = 1;
    num_chunks_ = 16;
  }

  for (size_t i = 0; i < num_chunks_; i++) {
    chunk_bufs_[i] = static_cast<uint8_t*>(
        heap_caps_calloc(1, chunk_bytes_, MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA | MALLOC_CAP_8BIT));
    if (chunk_bufs_[i] == null) {
      free_bounce_ring();
      return false;
    }
  }

  size_t total_descs = num_chunks_ * descs_per_chunk_;
  dma_descs_ = static_cast<lldesc_t*>(
      heap_caps_calloc(total_descs, sizeof(lldesc_t), MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA | MALLOC_CAP_8BIT));
  if (dma_descs_ == null) {
    free_bounce_ring();
    return false;
  }

  size_t desc_bytes = chunk_bytes_ / descs_per_chunk_;
  for (size_t c = 0; c < num_chunks_; c++) {
    for (size_t sub = 0; sub < descs_per_chunk_; sub++) {
      size_t idx = c * descs_per_chunk_ + sub;
      size_t next_idx = (idx + 1) % total_descs;
      dma_descs_[idx].size = desc_bytes;
      dma_descs_[idx].length = 0;
      dma_descs_[idx].offset = 0;
      dma_descs_[idx].sosf = 0;
      dma_descs_[idx].eof = 0;
      dma_descs_[idx].owner = 1;
      dma_descs_[idx].buf = chunk_bufs_[c] + sub * desc_bytes;
      dma_descs_[idx].qe.stqe_next = &dma_descs_[next_idx];
    }
  }
  return true;
}

void DvpResource::free_bounce_ring() {
  if (dma_descs_ != null) {
    heap_caps_free(dma_descs_);
    dma_descs_ = null;
  }
  for (size_t i = 0; i < kMaxBounceChunks; i++) {
    if (chunk_bufs_[i] != null) {
      heap_caps_free(chunk_bufs_[i]);
      chunk_bufs_[i] = null;
    }
  }
}

void DvpResource::reset_dma_ring() {
  size_t total_descs = num_chunks_ * descs_per_chunk_;
  for (size_t i = 0; i < total_descs; i++) {
    dma_descs_[i].length = 0;
    dma_descs_[i].eof = 0;
    dma_descs_[i].owner = 1;
  }
  for (size_t i = 0; i < num_chunks_; i++) {
    memset(chunk_bufs_[i], 0xff, chunk_bytes_);
  }
  chunk_idx_ = 0;
  bus_bytes_seen_ = 0;
  has_swap_carry_ = false;
  swap_carry_ = 0;
}

void DvpResource::start_i2s0_capture() {
  __atomic_store_n(&hw_queue_overflow_, false, __ATOMIC_RELEASE);
  reset_dma_ring();
  I2S0.conf.rx_start = 0;
  I2S0.int_ena.in_suc_eof = 0;
  I2S0.int_clr.val = 0xffffffff;
  I2S0.conf.rx_reset = 1;
  I2S0.conf.rx_reset = 0;
  I2S0.conf.rx_fifo_reset = 1;
  I2S0.conf.rx_fifo_reset = 0;
  I2S0.lc_conf.in_rst = 1;
  I2S0.lc_conf.in_rst = 0;
  I2S0.lc_conf.ahbm_fifo_rst = 1;
  I2S0.lc_conf.ahbm_fifo_rst = 0;
  I2S0.lc_conf.ahbm_rst = 1;
  I2S0.lc_conf.ahbm_rst = 0;
  I2S0.lc_conf.check_owner = 1;

  I2S0.rx_eof_num = static_cast<uint32_t>(eof_words_);
  I2S0.in_link.addr = reinterpret_cast<uint32_t>(&dma_descs_[0]) & 0xfffff;
  I2S0.int_clr.in_suc_eof = 1;
  I2S0.int_ena.in_suc_eof = 1;
  I2S0.in_link.start = 1;
  I2S0.conf.rx_start = 1;
}

void DvpResource::stop_i2s0_capture() {
  I2S0.conf.rx_start = 0;
  I2S0.int_ena.in_suc_eof = 0;
  I2S0.int_clr.in_suc_eof = 1;
  I2S0.in_link.stop = 1;
}

void DvpResource::unpack_chunk(const uint8_t* dma_chunk,
                               size_t sample_words,
                               int slot,
                               size_t max_bytes,
                               size_t* written_out) {
  if (sample_words == 0) return;
  uint8_t* dst = slots_[slot].buf + *written_out;
  size_t out = 0;

  if (jpeg_ || (byte_stride_ == 1 && !byte_swap_)) {
    size_t n = Utils::min(sample_words, max_bytes);
    for (size_t i = 0; i < n; i++) {
      dst[i] = dma_chunk[4 * i + 2];
    }
    out = n;
    bus_bytes_seen_ += sample_words;
  } else if (byte_stride_ == 2) {
    size_t target_parity = byte_swap_ ? 1 : 0;
    for (size_t i = 0; i < sample_words; i++) {
      if ((bus_bytes_seen_ & 1) == target_parity && out < max_bytes) {
        dst[out++] = dma_chunk[4 * i + 2];
      }
      bus_bytes_seen_++;
    }
  } else {
    // byte_stride_ == 1 && byte_swap_
    size_t i = 0;
    if (has_swap_carry_ && max_bytes >= 2 && sample_words >= 1) {
      dst[0] = dma_chunk[2];
      dst[1] = swap_carry_;
      out = 2;
      i = 1;
      has_swap_carry_ = false;
    }
    while (i + 1 < sample_words && out + 1 < max_bytes) {
      dst[out] = dma_chunk[4 * (i + 1) + 2];
      dst[out + 1] = dma_chunk[4 * i + 2];
      out += 2;
      i += 2;
    }
    if (i < sample_words && out < max_bytes && (max_bytes - out) >= 2) {
      swap_carry_ = dma_chunk[4 * i + 2];
      has_swap_carry_ = true;
    } else if (i < sample_words && out < max_bytes) {
      dst[out++] = dma_chunk[4 * i + 2];
    }
    bus_bytes_seen_ += sample_words;
  }
  *written_out += out;
}

void DvpResource::finish_i2s0_frame(int* capturing_slot,
                                    size_t* written,
                                    bool vsync_boundary) {
  int slot = *capturing_slot;
  if (slot < 0) return;

  bool dma_overrun = (I2S0.int_raw.in_dscr_empty != 0) || (I2S0.int_raw.in_dscr_err != 0);
  I2S0.int_clr.in_dscr_empty = 1;
  I2S0.int_clr.in_dscr_err = 1;

  stop_i2s0_capture();
  int64 ts_us = esp_timer_get_time();

  if (vsync_boundary) {
    // Drain any EOF chunks queued before/around VSYNC first so chunk_idx_ points
    // to the first unqueued or partial trailing chunk.
    uint8_t next_raw;
    size_t chunk_out = eof_words_ / static_cast<size_t>(jpeg_ ? 1 : byte_stride_);
    while (xQueuePeek(hw_queue_, &next_raw, 0) == pdTRUE &&
           static_cast<HwEvent>(next_raw) == HwEvent::EOF_CHUNK) {
      xQueueReceive(hw_queue_, &next_raw, 0);
      size_t chunk_no = chunk_idx_ % num_chunks_;
      if (*written + chunk_out > buffer_size_ ||
          (!jpeg_ && bus_bytes_seen_ + eof_words_ > raw_bus_size_)) {
        *written = buffer_size_ + 1;  // Mark overflow.
        bus_bytes_seen_ += eof_words_;
      } else if (*written < buffer_size_ || (!jpeg_ && byte_stride_ == 2)) {
        size_t avail = buffer_size_ - *written;
        unpack_chunk(chunk_bufs_[chunk_no], eof_words_, slot, avail, written);
      } else {
        bus_bytes_seen_ += eof_words_;
      }
      memset(chunk_bufs_[chunk_no], 0xff, chunk_bytes_);
      for (size_t sub = 0; sub < descs_per_chunk_; sub++) {
        size_t d = chunk_no * descs_per_chunk_ + sub;
        dma_descs_[d].length = 0;
        dma_descs_[d].eof = 0;
        dma_descs_[d].owner = 1;
      }
      chunk_idx_++;
    }

    // Drain any unqueued full or partial trailing chunks written before VSYNC.
    for (size_t guard = 0; guard < num_chunks_; guard++) {
      size_t chunk_no = chunk_idx_ % num_chunks_;
      const uint32_t* words = reinterpret_cast<const uint32_t*>(chunk_bufs_[chunk_no]);
      size_t dma_words = 0;
      while (dma_words < eof_words_ && (words[dma_words] & 0xff00ff00u) == 0) {
        dma_words++;
      }
      if (dma_words == 0) break;

      if (*written > buffer_size_ ||
          (jpeg_ && *written + dma_words > buffer_size_) ||
          (!jpeg_ && bus_bytes_seen_ + dma_words > raw_bus_size_)) {
        *written = buffer_size_ + 1;
        bus_bytes_seen_ += dma_words;
      } else if (*written < buffer_size_ || (!jpeg_ && byte_stride_ == 2)) {
        size_t avail = buffer_size_ - *written;
        unpack_chunk(chunk_bufs_[chunk_no], dma_words, slot, avail, written);
      } else {
        bus_bytes_seen_ += dma_words;
      }

      if (dma_words < eof_words_) break;

      memset(chunk_bufs_[chunk_no], 0xff, chunk_bytes_);
      for (size_t sub = 0; sub < descs_per_chunk_; sub++) {
        size_t d = chunk_no * descs_per_chunk_ + sub;
        dma_descs_[d].length = 0;
        dma_descs_[d].eof = 0;
        dma_descs_[d].owner = 1;
      }
      chunk_idx_++;
    }
  }

  bool ok = false;
  size_t final_len = *written;
  if (jpeg_) {
    if (final_len <= buffer_size_) {
      final_len = validate_and_trim_jpeg(slots_[slot].buf, final_len);
      ok = final_len > 0;
    }
  } else {
    ok = (final_len == buffer_size_ && bus_bytes_seen_ == raw_bus_size_);
  }
  bool queue_overflow = __atomic_exchange_n(&hw_queue_overflow_, false, __ATOMIC_ACQ_REL);
  if (dma_overrun || queue_overflow) ok = false;

  portENTER_CRITICAL(&spinlock_);
  if (ok) {
    publish_captured_slot_locked(slot, final_len, ts_us, /*need_sync=*/false, /*validated=*/true);
  } else {
    abort_capture_slot_locked(slot, true);
  }
  portEXIT_CRITICAL(&spinlock_);

  if (ok) signal_from_task(kDvpFrameReadyState);

  *capturing_slot = -1;
  *written = 0;
}

void DvpResource::worker_entry(void* arg) {
  auto* self = static_cast<DvpResource*>(arg);
  self->worker_loop();
}

void DvpResource::worker_loop() {
  esp_err_t err = esp_intr_alloc(
      ETS_I2S0_INTR_SOURCE,
      ESP_INTR_FLAG_LOWMED | ESP_INTR_FLAG_IRAM,
      i2s_dma_isr,
      this,
      &i2s_intr_handle_);
  worker_init_err_ = err;
  if (err == ESP_OK) {
    portENTER_CRITICAL(&spinlock_);
    running_ = true;
    portEXIT_CRITICAL(&spinlock_);
    gpio_num_t vsync_gpio = static_cast<gpio_num_t>(vsync_pin_);
    gpio_set_intr_type(
        vsync_gpio, vsync_invert_ ? GPIO_INTR_POSEDGE : GPIO_INTR_NEGEDGE);
    gpio_intr_enable(vsync_gpio);
  }
  xSemaphoreGive(ready_sem_);
  if (err != ESP_OK) {
#ifdef CONFIG_FREERTOS_UNICORE
    // Self-deletion leaves the task's stack allocated until the idle task runs.
    // On a single core the caller runs next, so let it delete this task and
    // reclaim the stack immediately.
    while (true) vTaskSuspend(null);
#else
    vTaskDelete(null);
    return;
#endif
  }

  int active_slot = -1;
  size_t written = 0;
  bool stopping = false;

  while (!stopping) {
    uint8_t ev_raw = 0;
    if (xQueueReceive(hw_queue_, &ev_raw, portMAX_DELAY) != pdTRUE) continue;
    HwEvent ev = static_cast<HwEvent>(ev_raw);

    switch (ev) {
      case HwEvent::STOP: {
        gpio_num_t vsync_gpio = static_cast<gpio_num_t>(vsync_pin_);
        gpio_intr_disable(vsync_gpio);
        gpio_set_intr_type(vsync_gpio, GPIO_INTR_DISABLE);
        stop_i2s0_capture();
        if (active_slot >= 0) {
          portENTER_CRITICAL(&spinlock_);
          abort_capture_slot_locked(active_slot, false);
          portEXIT_CRITICAL(&spinlock_);
          active_slot = -1;
          written = 0;
        }
        stopping = true;
        break;
      }

      case HwEvent::EOF_CHUNK: {
        if (active_slot < 0) continue;
        size_t chunk_no = chunk_idx_ % num_chunks_;
        size_t chunk_samples = eof_words_;
        size_t expected_bytes = chunk_samples / static_cast<size_t>(jpeg_ ? 1 : byte_stride_);
        if (!jpeg_ && (written + expected_bytes > buffer_size_ ||
                       bus_bytes_seen_ + chunk_samples > raw_bus_size_)) {
          stop_i2s0_capture();
          portENTER_CRITICAL(&spinlock_);
          abort_capture_slot_locked(active_slot, true);
          portEXIT_CRITICAL(&spinlock_);
          active_slot = -1;
          written = 0;
          break;
        }
        if (jpeg_) {
          if (written + chunk_samples > buffer_size_) {
            written = buffer_size_ + 1;
            bus_bytes_seen_ += chunk_samples;
          } else {
            unpack_chunk(chunk_bufs_[chunk_no], chunk_samples, active_slot, buffer_size_ - written, &written);
          }
        } else {
          unpack_chunk(chunk_bufs_[chunk_no], chunk_samples, active_slot, buffer_size_ - written, &written);
        }
        memset(chunk_bufs_[chunk_no], 0xff, chunk_bytes_);
        for (size_t sub = 0; sub < descs_per_chunk_; sub++) {
          size_t d = chunk_no * descs_per_chunk_ + sub;
          dma_descs_[d].length = 0;
          dma_descs_[d].eof = 0;
          dma_descs_[d].owner = 1;
        }
        chunk_idx_++;
        break;
      }

      case HwEvent::VSYNC: {
        if (active_slot >= 0) {
          finish_i2s0_frame(&active_slot, &written, true);
        }
        portENTER_CRITICAL(&spinlock_);
        active_slot = claim_capture_slot_locked();
        if (active_slot < 0) dropped_frames_++;
        portEXIT_CRITICAL(&spinlock_);
        if (active_slot >= 0) {
          written = 0;
          start_i2s0_capture();
        }
        break;
      }
    }
  }

  esp_intr_free(i2s_intr_handle_);
  i2s_intr_handle_ = null;
  xSemaphoreGive(stopped_sem_);
#ifdef CONFIG_FREERTOS_UNICORE
  // Self-deletion leaves the task's stack allocated until the idle task runs.
  // On a single core the caller runs next, so let it delete this task and
  // reclaim the stack immediately.
  while (true) vTaskSuspend(null);
#else
  vTaskDelete(null);
#endif
}

Object* DvpResource::start(Process* process) {
  if (!hw_initialized_) FAIL(ALREADY_CLOSED);
  if (running_) return null;
  // The last call to `configure` failed.
  if (!has_frame_slots()) FAIL(INVALID_STATE);

  if (!allocate_bounce_ring()) FAIL(MALLOC_FAILED);

  if (hw_queue_ == null) FAIL(ALREADY_CLOSED);
  xQueueReset(hw_queue_);
  ready_sem_ = xSemaphoreCreateBinary();
  stopped_sem_ = xSemaphoreCreateBinary();
  if (ready_sem_ == null || stopped_sem_ == null) {
    stop();
    FAIL(MALLOC_FAILED);
  }

  portENTER_CRITICAL(&spinlock_);
  pending_event_ &= ~kDvpFrameReadyState;
  portEXIT_CRITICAL(&spinlock_);

  worker_init_err_ = ESP_OK;
  BaseType_t core = tskNO_AFFINITY;
#if !defined(CONFIG_FREERTOS_UNICORE)
  core = (portNUM_PROCESSORS > 1) ? 1 : tskNO_AFFINITY;
#endif
  BaseType_t ok = xTaskCreatePinnedToCore(
      worker_entry,
      "dvp_worker",
      3072,
      this,
      configMAX_PRIORITIES - 2,
      &worker_task_,
      core);
  if (ok != pdPASS) {
    worker_task_ = null;
    stop();
    FAIL(MALLOC_FAILED);
  }

  xSemaphoreTake(ready_sem_, portMAX_DELAY);
  if (worker_init_err_ != ESP_OK) {
    esp_err_t err = worker_init_err_;
#ifdef CONFIG_FREERTOS_UNICORE
    // The worker has signaled and suspended itself; see worker_loop().
    vTaskDelete(worker_task_);
#endif
    worker_task_ = null;
    stop();
    return Primitive::os_error(err, process);
  }

  return null;
}

void DvpResource::stop() {
  portENTER_CRITICAL(&spinlock_);
  running_ = false;
  portEXIT_CRITICAL(&spinlock_);

  if (worker_task_ != null) {
    uint8_t stop_ev = static_cast<uint8_t>(HwEvent::STOP);
    // Guarantee delivery even if hw_queue_ is full of unread VSYNC/EOF events.
    if (xQueueSend(hw_queue_, &stop_ev, 0) != pdTRUE) {
      xQueueReset(hw_queue_);
      xQueueSend(hw_queue_, &stop_ev, portMAX_DELAY);
    }
    xSemaphoreTake(stopped_sem_, portMAX_DELAY);
#ifdef CONFIG_FREERTOS_UNICORE
    // The worker has signaled and suspended itself; see worker_loop().
    vTaskDelete(worker_task_);
#endif
    worker_task_ = null;
  }

  portENTER_CRITICAL(&spinlock_);
  running_ = false;
  release_capturing_ready_and_acquiring_locked();
  portEXIT_CRITICAL(&spinlock_);

  if (hw_queue_ != null) {
    xQueueReset(hw_queue_);
  }
  if (ready_sem_ != null) {
    vSemaphoreDelete(ready_sem_);
    ready_sem_ = null;
  }
  if (stopped_sem_ != null) {
    vSemaphoreDelete(stopped_sem_);
    stopped_sem_ = null;
  }
  free_bounce_ring();

  if (queue() != null) {
    signal_from_task(kDvpStoppedState);
  }
}

#elif defined(CONFIG_SOC_LCDCAM_CAM_SUPPORTED)

Object* DvpResource::allocate_frame_slots(Process* process) {
  size_t psram_cache_align = 64;
  esp_cache_get_alignment(MALLOC_CAP_SPIRAM | MALLOC_CAP_DMA, &psram_cache_align);
  psram_align_ = Utils::max(Utils::max(psram_align_, psram_cache_align), static_cast<size_t>(64));

  size_t int_cache_align = 4;
#if SOC_CACHE_INTERNAL_MEM_VIA_L1CACHE
  esp_cache_get_alignment(MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA, &int_cache_align);
#endif
  int_align_ = Utils::max(Utils::max(int_align_, int_cache_align), static_cast<size_t>(4));

  size_t max_slot_bytes = align_up(raw_bus_size_, psram_align_);
  if (max_slot_bytes > static_cast<size_t>(INT_MAX / buffer_count_)) FAIL(OUT_OF_RANGE);
  size_t estimated_total = max_slot_bytes * static_cast<size_t>(buffer_count_);
  if (!process->should_allow_external_allocation(static_cast<word>(estimated_total))) {
    FAIL(ALLOCATION_FAILED);
  }

  size_t allocated_bytes = 0;
  for (int i = 0; i < buffer_count_; i++) {
    size_t align = psram_align_;
    size_t alloc_size = align_up(raw_bus_size_, align);
    uint8_t* ptr = static_cast<uint8_t*>(
        heap_caps_aligned_alloc(align, alloc_size, MALLOC_CAP_SPIRAM | MALLOC_CAP_DMA | MALLOC_CAP_8BIT));
    if (ptr == null) {
      align = int_align_;
      alloc_size = align_up(raw_bus_size_, align);
      ptr = static_cast<uint8_t*>(
          heap_caps_aligned_alloc(align, alloc_size, MALLOC_CAP_INTERNAL | MALLOC_CAP_DMA | MALLOC_CAP_8BIT));
    }
    if (ptr == null) {
      free_frame_slots();
      FAIL(MALLOC_FAILED);
    }
    if (esp_cache_get_line_size_by_addr(ptr) > 0) {
      esp_err_t sync_err = esp_cache_msync(ptr, alloc_size, ESP_CACHE_MSYNC_FLAG_DIR_M2C);
      if (sync_err != ESP_OK) {
        heap_caps_free(ptr);
        free_frame_slots();
        return Primitive::os_error(sync_err, process);
      }
    }
    slots_[i].buf = ptr;
    slots_[i].alloc_size = alloc_size;
    slots_[i].align = align;
    slots_[i].state = SlotState::FREE;
    allocated_bytes += alloc_size;
  }

  // Allocate a cache-aligned slack/overflow buffer appended as a trailing DMA
  // descriptor so exact-sized raw frames do not trigger on_descr_empty before
  // VSYNC EOF arrives, while genuine overruns spill into it and are rejected.
  overflow_buf_size_ = Utils::max(int_align_, static_cast<size_t>(64));
  overflow_buf_ = static_cast<uint8_t*>(
      heap_caps_aligned_alloc(overflow_buf_size_, overflow_buf_size_, DVP_GDMA_DESC_CAPS));
  if (overflow_buf_ == null) {
    free_frame_slots();
    FAIL(MALLOC_FAILED);
  }
  if (esp_cache_get_line_size_by_addr(overflow_buf_) > 0) {
    esp_err_t sync_err = esp_cache_msync(overflow_buf_, overflow_buf_size_, ESP_CACHE_MSYNC_FLAG_DIR_M2C);
    if (sync_err != ESP_OK) {
      free_frame_slots();
      return Primitive::os_error(sync_err, process);
    }
  }

  // Allocate GDMA descriptor array large enough for the maximum slot size + 1 slack descriptor.
  size_t min_align = Utils::min(psram_align_, int_align_);
  max_desc_size_ = align_down(DMA_DESCRIPTOR_BUFFER_MAX_SIZE_4B_ALIGNED, psram_align_);
  if (max_desc_size_ < min_align) max_desc_size_ = DMA_DESCRIPTOR_BUFFER_MAX_SIZE_4B_ALIGNED;
  desc_count_ = dma_desc_get_required_num(max_slot_bytes, max_desc_size_) + 1;
  size_t desc_align = alignof(DvpDmaDesc);
  esp_cache_get_alignment(DVP_GDMA_DESC_CAPS, &desc_align);
  desc_align = Utils::max(desc_align, alignof(DvpDmaDesc));
  desc_alloc_size_ = align_up(desc_count_ * sizeof(DvpDmaDesc), desc_align);
  descs_ = static_cast<DvpDmaDesc*>(
      heap_caps_aligned_alloc(desc_align, desc_alloc_size_, DVP_GDMA_DESC_CAPS));
  if (descs_ == null) {
    free_frame_slots();
    FAIL(MALLOC_FAILED);
  }
  memset(descs_, 0, desc_alloc_size_);
  tracked_external_bytes_ = allocated_bytes;
  process_->register_external_allocation(static_cast<word>(tracked_external_bytes_));
  return null;
}

esp_err_t DvpResource::init_hw(const bool* data_owned,
                               bool pclk_owned,
                               bool vsync_owned,
                               bool href_owned) {
  if (!claim_lcdcam_controller()) return ESP_ERR_NOT_FOUND;
  lcdcam_claimed_ = true;

  PERIPH_RCC_ACQUIRE_ATOMIC(cam_periph_signals.buses[0].module, ref_count) {
    if (ref_count == 0) {
      cam_ll_enable_bus_clock(0, true);
      cam_ll_reset_register(0);
    }
  }
  cam_bus_acquired_ = true;

  esp_err_t err = esp_clk_tree_enable_src(static_cast<soc_module_clk_t>(CAM_CLK_SRC_DEFAULT), true);
  if (err != ESP_OK) return err;
  cam_src_clk_enabled_ = true;

  uint32_t src_clk_hz = 0;
  err = esp_clk_tree_src_get_freq_hz(
      static_cast<soc_module_clk_t>(CAM_CLK_SRC_DEFAULT),
      ESP_CLK_TREE_SRC_FREQ_PRECISION_CACHED,
      &src_clk_hz);
  if (err != ESP_OK) return err;

  uint32_t div_num = src_clk_hz / 40000000;
  if (div_num < 2) div_num = 2;
  if (div_num >= CAM_LL_CLK_FRAC_DIV_N_MAX) div_num = CAM_LL_CLK_FRAC_DIV_N_MAX - 1;

  PERIPH_RCC_ATOMIC() {
    cam_ll_enable_clk(0, true);
    cam_ll_select_clk_src(0, CAM_CLK_SRC_DEFAULT);
    cam_ll_set_group_clock_coeff(0, div_num, 0, 0);
  }
  cam_clock_enabled_ = true;

  gdma_channel_alloc_config_t rx_alloc_config = {};
  rx_alloc_config.flags.isr_cache_safe = 1;
  err = DVP_GDMA_NEW_CHANNEL(&rx_alloc_config, NULL, &dma_chan_);
  if (err != ESP_OK) return err;

  err = gdma_connect(dma_chan_, GDMA_MAKE_TRIGGER(GDMA_TRIG_PERIPH_CAM, 0));
  if (err != ESP_OK) return err;

  gdma_strategy_config_t strategy_config = {};
  strategy_config.auto_update_desc = false;
  strategy_config.owner_check = true;
  err = gdma_apply_strategy(dma_chan_, &strategy_config);
  if (err != ESP_OK) return err;

  gdma_transfer_config_t transfer_config = {};
  transfer_config.max_data_burst_size = 32;
  transfer_config.access_ext_mem = true;
  err = gdma_config_transfer(dma_chan_, &transfer_config);
  if (err != ESP_OK) return err;

  gdma_channel_alignment_info_t align_info = {};
  err = gdma_get_channel_alignment_constraints(dma_chan_, &align_info);
  if (err != ESP_OK) return err;
  psram_align_ = Utils::max(align_info.ext_enc_mem_alignment, static_cast<size_t>(1));
  int_align_ = Utils::max(align_info.int_mem_alignment, static_cast<size_t>(1));

  gdma_rx_event_callbacks_t cbs = {};
  cbs.on_recv_eof = gdma_eof_isr;
  cbs.on_descr_empty = gdma_error_isr;
  cbs.on_descr_err = gdma_error_isr;
  err = gdma_register_rx_event_callbacks(dma_chan_, &cbs, this);
  if (err != ESP_OK) return err;

  for (int i = 0; i < kDvpDataWidth; i++) {
    if (data_owned[i]) configure_owned_input_pin(data_pins_[i]);
    esp_rom_gpio_connect_in_signal(
        data_pins_[i], cam_periph_signals.buses[0].data_sigs[i], false);
  }
  if (pclk_owned) configure_owned_input_pin(pclk_pin_);
  if (vsync_owned) configure_owned_input_pin(vsync_pin_);
  if (href_owned) configure_owned_input_pin(href_pin_);

  esp_rom_gpio_connect_in_signal(
      pclk_pin_, cam_periph_signals.buses[0].pclk_sig, pclk_invert_);
  esp_rom_gpio_connect_in_signal(
      href_pin_, cam_periph_signals.buses[0].de_sig, href_invert_);
  // LCD_CAM expects active-high blanking rising edge on cam_vsync_sig.
  esp_rom_gpio_connect_in_signal(
      vsync_pin_, cam_periph_signals.buses[0].vsync_sig, !vsync_invert_);
  pins_routed_ = true;

  cam_hal_config_t hal_cfg = {};
  hal_cfg.port = 0;
  hal_cfg.cam_data_width = 8;
  hal_cfg.bit_swap_en = false;
  // LCD_CAM only swaps bytes if the bus has 16 bits. See 'acquire_frame'.
  hal_cfg.byte_swap_en = false;
  cam_hal_init(&hal_, &hal_cfg);
  hal_initted_ = true;

  cam_ll_enable_vsync_filter(hal_.hw, true);
  cam_ll_set_vsync_filter_thres(hal_.hw, 4);
  cam_ll_stop(hal_.hw);

  PERIPH_RCC_ATOMIC() {
    cam_ll_enable_interrupt(hal_.hw, kLcdCamVsyncIntMask, false);
  }
  cam_ll_clear_interrupt_status(hal_.hw, kLcdCamVsyncIntMask);

  err = esp_intr_alloc(
      cam_periph_signals.buses[0].irq_id,
      ESP_INTR_FLAG_LOWMED | ESP_INTR_FLAG_IRAM,
      lcdcam_vsync_isr,
      this,
      &vsync_intr_handle_);
  if (err != ESP_OK) return err;

  hw_initialized_ = true;
  return ESP_OK;
}

void DvpResource::deinit_hw() {
  if (!lcdcam_claimed_) return;

  if (vsync_intr_handle_ != null) {
    esp_intr_free(vsync_intr_handle_);
    vsync_intr_handle_ = null;
  }
  if (dma_chan_ != null) {
    gdma_stop(dma_chan_);
    gdma_disconnect(dma_chan_);
    gdma_del_channel(dma_chan_);
    dma_chan_ = null;
  }
  if (hal_initted_) {
    cam_hal_deinit(&hal_);
    hal_initted_ = false;
  }
  if (pins_routed_) {
    for (int i = 0; i < kDvpDataWidth; i++) {
      esp_rom_gpio_connect_in_signal(
          GPIO_MATRIX_CONST_ZERO_INPUT, cam_periph_signals.buses[0].data_sigs[i], false);
    }
    esp_rom_gpio_connect_in_signal(
        GPIO_MATRIX_CONST_ZERO_INPUT, cam_periph_signals.buses[0].pclk_sig, false);
    esp_rom_gpio_connect_in_signal(
        GPIO_MATRIX_CONST_ZERO_INPUT, cam_periph_signals.buses[0].de_sig, false);
    esp_rom_gpio_connect_in_signal(
        GPIO_MATRIX_CONST_ZERO_INPUT, cam_periph_signals.buses[0].vsync_sig, false);
    pins_routed_ = false;
  }

  if (cam_clock_enabled_) {
    PERIPH_RCC_ATOMIC() {
      cam_ll_enable_clk(0, false);
    }
    cam_clock_enabled_ = false;
  }
  if (cam_bus_acquired_) {
    PERIPH_RCC_RELEASE_ATOMIC(cam_periph_signals.buses[0].module, ref_count) {
      if (ref_count == 0) {
        cam_ll_reset_register(0);
        cam_ll_enable_bus_clock(0, false);
      }
    }
    cam_bus_acquired_ = false;
  }
  if (cam_src_clk_enabled_) {
    esp_clk_tree_enable_src(static_cast<soc_module_clk_t>(CAM_CLK_SRC_DEFAULT), false);
    cam_src_clk_enabled_ = false;
  }
  release_lcdcam_controller();
  lcdcam_claimed_ = false;
  hw_initialized_ = false;
}

// LCD_CAM must run to detect VSYNC. After a reset it discards everything until
// the first VSYNC, for which it reports neither an interrupt nor the end of a
// frame.
// If 'synchronize' is true, then LCD_CAM is reset, and the capture starts with the
// next complete frame. Otherwise, this function must be called between two
// frames, and LCD_CAM continues to run. A reset would lose the next frame.
void DvpResource::arm_gdma_isr_locked(int slot, bool synchronize) {
  if (synchronize) {
    cam_ll_stop(hal_.hw);
    cam_ll_reset(hal_.hw);
    cam_ll_fifo_reset(hal_.hw);
  }
  gdma_stop(dma_chan_);
  gdma_reset(dma_chan_);

  uint8_t* ptr = slots_[slot].buf;
  size_t remaining = slots_[slot].alloc_size;
  size_t chunk_max = max_desc_size_;
  size_t idx = 0;
  // Reserve the final descriptor for overflow_buf_ so exact-sized raw frames do
  // not hit on_descr_empty before VSYNC end-of-frame arrives.
  while (remaining > 0 && idx + 1 < desc_count_) {
    size_t node_size = Utils::min(remaining, chunk_max);
    descs_[idx].dw0.size = node_size;
    descs_[idx].dw0.length = 0;
    descs_[idx].dw0.err_eof = 0;
    descs_[idx].dw0.suc_eof = 0;
    descs_[idx].dw0.owner = DMA_DESCRIPTOR_BUFFER_OWNER_DMA;
    descs_[idx].buffer = ptr;
    descs_[idx].next = &descs_[idx + 1];
    ptr += node_size;
    remaining -= node_size;
    idx++;
  }
  descs_[idx].dw0.size = overflow_buf_size_;
  descs_[idx].dw0.length = 0;
  descs_[idx].dw0.err_eof = 0;
  descs_[idx].dw0.suc_eof = 0;
  descs_[idx].dw0.owner = DMA_DESCRIPTOR_BUFFER_OWNER_DMA;
  descs_[idx].buffer = overflow_buf_;
  descs_[idx].next = null;

  if (esp_cache_get_line_size_by_addr(descs_) > 0) {
    esp_cache_msync(descs_, desc_alloc_size_, ESP_CACHE_MSYNC_FLAG_DIR_C2M | ESP_CACHE_MSYNC_FLAG_INVALIDATE);
  }

  gdma_start(dma_chan_, reinterpret_cast<intptr_t>(&descs_[0]));
  if (synchronize) cam_ll_start(hal_.hw);
}

// Captures the next frame, or waits if there is no free buffer. LCD_CAM continues
// to run while waiting, so that the VSYNC interrupt can count the dropped frames.
void DvpResource::capture_next_frame_locked(bool synchronize) {
  int slot = claim_capture_slot_locked();
  if (slot >= 0) {
    sync_state_ = SyncState::CAPTURING;
    arm_gdma_isr_locked(slot, synchronize);
  } else {
    gdma_stop(dma_chan_);
    sync_state_ = SyncState::WAIT_BUFFER;
    cam_ll_clear_interrupt_status(hal_.hw, kLcdCamVsyncIntMask);
  }
  PERIPH_RCC_ATOMIC() {
    cam_ll_enable_interrupt(hal_.hw, kLcdCamVsyncIntMask, slot < 0);
  }
}

void DvpResource::lcdcam_vsync_isr(void* arg) {
  auto* self = static_cast<DvpResource*>(arg);
  if ((cam_ll_get_interrupt_status(self->hal_.hw) & kLcdCamVsyncIntMask) == 0) return;
  cam_ll_clear_interrupt_status(self->hal_.hw, kLcdCamVsyncIntMask);

  portENTER_CRITICAL_ISR(&self->spinlock_);
  if (self->running_ && self->sync_state_ == SyncState::WAIT_BUFFER) {
    self->dropped_frames_++;
  }
  portEXIT_CRITICAL_ISR(&self->spinlock_);
}

bool DvpResource::gdma_eof_isr(gdma_channel_handle_t dma_chan,
                               gdma_event_data_t* event_data,
                               void* user_data) {
  (void)dma_chan;
  (void)event_data;
  auto* self = static_cast<DvpResource*>(user_data);
  int64 ts_us = esp_timer_get_time();

  bool notify = false;
  portENTER_CRITICAL_ISR(&self->spinlock_);
  if (!self->running_ || self->capturing_slot_ < 0) {
    portEXIT_CRITICAL_ISR(&self->spinlock_);
    return false;
  }

  if (esp_cache_get_line_size_by_addr(self->descs_) > 0) {
    esp_cache_msync(self->descs_, self->desc_alloc_size_, ESP_CACHE_MSYNC_FLAG_DIR_M2C);
  }

  size_t recv_len = 0;
  bool saw_suc_eof = false;
  bool saw_err_eof = false;
  for (size_t i = 0; i < self->desc_count_; i++) {
    recv_len += self->descs_[i].dw0.length;
    if (self->descs_[i].dw0.err_eof) saw_err_eof = true;
    if (self->descs_[i].dw0.suc_eof) {
      saw_suc_eof = true;
      break;
    }
    if (self->descs_[i].next == null) break;
  }

  int finished_slot = self->capturing_slot_;
  self->capturing_slot_ = -1;

  bool length_ok = false;
  if (!saw_err_eof && saw_suc_eof) {
    if (self->jpeg_) {
      length_ok = (recv_len >= 4 && recv_len <= self->raw_bus_size_);
    } else {
      length_ok = (recv_len == self->raw_bus_size_);
    }
  }

  if (length_ok) {
    self->publish_captured_slot_locked(finished_slot, recv_len, ts_us, /*need_sync=*/true, /*validated=*/false);
    notify = true;
  } else {
    self->abort_capture_slot_locked(finished_slot, true);
  }

  self->capture_next_frame_locked(/*synchronize=*/false);
  portEXIT_CRITICAL_ISR(&self->spinlock_);

  BaseType_t higher_priority_woken = pdFALSE;
  if (notify) {
    word payload = 0;
    xQueueSendFromISR(self->queue(), &payload, &higher_priority_woken);
  }
  return higher_priority_woken == pdTRUE;
}

bool DvpResource::gdma_error_isr(gdma_channel_handle_t dma_chan,
                                 gdma_event_data_t* event_data,
                                 void* user_data) {
  (void)dma_chan;
  (void)event_data;
  auto* self = static_cast<DvpResource*>(user_data);
  portENTER_CRITICAL_ISR(&self->spinlock_);
  if (self->running_) {
    if (self->capturing_slot_ >= 0) {
      self->abort_capture_slot_locked(self->capturing_slot_, true);
    } else {
      self->dropped_frames_++;
    }
    // The rest of the frame is still arriving.
    self->capture_next_frame_locked(/*synchronize=*/true);
  }
  portEXIT_CRITICAL_ISR(&self->spinlock_);
  return false;
}

void DvpResource::resume_if_waiting_on_slot() {
  portENTER_CRITICAL(&spinlock_);
  if (running_ && sync_state_ == SyncState::WAIT_BUFFER && capturing_slot_ < 0) {
    capture_next_frame_locked(/*synchronize=*/true);
    // The current frame is lost.
    if (capturing_slot_ >= 0) dropped_frames_++;
  }
  portEXIT_CRITICAL(&spinlock_);
}

Object* DvpResource::start(Process* process) {
  if (!hw_initialized_) FAIL(ALREADY_CLOSED);
  // The last call to `configure` failed.
  if (!has_frame_slots()) FAIL(INVALID_STATE);

  portENTER_CRITICAL(&spinlock_);
  if (running_) {
    portEXIT_CRITICAL(&spinlock_);
    return null;
  }
  running_ = true;
  capturing_slot_ = -1;
  pending_event_ &= ~kDvpFrameReadyState;
  capture_next_frame_locked(/*synchronize=*/true);
  portEXIT_CRITICAL(&spinlock_);
  return null;
}

void DvpResource::stop() {
  if (!hw_initialized_) return;

  uint8_t* dirty_buf = null;
  size_t dirty_size = 0;

  portENTER_CRITICAL(&spinlock_);
  running_ = false;
  sync_state_ = SyncState::STOPPED;
  PERIPH_RCC_ATOMIC() {
    cam_ll_enable_interrupt(hal_.hw, kLcdCamVsyncIntMask, false);
  }
  cam_ll_clear_interrupt_status(hal_.hw, kLcdCamVsyncIntMask);
  cam_ll_stop(hal_.hw);
  if (dma_chan_ != null) gdma_stop(dma_chan_);
  if (acquiring_slot_ >= 0 && slots_[acquiring_slot_].compacted) {
    dirty_buf = slots_[acquiring_slot_].buf;
    dirty_size = slots_[acquiring_slot_].alloc_size;
  }
  release_capturing_ready_and_acquiring_locked();
  portEXIT_CRITICAL(&spinlock_);

  if (dirty_buf != null && esp_cache_get_line_size_by_addr(dirty_buf) > 0) {
    esp_cache_msync(dirty_buf, dirty_size, ESP_CACHE_MSYNC_FLAG_DIR_M2C);
  }
  if (queue() != null) {
    signal_from_task(kDvpStoppedState);
  }
}
#endif

MODULE_IMPLEMENTATION(dvp, MODULE_DVP);

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  auto* group = _new DvpResourceGroup(process, EventQueueEventSource::instance());
  if (group == null) FAIL(MALLOC_FAILED);

  proxy->set_external_address(group);
  return proxy;
}

static Object* validate_encoded_pin(word encoded, Process* process) {
  if (encoded == -1 || encoded < -(GPIO_NUM_MAX + 1) || encoded >= GPIO_NUM_MAX) {
    FAIL(INVALID_ARGUMENT);
  }
  bool owned = false;
  int num = gpio_decode_pin(static_cast<int>(encoded), &owned);
  if (num < 0 || !GPIO_IS_VALID_GPIO(num)) FAIL(INVALID_ARGUMENT);
  if (owned && gpio_is_restricted_pin(num)) FAIL(PERMISSION_DENIED);
  return null;
}

static Object* validate_format(int buffer_size, int buffer_count, int packing, int flags, Process* process) {
  if (buffer_size < static_cast<int>(kDvpMinBufferSize)) FAIL(INVALID_ARGUMENT);
  if (buffer_count < 1 || buffer_count > kDvpMaxBuffers) FAIL(INVALID_ARGUMENT);
  if (packing < kDvpPackingNone || packing > kDvpPackingOddBytes) FAIL(INVALID_ARGUMENT);
  if ((flags & kDvpFlagJpeg) != 0 && packing != kDvpPackingNone) FAIL(INVALID_ARGUMENT);
  // With a single buffer there is never an older frame that could be replaced.
  if ((flags & kDvpFlagGrabLatest) != 0 && buffer_count < 2) FAIL(INVALID_ARGUMENT);
  if (packing == kDvpPackingSwapPairs && (buffer_size & 1) != 0) FAIL(INVALID_ARGUMENT);
  // The camera sends twice as many bytes if only every second one is kept.
  if (packing >= kDvpPackingEvenBytes && buffer_size > INT_MAX / 2) FAIL(OUT_OF_RANGE);
  return null;
}

PRIMITIVE(create) {
  ARGS(DvpResourceGroup, group,
       Array, data_pins,
       int, pclk,
       int, vsync,
       int, href,
       int, buffer_size,
       int, buffer_count,
       int, packing,
       int, flags);

  if (data_pins->length() != kDvpDataWidth) FAIL(INVALID_ARGUMENT);
  if ((flags & ~kDvpAllFlagsMask) != 0) FAIL(INVALID_ARGUMENT);
  Object* format_err = validate_format(buffer_size, buffer_count, packing, flags, process);
  if (format_err != null) return format_err;

  word encoded_data[kDvpDataWidth] = {};
  for (int i = 0; i < kDvpDataWidth; i++) {
    Object* raw = data_pins->at(i);
    if (!is_smi(raw)) FAIL(WRONG_OBJECT_TYPE);
    encoded_data[i] = Smi::value(raw);
    Object* pin_err = validate_encoded_pin(encoded_data[i], process);
    if (pin_err != null) return pin_err;
  }
  Object* pin_err = validate_encoded_pin(pclk, process);
  if (pin_err != null) return pin_err;
  pin_err = validate_encoded_pin(vsync, process);
  if (pin_err != null) return pin_err;
  pin_err = validate_encoded_pin(href, process);
  if (pin_err != null) return pin_err;

  int all_pins[kDvpDataWidth + 3];
  for (int i = 0; i < kDvpDataWidth; i++) {
    bool unused_owned = false;
    all_pins[i] = gpio_decode_pin(static_cast<int>(encoded_data[i]), &unused_owned);
  }
  bool unused_owned = false;
  all_pins[kDvpDataWidth + 0] = gpio_decode_pin(pclk, &unused_owned);
  all_pins[kDvpDataWidth + 1] = gpio_decode_pin(vsync, &unused_owned);
  all_pins[kDvpDataWidth + 2] = gpio_decode_pin(href, &unused_owned);
  for (int i = 0; i < kDvpDataWidth + 3; i++) {
    for (int j = i + 1; j < kDvpDataWidth + 3; j++) {
      if (all_pins[i] == all_pins[j]) FAIL(INVALID_ARGUMENT);
    }
  }

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  GpioPinReserver reserver;
  bool reserve_ok = true;
  int data_nums[kDvpDataWidth] = {};
  bool data_owned[kDvpDataWidth] = {};

  for (int i = 0; i < kDvpDataWidth; i++) {
    data_nums[i] = reserver.decode_and_take(encoded_data[i], &reserve_ok, &data_owned[i]);
    if (!reserve_ok) FAIL(ALREADY_IN_USE);
  }

  bool pclk_owned = false;
  bool vsync_owned = false;
  bool href_owned = false;
  int pclk_num = reserver.decode_and_take(pclk, &reserve_ok, &pclk_owned);
  if (!reserve_ok) FAIL(ALREADY_IN_USE);
  int vsync_num = reserver.decode_and_take(vsync, &reserve_ok, &vsync_owned);
  if (!reserve_ok) FAIL(ALREADY_IN_USE);
  int href_num = reserver.decode_and_take(href, &reserve_ok, &href_owned);
  if (!reserve_ok) FAIL(ALREADY_IN_USE);

  DvpResource* resource = null;
  Object* err = DvpResource::create(
      group,
      process,
      data_nums,
      data_owned,
      pclk_num,
      pclk_owned,
      vsync_num,
      vsync_owned,
      href_num,
      href_owned,
      static_cast<size_t>(buffer_size),
      buffer_count,
      packing,
      flags,
      &resource);
  if (err != null) return err;

  resource->owned_pins().adopt(reserver);
  reserver.keep();
  group->register_resource(resource);
  proxy->set_external_address(resource);
  return proxy;
}

PRIMITIVE(destroy) {
  ARGS(DvpResourceGroup, group, DvpResource, resource);
  if (resource->resource_group() != group) FAIL(INVALID_ARGUMENT);
  resource->stop();
  group->unregister_resource(resource);
  resource_proxy->clear_external_address();
  return process->null_object();
}

PRIMITIVE(start) {
  ARGS(DvpResource, resource);
  Object* err = resource->start(process);
  if (err != null) return err;
  return process->null_object();
}

PRIMITIVE(stop) {
  ARGS(DvpResource, resource);
  resource->stop();
  return process->null_object();
}

PRIMITIVE(configure) {
  ARGS(DvpResource, resource,
       int, buffer_size,
       int, buffer_count,
       int, packing,
       int, flags);
  if ((flags & ~kDvpFormatFlagsMask) != 0) FAIL(INVALID_ARGUMENT);
  Object* err = validate_format(buffer_size, buffer_count, packing, flags, process);
  if (err != null) return err;
  err = resource->configure(process, static_cast<size_t>(buffer_size), buffer_count, packing, flags);
  if (err != null) return err;
  return process->null_object();
}

PRIMITIVE(acquire_frame) {
  ARGS(DvpResource, resource);
  return resource->acquire_frame(process);
}

PRIMITIVE(release_frame) {
  ARGS(DvpResource, resource, ByteArray, leased_bytes);
  if (!resource->release_frame(leased_bytes)) FAIL(INVALID_ARGUMENT);
  return process->null_object();
}

PRIMITIVE(dropped_frame_count) {
  ARGS(DvpResource, resource);
  return Primitive::integer(resource->dropped_frame_count(), process);
}

}  // namespace toit

#endif  // defined(TOIT_ESP32) && defined(CONFIG_TOIT_ENABLE_DVP)
