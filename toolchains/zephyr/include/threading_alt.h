// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by the LGPL-2.1 license in LICENSE.
#pragma once
#include <zephyr/kernel.h>

typedef struct mbedtls_platform_mutex_t {
  struct k_mutex mutex;
  bool is_valid;
} mbedtls_platform_mutex_t;

typedef struct mbedtls_platform_condition_variable_t {
  struct k_condvar cond;
  bool is_valid;
} mbedtls_platform_condition_variable_t;
