// Copyright (C) 2018 Toit contributors.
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

#if !defined(TOIT_EMBEDDED)
#define CONFIG_TOIT_CRYPTO_EXTRA 1
#endif

#define MBEDTLS_ALLOW_PRIVATE_ACCESS
#include <psa/crypto.h>
#include <mbedtls/psa_util.h>
#include <mbedtls/pk.h>
#include <mbedtls/platform_util.h>
#include <mbedtls/private/bignum.h>
#include <mbedtls/private/ecdsa.h>
#include <mbedtls/private/ecp.h>
#include <mbedtls/private/rsa.h>

#include "aes.h"
#include "objects.h"
#include "objects_inline.h"
#include "primitive.h"
#include "process.h"
#include "resource.h"
#include "mbedtls_common.h"
#include "sha1.h"
#include "blake2s.h"
#include "sha.h"
#include "siphash.h"
#include "tags.h"
#include "vm.h"
#include "scheduler.h"
#include "os.h"
#include "event_sources/async.h"

#if defined(PSA_WANT_ALG_CHACHA20_POLY1305) || (defined(MBEDTLS_CHACHAPOLY_C) && defined(MBEDTLS_CHACHA20_C)) || (defined(CONFIG_MBEDTLS_POLY1305_C) && defined(CONFIG_MBEDTLS_CHACHA20_C))
#define SUPPORT_CHACHA20_POLY1305 1
#else
#define SUPPORT_CHACHA20_POLY1305 0
#endif

// From mbedtls/library/pkwrite.h
#define RSA_PUB_DER_MAX_BYTES  (38 + 2 * MBEDTLS_MPI_MAX_SIZE)
#define RSA_PRV_DER_MAX_BYTES  (47 + 3 * MBEDTLS_MPI_MAX_SIZE + 5 * (MBEDTLS_MPI_MAX_SIZE / 2 + MBEDTLS_MPI_MAX_SIZE % 2))

namespace toit {

MODULE_IMPLEMENTATION(crypto, MODULE_CRYPTO)

PRIMITIVE(sha1_start) {
  ARGS(SimpleResourceGroup, group);
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  Sha1* sha1 = _new Sha1(group);
  if (!sha1) FAIL(MALLOC_FAILED);
  proxy->set_external_address(sha1);
  return proxy;
}

PRIMITIVE(sha1_clone) {
  ARGS(Sha1, parent);
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  Sha1* child = _new Sha1(static_cast<SimpleResourceGroup*>(parent->resource_group()));
  if (!child) FAIL(MALLOC_FAILED);
  parent->clone(child);
  proxy->set_external_address(child);
  return proxy;
}

PRIMITIVE(sha1_add) {
  ARGS(Sha1, sha1, Blob, data, word, from, word, to);

  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_RANGE);
  sha1->add(data.address() + from, to - from);
  return process->null_object();
}

PRIMITIVE(sha1_get) {
  ARGS(Sha1, sha1);
  ByteArray* result = process->allocate_byte_array(20);
  if (result == null) FAIL(ALLOCATION_FAILED);
  uint8 hash[20];
  sha1->get_hash(hash);
  memcpy(ByteArray::Bytes(result).address(), hash, 20);
  sha1->resource_group()->unregister_resource(sha1);
  sha1_proxy->clear_external_address();
  return result;
}

PRIMITIVE(blake2s_start) {
#ifdef CONFIG_TOIT_CRYPTO_EXTRA
  ARGS(SimpleResourceGroup, group, Blob, key, word, output_length);
  if (key.length() > Blake2s::BLOCK_SIZE) FAIL(INVALID_ARGUMENT);
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  Blake2s* blake = _new Blake2s(group, key.length(), output_length);
  if (!blake) FAIL(MALLOC_FAILED);
  if (key.length() > 0) {
    uint8 padded_key[Blake2s::BLOCK_SIZE];
    memset(padded_key, 0, Blake2s::BLOCK_SIZE);
    memcpy(padded_key, key.address(), key.length());
    blake->add(padded_key, Blake2s::BLOCK_SIZE);
  }
  proxy->set_external_address(blake);
  return proxy;
#else
  FAIL(UNIMPLEMENTED);
#endif
}

PRIMITIVE(blake2s_clone) {
#ifdef CONFIG_TOIT_CRYPTO_EXTRA
  ARGS(Blake2s, parent);
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  Blake2s* child = _new Blake2s(static_cast<SimpleResourceGroup*>(parent->resource_group()), 0, 0);
  if (!child) FAIL(MALLOC_FAILED);
  parent->clone(child);
  proxy->set_external_address(child);
  return proxy;
#else
  FAIL(UNIMPLEMENTED);
#endif
}

PRIMITIVE(blake2s_add) {
#ifdef CONFIG_TOIT_CRYPTO_EXTRA
  ARGS(Blake2s, blake, Blob, data, word, from, word, to);

  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_RANGE);
  blake->add(data.address() + from, to - from);
  return process->null_object();
#else
  FAIL(UNIMPLEMENTED);
#endif
}

PRIMITIVE(blake2s_get) {
#ifdef CONFIG_TOIT_CRYPTO_EXTRA
  ARGS(Blake2s, blake, word, size);
  if (!(1 <= size && size <= Blake2s::MAX_HASH_SIZE)) FAIL(INVALID_ARGUMENT);
  ByteArray* result = process->allocate_byte_array(size);
  if (result == null) FAIL(ALLOCATION_FAILED);
  uint8 hash[Blake2s::MAX_HASH_SIZE];
  blake->get_hash(hash);
  memcpy(ByteArray::Bytes(result).address(), hash, size);
  blake->resource_group()->unregister_resource(blake);
  blake_proxy->clear_external_address();
  return result;
#else
  FAIL(UNIMPLEMENTED);
#endif
}

PRIMITIVE(sha_start) {
  ARGS(SimpleResourceGroup, group, int, bits);
  if (bits != 224 && bits != 256 && bits != 384 && bits != 512) FAIL(INVALID_ARGUMENT);
  psa_status_t status = ensure_psa_crypto_initialized();
  if (status != PSA_SUCCESS) return Sha::error(process, static_cast<int>(status));
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  Sha* sha = _new Sha(group, bits);
  if (!sha) FAIL(MALLOC_FAILED);
  if (int error = sha->status()) {
    group->unregister_resource(sha);
    return Sha::error(process, error);
  }
  proxy->set_external_address(sha);
  return proxy;
}

PRIMITIVE(sha_clone) {
  ARGS(Sha, parent);
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  Sha* child = _new Sha(parent);
  if (!child) FAIL(MALLOC_FAILED);
  if (int error = child->status()) {
    parent->resource_group()->unregister_resource(child);
    return Sha::error(process, error);
  }
  proxy->set_external_address(child);
  return proxy;
}


PRIMITIVE(sha_add) {
  ARGS(Sha, sha, Blob, data, word, from, word, to);
  if (!sha) FAIL(INVALID_ARGUMENT);
  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_RANGE);
  if (int error = sha->add(data.address() + from, to - from)) return Sha::error(process, error);
  return process->null_object();
}

PRIMITIVE(sha_get) {
  ARGS(Sha, sha);
  ByteArray* result = process->allocate_byte_array(sha->hash_length());
  if (result == null) FAIL(ALLOCATION_FAILED);
  ByteArray::Bytes bytes(result);
  if (int error = sha->get(bytes.address())) return Sha::error(process, error);
  sha->resource_group()->unregister_resource(sha);
  sha_proxy->clear_external_address();
  return result;
}

PRIMITIVE(siphash_start) {
#ifdef CONFIG_TOIT_CRYPTO_EXTRA
  ARGS(SimpleResourceGroup, group, Blob, key, word, output_length, int, c_rounds, int, d_rounds);
  if (output_length != 8 && output_length != 16) FAIL(INVALID_ARGUMENT);
  if (key.length() < 16) FAIL(INVALID_ARGUMENT);
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  Siphash* siphash = _new Siphash(group, key.address(), output_length, c_rounds, d_rounds);
  if (!siphash) FAIL(MALLOC_FAILED);
  proxy->set_external_address(siphash);
  return proxy;
#else
  FAIL(UNIMPLEMENTED);
#endif
}

PRIMITIVE(siphash_clone) {
#ifdef CONFIG_TOIT_CRYPTO_EXTRA
  ARGS(Siphash, parent);
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  Siphash* child = _new Siphash(parent);
  if (!child) FAIL(MALLOC_FAILED);
  proxy->set_external_address(child);
  return proxy;
#else
  FAIL(UNIMPLEMENTED);
#endif
}

PRIMITIVE(siphash_add) {
#ifdef CONFIG_TOIT_CRYPTO_EXTRA
  ARGS(Siphash, siphash, Blob, data, word, from, word, to);

  if (from < 0 || from > to || to > data.length()) FAIL(OUT_OF_RANGE);
  siphash->add(data.address() + from, to - from);
  return process->null_object();
#else
  FAIL(UNIMPLEMENTED);
#endif
}

