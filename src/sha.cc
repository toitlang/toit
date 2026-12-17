// Copyright (C) 2019 Toitware ApS.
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

#include "sha.h"
#include "primitive.h"
#include "process.h"

namespace toit {

static psa_algorithm_t algorithm_for_bits(int bits) {
  switch (bits) {
    case 224: return PSA_ALG_SHA_224;
    case 256: return PSA_ALG_SHA_256;
    case 384: return PSA_ALG_SHA_384;
    case 512: return PSA_ALG_SHA_512;
    default:
      UNREACHABLE();
  }
}

Sha::Sha(SimpleResourceGroup* group, int bits)
    : SimpleResource(group)
    , bits_(bits)
    , status_(0)
    , operation_(PSA_HASH_OPERATION_INIT) {
  ASSERT(bits == 224 || bits == 256 || bits == 384 || bits == 512);
  psa_status_t init_status = psa_crypto_init();
  if (init_status != PSA_SUCCESS) {
    status_ = static_cast<int>(init_status);
    return;
  }
  status_ = static_cast<int>(psa_hash_setup(&operation_, algorithm_for_bits(bits)));
}

Sha::Sha(const Sha* parent)
    : SimpleResource(static_cast<SimpleResourceGroup*>(parent->resource_group()))
    , bits_(parent->bits_)
    , status_(parent->status_)
    , operation_(PSA_HASH_OPERATION_INIT) {
  if (status_ == 0) {
    status_ = static_cast<int>(psa_hash_clone(&parent->operation_, &operation_));
  }
}

Sha::~Sha() {
  psa_hash_abort(&operation_);
}

int Sha::add(const uint8* contents, intptr_t extra) {
  if (status_ != 0 || extra == 0) return status_;
  status_ = static_cast<int>(psa_hash_update(&operation_, contents, extra));
  return status_;
}

int Sha::get(uint8_t* hash) {
  if (status_ != 0) return status_;
  uint8 buffer[HASH_LENGTH_512];
  size_t hash_len = 0;
  status_ = static_cast<int>(psa_hash_finish(&operation_, buffer, sizeof(buffer), &hash_len));
  if (status_ != 0) return status_;
  ASSERT(hash_len == static_cast<size_t>(bits_ >> 3));
  memcpy(hash, buffer, bits_ >> 3);
  return 0;
}

Object* Sha::error(Process* process, int code) {
  if (code == -1 || code == PSA_ERROR_INSUFFICIENT_MEMORY) FAIL(MALLOC_FAILED);
  char message[64];
  snprintf(message, sizeof(message), "SHA operation failed (%d)", code);
  String* error = process->allocate_string(message);
  if (error == null) FAIL(ALLOCATION_FAILED);
  return Primitive::mark_as_error(error);
}

}
