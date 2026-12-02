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

// ESP-IDF's esp_err.h for the model-checker jobs in the ESP32 configuration
// (src/primitive.cc's Primitive::os_error): the error type and the codes as
// ESP-IDF defines them (run.sh copies their lines from
// third_party/esp-idf/components/esp_common/include/esp_err.h into the
// job's directory: esp_err_codes.inc) and esp_err_to_name_r, declared (no
// job reaches it).

#pragma once

#include <stddef.h>

typedef int esp_err_t;

#include "esp_err_codes.inc"

extern "C" const char* esp_err_to_name_r(esp_err_t code, char* buf, size_t buflen);