PRIMITIVE(siphash_get) {
#ifdef CONFIG_TOIT_CRYPTO_EXTRA
  ARGS(Siphash, siphash);
  ByteArray* result = process->allocate_byte_array(siphash->output_length());
  if (result == null) FAIL(ALLOCATION_FAILED);
  siphash->get_hash(ByteArray::Bytes(result).address());
  siphash->resource_group()->unregister_resource(siphash);
  siphash_proxy->clear_external_address();
  return result;
#else
  FAIL(UNIMPLEMENTED);
#endif
}

/**
AEAD (Authenticated encryption with associated data).
This is used for popular TLS symmetric (post-handshake) crypto operations like
  TLS_AES_128_GCM_SHA256.
*/
class AeadContext : public SimpleResource {
 public:
  TAG(AeadContext);
  AeadContext(SimpleResourceGroup* group,
              mbedtls_svc_key_id_t key_id,
              psa_algorithm_t alg,
              bool encrypt)
      : SimpleResource(group)
      , key_id_(key_id)
      , alg_(alg)
      , operation_(PSA_AEAD_OPERATION_INIT)
      , encrypt_(encrypt) {}

  virtual ~AeadContext();

  static const word NONCE_SIZE = 12;
  static const word BLOCK_SIZE = 16;
  static const word TAG_SIZE = 16;

  inline mbedtls_svc_key_id_t key_id() const { return key_id_; }
  inline psa_algorithm_t alg() const { return alg_; }
  inline psa_aead_operation_t* operation() { return &operation_; }
  inline bool is_encrypt() const { return encrypt_; }
  inline bool currently_generating_message() const { return currently_generating_message_; }
  inline void set_currently_generating_message() {
    currently_generating_message_ = true;
    length_ = 0;
    mbedtls_platform_zeroize(buffered_data_, sizeof(buffered_data_));
  }
  inline void finish_message() {
    psa_aead_abort(&operation_);
    operation_ = PSA_AEAD_OPERATION_INIT;
    currently_generating_message_ = false;
    length_ = 0;
    mbedtls_platform_zeroize(buffered_data_, sizeof(buffered_data_));
  }
  inline void increment_length(word by) { length_ += by; }
  inline uint8* buffered_data() { return buffered_data_; }
  inline word number_of_buffered_bytes() const { return length_ & (BLOCK_SIZE - 1); }
  psa_status_t update(word size, const uint8* input_data, uint8* output_data, size_t output_size, size_t* output_length);

 private:
  uint8 buffered_data_[BLOCK_SIZE];
  bool currently_generating_message_ = false;
  uint64_t length_ = 0;
  mbedtls_svc_key_id_t key_id_;
  psa_algorithm_t alg_;
  psa_aead_operation_t operation_;
  bool encrypt_;
};

psa_status_t AeadContext::update(word size, const uint8* input_data, uint8* output_data, size_t output_size, size_t* output_length) {
  *output_length = 0;
  if (size == 0) return PSA_SUCCESS;
  return psa_aead_update(&operation_, input_data, static_cast<size_t>(size), output_data, output_size, output_length);
}



AeadContext::~AeadContext() {
  psa_aead_abort(&operation_);
  if (!mbedtls_svc_key_id_is_null(key_id_)) {
    psa_destroy_key(key_id_);
    key_id_ = MBEDTLS_SVC_KEY_ID_INIT;
  }
  mbedtls_platform_zeroize(buffered_data_, sizeof(buffered_data_));
}

PRIMITIVE(aead_init) {
  ARGS(SimpleResourceGroup, group, Blob, key, int, algorithm, bool, encrypt);
  if (!(0 <= algorithm && algorithm < NUMBER_OF_ALGORITHM_TYPES)) {
    FAIL(INVALID_ARGUMENT);
  }

  psa_key_type_t key_type;
  psa_algorithm_t psa_alg;

  switch (algorithm) {
    case ALGORITHM_AES_GCM:
      if (key.length() != 16 && key.length() != 24 && key.length() != 32) {
        FAIL(INVALID_ARGUMENT);
      }
      key_type = PSA_KEY_TYPE_AES;
      psa_alg = PSA_ALG_GCM;
      break;
#if SUPPORT_CHACHA20_POLY1305
    case ALGORITHM_CHACHA20_POLY1305:
      if (key.length() != 32) FAIL(INVALID_ARGUMENT);
      key_type = PSA_KEY_TYPE_CHACHA20;
      psa_alg = PSA_ALG_CHACHA20_POLY1305;
      break;
#endif
    default:
      FAIL(UNIMPLEMENTED);
  }

  psa_status_t status = ensure_psa_crypto_initialized();
  if (status != PSA_SUCCESS) return mbedtls_error(process, status);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  psa_key_attributes_t attributes = PSA_KEY_ATTRIBUTES_INIT;
  Defer reset_attributes{ [&attributes] { psa_reset_key_attributes(&attributes); } };
  psa_set_key_type(&attributes, key_type);
  psa_set_key_bits(&attributes, key.length() * BYTE_BIT_SIZE);
  psa_set_key_usage_flags(&attributes, encrypt ? PSA_KEY_USAGE_ENCRYPT : PSA_KEY_USAGE_DECRYPT);
  psa_set_key_algorithm(&attributes, psa_alg);

  mbedtls_svc_key_id_t key_id = MBEDTLS_SVC_KEY_ID_INIT;
  status = psa_import_key(&attributes, key.address(), key.length(), &key_id);
  if (status != PSA_SUCCESS) return mbedtls_error(process, status);

  AeadContext* aead_context = _new AeadContext(group, key_id, psa_alg, encrypt);
  if (!aead_context) {
    psa_destroy_key(key_id);
    FAIL(MALLOC_FAILED);
  }

  proxy->set_external_address(aead_context);
  return proxy;
}

PRIMITIVE(aead_close) {
  ARGS(AeadContext, context);
  context->resource_group()->unregister_resource(context);
  context_proxy->clear_external_address();
  return process->null_object();
}

// Start the encryption of a message.  Takes a 12 byte nonce.
// It is vital that the nonce is not reused with the same key.
// Internally the aead_* primitives will add 4 more bytes of block counter,
//   starting at 1, to form a 16 byte IV.
//
// TLS:
// In TLS each record corresponds to one message, and it is the responsiblity
//   of the TLS layer to supply a fresh nonce per message.
// As described in RFC5288 section 3, the first 4 bytes of the nonce are kept
//   secret, and the next 8 bytes are transmitted along with each record.
// In order to avoid reuse of the nonce, the explicit part is normally counted
//   up by one for each record that is encrypted.  This means that this part of
//   the nonce corresponds to the sequence number of the record.
PRIMITIVE(aead_start_message) {
  ARGS(AeadContext, context, Blob, authenticated_data, Blob, nonce);
  if (context->currently_generating_message() != 0) FAIL(INVALID_ARGUMENT);
  if (nonce.length() != AeadContext::NONCE_SIZE) FAIL(INVALID_ARGUMENT);
  context->set_currently_generating_message();

  psa_status_t status = context->is_encrypt()
      ? psa_aead_encrypt_setup(context->operation(), context->key_id(), context->alg())
      : psa_aead_decrypt_setup(context->operation(), context->key_id(), context->alg());
  if (status == PSA_SUCCESS) {
    status = psa_aead_set_nonce(context->operation(), nonce.address(), nonce.length());
  }
  if (status == PSA_SUCCESS && authenticated_data.length() != 0) {
    status = psa_aead_update_ad(context->operation(), authenticated_data.address(), authenticated_data.length());
  }

  if (status != PSA_SUCCESS) {
    context->finish_message();
    return mbedtls_error(process, status);
  }

  return process->null_object();
}

