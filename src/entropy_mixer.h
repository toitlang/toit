// Copyright (C) 2020 Toitware ApS.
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

#define MBEDTLS_ALLOW_PRIVATE_ACCESS
#include <mbedtls/error.h>
#include <mbedtls/entropy.h>

#include "top.h"
#include "os.h"
#include "utils.h"

namespace toit {

// A VM-global entropy mixer for random numbers.  Each process
// also has an entropy mixer if it starts TLS connections, but
// those are used by the TLS library and it does not do locking
// so we can't use those for a system-wide entropy mixer.
class EntropyMixer {
 public:
  EntropyMixer()
#if !defined(TOIT_EC618) && !defined(TOIT_ZEPHYR)
    // Level 1 (do not nest with OS::tls_mutex()): OOM inside Mbed TLS calls Scheduler::gc (level 2).
    : mutex_(OS::allocate_mutex(1, "Entropy mutex")) {
    mbedtls_entropy_init(&context_);
#else
    // On these embedded ports, static constructors run before the runtime is ready,
    // so we can't allocate a mutex here. set_up is called during the
    // single-threaded VM startup, after the OS and mbedTLS threading setup.
    : mutex_(null) {
#endif
  }

  ~EntropyMixer() {
    if (mutex_) {
      mbedtls_entropy_free(&context_);
      OS::dispose(mutex_);
    }
  }

#if defined(TOIT_EC618) || defined(TOIT_ZEPHYR)
  void set_up() {
    ASSERT(mutex_ == null);
    // Level 1 (do not nest with OS::tls_mutex()): OOM inside Mbed TLS calls Scheduler::gc (level 2).
    mutex_ = OS::allocate_mutex(1, "Entropy mutex");
    mbedtls_entropy_init(&context_);
  }
#endif

  void add_entropy_byte(int datum) {
    const uint8 d = datum;
    add_entropy(&d, 1);
  }

  void add_entropy(const uint8* data, size_t size) {
    ASSERT(mutex_ != null);
    Locker locker(mutex_);
    mbedtls_entropy_update_manual(&context_, data, size);
  }

  bool get_entropy(uint8* data, size_t size) {
    ASSERT(mutex_ != null);
    Locker locker(mutex_);
    while (size > 0) {
      size_t chunk = Utils::min(size, static_cast<size_t>(MBEDTLS_ENTROPY_BLOCK_SIZE));
      int result = mbedtls_entropy_func(&context_, data, chunk);
      if (result != 0) {
        // If MbedTLS runs out of memory it leaves an unusable context behind, and
        // the next use would crash. Start again. The hardware sources are always
        // polled before the entropy is used.
        mbedtls_entropy_free(&context_);
        mbedtls_entropy_init(&context_);
        return false;
      }
      data += chunk;
      size -= chunk;
    }
    return true;
  }

  static EntropyMixer* instance() { return &instance_; }

 private:
  mbedtls_entropy_context context_;
  Mutex* mutex_;
  static EntropyMixer instance_;
};

}
