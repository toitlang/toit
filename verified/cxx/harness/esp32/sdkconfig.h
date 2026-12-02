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

// The firmware configuration's sdkconfig.h for the model-checker jobs in the
// ESP32 configuration (run.sh's ILP32-esp32 variants; harness/device_esp32.h):
// the Kconfig values of the classic ESP32 firmware the sandbox claim is about
// (verified/tools/device_config.sh esp32) that the sources these jobs compile
// read. device-check.sh (section cxx-device) compares every value here
// with the classic ESP32 configuration's generated sdkconfig.h, and checks
// that the names listed undefined are undefined there.
//
// The three floor settings are not one firmware's values but every value
// their Kconfig ranges allow (toolchains/idf/components/toit/Kconfig: range 0
// 1024, in KB): each is a harness variable, nondeterministic within that
// range (device_esp32.h), so a job proves its property for every firmware
// configuration. device-check.sh checks that each device configuration's
// value lies in the range.

#pragma once

// The floor settings, symbolic (device_esp32.h).
extern int cxxv_sandbox_heap_floor_kb;
extern int cxxv_sandbox_growth_headroom_kb;
extern int cxxv_sandbox_start_kb;
#define CONFIG_TOIT_SANDBOX_HEAP_FLOOR_KB cxxv_sandbox_heap_floor_kb
#define CONFIG_TOIT_SANDBOX_GROWTH_HEADROOM_KB cxxv_sandbox_growth_headroom_kb
#define CONFIG_TOIT_SANDBOX_START_KB cxxv_sandbox_start_kb
// device-check.sh: range CONFIG_TOIT_SANDBOX_HEAP_FLOOR_KB 0 1024
// device-check.sh: range CONFIG_TOIT_SANDBOX_GROWTH_HEADROOM_KB 0 1024
// device-check.sh: range CONFIG_TOIT_SANDBOX_START_KB 0 1024

// The classic ESP32 firmware's values (an undefined one is listed as
// undefined).
#define CONFIG_TOIT_HEARTBEAT_S 0
#define CONFIG_TOIT_INTERPRETER_IN_IRAM 1
#define CONFIG_TOIT_BYTE_DISPLAY 1
#define CONFIG_TOIT_BIT_DISPLAY 1
#define CONFIG_TOIT_FONT 1
#define CONFIG_TOIT_ZLIB_RLE 1
// device-check.sh: undefined CONFIG_TOIT_INTERPRETER_HELPERS_IN_IRAM
// device-check.sh: undefined CONFIG_TOIT_SANDBOX_GC_FOOTPRINT
// device-check.sh: undefined CONFIG_TOIT_HEAP_REPORT_IDF_DETAIL
// device-check.sh: undefined CONFIG_TOIT_FULL_ZLIB
// device-check.sh: undefined CONFIG_TOIT_AUDIO
// device-check.sh: undefined CONFIG_TOIT_AUDIO_EXTRA
// device-check.sh: undefined CONFIG_TOIT_AUDIO_FLOAT_FFT
