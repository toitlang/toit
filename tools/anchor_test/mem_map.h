// Copyright (C) 2026 Toit contributors.
//
// Map the emulator's anchor buffer to its real EC618 physical address.
// Model the base ID address without a platform-specific linker alias.
#pragma once
#include <stdint.h>
extern uint8_t __toit_anchor_start[];
#define AP_FLASH_XIP_ADDR ((uint32_t)(uintptr_t)__toit_anchor_start - 0x1b1000u)
#define TOIT_BASE_ID_XIP_ADDRESS ((uintptr_t)__toit_anchor_start - 0x21000u)
