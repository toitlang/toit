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

#include "top.h"

namespace toit {

class Object;
class Process;

// These numbers must stay in sync with constants in aes.toit.
enum AeadAlgorithmType {
  ALGORITHM_AES_GCM = 0,
  ALGORITHM_CHACHA20_POLY1305 = 1,
  NUMBER_OF_ALGORITHM_TYPES = 2
};

// Whether an MbedTLS error code reports a failed allocation.
bool is_mbedtls_malloc_failure(int err);

// Writes a description of the MbedTLS error code to the buffer.
void mbedtls_error_message(int err, char* buffer, size_t buffer_length);

// The primitive error for an MbedTLS error code: MALLOC_FAILED for failed
// allocations, otherwise a string describing the error.
Object* mbedtls_error(Process* process, int err);

// Allocator for MbedTLS that tags its allocations and collects garbage
// when an allocation fails.
void* tagging_mbedtls_calloc(size_t nelem, size_t size);
void tagging_mbedtls_free(void* address);

// Installs the allocator (once) and initializes the PSA crypto core.
// Used by the crypto primitives and the TLS code.
int32_t ensure_psa_crypto_initialized();  // Returns a psa_status_t.

// Detects that an allocation of MbedTLS failed on this thread since this object
// was created. Failures on other threads don't count, as the errors of this
// thread have nothing to do with them.
//
// The error codes of MbedTLS don't tell reliably. For example, parsing a key
// tries several formats and reports an invalid key if none of them succeeds,
// whatever the reason was. A primitive that reports a failed allocation as
// such is run again after a garbage collection of its own process, which the
// allocator itself can't do.
//
// Only sees allocations with the allocator that $ensure_psa_crypto_initialized
// installs.
class MbedTlsAllocationCheck {
 public:
  MbedTlsAllocationCheck();

  bool has_failed() const;

  // Like mbedtls_error, but MALLOC_FAILED if an allocation failed.
  Object* error(Process* process, int err) const;

 private:
  uint32 failures_at_start_;
};

}  // namespace toit
