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

// A diagnostic one-line map of the system heap's 4 KB pages (Kconfig
// TOIT_HEAP_PAGE_MAP, off by default): what sits where, so that the largest
// free block and its neighbours can be read from a log. The hook is a macro
// that expands to nothing without the option, so a default build is
// unchanged; it is used on the line of an existing statement.

#include "top.h"

#if defined(TOIT_ESP32) && defined(CONFIG_TOIT_HEAP_PAGE_MAP)

namespace toit {

// Prints "[page-map] <marker> ..." (see page_map_esp32.cc for the letters).
void page_map_print(const char* marker);

}  // namespace toit

#define TOIT_PAGE_MAP_PRINT(marker) toit::page_map_print(marker)

#else

#define TOIT_PAGE_MAP_PRINT(marker) do {} while (false)

#endif
