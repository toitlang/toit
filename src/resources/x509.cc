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

#include <mbedtls/error.h>

#include "../primitive.h"
#include "../process.h"
#include "../objects_inline.h"
#include "../resource.h"
#include "../vm.h"

#include "../mbedtls_common.h"
#include "tls.h"
#include "x509.h"

#if !defined(TOIT_EMBEDDED) || defined(CONFIG_TOIT_TLS)
namespace toit {

// A simple whitespace detector tuned for PEM format that doesn't accept exotic
// whitespace characters.
static inline bool is_white_space(int c) {
  return c == ' ' or c == '\n' or c == '\r';
}

bool X509ResourceGroup::is_pem_format(const uint8* data, size_t length) {
  const char HEADER[] = "-----BEGIN ";
  const size_t HEADER_SIZE = sizeof(HEADER) - 1;  // Don't include trailing nul character.
  while (length > 0 && is_white_space(data[0])) {
    length--;
    data++;
  }
  if (length < HEADER_SIZE) return false;
  int cmp = memcmp(char_cast(data), HEADER, HEADER_SIZE);
  return cmp == 0;
}

Object* X509ResourceGroup::parse(Process* process, const uint8_t* encoded, size_t encoded_size, bool in_flash) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  psa_status_t status = ensure_psa_crypto_initialized();
  if (status != PSA_SUCCESS) {
    return tls_error(null, process, status);
  }

  uint8 checksum[Sha::HASH_LENGTH_256];
  { Sha sha256(null, 256);
    if (int error = sha256.add(encoded, encoded_size)) return Sha::error(process, error);
    if (int error = sha256.get(&checksum[0])) return Sha::error(process, error);
  }

  for (Resource* it : resources()) {
    X509Certificate* other = static_cast<X509Certificate*>(it);
    if (memcmp(checksum, other->checksum(), Sha::HASH_LENGTH_256) == 0) {
      other->reference();
      proxy->set_external_address(other);
      return proxy;
    }
  }

  X509Certificate* cert = _new X509Certificate(this);
  if (!cert) FAIL(MALLOC_FAILED);

  MbedTlsAllocationCheck allocations;
  int ret;
  if (is_pem_format(encoded, encoded_size)) {
    ret = mbedtls_x509_crt_parse(cert->cert(), encoded, encoded_size);
  } else if (in_flash) {
    ret = mbedtls_x509_crt_parse_der_nocopy(cert->cert(), encoded, encoded_size);
  } else {
    ret = mbedtls_x509_crt_parse_der(cert->cert(), encoded, encoded_size);
  }
  if (ret != 0) {
    delete cert;
    return allocations.error(process, ret);
  }

  memcpy(cert->checksum(), checksum, Sha::HASH_LENGTH_256);
  register_resource(cert);

  proxy->set_external_address(cert);
  return proxy;
}

Object* X509Certificate::common_name_or_error(Process* process) {
  const mbedtls_asn1_named_data* item = &cert_.subject;
  while (item) {
    // Find OID that corresponds to the CN (CommonName) field of the subject.
    if (item->oid.len == 3 && strncmp("\x55\x04\x03", char_cast(item->oid.p), 3) == 0) {
      // Depending on the ASN.1 type, the name might use another encoding.
      if (!Utils::is_valid_utf_8(item->val.p, item->val.len)) FAIL(ILLEGAL_UTF_8);
      return process->allocate_string_or_error(char_cast(item->val.p), item->val.len);
    }
    item = item->next;
  }
  return process->null_object();
}

MODULE_IMPLEMENTATION(x509, MODULE_X509)

PRIMITIVE(init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  X509ResourceGroup* resource_group = _new X509ResourceGroup(process);
  if (!resource_group) FAIL(MALLOC_FAILED);

  proxy->set_external_address(resource_group);
  return proxy;
}

Object* X509ResourceGroup::get_certificate_data(Process* process, Object* input, bool* needs_delete, const uint8** data_return, size_t* length_return) {
  Blob blob;
  const uint8* data = null;
  size_t length = 0;
  if (is_string(input)) {  // Only for actual strings, not slices of strings.
    // For the PEM format, we must provide a zero-terminated string and
    // the size of the string including the termination character,
    // otherwise the parsing will fail.
    String* str = String::cast(input);
    data = reinterpret_cast<const uint8_t*>(str->as_cstr());
    length = str->length() + 1;
    // Toit strings are stored null terminated.
    ASSERT(data[length - 1] == '\0');
    if (strlen(char_cast(data)) != length - 1) FAIL(INVALID_ARGUMENT);  // String with nulls in it.
    if (!X509ResourceGroup::is_pem_format(data, length)) FAIL(INVALID_ARGUMENT);  // UTF-8 is not compatible with DER format.
  } else if (input->byte_content(process->program(), &blob, STRINGS_OR_BYTE_ARRAYS)) {
    // If we're passed a byte array or a string slice, and it's in
    // PEM format, we hope that it ends with a zero character.
    // Otherwise parsing will fail.
    data = blob.address();
    length = blob.length();
    bool is_pem = X509ResourceGroup::is_pem_format(data, length);
    if (is_pem && (length < 1 || data[length - 1] != '\0')) {
      // We need to add a zero character to the end of the string.
      // We can't do that in place, so we need to allocate a new
      // string.
      uint8* new_data = _new uint8[length + 1];
      if (!new_data) FAIL(MALLOC_FAILED);
      memcpy(new_data, data, length);
      new_data[length] = '\0';
      data = new_data;
      length++;
      *needs_delete = true;
    }
  } else {
    FAIL(WRONG_OBJECT_TYPE);
  }
  *length_return = length;
  *data_return = data;
  return null;
}

PRIMITIVE(parse) {
  ARGS(X509ResourceGroup, resource_group, Object, input);
  HeapTagScope scope(ITERATE_CUSTOM_TAGS + BIGNUM_MALLOC_TAG);

  const uint8_t* data = null;
  size_t length = 0;
  bool needs_delete = false;
  Object* result = X509ResourceGroup::get_certificate_data(process, input, &needs_delete, &data, &length);
  if (result) return result;  // Error.
  bool in_flash = reinterpret_cast<const HeapObject*>(data)->on_program_heap(process);
  result = resource_group->parse(process, data, length, in_flash);
  if (needs_delete) delete[] data;
  return result;
}

PRIMITIVE(get_common_name) {
  ARGS(X509Certificate, cert);
  return cert->common_name_or_error(process);
}

PRIMITIVE(close) {
  ARGS(X509Certificate, cert);
  if (cert->dereference()) {
    cert->resource_group()->unregister_resource(cert);
  }
  cert_proxy->clear_external_address();
  return process->null_object();
}


} // namespace toit
#endif // !defined(TOIT_EMBEDDED) || defined(CONFIG_TOIT_TLS)
