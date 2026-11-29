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

// The diagnostic breakdown of untagged system memory (idf_detail_esp32.h,
// Kconfig TOIT_HEAP_REPORT_IDF_DETAIL). Nothing here is compiled without
// the option.

#include "top.h"

#if defined(TOIT_ESP32) && defined(CONFIG_TOIT_HEAP_REPORT_IDF_DETAIL)

#include <stdio.h>
#include <string.h>

#include <esp_heap_caps.h>
#include <esp_wifi.h>
#include <freertos/FreeRTOS.h>
#include <freertos/task.h>
#include <multi_heap.h>

#ifdef CONFIG_TOIT_HEAP_REPORT_IDF_TRACE
#include <esp_debug_helpers.h>
#endif

#include "heap_report.h"
#include "idf_detail_esp32.h"
#include "os.h"

// The WiFi library's buffer bookkeeping (libpp esf_buf.o; what
// esf_buf_statis_dump prints, which needs the WiFi driver's INFO log): 10
// descriptors of 20 bytes (type at 8, allocated now at 14, maximum at 16)
// and, 12 bytes per type from g_lmac_cnt, the totals (allocations at 0,
// frees at 4, flow-control and out-of-memory failures at 8 and 10). Types
// 1 to 9 are printed. Read for the diagnostic only.
extern "C" uint8_t g_eb_list_desc[];
extern "C" uint8_t g_lmac_cnt[];

