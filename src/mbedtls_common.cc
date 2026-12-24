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

#include <mbedtls/asn1.h>
#include <mbedtls/bignum.h>
#include <mbedtls/cipher.h>
#include <mbedtls/ecp.h>
#include <mbedtls/error.h>
#include <mbedtls/md.h>
#include <mbedtls/pem.h>
#include <mbedtls/pk.h>
#include <mbedtls/ssl.h>
#include <mbedtls/x509.h>

#include "mbedtls_common.h"
#include "objects_inline.h"
#include "primitive.h"
#include "process.h"

namespace toit {

bool is_mbedtls_malloc_failure(int err) {
  // For some reason Mbedtls doesn't seem to export this mask.
  static const int MBED_LOW_LEVEL_ERROR_MASK = 0x7f;
  // An error code is the negated sum of a high-level and a low-level code, so
  // negate it before splitting it.
  int lo_error = -(-err & MBED_LOW_LEVEL_ERROR_MASK);
  int hi_error = -(-err & ~MBED_LOW_LEVEL_ERROR_MASK);
  return hi_error == MBEDTLS_ERR_CIPHER_ALLOC_FAILED ||
      hi_error == MBEDTLS_ERR_ECP_ALLOC_FAILED ||
      hi_error == MBEDTLS_ERR_MD_ALLOC_FAILED ||
      lo_error == MBEDTLS_ERR_MPI_ALLOC_FAILED ||
      lo_error == MBEDTLS_ERR_ASN1_ALLOC_FAILED ||
      hi_error == MBEDTLS_ERR_PEM_ALLOC_FAILED ||
      hi_error == MBEDTLS_ERR_PK_ALLOC_FAILED ||
      hi_error == MBEDTLS_ERR_SSL_ALLOC_FAILED ||
      hi_error == MBEDTLS_ERR_X509_ALLOC_FAILED;
}

void mbedtls_error_message(int err, char* buffer, size_t buffer_length) {
  if (((-err) & 0xff80) == -MBEDTLS_ERR_SSL_CA_CHAIN_REQUIRED) {
    strncpy(buffer, "No root certificate provided.\n", buffer_length);
  }
#ifdef TOIT_EMBEDDED
  // On small platforms we don't want to pay the 14k to have all the error
  // messages from MbedTLS, so we just print the code and a link to the
  // explanation.
  else if (err < 0) {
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
