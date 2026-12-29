// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.

// Threading alt implementation for mbedTLS / TF-PSA-Crypto on FreeRTOS/EC618.
// Provides mutex and condition variable types backed by FreeRTOS semaphores.

#ifndef THREADING_ALT_H
#define THREADING_ALT_H

#include "FreeRTOS.h"
#include "semphr.h"

struct toit_ec618_cond_waiter {
  SemaphoreHandle_t semaphore;
  struct toit_ec618_cond_waiter* next;
};

typedef struct mbedtls_platform_mutex_t {
  SemaphoreHandle_t mutex;
  char is_valid;
} mbedtls_platform_mutex_t;

typedef struct mbedtls_platform_condition_variable_t {
  SemaphoreHandle_t mutex;
  struct toit_ec618_cond_waiter* waiters;
  char is_valid;
} mbedtls_platform_condition_variable_t;

#endif // THREADING_ALT_H