namespace toit {

// The tasks whose allocations are split out. Each is tagged (thread-local
// heap tag, MULTI_HEAP_THREAD_TAG_INDEX) if it has no tag of its own.
static const char* const TASK_NAMES[] = {
  "wifi", "sys_evt", "esp_timer", "ipc0", "ipc1", "Tmr Svc",
};
static const int TASK_SLOTS = sizeof(TASK_NAMES) / sizeof(TASK_NAMES[0]);
// The slot of untagged allocations not made by a tagged task (before the
// tagging, by other tasks, from interrupts).
static const int OTHER_SLOT = TASK_SLOTS;
// Allocations from interrupts (untagged; only the trace tells them apart).
static const int ISR_SLOT = TASK_SLOTS + 1;
static const char* slot_name(int slot) {
  if (slot < TASK_SLOTS) return TASK_NAMES[slot];
  return slot == ISR_SLOT ? "isr" : "other";
}
static const word TASK_TAG_BASE = ITERATE_CUSTOM_TAGS + 64;

bool idf_detail_is_task_tag(word tag) {
  return TASK_TAG_BASE <= tag && tag < TASK_TAG_BASE + TASK_SLOTS;
}

static int slot_of(word tag) {
  if (tag == 0) return OTHER_SLOT;
  if (idf_detail_is_task_tag(tag)) return static_cast<int>(tag - TASK_TAG_BASE);
  return -1;
}

#ifdef CONFIG_TOIT_HEAP_REPORT_IDF_TRACE
static volatile bool trace_armed = false;
#endif

void idf_detail_tag_tasks() {
  for (int i = 0; i < TASK_SLOTS; i++) {
    TaskHandle_t handle = xTaskGetHandle(TASK_NAMES[i]);
    if (handle == null) continue;
    if (pvTaskGetThreadLocalStoragePointer(handle, MULTI_HEAP_THREAD_TAG_INDEX) != null) continue;
    vTaskSetThreadLocalStoragePointer(handle, MULTI_HEAP_THREAD_TAG_INDEX,
                                      reinterpret_cast<void*>(TASK_TAG_BASE + i));
  }
#ifdef CONFIG_TOIT_HEAP_REPORT_IDF_TRACE
  trace_armed = true;
#endif
}

// The association, without the SSID and the BSSID: the BSSID is only
// compared with the ones seen before, to number the access points.
static const int MAX_APS = 4;
static uint8 ap_bssids[MAX_APS][6];
static int ap_count = 0;
static int connects = 0;
static int last_ap = -1;
static wifi_ap_record_t last_record;
static wifi_phy_mode_t last_phymode;
static bool last_phymode_valid = false;

static void print_association(const char* when, int ap, const wifi_ap_record_t* r,
                              bool phymode_valid, wifi_phy_mode_t phymode) {
  printf("[idf] wifi %s connects=%d ap=%d phy=%s%s%s%s%s%s second=%d rssi=%d auth=%d"
         " pairwise=%d group=%d bandwidth=%d negotiated=%d\n",
         when, connects, ap,
         r->phy_11b ? "b" : "", r->phy_11g ? "g" : "", r->phy_11n ? "n" : "",
         r->phy_lr ? "+lr" : "", r->phy_11ax ? "+ax" : "", r->wps ? "+wps" : "",
         static_cast<int>(r->second), static_cast<int>(r->rssi),
         static_cast<int>(r->authmode), static_cast<int>(r->pairwise_cipher),
         static_cast<int>(r->group_cipher), static_cast<int>(r->bandwidth),
         phymode_valid ? static_cast<int>(phymode) : -1);
}

void idf_detail_on_wifi_connected() {
  wifi_ap_record_t record;
  if (esp_wifi_sta_get_ap_info(&record) != ESP_OK) return;
  int ap = -1;
  for (int i = 0; i < ap_count; i++) {
    if (memcmp(ap_bssids[i], record.bssid, 6) == 0) ap = i;
  }
  if (ap < 0 && ap_count < MAX_APS) {
    memcpy(ap_bssids[ap_count], record.bssid, 6);
    ap = ap_count++;
  }
  connects++;
  memset(record.ssid, 0, sizeof(record.ssid));
  memset(record.bssid, 0, sizeof(record.bssid));
  last_record = record;
  last_ap = ap;
  last_phymode_valid = esp_wifi_sta_get_negotiated_phymode(&last_phymode) == ESP_OK;
  print_association("connected", ap, &record, last_phymode_valid, last_phymode);
}

#ifdef CONFIG_TOIT_HEAP_REPORT_IDF_TRACE
// Live untagged allocations of at least TRACE_MIN_SIZE bytes since the
// WiFi driver's initialization, with return addresses (heap hooks).
static const int TRACE_RECORDS = 64;
static const int TRACE_PCS = 6;
static const size_t TRACE_MIN_SIZE = 128;
struct TraceRecord {
  void* address;
  uint16 size;
  uint8 slot;
  uint32 pcs[TRACE_PCS];
};
static TraceRecord trace_records[TRACE_RECORDS];
static uint32 trace_dropped = 0;
static portMUX_TYPE trace_lock = portMUX_INITIALIZER_UNLOCKED;

extern "C" void esp_heap_trace_alloc_hook(void* ptr, size_t size, uint32_t caps) {
  if (!trace_armed || ptr == null || size < TRACE_MIN_SIZE) return;
  // The heap tags an allocation from an interrupt with null (cmpctmalloc).
  bool in_isr = xPortInIsrContext();
  int slot = ISR_SLOT;
  if (!in_isr) {
    word tag = reinterpret_cast<word>(pvTaskGetThreadLocalStoragePointer(null, MULTI_HEAP_THREAD_TAG_INDEX));
    slot = slot_of(tag);
    if (slot < 0) return;
  }
  uint32 pcs[TRACE_PCS] = { 0 };
  esp_backtrace_frame_t frame;
  esp_backtrace_get_start(&frame.pc, &frame.sp, &frame.next_pc);
  frame.exc_frame = null;
  // Frame 0 is this hook, 1 the heap's allocation function.
  int n = 0;
  for (int depth = 0; n < TRACE_PCS && depth < TRACE_PCS + 3; depth++) {
    if (depth >= 2) pcs[n++] = frame.pc;
    if (frame.next_pc == 0 || !esp_backtrace_get_next_frame(&frame)) break;
  }
  portENTER_CRITICAL_SAFE(&trace_lock);
  bool stored = false;
  for (int i = 0; i < TRACE_RECORDS; i++) {
    if (trace_records[i].address != null) continue;
    trace_records[i].address = ptr;
    trace_records[i].size = size > 0xffff ? 0xffff : static_cast<uint16>(size);
    trace_records[i].slot = static_cast<uint8>(slot);
    memcpy(trace_records[i].pcs, pcs, sizeof(pcs));
    stored = true;
    break;
  }
  if (!stored) trace_dropped++;
  portEXIT_CRITICAL_SAFE(&trace_lock);
}

extern "C" void esp_heap_trace_free_hook(void* ptr) {
  if (!trace_armed || ptr == null) return;
  portENTER_CRITICAL_SAFE(&trace_lock);
  for (int i = 0; i < TRACE_RECORDS; i++) {
    if (trace_records[i].address == ptr) {
      trace_records[i].address = null;
      break;
    }
  }
  portEXIT_CRITICAL_SAFE(&trace_lock);
}

static void print_trace() {
  static TraceRecord copy[TRACE_RECORDS];
  portENTER_CRITICAL(&trace_lock);
  memcpy(copy, trace_records, sizeof(copy));
  uint32 dropped = trace_dropped;
  portEXIT_CRITICAL(&trace_lock);
  int live = 0;
  for (int i = 0; i < TRACE_RECORDS; i++) {
    if (copy[i].address == null) continue;
    live++;
    printf("[idf-trace] %u %s", static_cast<unsigned>(copy[i].size), slot_name(copy[i].slot));
    for (int j = 0; j < TRACE_PCS && copy[i].pcs[j] != 0; j++) {
      printf(" 0x%08x", static_cast<unsigned>(copy[i].pcs[j]));
    }
    printf("\n");
  }
  printf("[idf-trace] live=%d dropped=%u\n", live, static_cast<unsigned>(dropped));
}
#endif  // CONFIG_TOIT_HEAP_REPORT_IDF_TRACE

static const int SIZE_CLASSES = 11;
static const uword SIZE_LIMITS[SIZE_CLASSES - 1] = {
  32, 64, 128, 256, 512, 1024, 1536, 1792, 2048, 4096,
};
static const int LARGEST = 16;

struct Breakdown {
  uword bytes[TASK_SLOTS + 1];
  uword counts[TASK_SLOTS + 1];
  uword class_bytes[SIZE_CLASSES];
  uword class_counts[SIZE_CLASSES];
  uword largest_size[LARGEST];
  uint8 largest_slot[LARGEST];
};

static bool collect(void* self, void* raw_tag, void* address, size_t size) {
  Breakdown* b = reinterpret_cast<Breakdown*>(self);
  int slot = slot_of(reinterpret_cast<word>(raw_tag));
  if (slot < 0) return false;
  b->bytes[slot] += size;
  b->counts[slot]++;
  int c = 0;
  while (c < SIZE_CLASSES - 1 && size > SIZE_LIMITS[c]) c++;
  b->class_bytes[c] += size;
  b->class_counts[c]++;
  // Keep the LARGEST largest sizes in descending order.
  if (size > b->largest_size[LARGEST - 1]) {
    int i = LARGEST - 1;
    while (i > 0 && b->largest_size[i - 1] < size) {
      b->largest_size[i] = b->largest_size[i - 1];
      b->largest_slot[i] = b->largest_slot[i - 1];
      i--;
    }
    b->largest_size[i] = size;
    b->largest_slot[i] = static_cast<uint8>(slot);
  }
  return false;
}

static void print_caps(const char* name, uint32_t caps) {
  multi_heap_info_t info;
  heap_caps_get_info(&info, caps);
  printf(" %s=%u/%u/%u/%u", name,
         static_cast<unsigned>(info.total_free_bytes),
         static_cast<unsigned>(info.largest_free_block),
         static_cast<unsigned>(info.minimum_free_bytes),
         static_cast<unsigned>(info.allocated_blocks));
}

void idf_detail_report(const char* marker) {
  static Breakdown b;
  memset(&b, 0, sizeof(b));
  int flags = ITERATE_ALL_ALLOCATIONS;
  heap_caps_iterate_tagged_memory_areas(&b, null, &collect, flags, OS::toit_heap_caps_flags_for_heap());

  uword total = 0, count = 0;
  for (int i = 0; i <= TASK_SLOTS; i++) {
    total += b.bytes[i];
    count += b.counts[i];
  }
  printf("[idf] @ %s: untagged=%u/%u", marker ? marker : "",
         static_cast<unsigned>(total), static_cast<unsigned>(count));
  for (int i = 0; i <= TASK_SLOTS; i++) {
    printf(" %s=%u/%u", slot_name(i), static_cast<unsigned>(b.bytes[i]), static_cast<unsigned>(b.counts[i]));
  }
  printf("\n[idf] sizes:");
  for (int c = 0; c < SIZE_CLASSES; c++) {
    if (b.class_counts[c] == 0) continue;
    if (c < SIZE_CLASSES - 1) {
      printf(" <=%u:%u/%u", static_cast<unsigned>(SIZE_LIMITS[c]),
             static_cast<unsigned>(b.class_bytes[c]), static_cast<unsigned>(b.class_counts[c]));
    } else {
      printf(" >4096:%u/%u", static_cast<unsigned>(b.class_bytes[c]), static_cast<unsigned>(b.class_counts[c]));
    }
  }
  printf("\n[idf] largest:");
  for (int i = 0; i < LARGEST && b.largest_size[i] != 0; i++) {
    printf(" %u:%s", static_cast<unsigned>(b.largest_size[i]), slot_name(b.largest_slot[i]));
  }
  // Free / largest free / minimum free since boot / allocated blocks.
  printf("\n[idf] caps");
  print_caps("8bit", MALLOC_CAP_8BIT);
  print_caps("internal", MALLOC_CAP_INTERNAL);
  print_caps("dma", MALLOC_CAP_DMA);
  print_caps("32bit", MALLOC_CAP_32BIT);
  printf("\n");

  wifi_mode_t mode;
  esp_err_t err = esp_wifi_get_mode(&mode);
  if (err == ESP_OK) {
    printf("[idf] esf");
    for (int t = 1; t <= 9; t++) {
      const uint8* desc = g_eb_list_desc + 20 * t;
      const uint8* cnt = g_lmac_cnt + 12 * t;
      uint32 total_alloc, total_free;
      uint16 now, max, fail_fc, fail_oom;
      memcpy(&now, desc + 14, 2);
      memcpy(&max, desc + 16, 2);
      memcpy(&total_alloc, cnt + 0, 4);
      memcpy(&total_free, cnt + 4, 4);
      memcpy(&fail_fc, cnt + 8, 2);
      memcpy(&fail_oom, cnt + 10, 2);
      printf(" t%d=%u/%u/%u/%u/%u/%u", desc[8], now, max,
             static_cast<unsigned>(total_alloc), static_cast<unsigned>(total_free),
             fail_fc, fail_oom);
    }
    printf("\n");
    wifi_ap_record_t record;
    if (esp_wifi_sta_get_ap_info(&record) == ESP_OK) {
      wifi_phy_mode_t phymode;
      bool phymode_valid = esp_wifi_sta_get_negotiated_phymode(&phymode) == ESP_OK;
      memset(record.ssid, 0, sizeof(record.ssid));
      memset(record.bssid, 0, sizeof(record.bssid));
      print_association("now", last_ap, &record, phymode_valid, phymode);
    } else if (connects > 0) {
      print_association("last", last_ap, &last_record, last_phymode_valid, last_phymode);
    } else {
      printf("[idf] wifi mode=%d never connected\n", static_cast<int>(mode));
    }
  } else {
    printf("[idf] wifi not initialized\n");
  }

  // The stack high-water marks (bytes never used) of every task.
  static const int MAX_TASKS = 24;
  static TaskStatus_t tasks[MAX_TASKS];
  UBaseType_t n = uxTaskGetSystemState(tasks, MAX_TASKS, null);
  printf("[idf] stacks");
  for (UBaseType_t i = 0; i < n; i++) {
    printf(" %s:%u", tasks[i].pcTaskName, static_cast<unsigned>(tasks[i].usStackHighWaterMark));
  }
  printf("\n");
#ifdef CONFIG_TOIT_HEAP_REPORT_IDF_TRACE
  print_trace();
#endif
}

}  // namespace toit

#endif  // TOIT_ESP32 && CONFIG_TOIT_HEAP_REPORT_IDF_DETAIL
