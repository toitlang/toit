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

#include "top.h"

#if !defined(TOIT_EMBEDDED) || defined(CONFIG_TOIT_CRYPTO)

#include <atomic>

#define MBEDTLS_ALLOW_PRIVATE_ACCESS
#include <psa/crypto.h>
#include <mbedtls/error.h>
#include <mbedtls/platform.h>
#include <mbedtls/private/bignum.h>
#include <mbedtls/ssl.h>
#include <mbedtls/x509.h>

#include "heap_report.h"
#include "mbedtls_common.h"
#include "objects_inline.h"
#include "os.h"
#include "primitive.h"
#include "process.h"
#include "scheduler.h"
#include "vm.h"

namespace toit {

bool is_mbedtls_malloc_failure(int err) {
  if (err == PSA_ERROR_INSUFFICIENT_MEMORY) return true;
  // For some reason Mbedtls doesn't seem to export this mask.
  static const int MBED_LOW_LEVEL_ERROR_MASK = 0x7f;
  // Error codes are negative so we use or-not instead of and.
  int lo_error = err | ~MBED_LOW_LEVEL_ERROR_MASK;
  int hi_error = err & ~MBED_LOW_LEVEL_ERROR_MASK;
  return hi_error == MBEDTLS_ERR_X509_ALLOC_FAILED ||
      lo_error == MBEDTLS_ERR_MPI_ALLOC_FAILED ||
      hi_error == MBEDTLS_ERR_SSL_ALLOC_FAILED;
}

void mbedtls_error_message(int err, char* buffer, size_t buffer_length) {
  if (((-err) & 0xff80) == -MBEDTLS_ERR_SSL_CA_CHAIN_REQUIRED) {
    strncpy(buffer, "No root certificate provided.\n", buffer_length);
  }
#ifdef TOIT_EMBEDDED
  // On small platforms we don't want to pay the 14k to have all the error
  // messages from MbedTLS, so we just print the code and a link to the
  // explanation.
  else if (err <= -128 && err >= -255) {
    snprintf(buffer, buffer_length, "PSA error %d", err);
  } else if (err < 0) {
    int major = (-err) & 0xff80;
    int minor = (-err) & ~0xff80;
    const char* gist = "https://gist.github.com/erikcorry/b25bdcacf3e0086f8a2afb688420678e";
    if (minor == 0) {
      snprintf(buffer, buffer_length, "Mbedtls high level error 0x%04x - see %s", major, gist);
    } else {
      snprintf(buffer, buffer_length, "Mbedtls high level error 0x%04x, low level error 0x%04x - see %s", major, minor, gist);
    }
  } else {
    snprintf(buffer, buffer_length, "Unknown mbedtls error 0x%x", err);
  }
#else
  else {
    mbedtls_strerror(err, buffer, buffer_length);
  }
#endif
  buffer[buffer_length - 1] = '\0';
}

// The number of allocations of MbedTLS that failed for good.
static std::atomic<uint32> failed_mbedtls_allocations(0);

void* tagging_mbedtls_calloc(size_t nelem, size_t size) {
  // Guard against multiplication overflow and unreasonably large single allocations.
  if (nelem > 0 && size > SIZE_MAX / nelem) return null;
  size_t total_size = nelem * size;
  if (total_size > 256 * 1024) return null;
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + BIGNUM_MALLOC_TAG);
  void* result = calloc(1, total_size);
  // The allocation functions of mbedTLS are global: other users of mbedTLS
  // allocate through this function too, on their own tasks (on the ESP32,
  // the WiFi supplicant with CONFIG_ESP_WIFI_MBEDTLS_CRYPTO). A thread the
  // VM did not create does not collect: it gets null, as from mbedTLS's own
  // calloc, and mbedTLS reports the failure to its caller.
  // On a thread of the VM that is not a scheduler thread (the TLS thread,
  // the NimBLE host under LE Secure Connections pairing) the collection
  // runs on a scheduler thread while this one waits (bounded).
  // Also guard with OS::prepare_timed_wait(): platform threads such as
  // app_main, lwip, and sys_evt call Thread::ensure_system_thread() without
  // a pre-allocated timed-wait timer, so a first timed wait under OOM would
  // otherwise fail fatally. On spawned VM threads prepare_timed_wait() is a
  // fast O(1) null check.
  if (!result && Thread::current_or_null() != null) {
    if (OS::prepare_timed_wait()) {
      VM::current()->scheduler()->gc_on_scheduler_thread();
      result = calloc(1, total_size);
    }
    if (!result) failed_mbedtls_allocations++;
  }
  return result;
}

void tagging_mbedtls_free(void* address) {
  free(address);
}

psa_status_t ensure_psa_crypto_initialized() {
  Locker locker(OS::tls_mutex());
#if defined(MBEDTLS_PLATFORM_MEMORY) && !defined(MBEDTLS_PLATFORM_CALLOC_MACRO)
  static bool allocator_installed = false;
  if (!allocator_installed) {
    mbedtls_platform_set_calloc_free(tagging_mbedtls_calloc, tagging_mbedtls_free);
    allocator_installed = true;
  }
#endif
  return psa_crypto_init();
}

MbedTlsAllocationCheck::MbedTlsAllocationCheck()
    : failures_at_start_(failed_mbedtls_allocations) {}

bool MbedTlsAllocationCheck::has_failed() const {
  return failed_mbedtls_allocations != failures_at_start_;
}

Object* MbedTlsAllocationCheck::error(Process* process, int err) const {
  if (has_failed()) FAIL(MALLOC_FAILED);
  return mbedtls_error(process, err);
}

Object* mbedtls_error(Process* process, int err) {
  if (is_mbedtls_malloc_failure(err)) FAIL(MALLOC_FAILED);
  static const size_t BUFFER_LEN = 400;
  char buffer[BUFFER_LEN];
  mbedtls_error_message(err, buffer, BUFFER_LEN);
  String* str = process->allocate_string(buffer);
  if (str == null) FAIL(ALLOCATION_FAILED);
  return Primitive::mark_as_error(str);
}

}  // namespace toit

#endif  // !defined(TOIT_EMBEDDED) || defined(CONFIG_TOIT_CRYPTO)