/**
If the out byte array was big enough, returns a Smi to indicate how much
  data was placed in it.
If the out byte array was not big enough, returns null.  In this case no
  data was consumed.
*/
PRIMITIVE(aead_add) {
  ARGS(AeadContext, context, Blob, in, MutableBlob, out);
  if (!context->currently_generating_message()) FAIL(INVALID_ARGUMENT);

  static const word BLOCK_SIZE = AeadContext::BLOCK_SIZE;

  uint8*       out_address = out.address();
  const uint8* in_address  = in.address();
  word         in_length   = in.length();

  word output_length = Utils::round_down(
      context->number_of_buffered_bytes() + in_length,
      BLOCK_SIZE);
  if (output_length > out.length()) {
    // Output byte array not big enough.
    return process->null_object();
  }
  if (in_length > 0 && output_length > 0 &&
      in_address < out_address + output_length &&
      out_address < in_address + in_length) {
    FAIL(INVALID_ARGUMENT);
  }

  word buffered = context->number_of_buffered_bytes();
  // We cache buffered above because the next line changes the result of
  // context->number_of_buffered_bytes().
  context->increment_length(in.length());

  if (buffered != 0) {
    // We have data buffered.  Fill the block and crypt it separately.
    const word to_copy = Utils::min(
        BLOCK_SIZE - buffered,
        in_length);
    memcpy(context->buffered_data() + buffered, in_address, to_copy);
    in_address += to_copy;
    in_length -= to_copy;
    if (buffered + to_copy == BLOCK_SIZE) {
      // We filled the temporary buffer.
      size_t written = 0;
      psa_status_t status = context->update(BLOCK_SIZE, context->buffered_data(), out_address, BLOCK_SIZE, &written);
      if (status != PSA_SUCCESS) {
        context->finish_message();
        return mbedtls_error(process, status);
      }
      ASSERT(written == static_cast<size_t>(BLOCK_SIZE));
      out_address += written;
    }
  }

  word to_process = Utils::round_down(in_length, BLOCK_SIZE);
  ASSERT(out_address + to_process <= out.address() + out.length());

  if (to_process > 0) {
    size_t written = 0;
    psa_status_t status = context->update(to_process, in_address, out_address, static_cast<size_t>(to_process), &written);
    if (status != PSA_SUCCESS) {
      context->finish_message();
      return mbedtls_error(process, status);
    }
    ASSERT(written == static_cast<size_t>(to_process));
    out_address += written;
  }

  in_address  += to_process;
  in_length   -= to_process;

  if (in_length > 0) {
    memcpy(context->buffered_data(), in_address, in_length);
  }

  // Return the amount of data output.
  return Smi::from(out_address - out.address());
}

PRIMITIVE(aead_get_tag_size) {
  ARGS(AeadContext, context);
  return Smi::from(AeadContext::TAG_SIZE);
}

/**
Ends the encryption of a message.
Returns the last data encrypted, followed by the encryption tag
*/
PRIMITIVE(aead_finish) {
  ARGS(AeadContext, context);
  if (!context->is_encrypt()) FAIL(INVALID_ARGUMENT);
  if (!context->currently_generating_message()) FAIL(INVALID_ARGUMENT);
  word rest = context->number_of_buffered_bytes();
  ByteArray* result = process->allocate_byte_array(rest + AeadContext::TAG_SIZE);
  if (result == null) FAIL(ALLOCATION_FAILED);
  ByteArray::Bytes result_bytes(result);

  uint8 final_block[AeadContext::BLOCK_SIZE];
  uint8 finish_block[AeadContext::BLOCK_SIZE];
  size_t rest_output = 0;
  size_t finish_output = 0;
  size_t tag_length = 0;
  uint8 tag[AeadContext::TAG_SIZE];

  psa_status_t status = context->update(rest, context->buffered_data(), final_block, sizeof(final_block), &rest_output);
  if (status == PSA_SUCCESS) {
    status = psa_aead_finish(
        context->operation(),
        finish_block,
        sizeof(finish_block),
        &finish_output,
        tag,
        sizeof(tag),
        &tag_length);
  }
  context->finish_message();

  if (status != PSA_SUCCESS ||
      rest_output + finish_output != static_cast<size_t>(rest) ||
      tag_length != static_cast<size_t>(AeadContext::TAG_SIZE)) {
    mbedtls_platform_zeroize(final_block, sizeof(final_block));
    mbedtls_platform_zeroize(finish_block, sizeof(finish_block));
    mbedtls_platform_zeroize(tag, sizeof(tag));
    return mbedtls_error(process, status != PSA_SUCCESS ? status : PSA_ERROR_CORRUPTION_DETECTED);
  }

  if (rest_output > 0) {
    memcpy(result_bytes.address(), final_block, rest_output);
  }
  if (finish_output > 0) {
    memcpy(result_bytes.address() + rest_output, finish_block, finish_output);
  }
  memcpy(result_bytes.address() + rest_output + finish_output, tag, tag_length);
  mbedtls_platform_zeroize(final_block, sizeof(final_block));
  mbedtls_platform_zeroize(finish_block, sizeof(finish_block));
  mbedtls_platform_zeroize(tag, sizeof(tag));

  return result;
}

/**
Ends the decryption of a message.
Returns zero if the tag matches the calculated one.
Returns non-zero if the tag does not match.
*/
PRIMITIVE(aead_verify) {
  ARGS(AeadContext, context, Blob, verification_tag, MutableBlob, rest);
  if (context->is_encrypt()) FAIL(INVALID_ARGUMENT);
  if (!context->currently_generating_message()) FAIL(INVALID_ARGUMENT);
  if (verification_tag.length() != AeadContext::TAG_SIZE) FAIL(INVALID_ARGUMENT);
  word buffered = context->number_of_buffered_bytes();
  if (rest.length() < buffered) FAIL(INVALID_ARGUMENT);

  uint8 final_block[AeadContext::BLOCK_SIZE];
  uint8 finish_block[AeadContext::BLOCK_SIZE];
  size_t rest_output = 0;
  size_t finish_output = 0;

  psa_status_t status = context->update(buffered, context->buffered_data(), final_block, sizeof(final_block), &rest_output);
  if (status == PSA_SUCCESS) {
    status = psa_aead_verify(
        context->operation(),
        finish_block,
        sizeof(finish_block),
        &finish_output,
        verification_tag.address(),
        AeadContext::TAG_SIZE);
  }
  context->finish_message();

  if (status == PSA_ERROR_INVALID_SIGNATURE) {
    mbedtls_platform_zeroize(final_block, sizeof(final_block));
    mbedtls_platform_zeroize(finish_block, sizeof(finish_block));
    return Smi::from(1);
  }
  if (status != PSA_SUCCESS) {
    mbedtls_platform_zeroize(final_block, sizeof(final_block));
    mbedtls_platform_zeroize(finish_block, sizeof(finish_block));
    return mbedtls_error(process, status);
  }

  ASSERT(rest_output + finish_output <= static_cast<size_t>(rest.length()));
  if (rest_output > 0) {
    memcpy(rest.address(), final_block, rest_output);
  }
  if (finish_output > 0) {
    memcpy(rest.address() + rest_output, finish_block, finish_output);
  }
  mbedtls_platform_zeroize(final_block, sizeof(final_block));
  mbedtls_platform_zeroize(finish_block, sizeof(finish_block));
  return Smi::zero();
}

AesContext::AesContext(
    SimpleResourceGroup* group,
    mbedtls_svc_key_id_t key_id,
    bool encrypt)
    : SimpleResource(group)
    , key_id_(key_id)
    , encrypt_(encrypt) {}

AesContext::~AesContext() {
  if (!mbedtls_svc_key_id_is_null(key_id_)) {
    psa_destroy_key(key_id_);
    key_id_ = MBEDTLS_SVC_KEY_ID_INIT;
  }
}

AesCbcContext::AesCbcContext(
    SimpleResourceGroup* group,
    mbedtls_svc_key_id_t key_id,
    const uint8* iv,
    bool encrypt) : AesContext(group, key_id, encrypt) {
  memcpy(iv_, iv, sizeof(iv_));
}

PRIMITIVE(aes_init) {
  ARGS(SimpleResourceGroup, group, Blob, key, Blob, iv, bool, encrypt);

  if (key.length() != AesContext::AES_BLOCK_SIZE * 2 &&
      key.length() != AesContext::AES_BLOCK_SIZE + 8 &&
      key.length() != AesContext::AES_BLOCK_SIZE) {
    FAIL(INVALID_ARGUMENT);
  }

  if (iv.length() != AesContext::AES_BLOCK_SIZE &&
      iv.length() != 0) {
    FAIL(INVALID_ARGUMENT);
  }

  psa_status_t status = ensure_psa_crypto_initialized();
  if (status != PSA_SUCCESS) return mbedtls_error(process, status);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  psa_algorithm_t alg = (iv.length() == 0) ? PSA_ALG_ECB_NO_PADDING : PSA_ALG_CBC_NO_PADDING;
  psa_key_attributes_t attributes = PSA_KEY_ATTRIBUTES_INIT;
  Defer reset_attributes{ [&attributes] { psa_reset_key_attributes(&attributes); } };
  psa_set_key_type(&attributes, PSA_KEY_TYPE_AES);
  psa_set_key_bits(&attributes, key.length() * BYTE_BIT_SIZE);
  psa_set_key_usage_flags(&attributes, encrypt ? PSA_KEY_USAGE_ENCRYPT : PSA_KEY_USAGE_DECRYPT);
  psa_set_key_algorithm(&attributes, alg);

  mbedtls_svc_key_id_t key_id = MBEDTLS_SVC_KEY_ID_INIT;
  status = psa_import_key(&attributes, key.address(), key.length(), &key_id);
  if (status != PSA_SUCCESS) return mbedtls_error(process, status);

  if (iv.length() == 0) {
    AesContext* aes = _new AesContext(group, key_id, encrypt);
    if (!aes) {
      psa_destroy_key(key_id);
      FAIL(MALLOC_FAILED);
    }
    proxy->set_external_address(aes);
  } else {
    AesCbcContext* aes = _new AesCbcContext(group, key_id, iv.address(), encrypt);
    if (!aes) {
      psa_destroy_key(key_id);
      FAIL(MALLOC_FAILED);
    }
    proxy->set_external_address(aes);
  }

  return proxy;
}

