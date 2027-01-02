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

#include "top.h"

#include <mbedtls/build_info.h>
#include <mbedtls/platform_util.h>
#include <psa/crypto.h>

#if defined(MBEDTLS_ENTROPY_C)
#define MBEDTLS_ALLOW_PRIVATE_ACCESS
#include <mbedtls/error.h>
#include <mbedtls/private/entropy.h>
#elif defined(TOIT_ESP32)
#include <esp_random.h>
#endif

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
#if defined(MBEDTLS_ENTROPY_C)
    mbedtls_entropy_init(&context_);
#endif
#else
    // On these embedded ports, static constructors run before the runtime is ready,
    // so we can't allocate a mutex here. set_up is called during the
    // single-threaded VM startup, after the OS and mbedTLS threading setup.
    : mutex_(null) {
#endif
  }

  ~EntropyMixer() {
    if (mutex_) {
#if defined(MBEDTLS_ENTROPY_C)
      mbedtls_entropy_free(&context_);
#endif
      OS::dispose(mutex_);
    }
  }

#if defined(TOIT_EC618) || defined(TOIT_ZEPHYR)
  void set_up() {
    ASSERT(mutex_ == null);
    // Level 1 (do not nest with OS::tls_mutex()): OOM inside Mbed TLS calls Scheduler::gc (level 2).
    mutex_ = OS::allocate_mutex(1, "Entropy mutex");
#if defined(MBEDTLS_ENTROPY_C)
    mbedtls_entropy_init(&context_);
#endif
  }
#endif

  void add_entropy_byte(int datum) {
    const uint8 d = datum;
    add_entropy(&d, 1);
  }

  void add_entropy(const uint8* data, size_t size) {
    ASSERT(mutex_ != null);
    Locker locker(mutex_);
#if defined(MBEDTLS_ENTROPY_C)
    mbedtls_entropy_update_manual(&context_, data, size);
#else
    if (psa_crypto_init() != PSA_SUCCESS) return;
    psa_hash_operation_t op = PSA_HASH_OPERATION_INIT;
    psa_status_t status = psa_hash_setup(&op, PSA_ALG_SHA_256);
    if (status == PSA_SUCCESS) {
      status = psa_hash_update(&op, manual_pool_, sizeof(manual_pool_));
    }
    if (status == PSA_SUCCESS && size > 0) {
      status = psa_hash_update(&op, data, size);
    }
    size_t len = 0;
    if (status == PSA_SUCCESS) {
      status = psa_hash_finish(&op, manual_pool_, sizeof(manual_pool_), &len);
    }
    if (status == PSA_SUCCESS) {
      has_manual_entropy_ = true;
    } else {
      psa_hash_abort(&op);
    }
#endif
  }

  bool get_entropy(uint8* data, size_t size) {
    ASSERT(mutex_ != null);
    Locker locker(mutex_);
#if defined(MBEDTLS_ENTROPY_C)
    size_t offset = 0;
    while (offset < size) {
      size_t chunk = Utils::min(size - offset, static_cast<size_t>(MBEDTLS_ENTROPY_BLOCK_SIZE));
      if (mbedtls_entropy_func(&context_, data + offset, chunk) != 0) {
        // If MbedTLS runs out of memory it leaves an unusable context behind, and
        // the next use would crash. Start again. The hardware sources are always
        // polled before the entropy is used.
        mbedtls_entropy_free(&context_);
        mbedtls_entropy_init(&context_);
        return false;
      }
      offset += chunk;
    }
    return true;
#else
#if defined(TOIT_ESP32)
    esp_fill_random(data, size);
#else
    if (psa_crypto_init() != PSA_SUCCESS ||
        psa_generate_random(data, size) != PSA_SUCCESS) {
      return false;
    }
#endif
    if (has_manual_entropy_ && size > 0) {
      if (psa_crypto_init() != PSA_SUCCESS) return false;
      size_t offset = 0;
      while (offset < size) {
        counter_++;
        uint8 block[32];
        size_t len = 0;
        psa_hash_operation_t op = PSA_HASH_OPERATION_INIT;
        psa_status_t status = psa_hash_setup(&op, PSA_ALG_SHA_256);
        if (status == PSA_SUCCESS) {
          status = psa_hash_update(&op, manual_pool_, sizeof(manual_pool_));
        }
        if (status == PSA_SUCCESS) {
          status = psa_hash_update(&op, reinterpret_cast<const uint8*>(&counter_), sizeof(counter_));
        }
        if (status == PSA_SUCCESS) {
          status = psa_hash_finish(&op, block, sizeof(block), &len);
        }
        if (status != PSA_SUCCESS) {
          psa_hash_abort(&op);
          mbedtls_platform_zeroize(block, sizeof(block));
          return false;
        }
        size_t chunk = Utils::min(size - offset, len);
        for (size_t i = 0; i < chunk; i++) {
          data[offset + i] ^= block[i];
        }
        mbedtls_platform_zeroize(block, sizeof(block));
        offset += chunk;
      }
      // Ratchet manual_pool_ forward for backtracking resistance.
      counter_++;
      uint8 next_pool[32];
      size_t next_len = 0;
      psa_hash_operation_t op = PSA_HASH_OPERATION_INIT;
      psa_status_t status = psa_hash_setup(&op, PSA_ALG_SHA_256);
      if (status == PSA_SUCCESS) {
        status = psa_hash_update(&op, manual_pool_, sizeof(manual_pool_));
      }
      if (status == PSA_SUCCESS) {
        status = psa_hash_update(&op, reinterpret_cast<const uint8*>(&counter_), sizeof(counter_));
      }
      if (status == PSA_SUCCESS) {
        status = psa_hash_finish(&op, next_pool, sizeof(next_pool), &next_len);
      }
      if (status != PSA_SUCCESS || next_len != sizeof(manual_pool_)) {
        psa_hash_abort(&op);
        mbedtls_platform_zeroize(next_pool, sizeof(next_pool));
        return false;
      }
      memcpy(manual_pool_, next_pool, sizeof(manual_pool_));
      mbedtls_platform_zeroize(next_pool, sizeof(next_pool));
    }
    return true;
#endif
  }

  static EntropyMixer* instance() { return &instance_; }

 private:
#if defined(MBEDTLS_ENTROPY_C)
  mbedtls_entropy_context context_;
#else
  uint8 manual_pool_[32] = {};
  uint64 counter_ = 0;
  bool has_manual_entropy_ = false;
#endif
  Mutex* mutex_;
  static EntropyMixer instance_;
};

}
