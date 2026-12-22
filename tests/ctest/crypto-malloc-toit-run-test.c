// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

#include <errno.h>
#include <stdatomic.h>
#include <stdbool.h>
#include <stddef.h>
#include <stdint.h>
#include <stdio.h>
#include <stdlib.h>

#include "../../include/toit/toit.h"

// Lets the Toit program inject allocation failures: a request with the
// little-endian number N makes the N'th calloc and the one after it fail.
// MbedTLS allocates with calloc, and the allocator we install for it tries
// twice. The reply says whether the previous failures happened, and whether
// failures are supported at all.

#ifdef __has_feature
#if __has_feature(address_sanitizer) || __has_feature(thread_sanitizer)
#define HAS_SANITIZER 1
#endif
#endif

#if defined(__GLIBC__) && !defined(__SANITIZE_ADDRESS__) && !defined(__SANITIZE_THREAD__) && !defined(HAS_SANITIZER)
#define SUPPORTED 1
#else
#define SUPPORTED 0
#endif

static atomic_int countdown = 0;
static atomic_int failures = 0;
// The handler runs on a thread of the scheduler, so the primitives can run on the same one.
static __thread bool is_replying = false;

#if SUPPORTED
extern void* __libc_calloc(size_t count, size_t size);

// Provided by the linker.
extern char __executable_start;
extern char etext;

static bool is_in_executable(void* address) {
  return (char*) address >= &__executable_start && (char*) address < &etext;
}

void* calloc(size_t count, size_t size) {
  // The VM allocates byte arrays as elements of size 1. Leave them alone, and
  // also the shared libraries, since glibc aborts in some cases.
  if (atomic_load(&countdown) > 0 && size != 1 && !is_replying && is_in_executable(__builtin_return_address(0))) {
    int remaining = atomic_fetch_sub(&countdown, 1);
    if (remaining == 1 || remaining == 2) {
      atomic_fetch_add(&failures, 1);
      errno = ENOMEM;
      return NULL;
    }
  }
  return __libc_calloc(count, size);
}
#endif

static toit_err_t on_rpc_request(void* user_data, int sender, int function, toit_msg_request_handle_t handle, uint8_t* data, int length) {
  int position = data[0] | (data[1] << 8);
  atomic_store(&countdown, 0);
  data[0] = SUPPORTED;
  data[1] = atomic_exchange(&failures, 0);
  is_replying = true;
  // Before the reply, since the Toit program continues when it gets it.
  if (position > 0) atomic_store(&countdown, position + 1);
  if (toit_msg_request_reply(handle, data, length, true) != TOIT_OK) {
    printf("unable to reply\n");
  }
  is_replying = false;
  return TOIT_OK;
}

static void __attribute__((constructor)) init() {
  toit_msg_cbs_t cbs = TOIT_MSG_EMPTY_CBS();
  cbs.on_rpc_request = on_rpc_request;
  toit_msg_add_handler("toit.io/crypto-malloc-test", NULL, cbs);
}