PRIMITIVE(aes_cbc_crypt) {
  ARGS(AesCbcContext, context, Blob, input, bool, encrypt);
  if (encrypt != context->is_encrypt()) FAIL(INVALID_ARGUMENT);
  if ((input.length() % AesContext::AES_BLOCK_SIZE) != 0) FAIL(INVALID_ARGUMENT);

  ByteArray* result = process->allocate_byte_array(input.length());
  if (result == null) FAIL(ALLOCATION_FAILED);
  if (input.length() == 0) return result;

  ByteArray::Bytes output_bytes(result);

  uint8 next_iv[AesContext::AES_BLOCK_SIZE];
  if (!encrypt) {
    memcpy(next_iv, input.address() + input.length() - AesContext::AES_BLOCK_SIZE, AesContext::AES_BLOCK_SIZE);
  }

  psa_cipher_operation_t op = PSA_CIPHER_OPERATION_INIT;
  Defer abort_op{ [&op] { psa_cipher_abort(&op); } };

  psa_status_t status = encrypt
      ? psa_cipher_encrypt_setup(&op, context->key_id(), PSA_ALG_CBC_NO_PADDING)
      : psa_cipher_decrypt_setup(&op, context->key_id(), PSA_ALG_CBC_NO_PADDING);
  if (status == PSA_SUCCESS) {
    status = psa_cipher_set_iv(&op, context->iv_, AesContext::AES_BLOCK_SIZE);
  }
  size_t out_len = 0;
  if (status == PSA_SUCCESS) {
    status = psa_cipher_update(&op, input.address(), input.length(),
                               output_bytes.address(), output_bytes.length(), &out_len);
  }
  uint8 finish_buf[AesContext::AES_BLOCK_SIZE];
  size_t finish_len = 0;
  if (status == PSA_SUCCESS) {
    status = psa_cipher_finish(&op, finish_buf, sizeof(finish_buf), &finish_len);
  }
  if (status != PSA_SUCCESS || out_len + finish_len != static_cast<size_t>(input.length())) {
    mbedtls_platform_zeroize(finish_buf, sizeof(finish_buf));
    return mbedtls_error(process, status != PSA_SUCCESS ? status : PSA_ERROR_CORRUPTION_DETECTED);
  }
  if (finish_len > 0) {
    memcpy(output_bytes.address() + out_len, finish_buf, finish_len);
  }
  mbedtls_platform_zeroize(finish_buf, sizeof(finish_buf));

  if (encrypt) {
    memcpy(context->iv_, output_bytes.address() + input.length() - AesContext::AES_BLOCK_SIZE, AesContext::AES_BLOCK_SIZE);
  } else {
    memcpy(context->iv_, next_iv, AesContext::AES_BLOCK_SIZE);
  }

  return result;
}

PRIMITIVE(aes_ecb_crypt) {
  ARGS(AesContext, context, Blob, input, bool, encrypt);
  if (encrypt != context->is_encrypt()) FAIL(INVALID_ARGUMENT);
  if ((input.length() % AesContext::AES_BLOCK_SIZE) != 0) FAIL(INVALID_ARGUMENT);

  ByteArray* result = process->allocate_byte_array(input.length());
  if (result == null) FAIL(ALLOCATION_FAILED);
  if (input.length() == 0) return result;

  ByteArray::Bytes output_bytes(result);

  psa_cipher_operation_t op = PSA_CIPHER_OPERATION_INIT;
  Defer abort_op{ [&op] { psa_cipher_abort(&op); } };

  psa_status_t status = encrypt
      ? psa_cipher_encrypt_setup(&op, context->key_id(), PSA_ALG_ECB_NO_PADDING)
      : psa_cipher_decrypt_setup(&op, context->key_id(), PSA_ALG_ECB_NO_PADDING);
  size_t out_len = 0;
  if (status == PSA_SUCCESS) {
    status = psa_cipher_update(&op, input.address(), input.length(),
                               output_bytes.address(), output_bytes.length(), &out_len);
  }
  uint8 finish_buf[AesContext::AES_BLOCK_SIZE];
  size_t finish_len = 0;
  if (status == PSA_SUCCESS) {
    status = psa_cipher_finish(&op, finish_buf, sizeof(finish_buf), &finish_len);
  }
  if (status != PSA_SUCCESS || out_len + finish_len != static_cast<size_t>(input.length())) {
    mbedtls_platform_zeroize(finish_buf, sizeof(finish_buf));
    return mbedtls_error(process, status != PSA_SUCCESS ? status : PSA_ERROR_CORRUPTION_DETECTED);
  }
  if (finish_len > 0) {
    memcpy(output_bytes.address() + out_len, finish_buf, finish_len);
  }
  mbedtls_platform_zeroize(finish_buf, sizeof(finish_buf));

  return result;
}

PRIMITIVE(aes_cbc_close) {
  ARGS(AesCbcContext, context);
  context->resource_group()->unregister_resource(context);
  context_proxy->clear_external_address();
  return process->null_object();
}

PRIMITIVE(aes_ecb_close) {
  ARGS(AesContext, context);
  context->resource_group()->unregister_resource(context);
  context_proxy->clear_external_address();
  return process->null_object();
}


static mbedtls_md_type_t get_md_alg(int id) {
  switch (id) {
    case 1:   return MBEDTLS_MD_SHA1;
    case 256: return MBEDTLS_MD_SHA256;
    case 384: return MBEDTLS_MD_SHA384;
    case 512: return MBEDTLS_MD_SHA512;
    default:  return MBEDTLS_MD_NONE;
  }
}

static bool is_pem(Blob key) {
  return key.length() > 5 && memcmp(key.address(), "-----", 5) == 0;
}

// Helper: parse a DER or PEM key blob into an mbedtls_pk_context.
// For private keys, an optional password blob may be supplied (length 0 = none).
// Returns 0 on success, a non-zero mbedtls error code on failure.
// The caller is responsible for calling mbedtls_pk_free on *pk in all cases.
static int rsa_parse_key_from_blob(mbedtls_pk_context* pk, Blob key, Blob password, bool is_private, Process* process) {
  psa_status_t status = ensure_psa_crypto_initialized();
  if (status != PSA_SUCCESS) return status;

  // mbedtls_pk_parse_key / mbedtls_pk_parse_public_key require the buffer to
  // be null-terminated when the input is PEM. For DER, the null byte is
  // actually harmful if it's passed as part of the length.
  bool pem = is_pem(key);

  // Only allocate a copy for PEM (to add the null terminator).
  // For DER we pass the original buffer directly.
  unsigned char* buf = null;
  const unsigned char* parse_buf;
  size_t parse_len;

  if (pem) {
    buf = unvoid_cast<unsigned char*>(malloc(key.length() + 1));
    if (!buf) return PSA_ERROR_INSUFFICIENT_MEMORY;
    memcpy(buf, key.address(), key.length());
    buf[key.length()] = '\0';
    parse_buf = buf;
    parse_len = key.length() + 1;
  } else {
    parse_buf = key.address();
    parse_len = key.length();
  }

  int ret;
  if (is_private) {
    const unsigned char* pwd = password.length() > 0 ? password.address() : null;
    ret = mbedtls_pk_parse_key(pk,
                               parse_buf, parse_len,
                               pwd, password.length());
  } else {
    ret = mbedtls_pk_parse_public_key(pk, parse_buf, parse_len);
  }
  if (buf != null) {
    if (is_private) mbedtls_platform_zeroize(buf, parse_len);
    free(buf);
  }
  return ret;
}

static int generate_rsa_pk(mbedtls_pk_context* pk, int bits) {
  psa_status_t status = ensure_psa_crypto_initialized();
  if (status != PSA_SUCCESS) return status;

  psa_key_attributes_t attributes = PSA_KEY_ATTRIBUTES_INIT;
  Defer reset_attributes{ [&attributes] { psa_reset_key_attributes(&attributes); } };
  psa_set_key_type(&attributes, PSA_KEY_TYPE_RSA_KEY_PAIR);
  psa_set_key_bits(&attributes, bits);
  psa_set_key_usage_flags(&attributes, PSA_KEY_USAGE_EXPORT);

  mbedtls_svc_key_id_t key_id = MBEDTLS_SVC_KEY_ID_INIT;
  status = psa_generate_key(&attributes, &key_id);
  if (status != PSA_SUCCESS) return status;
  Defer destroy_key{ [&key_id] { psa_destroy_key(key_id); } };

  return mbedtls_pk_copy_from_psa(key_id, pk);
}

