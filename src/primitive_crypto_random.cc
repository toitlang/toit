// Copyright (C) 2018 Toitware ApS.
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

#include "entropy_mixer.h"
#include "mbedtls_common.h"
#include "objects.h"
#include "objects_inline.h"
#include "primitive.h"
#include "process.h"
#include "tags.h"


namespace toit {

MODULE_IMPLEMENTATION(crypto_random, MODULE_CRYPTO_RANDOM)

PRIMITIVE(random) {
  ARGS(int, size);

  if (size < 0) FAIL(INVALID_ARGUMENT);

  ByteArray* result = process->allocate_byte_array(size);
  if (result == null) FAIL(ALLOCATION_FAILED);

  if (size == 0) return result;

  ByteArray::Bytes bytes(result);
#if !defined(TOIT_EMBEDDED) || defined(CONFIG_TOIT_CRYPTO)
  MbedTlsAllocationCheck allocations;
  bool success = EntropyMixer::instance()->get_entropy(bytes.address(), size);
  // The primitive is run again after a garbage collection.
  if (!success && allocations.has_failed()) FAIL(MALLOC_FAILED);
#else
  bool success = EntropyMixer::instance()->get_entropy(bytes.address(), size);
#endif
  if (!success) {
    FAIL(ERROR);
  }

  return result;
}

}
