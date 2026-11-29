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

#pragma once

// A diagnostic breakdown of the system memory the heap report counts as
// "untagged" (Kconfig TOIT_HEAP_REPORT_IDF_DETAIL, off by default). The
// hooks are macros that expand to nothing without the option, so a default
// build is unchanged; they are used on the line of an existing statement.

#include "top.h"

#if defined(TOIT_ESP32) && defined(CONFIG_TOIT_HEAP_REPORT_IDF_DETAIL)

namespace toit {

// Whether a heap tag is one of the task tags of the diagnostic: the heap
// report still counts those allocations as untagged.
bool idf_detail_is_task_tag(word tag);
// Tags the ESP-IDF tasks (WiFi, event loop, timer, IPC) that allocate
// without a tag; called once the WiFi driver is initialized.
void idf_detail_tag_tasks();
// Records the association (no SSID, no BSSID) when the station connects.
void idf_detail_on_wifi_connected();
// Prints the "[idf]" lines after a heap report.
void idf_detail_report(const char* marker);

}  // namespace toit

#define TOIT_IDF_DETAIL_OR_TASK_TAG(tag) || toit::idf_detail_is_task_tag(tag)
#define TOIT_IDF_DETAIL_TAG_TASKS() toit::idf_detail_tag_tasks()
#define TOIT_IDF_DETAIL_ON_WIFI_CONNECTED() toit::idf_detail_on_wifi_connected()
#define TOIT_IDF_DETAIL_REPORT(marker) toit::idf_detail_report(marker)

#else

#define TOIT_IDF_DETAIL_OR_TASK_TAG(tag)
#define TOIT_IDF_DETAIL_TAG_TASKS() do {} while (false)
#define TOIT_IDF_DETAIL_ON_WIFI_CONNECTED() do {} while (false)
#define TOIT_IDF_DETAIL_REPORT(marker) do {} while (false)

#endif