static psa_ecc_family_t ecc_family_from_group(mbedtls_ecp_group_id grp_id, size_t* key_bits) {
  switch (grp_id) {
    case MBEDTLS_ECP_DP_SECP256R1:
      *key_bits = 256;
      return PSA_ECC_FAMILY_SECP_R1;
    case MBEDTLS_ECP_DP_SECP384R1:
      *key_bits = 384;
      return PSA_ECC_FAMILY_SECP_R1;
    case MBEDTLS_ECP_DP_SECP521R1:
      *key_bits = 521;
      return PSA_ECC_FAMILY_SECP_R1;
    case MBEDTLS_ECP_DP_SECP256K1:
      *key_bits = 256;
      return PSA_ECC_FAMILY_SECP_K1;
    case MBEDTLS_ECP_DP_BP256R1:
      *key_bits = 256;
      return PSA_ECC_FAMILY_BRAINPOOL_P_R1;
    case MBEDTLS_ECP_DP_BP384R1:
      *key_bits = 384;
      return PSA_ECC_FAMILY_BRAINPOOL_P_R1;
    case MBEDTLS_ECP_DP_BP512R1:
      *key_bits = 512;
      return PSA_ECC_FAMILY_BRAINPOOL_P_R1;
    case MBEDTLS_ECP_DP_CURVE25519:
      *key_bits = 255;
      return PSA_ECC_FAMILY_MONTGOMERY;
    case MBEDTLS_ECP_DP_CURVE448:
      *key_bits = 448;
      return PSA_ECC_FAMILY_MONTGOMERY;
    default:
      *key_bits = 0;
      return 0;
  }
}

struct ScopedDerBuffer {
  unsigned char* buf;
  size_t zeroize_len;
  ~ScopedDerBuffer() {
    if (buf != null) {
      if (zeroize_len > 0) mbedtls_platform_zeroize(buf, zeroize_len);
      free(buf);
    }
  }
};

// Helper: export an mbedtls_pk_context to a freshly-allocated ByteArray in DER format.
// Returns null and sets *ret_code to a non-zero mbedtls error on failure.
static ByteArray* rsa_export_der(mbedtls_pk_context* pk, Process* process, bool is_private, int* ret_code) {
  size_t buf_size = is_private ? RSA_PRV_DER_MAX_BYTES : RSA_PUB_DER_MAX_BYTES;
  unsigned char* buf = unvoid_cast<unsigned char*>(malloc(buf_size));
  if (!buf) {
    *ret_code = PSA_ERROR_INSUFFICIENT_MEMORY;
    return null;
  }
  ScopedDerBuffer cleanup_buf{ buf, is_private ? buf_size : 0 };

  int ret;
  if (is_private) {
    ret = mbedtls_pk_write_key_der(pk, buf, buf_size);
  } else {
    ret = mbedtls_pk_write_pubkey_der(pk, buf, buf_size);
  }

  if (ret < 0) {
    *ret_code = ret;
    return null;
  }

  // mbedtls writes DER from the end of the buffer, so the valid bytes start at
  // buf + buf_size - ret. We allocate an external ByteArray so we can hand off
  // the buffer directly without copying.
  ByteArray* result = process->allocate_byte_array(ret, /*force_external*/ true);
  if (result == null) {
    *ret_code = 0;  // Indicate allocation failure, not mbedtls error.
    return null;
  }
  memcpy(ByteArray::Bytes(result).address(), buf + buf_size - ret, ret);
  *ret_code = ret;  // Positive value = success, indicates byte count.
  return result;
}

// These values must stay in sync with the constants in lib/crypto/rsa.toit.
static const int RSA_PADDING_PKCS1_V15 = 0;
static const int RSA_PADDING_OAEP_V21  = 1;

// Zephyr does not yet implement the generic async event source lifecycle.
#if defined(CONFIG_TOIT_CRYPTO_EXTRA) && !defined(TOIT_ZEPHYR)

class RsaGenerationEventSource : public AsyncEventSource {
 public:
  // Creates the instance if necessary. Returns null if that fails, in which case
  // the next call tries again.
  static RsaGenerationEventSource* ensure_instance() {
    Locker locker(OS::global_mutex());
    if (instance_ == null) instance_ = _new RsaGenerationEventSource();
    return instance_;
  }

  // Must only be used if there is a resource group, since that needed the instance.
  static RsaGenerationEventSource* instance() {
    ASSERT(instance_ != null);
    return instance_;
  }

  AsyncEventThread* thread() {
    // Several processes can generate keys at the same time.
    Locker locker(mutex());
    if (thread_ == null) {
      thread_ = _new AsyncEventThread("RSA Gen", this);
      if (thread_ && !thread_->start(12 * KB)) {
        delete thread_;
        thread_ = null;
      }
    }
    return thread_;
  }
 private:
  RsaGenerationEventSource() : AsyncEventSource("RsaGeneration") {}
  void on_event(Resource* resource, word data) override;
  static RsaGenerationEventSource* instance_;
  AsyncEventThread* thread_ = null;
};

RsaGenerationEventSource* RsaGenerationEventSource::instance_ = null;

class RsaGenerationResourceGroup : public ResourceGroup {
 public:
  TAG(RsaGenerationResourceGroup);
  RsaGenerationResourceGroup(Process* process, RsaGenerationEventSource* event_source)
      : ResourceGroup(process, event_source) {}

 protected:
  uint32 on_event(Resource* resource, word data, uint32_t state) override {
    return state | data;
  }
};

class RsaGenerationResource : public Resource {
 public:
  TAG(RsaGenerationResource);
  explicit RsaGenerationResource(RsaGenerationResourceGroup* group, int bits)
      : Resource(group), bits_(bits) {}

  ~RsaGenerationResource() {
    if (prv_buf_) {
      mbedtls_platform_zeroize(prv_buf_, prv_len_ > 0 ? prv_len_ : RSA_PRV_DER_MAX_BYTES);
      free(prv_buf_);
    }
    if (pub_buf_) free(pub_buf_);
  }

  void delete_or_mark_for_deletion() override {
    bool should_delete = false;
    {
      Locker locker(RsaGenerationEventSource::instance()->mutex());
      if (thread_running_) {
        destroy_when_done_ = true;
      } else {
        should_delete = true;
      }
    }
    if (should_delete) delete this;
  }

  // Called with the event-source mutex held. The group may already be gone.
  bool on_thread_done() {
    if (destroy_when_done_) {
      delete this;
      return false;
    }
    thread_running_ = false;
    return true;
  }

  int bits() const { return bits_; }
  bool is_thread_running() const { return thread_running_; }
  int error() const { return error_; }
  size_t prv_len() const { return prv_len_; }
  size_t pub_len() const { return pub_len_; }
  unsigned char* prv_buf() const { return prv_buf_; }
  unsigned char* pub_buf() const { return pub_buf_; }

  void set_buffers(unsigned char* prv, unsigned char* pub) {
    prv_buf_ = prv;
    pub_buf_ = pub;
  }

  void set_thread_running(bool running) { thread_running_ = running; }

  void set_result(unsigned char* prv, size_t prv_len,
                  unsigned char* pub, size_t pub_len) {
    prv_buf_ = prv; prv_len_ = prv_len;
    pub_buf_ = pub; pub_len_ = pub_len;
  }

  void set_error(int err) { error_ = err; }

  void try_shrink_buffers() {
    if (prv_buf_) {
      unsigned char* p = unvoid_cast<unsigned char*>(realloc(prv_buf_, prv_len_));
      if (p) prv_buf_ = p;
    }
    if (pub_buf_) {
      unsigned char* p = unvoid_cast<unsigned char*>(realloc(pub_buf_, pub_len_));
      if (p) pub_buf_ = p;
    }
  }

  void free_and_release_buffers() {
    if (prv_buf_) {
      mbedtls_platform_zeroize(prv_buf_, prv_len_ > 0 ? prv_len_ : RSA_PRV_DER_MAX_BYTES);
      free(prv_buf_);
      prv_buf_ = null;
    }
    free(pub_buf_); pub_buf_ = null;
  }

 private:
  int bits_;
  bool thread_running_ = false;
  bool destroy_when_done_ = false;
  unsigned char* prv_buf_ = null;
  unsigned char* pub_buf_ = null;
  int error_ = 0;
  size_t prv_len_ = 0;
  size_t pub_len_ = 0;
};

void RsaGenerationEventSource::on_event(Resource* resource, word data) {
  Locker locker(mutex());
  if (static_cast<RsaGenerationResource*>(resource)->on_thread_done()) {
    dispatch(locker, resource, data);
  }
}

PRIMITIVE(rsa_generate_init) {
  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);
  RsaGenerationEventSource* event_source = RsaGenerationEventSource::ensure_instance();
  if (event_source == null) FAIL(MALLOC_FAILED);
  RsaGenerationResourceGroup* group = _new RsaGenerationResourceGroup(process, event_source);
  if (group == null) FAIL(MALLOC_FAILED);
  proxy->set_external_address(group);
  return proxy;
}

