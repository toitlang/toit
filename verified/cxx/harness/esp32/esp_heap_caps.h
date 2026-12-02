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

// ESP-IDF's esp_heap_caps.h for the model-checker jobs in the ESP32
// configuration: the capability bits as ESP-IDF defines them (run.sh copies
// their lines from third_party/esp-idf/components/heap/include/
// esp_heap_caps.h into the job's directory: heap_caps_bits.inc) and the one
// function the VM's floor reads, heap_caps_get_free_size, by its contract
// (device_esp32.h).

#pragma once

#include <stddef.h>
#include <stdint.h>

#include "heap_caps_bits.inc"

extern "C" size_t heap_caps_get_free_size(uint32_t caps);
