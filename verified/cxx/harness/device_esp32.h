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

// The ESP32 configuration of a model-checker job (run.sh's ILP32-esp32
// variants), included right after prelude.h. The job is compiled with the
// firmware's platform macros (-DESP_PLATFORM -DESP32 -D__FREERTOS__: src/top.h
// selects TOIT_ESP32, TOIT_FREERTOS, 32-bit words and the devices' 4 KB
// pages), the firmware configuration's Kconfig values (esp32/sdkconfig.h)
// and these ESP-IDF headers: esp32/esp_heap_caps.h, esp32/esp_attr.h. So the
// VM sources it compiles take their device branches: the sandbox heap floor,
// the growth headroom and the start reserve from Kconfig, the free system
// heap from heap_caps_get_free_size, no simulated system heap, the floor
// test of a queued message after its allocation.
//
// What is assumed of the device's system (the hypotheses of these jobs,
// docs/sandbox-guarantee.md):
//   H-CAPS  heap_caps_get_free_size(caps) returns, at each call, some size_t
//           (any value: other tasks allocate and free concurrently, so two
//           calls need not agree) and changes nothing the VM can see. The
//           contract below returns a fresh nondeterministic value at each
//           call and records it (cxxv_free_reads, cxxv_last_free_read) for
//           the jobs' assertions; the VM only asks for MALLOC_CAP_8BIT
//           memory (asserted).
//   H-KCFG  the three floor settings are the firmware's Kconfig values, each
//           in its Kconfig range [0, 1024] KB (assumed by cxxv_esp32_setup;
//           device-check.sh checks every device configuration's value
//           against the range).
// Not modeled here: the mailbox mutex (src/mutex.h's FreeRTOS semaphore) is
// the host's pthread type, as in the other FreeRTOS jobs: the harnesses
// replace Locker::enter/leave by their own models, so the mutex's
// representation is never read.

#pragma once

#if !defined(TOIT_ESP32) || !defined(TOIT_FREERTOS) || !defined(BUILD_32)
#error "device_esp32.h: compile with -DESP_PLATFORM -DESP32 -D__FREERTOS__ and --32"
#endif
static_assert(TOIT_PAGE_SIZE == 4096, "the devices' 4 KB pages");

#undef TOIT_FREERTOS
#include "mutex.h"
#define TOIT_FREERTOS

#include "esp_heap_caps.h"
#include "sdkconfig.h"

int cxxv_sandbox_heap_floor_kb;
int cxxv_sandbox_growth_headroom_kb;
int cxxv_sandbox_start_kb;

// H-KCFG.
static void cxxv_esp32_setup() {
  cxxv_sandbox_heap_floor_kb = nondet_int();
  cxxv_sandbox_growth_headroom_kb = nondet_int();
  cxxv_sandbox_start_kb = nondet_int();
  CXXV_ASSUME(0 <= cxxv_sandbox_heap_floor_kb && cxxv_sandbox_heap_floor_kb <= 1024);
  CXXV_ASSUME(0 <= cxxv_sandbox_growth_headroom_kb && cxxv_sandbox_growth_headroom_kb <= 1024);
  CXXV_ASSUME(0 <= cxxv_sandbox_start_kb && cxxv_sandbox_start_kb <= 1024);
}

// H-CAPS: the reads of the free system heap, the last one as the VM's floor
// code converts it (Process::system_free_bytes: static_cast<word>).
static unsigned cxxv_free_reads;
static intptr_t cxxv_last_free_read;

extern "C" size_t heap_caps_get_free_size(uint32_t caps) {
  CXXV_ASSERT(caps == MALLOC_CAP_8BIT, "the floor reads the free 8-bit capable system heap");
  size_t free = static_cast<size_t>(nondet_ulong());
  ++cxxv_free_reads;
  cxxv_last_free_read = static_cast<intptr_t>(free);
  return free;
}