PRIMITIVE(rsa_generate_start) {
  ARGS(RsaGenerationResourceGroup, group, int, bits);
  if (bits != 1024 && bits != 2048 && bits != 3072 && bits != 4096) FAIL(INVALID_ARGUMENT);

  psa_status_t status = ensure_psa_crypto_initialized();
  if (status != PSA_SUCCESS) return mbedtls_error(process, status);

  RsaGenerationResource* resource = _new RsaGenerationResource(group, bits);
  if (!resource) FAIL(MALLOC_FAILED);

  resource->set_buffers(
      unvoid_cast<unsigned char*>(malloc(RSA_PRV_DER_MAX_BYTES)),
      unvoid_cast<unsigned char*>(malloc(RSA_PUB_DER_MAX_BYTES)));
  if (!resource->prv_buf() || !resource->pub_buf()) {
    delete resource;
    FAIL(MALLOC_FAILED);
  }

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) {
    delete resource;
    FAIL(ALLOCATION_FAILED);
  }

  AsyncEventThread* thread = RsaGenerationEventSource::instance()->thread();
  if (!thread) {
    delete resource;
    FAIL(MALLOC_FAILED);
  }

  resource->set_thread_running(true);
  group->register_resource(resource);
  bool enqueued = thread->enqueue(resource, [](Resource* r) {
    RsaGenerationResource* res = static_cast<RsaGenerationResource*>(r);
    MbedTlsAllocationCheck allocations;
    mbedtls_pk_context pk;
    mbedtls_pk_init(&pk);
    int ret = generate_rsa_pk(&pk, res->bits());

    if (ret == 0) {
      unsigned char* prv = res->prv_buf();
      unsigned char* pub = res->pub_buf();
      int prv_len = mbedtls_pk_write_key_der(&pk, prv, RSA_PRV_DER_MAX_BYTES);
      int pub_len = mbedtls_pk_write_pubkey_der(&pk, pub, RSA_PUB_DER_MAX_BYTES);
      if (prv_len < 0 || pub_len < 0) {
        ret = prv_len < 0 ? prv_len : pub_len;
      } else {
        // mbedtls writes from the end. Move to start and zeroize tail before shrinking.
        memmove(prv, prv + RSA_PRV_DER_MAX_BYTES - prv_len, prv_len);
        mbedtls_platform_zeroize(prv + prv_len, RSA_PRV_DER_MAX_BYTES - prv_len);
        memmove(pub, pub + RSA_PUB_DER_MAX_BYTES - pub_len, pub_len);

        // RSA_PRV_DER_MAX_BYTES is typically ~550 bytes, but generated keys
        // usually only need ~300 bytes. The realloc shrinks the buffer to the
        // actual size to recover the unused memory. If realloc fails, it returns
        // null without freeing the original block, so the original pointer is
        // preserved and no memory is leaked — it just means we keep the larger
        // buffer, which is acceptable.
        unsigned char* prv_resized = unvoid_cast<unsigned char*>(realloc(prv, prv_len));
        if (prv_resized) prv = prv_resized;

        unsigned char* pub_resized = unvoid_cast<unsigned char*>(realloc(pub, pub_len));
        if (pub_resized) pub = pub_resized;

        res->set_result(prv, prv_len, pub, pub_len);
      }
    }
    mbedtls_pk_free(&pk);
    // Some errors hide that an allocation failed.
    if (ret != 0 && allocations.has_failed()) ret = PSA_ERROR_INSUFFICIENT_MEMORY;
    res->set_error(ret);
    return (word)1; // Indicate done.
  });
  if (!enqueued) {
    resource->set_thread_running(false);
    group->unregister_resource(resource);
    FAIL(MALLOC_FAILED);
  }

  proxy->set_external_address(resource);
  return proxy;
}

PRIMITIVE(rsa_generate_finish) {
  ARGS(RsaGenerationResource, resource);

  // Guard: if the worker thread is still running, buffers and lengths are
  // not yet finalized. The caller should wait for the resource event first.
  if (resource->is_thread_running()) FAIL(INVALID_STATE);

  if (resource->error() != 0) {
    // Keep the resource: this can report a failed allocation, and then the VM
    // calls the primitive again. The caller closes the group in any case.
    return mbedtls_error(process, resource->error());
  }

  // Attempt a best-effort final realloc in case the one in the generation
  // thread failed due to heap fragmentation at that point in time.
  // If this also fails, we harmlessly keep the original (larger) buffer.
  resource->try_shrink_buffers();

  // Use the copy pattern (allocate + memcpy). This is safer for GC retries than
  // transferring ownership, as the original buffers remain intact until
  // the primitive is guaranteed to succeed.
  ByteArray* prv_der = process->allocate_byte_array(resource->prv_len());
  ByteArray* pub_der = process->allocate_byte_array(resource->pub_len());
  if (!prv_der || !pub_der) {
    // Do not call unregister_resource or clear_external_address on OOM error paths.
    FAIL(ALLOCATION_FAILED);
  }

  memcpy(ByteArray::Bytes(prv_der).address(), resource->prv_buf(), resource->prv_len());
  memcpy(ByteArray::Bytes(pub_der).address(), resource->pub_buf(), resource->pub_len());

  Array* pair = process->object_heap()->allocate_array(2, process->null_object());
  if (pair == null) {
    // Do not call unregister_resource or clear_external_address on OOM error paths.
    FAIL(ALLOCATION_FAILED);
  }

  // Success path: free the original buffers now that they have been copied.
  resource->free_and_release_buffers();

  pair->at_put(0, prv_der);
  pair->at_put(1, pub_der);

  resource->resource_group()->unregister_resource(resource);
  resource_proxy->clear_external_address();

  return pair;
}

PRIMITIVE(rsa_generate_close) {
  ARGS(RsaGenerationResourceGroup, group);
  group->tear_down();
  group_proxy->clear_external_address();
  return process->null_object();
}

#else

PRIMITIVE(rsa_generate_init) {
  FAIL(UNIMPLEMENTED);
}

PRIMITIVE(rsa_generate_start) {
  FAIL(UNIMPLEMENTED);
}

PRIMITIVE(rsa_generate_finish) {
  FAIL(UNIMPLEMENTED);
}

PRIMITIVE(rsa_generate_close) {
  FAIL(UNIMPLEMENTED);
}

#endif // CONFIG_TOIT_CRYPTO_EXTRA && !TOIT_ZEPHYR

// rsa_generate returns [private_key_der, public_key_der] as a Toit Array.
PRIMITIVE(rsa_generate) {
  ARGS(int, bits);

  if (bits != 1024 && bits != 2048 && bits != 3072 && bits != 4096) FAIL(INVALID_ARGUMENT);

  MbedTlsAllocationCheck allocations;
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = generate_rsa_pk(&pk, bits);
  if (ret != 0) return allocations.error(process, ret);

  int prv_ret, pub_ret;
  ByteArray* prv_der = rsa_export_der(&pk, process, true, &prv_ret);
  ByteArray* pub_der = null;
  if (prv_der != null) {
    pub_der = rsa_export_der(&pk, process, false, &pub_ret);
  }

  if (prv_der == null) {
    if (prv_ret != 0) return allocations.error(process, prv_ret);
    FAIL(ALLOCATION_FAILED);
  }
  if (pub_der == null) {
    if (pub_ret != 0) return allocations.error(process, pub_ret);
    FAIL(ALLOCATION_FAILED);
  }

  Array* pair = process->object_heap()->allocate_array(2, process->null_object());
  if (pair == null) FAIL(ALLOCATION_FAILED);
  pair->at_put(0, prv_der);
  pair->at_put(1, pub_der);
  return pair;
}

PRIMITIVE(rsa_sign) {
  ARGS(Blob, private_key_der, Blob, digest, int, hash_algo_id);

  if (is_pem(private_key_der)) FAIL(INVALID_ARGUMENT);

  mbedtls_md_type_t md_alg = get_md_alg(hash_algo_id);
  if (md_alg == MBEDTLS_MD_NONE) FAIL(INVALID_ARGUMENT);

  MbedTlsAllocationCheck allocations;
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, private_key_der, Blob(), true,process);
  if (ret != 0) return allocations.error(process, ret);
  if (!PSA_KEY_TYPE_IS_RSA(mbedtls_pk_get_key_type(&pk))) FAIL(INVALID_ARGUMENT);

  uint8_t sig[MBEDTLS_PK_SIGNATURE_MAX_SIZE];
  size_t actual_len = 0;
  ret = mbedtls_pk_sign(&pk, md_alg, digest.address(), digest.length(),
                        sig, sizeof(sig), &actual_len);

  if (ret != 0) return allocations.error(process, ret);

  ByteArray* result = process->allocate_byte_array(actual_len);
  if (result == null) FAIL(ALLOCATION_FAILED);
  memcpy(ByteArray::Bytes(result).address(), sig, actual_len);
  return result;
}

PRIMITIVE(rsa_verify) {
  ARGS(Blob, public_key_der, Blob, digest, Blob, signature, int, hash_algo_id);

  if (is_pem(public_key_der)) FAIL(INVALID_ARGUMENT);

  mbedtls_md_type_t md_alg = get_md_alg(hash_algo_id);
  if (md_alg == MBEDTLS_MD_NONE) FAIL(INVALID_ARGUMENT);

  MbedTlsAllocationCheck allocations;
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, public_key_der, Blob(), false, process);
  if (ret != 0) return allocations.error(process, ret);
  if (!PSA_KEY_TYPE_IS_RSA(mbedtls_pk_get_key_type(&pk))) FAIL(INVALID_ARGUMENT);

  ret = mbedtls_pk_verify(&pk, md_alg, digest.address(), digest.length(), signature.address(), signature.length());
  // A failed allocation says nothing about the signature. Failing lets the
  // VM collect garbage and retry instead of rejecting a valid signature.
  if (ret != 0 && (allocations.has_failed() || is_mbedtls_malloc_failure(ret))) FAIL(MALLOC_FAILED);

  return BOOL(ret == 0);
}

PRIMITIVE(rsa_get_private_key_der) {
  ARGS(Blob, key, Blob, password);

  MbedTlsAllocationCheck allocations;
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, key, password, true, process);
  if (ret != 0) return allocations.error(process, ret);
  if (!PSA_KEY_TYPE_IS_RSA(mbedtls_pk_get_key_type(&pk))) FAIL(INVALID_ARGUMENT);

  int export_ret;
  ByteArray* result = rsa_export_der(&pk, process, true, &export_ret);

  if (result == null) {
    if (export_ret != 0) return allocations.error(process, export_ret);
    FAIL(ALLOCATION_FAILED);
  }
  return result;
}

PRIMITIVE(rsa_get_public_key_der) {
  ARGS(Blob, key);

  MbedTlsAllocationCheck allocations;
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  // Try parsing as a private key first (which contains the public key).
  // If that fails, try as a public key.
  int ret = rsa_parse_key_from_blob(&pk, key, Blob(), true, process);
  if (ret != 0) {
    ret = rsa_parse_key_from_blob(&pk, key, Blob(), false, process);
  }
  if (ret != 0) return allocations.error(process, ret);
  if (!PSA_KEY_TYPE_IS_RSA(mbedtls_pk_get_key_type(&pk))) FAIL(INVALID_ARGUMENT);

  int export_ret;
  ByteArray* result = rsa_export_der(&pk, process, false, &export_ret);

  if (result == null) {
    if (export_ret != 0) return allocations.error(process, export_ret);
    FAIL(ALLOCATION_FAILED);
  }
  return result;
}

PRIMITIVE(rsa_encrypt) {
  ARGS(Blob, public_key_der, Blob, data, int, padding_mode, int, hash_id);

  if (is_pem(public_key_der)) FAIL(INVALID_ARGUMENT);
  if (padding_mode != RSA_PADDING_PKCS1_V15 && padding_mode != RSA_PADDING_OAEP_V21) FAIL(INVALID_ARGUMENT);

  psa_algorithm_t psa_alg = PSA_ALG_RSA_PKCS1V15_CRYPT;
  if (padding_mode == RSA_PADDING_OAEP_V21) {
    mbedtls_md_type_t hash = get_md_alg(hash_id);
    if (hash == MBEDTLS_MD_NONE) FAIL(INVALID_ARGUMENT);
    psa_alg = PSA_ALG_RSA_OAEP(mbedtls_md_psa_alg_from_type(hash));
  }

  MbedTlsAllocationCheck allocations;
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, public_key_der, Blob(), false, process);
  if (ret != 0) return allocations.error(process, ret);
  if (!PSA_KEY_TYPE_IS_RSA(mbedtls_pk_get_key_type(&pk))) FAIL(INVALID_ARGUMENT);

  psa_key_attributes_t attributes = PSA_KEY_ATTRIBUTES_INIT;
  Defer reset_attributes{ [&attributes] { psa_reset_key_attributes(&attributes); } };
  ret = mbedtls_pk_get_psa_attributes(&pk, PSA_KEY_USAGE_ENCRYPT, &attributes);
  if (ret != 0) return allocations.error(process, ret);
  psa_set_key_algorithm(&attributes, psa_alg);

  mbedtls_svc_key_id_t key_id = MBEDTLS_SVC_KEY_ID_INIT;
  ret = mbedtls_pk_import_into_psa(&pk, &attributes, &key_id);
  if (ret != 0) return allocations.error(process, ret);
  Defer destroy_key{ [&key_id] { psa_destroy_key(key_id); } };

  size_t output_size = (mbedtls_pk_get_bitlen(&pk) + 7) / 8;
  ByteArray* result = process->allocate_byte_array(output_size, /*force_external*/ true);
  if (result == null) FAIL(ALLOCATION_FAILED);

  size_t output_len = 0;
  psa_status_t status = psa_asymmetric_encrypt(key_id, psa_alg,
                                               data.address(), data.length(),
                                               null, 0,
                                               ByteArray::Bytes(result).address(),
                                               output_size, &output_len);

  if (status != PSA_SUCCESS) return allocations.error(process, status);

  result->resize_external(process, output_len);
  return result;
}

PRIMITIVE(rsa_decrypt) {
  ARGS(Blob, private_key_der, Blob, data, int, padding_mode, int, hash_id);

  if (is_pem(private_key_der)) FAIL(INVALID_ARGUMENT);
  if (padding_mode != RSA_PADDING_PKCS1_V15 && padding_mode != RSA_PADDING_OAEP_V21) FAIL(INVALID_ARGUMENT);

  psa_algorithm_t psa_alg = PSA_ALG_RSA_PKCS1V15_CRYPT;
  if (padding_mode == RSA_PADDING_OAEP_V21) {
    mbedtls_md_type_t hash = get_md_alg(hash_id);
    if (hash == MBEDTLS_MD_NONE) FAIL(INVALID_ARGUMENT);
    psa_alg = PSA_ALG_RSA_OAEP(mbedtls_md_psa_alg_from_type(hash));
  }

  MbedTlsAllocationCheck allocations;
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, private_key_der, Blob(), true, process);
  if (ret != 0) return allocations.error(process, ret);
  if (!PSA_KEY_TYPE_IS_RSA(mbedtls_pk_get_key_type(&pk))) FAIL(INVALID_ARGUMENT);

  psa_key_attributes_t attributes = PSA_KEY_ATTRIBUTES_INIT;
  Defer reset_attributes{ [&attributes] { psa_reset_key_attributes(&attributes); } };
  ret = mbedtls_pk_get_psa_attributes(&pk, PSA_KEY_USAGE_DECRYPT, &attributes);
  if (ret != 0) return allocations.error(process, ret);
  psa_set_key_algorithm(&attributes, psa_alg);

  mbedtls_svc_key_id_t key_id = MBEDTLS_SVC_KEY_ID_INIT;
  ret = mbedtls_pk_import_into_psa(&pk, &attributes, &key_id);
  if (ret != 0) return allocations.error(process, ret);
  Defer destroy_key{ [&key_id] { psa_destroy_key(key_id); } };

  size_t output_size = (mbedtls_pk_get_bitlen(&pk) + 7) / 8;
  ByteArray* result = process->allocate_byte_array(output_size, /*force_external*/ true);
  if (result == null) FAIL(ALLOCATION_FAILED);

  size_t output_len = 0;
  psa_status_t status = psa_asymmetric_decrypt(key_id, psa_alg,
                                               data.address(), data.length(),
                                               null, 0,
                                               ByteArray::Bytes(result).address(),
                                               output_size, &output_len);

  if (status != PSA_SUCCESS) return allocations.error(process, status);

  result->resize_external(process, output_len);
  return result;
}

static Object* ec_get_der_helper(Process* process, ByteArray* result, Blob key, Blob password, bool is_private) {
  MbedTlsAllocationCheck allocations;
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret;
  if (is_private) {
    ret = rsa_parse_key_from_blob(&pk, key, password, true, process);
  } else {
    ret = rsa_parse_key_from_blob(&pk, key, Blob(), true, process);
    if (ret != 0) ret = rsa_parse_key_from_blob(&pk, key, Blob(), false, process);
  }
  if (ret != 0) {
    result->resize_external(process, 0);
    return allocations.error(process, ret);
  }
  if (!PSA_KEY_TYPE_IS_ECC(mbedtls_pk_get_key_type(&pk))) {
    result->resize_external(process, 0);
    FAIL(INVALID_ARGUMENT);
  }

  size_t buf_size = is_private ? RSA_PRV_DER_MAX_BYTES : RSA_PUB_DER_MAX_BYTES;
  unsigned char* buf = unvoid_cast<unsigned char*>(malloc(buf_size));
  if (!buf) FAIL(MALLOC_FAILED);
  ScopedDerBuffer cleanup_buf{ buf, is_private ? buf_size : 0 };

  if (is_private) {
    ret = mbedtls_pk_write_key_der(&pk, buf, buf_size);
  } else {
    ret = mbedtls_pk_write_pubkey_der(&pk, buf, buf_size);
  }

  if (ret < 0) {
    result->resize_external(process, 0);
    return allocations.error(process, ret);
  }

  ASSERT(ret <= ByteArray::Bytes(result).length());
  memcpy(ByteArray::Bytes(result).address(), buf + buf_size - ret, ret);
  result->resize_external(process, ret);
  return result;
}

PRIMITIVE(ec_generate_key) {
  ARGS(cstring, curve_name);

  const mbedtls_ecp_curve_info* info = mbedtls_ecp_curve_info_from_name(curve_name);
  if (info == null) FAIL(INVALID_ARGUMENT);
  size_t key_bits = 0;
  psa_ecc_family_t family = ecc_family_from_group(info->grp_id, &key_bits);
  if (family == 0) FAIL(INVALID_ARGUMENT);

  MbedTlsAllocationCheck allocations;
  psa_status_t status = ensure_psa_crypto_initialized();
  if (status != PSA_SUCCESS) return allocations.error(process, status);

  Array* pair = process->object_heap()->allocate_array(2, process->null_object());
  if (pair == null) FAIL(ALLOCATION_FAILED);

  psa_key_attributes_t attributes = PSA_KEY_ATTRIBUTES_INIT;
  Defer reset_attributes{ [&attributes] { psa_reset_key_attributes(&attributes); } };
  psa_set_key_type(&attributes, PSA_KEY_TYPE_ECC_KEY_PAIR(family));
  psa_set_key_bits(&attributes, key_bits);
  psa_set_key_usage_flags(&attributes, PSA_KEY_USAGE_EXPORT);

  mbedtls_svc_key_id_t key_id = MBEDTLS_SVC_KEY_ID_INIT;
  status = psa_generate_key(&attributes, &key_id);
  if (status != PSA_SUCCESS) return allocations.error(process, status);

  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = mbedtls_pk_copy_from_psa(key_id, &pk);
  psa_destroy_key(key_id);
  if (ret != 0) return allocations.error(process, ret);

  int prv_ret, pub_ret;
  ByteArray* prv_der = rsa_export_der(&pk, process, true, &prv_ret);
  if (prv_der == null) {
    if (prv_ret != 0) return allocations.error(process, prv_ret);
    FAIL(ALLOCATION_FAILED);
  }

  ByteArray* pub_der = rsa_export_der(&pk, process, false, &pub_ret);
  if (pub_der == null) {
    if (pub_ret != 0) return allocations.error(process, pub_ret);
    FAIL(ALLOCATION_FAILED);
  }

  pair->at_put(0, prv_der);
  pair->at_put(1, pub_der);
  return pair;
}

PRIMITIVE(ec_sign) {
  ARGS(Blob, private_key_der, Blob, digest, int, hash_algo_id);

  mbedtls_md_type_t md_alg = get_md_alg(hash_algo_id);
  if (md_alg == MBEDTLS_MD_NONE) FAIL(INVALID_ARGUMENT);

  MbedTlsAllocationCheck allocations;
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, private_key_der, Blob(), true, process);
  if (ret != 0) return allocations.error(process, ret);
  if (!PSA_KEY_TYPE_IS_ECC(mbedtls_pk_get_key_type(&pk))) FAIL(INVALID_ARGUMENT);

  uint8_t sig[MBEDTLS_PK_SIGNATURE_MAX_SIZE];
  size_t actual_len = 0;
  ret = mbedtls_pk_sign(&pk, md_alg, digest.address(), digest.length(),
                        sig, sizeof(sig), &actual_len);

  if (ret != 0) return allocations.error(process, ret);

  ByteArray* result = process->allocate_byte_array(actual_len);
  if (result == null) FAIL(ALLOCATION_FAILED);
  memcpy(ByteArray::Bytes(result).address(), sig, actual_len);
  return result;
}

PRIMITIVE(ec_verify) {
  ARGS(Blob, public_key_der, Blob, digest, Blob, signature, int, hash_algo_id);

  mbedtls_md_type_t md_alg = get_md_alg(hash_algo_id);
  if (md_alg == MBEDTLS_MD_NONE) FAIL(INVALID_ARGUMENT);

  MbedTlsAllocationCheck allocations;
  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, public_key_der, Blob(), false, process);
  if (ret != 0) return allocations.error(process, ret);
  if (!PSA_KEY_TYPE_IS_ECC(mbedtls_pk_get_key_type(&pk))) FAIL(INVALID_ARGUMENT);

  ret = mbedtls_pk_verify(&pk, md_alg, digest.address(), digest.length(), signature.address(), signature.length());
  // A failed allocation says nothing about the signature. Failing lets the
  // VM collect garbage and retry instead of rejecting a valid signature.
  if (ret != 0 && (allocations.has_failed() || is_mbedtls_malloc_failure(ret))) FAIL(MALLOC_FAILED);

  return BOOL(ret == 0);
}

PRIMITIVE(ec_get_private_key_der) {
  ARGS(Blob, key, Blob, password);
  ByteArray* result = process->allocate_byte_array(RSA_PRV_DER_MAX_BYTES, /*force_external*/ true);
  if (result == null) FAIL(ALLOCATION_FAILED);

  return ec_get_der_helper(process, result, key, password, true);
}

PRIMITIVE(ec_get_public_key_der) {
  ARGS(Blob, key);
  ByteArray* result = process->allocate_byte_array(RSA_PUB_DER_MAX_BYTES, /*force_external*/ true);
  if (result == null) FAIL(ALLOCATION_FAILED);

  return ec_get_der_helper(process, result, key, Blob(), false);
}

PRIMITIVE(ec_compute_shared_secret) {
  ARGS(Blob, private_key_der, Blob, public_key_der);

  // GLEN_MAX is 66 for secp521r1.
  static const int GLEN_MAX = 66;
  ByteArray* result = process->allocate_byte_array(GLEN_MAX, /*force_external*/ true);
  if (result == null) FAIL(ALLOCATION_FAILED);

  MbedTlsAllocationCheck allocations;
  mbedtls_pk_context pk_prv, pk_pub;
  mbedtls_pk_init(&pk_prv);
  mbedtls_pk_init(&pk_pub);
  Defer free_pk_prv{ [&pk_prv] { mbedtls_pk_free(&pk_prv); } };
  Defer free_pk_pub{ [&pk_pub] { mbedtls_pk_free(&pk_pub); } };

  int ret = rsa_parse_key_from_blob(&pk_prv, private_key_der, Blob(), true, process);
  if (ret != 0) {    
    return allocations.error(process, ret);
  }

  ret = rsa_parse_key_from_blob(&pk_pub, public_key_der, Blob(), false, process);
  if (ret != 0) {
    return allocations.error(process, ret);
  }

  psa_key_type_t prv_type = mbedtls_pk_get_key_type(&pk_prv);
  psa_key_type_t pub_type = mbedtls_pk_get_key_type(&pk_pub);
  if (!PSA_KEY_TYPE_IS_ECC(prv_type) || !PSA_KEY_TYPE_IS_ECC(pub_type)) {
    FAIL(INVALID_ARGUMENT);
  }
  if (PSA_KEY_TYPE_ECC_GET_FAMILY(prv_type) != PSA_KEY_TYPE_ECC_GET_FAMILY(pub_type) ||
      mbedtls_pk_get_bitlen(&pk_prv) != mbedtls_pk_get_bitlen(&pk_pub)) {
    FAIL(INVALID_ARGUMENT);
  }

  psa_key_attributes_t attributes = PSA_KEY_ATTRIBUTES_INIT;
  Defer reset_attributes{ [&attributes] { psa_reset_key_attributes(&attributes); } };
  ret = mbedtls_pk_get_psa_attributes(&pk_prv, PSA_KEY_USAGE_DERIVE, &attributes);
  if (ret != 0) return allocations.error(process, ret);

  mbedtls_svc_key_id_t key_id = MBEDTLS_SVC_KEY_ID_INIT;
  ret = mbedtls_pk_import_into_psa(&pk_prv, &attributes, &key_id);
  if (ret != 0) return allocations.error(process, ret);
  Defer destroy_key{ [&key_id] { psa_destroy_key(key_id); } };

  size_t actual_len = 0;
  psa_status_t status = psa_raw_key_agreement(PSA_ALG_ECDH, key_id,
                                              pk_pub.pub_raw, pk_pub.pub_raw_len,
                                              ByteArray::Bytes(result).address(),
                                              GLEN_MAX, &actual_len);
  if (status != PSA_SUCCESS) {
    return allocations.error(process, status);
  }

  result->resize_external(process, actual_len);
  return result;
}
}

#endif
