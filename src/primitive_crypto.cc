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
#if defined(TOIT_ESP32)
#include <esp_random.h>
#elif defined(TOIT_ZEPHYR)
#include "entropy_mixer.h"
#elif defined(TOIT_EC618)
// The hardware TRNG, through the same entry the mbedtls entropy source uses
// (os_ec618.cc, backed by rngGenRandom).
extern "C" int mbedtls_hardware_poll(void* data, unsigned char* output,
                                     size_t len, size_t* olen);
#else
#include <random>
#endif

#if !defined(TOIT_EMBEDDED) || defined(CONFIG_TOIT_CRYPTO)

#if !defined(TOIT_EMBEDDED)
#define CONFIG_TOIT_CRYPTO_EXTRA 1
#endif

#define MBEDTLS_ALLOW_PRIVATE_ACCESS
#include "mbedtls_compat.h"
#if MBEDTLS_VERSION_MAJOR >= 4
#include <psa/crypto.h>
extern "C" {
#include "psa_util_internal.h"
}
#endif

#include "aes.h"
#include "objects.h"
#include "objects_inline.h"
#include "primitive.h"
#include "process.h"
#include "resource.h"
#include "resources/tls.h"
#include "sha1.h"
#include "blake2s.h"
#include "sha.h"
#include "siphash.h"
#include "tags.h"
#include "vm.h"
#include "scheduler.h"
#include "os.h"
#include "event_sources/async.h"

#if (defined(MBEDTLS_CHACHAPOLY_C) && defined(MBEDTLS_CHACHA20_C)) || (defined(CONFIG_MBEDTLS_POLY1305_C) && defined(CONFIG_MBEDTLS_CHACHA20_C))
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
  // The cipher_id must currently be MBEDTLS_CIPHER_ID_AES or
  // MBEDTLS_CIPHER_ID_CHACHA20.
  AeadContext(SimpleResourceGroup* group, mbedtls_cipher_id_t cipher_id, bool encrypt)
      : SimpleResource(group)
      , cipher_id_(cipher_id)
      , encrypt_(encrypt) {
    switch (cipher_id) {
      case MBEDTLS_CIPHER_ID_AES:
        mbedtls_gcm_init(&gcm_context_);
        break;
#if SUPPORT_CHACHA20_POLY1305
      case MBEDTLS_CIPHER_ID_CHACHA20:
        mbedtls_chachapoly_init(&chachapoly_context_);
        break;
#endif
      default:
        UNREACHABLE();
    }
  }

  virtual ~AeadContext();

  static const word NONCE_SIZE = 12;
  static const word BLOCK_SIZE = 16;
  static const word TAG_SIZE = 16;

  inline mbedtls_chachapoly_context* chachapoly_context() { return &chachapoly_context_; }
  inline mbedtls_gcm_context* gcm_context() { return &gcm_context_; }
  inline mbedtls_cipher_id_t cipher_id() const { return cipher_id_; }
  inline bool is_encrypt() const { return encrypt_; }
  inline bool currently_generating_message() const { return currently_generating_message_; }
  inline void set_currently_generating_message() { currently_generating_message_ = true; }
  inline void increment_length(word by) { length_ += by; }
  inline uint8* buffered_data() { return buffered_data_; }
  inline word number_of_buffered_bytes() const { return length_ & (BLOCK_SIZE - 1); }
  word update(word size, const uint8* input_data, uint8* output_data, uword* output_length = null);
  word finish(uint8* output_data, word size);

 private:
  uint8 buffered_data_[BLOCK_SIZE];
  bool currently_generating_message_ = false;
  uint64_t length_ = 0;
  mbedtls_cipher_id_t cipher_id_;
  bool encrypt_;
  union {
    mbedtls_chachapoly_context chachapoly_context_;
    mbedtls_gcm_context gcm_context_;
  };
};

word AeadContext::update(word size, const uint8* input_data, uint8* output_data, uword* output_length) {
  uword dummy;
  if (output_length == null) {
    ASSERT(size == Utils::round_down(size, BLOCK_SIZE));
    output_length = &dummy;
  }
  switch (cipher_id_) {
    case MBEDTLS_CIPHER_ID_AES: {
#if MBEDTLS_VERSION_MAJOR >= 3
      size_t written = 0;
      int result = mbedtls_gcm_update(&gcm_context_, input_data, size, output_data, size, &written);
      *output_length = written;
      return result;
#else
      *output_length = size;
      return mbedtls_gcm_update(&gcm_context_, size, input_data, output_data);
#endif
    }
#if SUPPORT_CHACHA20_POLY1305
    case MBEDTLS_CIPHER_ID_CHACHA20:
      *output_length = size;
      return mbedtls_chachapoly_update(&chachapoly_context_, size, input_data, output_data);
#endif
    default:
      UNREACHABLE();
  }
}

word AeadContext::finish(uint8* output_data, word size) {
  switch (cipher_id_) {
    case MBEDTLS_CIPHER_ID_AES:
#if MBEDTLS_VERSION_MAJOR >= 3
      size_t output_length;
      return mbedtls_gcm_finish(&gcm_context_, null, 0, &output_length, output_data, size);
#else
      return mbedtls_gcm_finish(&gcm_context_, output_data, size);
#endif
#if SUPPORT_CHACHA20_POLY1305
    case MBEDTLS_CIPHER_ID_CHACHA20:
      ASSERT(size == TAG_SIZE);
      return mbedtls_chachapoly_finish(&chachapoly_context_, output_data);
#endif
    default:
      UNREACHABLE();
  }
}


class MbedTlsResourceGroup;

// From resources/tls.cc.
extern Object* tls_error(BaseMbedTlsSocket* group, Process* process, int err);

AeadContext::~AeadContext(){
  switch (cipher_id_) {
    case MBEDTLS_CIPHER_ID_AES:
      mbedtls_gcm_free(&gcm_context_);
      break;
#if SUPPORT_CHACHA20_POLY1305
    case MBEDTLS_CIPHER_ID_CHACHA20:
      mbedtls_chachapoly_free(&chachapoly_context_);
      break;
#endif
    default:
      UNREACHABLE();
  }
}

PRIMITIVE(aead_init) {
  ARGS(SimpleResourceGroup, group, Blob, key, int, algorithm, bool, encrypt);
  if (!(0 <= algorithm && algorithm < NUMBER_OF_ALGORITHM_TYPES)) {
    FAIL(INVALID_ARGUMENT);
  }

  if (key.length() != 16 && key.length() != 24 && key.length() != 32) FAIL(INVALID_ARGUMENT);

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  mbedtls_cipher_id_t mbedtls_cipher;

  switch (algorithm) {
    case ALGORITHM_AES_GCM:
      mbedtls_cipher = MBEDTLS_CIPHER_ID_AES;
      break;
#if SUPPORT_CHACHA20_POLY1305
    case ALGORITHM_CHACHA20_POLY1305:
      mbedtls_cipher = MBEDTLS_CIPHER_ID_CHACHA20;
      break;
#endif
    default:
      FAIL(UNIMPLEMENTED);
  }

  AeadContext* aead_context = _new AeadContext(
      group,
      mbedtls_cipher,
      encrypt);

  if (!aead_context) {
    FAIL(MALLOC_FAILED);
  }

  int err = 0;
  switch (mbedtls_cipher) {
    case MBEDTLS_CIPHER_ID_AES:
      err = mbedtls_gcm_setkey(aead_context->gcm_context(), mbedtls_cipher, key.address(), key.length() * BYTE_BIT_SIZE);
      break;
#if SUPPORT_CHACHA20_POLY1305
    case MBEDTLS_CIPHER_ID_CHACHA20:
      ASSERT(key.length() * BYTE_BIT_SIZE == 256);
      err = mbedtls_chachapoly_setkey(aead_context->chachapoly_context(), key.address());
      break;
#endif
    default:
      UNREACHABLE();
  }

  if (err != 0) {
    group->unregister_resource(aead_context);
    return tls_error(null, process, err);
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
  int result = 0;
  switch (context->cipher_id()) {
    case MBEDTLS_CIPHER_ID_AES: {
      int mode = context->is_encrypt() ? MBEDTLS_GCM_ENCRYPT : MBEDTLS_GCM_DECRYPT;
#if MBEDTLS_VERSION_MAJOR >= 3
      result = mbedtls_gcm_starts(
          context->gcm_context(),
          mode,
          nonce.address(),
          nonce.length());
      if (result == 0 && authenticated_data.length() != 0) {
        result = mbedtls_gcm_update_ad(
            context->gcm_context(),
            authenticated_data.address(),
            authenticated_data.length());
      }
#else
      result = mbedtls_gcm_starts(
          context->gcm_context(),
          mode,
          nonce.address(),
          nonce.length(),
          authenticated_data.address(),
          authenticated_data.length());
#endif
      break;
    }
#if SUPPORT_CHACHA20_POLY1305
    case MBEDTLS_CIPHER_ID_CHACHA20: {
      ASSERT(nonce.length() == 12);
      mbedtls_chachapoly_mode_t mode = context->is_encrypt() ? MBEDTLS_CHACHAPOLY_ENCRYPT : MBEDTLS_CHACHAPOLY_DECRYPT;
      result = mbedtls_chachapoly_starts(
          context->chachapoly_context(),
          nonce.address(),
          mode);
      if (result == 0 && authenticated_data.length() != 0) {
        result = mbedtls_chachapoly_update_aad(
            context->chachapoly_context(),
            authenticated_data.address(),
            authenticated_data.length());
      }
      break;
    }
#endif
    default:
      UNREACHABLE();
  }

  if (result != 0) return tls_error(null, process, result);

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
      context->update(BLOCK_SIZE, context->buffered_data(), out_address);
      out_address += BLOCK_SIZE;
    }
  }

  word to_process = Utils::round_down(in_length, BLOCK_SIZE);
  ASSERT(out_address + to_process <= out.address() + out.length());

  context->update(to_process, in_address, out_address);

  in_address  += to_process;
  in_length   -= to_process;
  out_address += to_process;

  memcpy(context->buffered_data(), in_address, in_length);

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

  uword rest_output = 0;
  int ok = context->update(rest, context->buffered_data(), result_bytes.address(), &rest_output);
  if (ok != 0) return tls_error(null, process, ok);

  ok = context->finish(
      result_bytes.address() + rest_output,
      result_bytes.length() - rest_output);
  if (ok != 0) return tls_error(null, process, ok);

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
  if (verification_tag.length() != AeadContext::TAG_SIZE) FAIL(INVALID_ARGUMENT);
  if (rest.length() < context->number_of_buffered_bytes()) FAIL(INVALID_ARGUMENT);

  uword rest_output = 0;
  int ok = context->update(context->number_of_buffered_bytes(), context->buffered_data(), rest.address(), &rest_output);
  if (ok != 0) return tls_error(null, process, ok);

  ASSERT(rest_output < AeadContext::BLOCK_SIZE);
  ASSERT(rest_output <= static_cast<uword>(rest.length()));
  uint8 plaintext_and_tag[AeadContext::BLOCK_SIZE + AeadContext::TAG_SIZE];
  word plaintext_from_finish = rest.length() - rest_output;
  ok = context->finish(plaintext_and_tag, AeadContext::TAG_SIZE + plaintext_from_finish);
  if (ok != 0) {
    return tls_error(null, process, ok);
  }
  uint8 zero = 0;
  // Constant time calculation.
  for (word i = 0; i < AeadContext::TAG_SIZE; i++) {
    zero |= plaintext_and_tag[plaintext_from_finish + i] ^ verification_tag.address()[i];
  }
  if (zero == 0) {
    memcpy(rest.address() + rest_output, plaintext_and_tag, plaintext_from_finish);
  }
  return Smi::from(zero);
}

AesContext::AesContext(
    SimpleResourceGroup* group,
    const Blob* key,
    bool encrypt) : SimpleResource(group) {
  mbedtls_aes_init(&context_);
  if (encrypt) {
    mbedtls_aes_setkey_enc(&context_, key->address(), key->length() * BYTE_BIT_SIZE);
  } else {
    mbedtls_aes_setkey_dec(&context_, key->address(), key->length() * BYTE_BIT_SIZE);
  }
}

AesContext::~AesContext() {
  mbedtls_aes_free(&context_);
}

AesCbcContext::AesCbcContext(
    SimpleResourceGroup* group,
    const Blob* key,
    const uint8* iv,
    bool encrypt) : AesContext(group, key, encrypt) {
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

  ByteArray* proxy = process->object_heap()->allocate_proxy();
  if (proxy == null) FAIL(ALLOCATION_FAILED);

  if (iv.length() == 0) {
    AesContext* aes = _new AesContext(group, &key, encrypt);
    if (!aes) FAIL(MALLOC_FAILED);
    proxy->set_external_address(aes);
  } else {
    AesCbcContext* aes = _new AesCbcContext(group, &key, iv.address(), encrypt);
    if (!aes) FAIL(MALLOC_FAILED);
    proxy->set_external_address(aes);
  }

  return proxy;
}

PRIMITIVE(aes_cbc_crypt) {
  ARGS(AesCbcContext, context, Blob, input, bool, encrypt);
  if ((input.length() % AesContext::AES_BLOCK_SIZE) != 0) FAIL(INVALID_ARGUMENT);

  ByteArray* result = process->allocate_byte_array(input.length());
  if (result == null) FAIL(ALLOCATION_FAILED);

  ByteArray::Bytes output_bytes(result);

  mbedtls_aes_crypt_cbc(
      &context->context_,
      encrypt ? MBEDTLS_AES_ENCRYPT : MBEDTLS_AES_DECRYPT,
      input.length(),
      static_cast<AesCbcContext*>(context)->iv_,
      input.address(),
      output_bytes.address());

  return result;
}

PRIMITIVE(aes_ecb_crypt) {
  ARGS(AesContext, context, Blob, input, bool, encrypt);
  if ((input.length() % AesContext::AES_BLOCK_SIZE) != 0) FAIL(INVALID_ARGUMENT);

  ByteArray* result = process->allocate_byte_array(input.length());
  if (result == null) FAIL(ALLOCATION_FAILED);

  ByteArray::Bytes output_bytes(result);

  for (word offset = 0; offset < input.length(); offset += AesContext::AES_BLOCK_SIZE) {
    mbedtls_aes_crypt_ecb(
        &context->context_,
        encrypt ? MBEDTLS_AES_ENCRYPT : MBEDTLS_AES_DECRYPT,
        input.address() + offset,
        output_bytes.address() + offset);
  }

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


static int rsa_rng(void* /*ctx*/, unsigned char* buffer, size_t len) {
#if defined(TOIT_ESP32)
  esp_fill_random(buffer, len);
#elif defined(TOIT_ZEPHYR)
  while (len != 0) {
    size_t count = Utils::min(len, static_cast<size_t>(MBEDTLS_ENTROPY_BLOCK_SIZE));
    if (!EntropyMixer::instance()->get_entropy(buffer, count)) return -1;
    buffer += count;
    len -= count;
  }
#elif defined(TOIT_EC618)
  // The hardware TRNG (see the declaration at the top of this file);
  // std::random_device on newlib is a deterministically seeded PRNG —
  // unusable for RSA. Any nonzero return aborts the mbedtls operation.
  size_t filled = 0;
  if (mbedtls_hardware_poll(null, buffer, len, &filled) != 0 || filled != len) {
    return -1;
  }
#else
  // Use std::random_device when no platform hardware RNG is available.
  static thread_local std::random_device device;
  static thread_local std::uniform_int_distribution<> distribution(0, 255);
  for (size_t i = 0; i < len; i++) {
    buffer[i] = static_cast<unsigned char>(distribution(device));
  }
#endif
  return 0;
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

#if MBEDTLS_VERSION_MAJOR >= 4
static int generate_psa_key(mbedtls_pk_context* pk, psa_key_type_t type, size_t bits) {
  psa_key_attributes_t attributes = PSA_KEY_ATTRIBUTES_INIT;
  psa_set_key_type(&attributes, type);
  psa_set_key_bits(&attributes, bits);
  psa_set_key_usage_flags(&attributes, PSA_KEY_USAGE_EXPORT);
  mbedtls_svc_key_id_t key = MBEDTLS_SVC_KEY_ID_INIT;
  psa_status_t status = psa_generate_key(&attributes, &key);
  psa_reset_key_attributes(&attributes);
  if (status != PSA_SUCCESS) return psa_pk_status_to_mbedtls(status);
  int ret = mbedtls_pk_copy_from_psa(key, pk);
  psa_destroy_key(key);
  return ret;
}

static int rsa_crypt(mbedtls_pk_context* pk, bool decrypt, int padding_mode,
                     mbedtls_md_type_t hash, Blob data, unsigned char* output,
                     size_t output_size, size_t* output_len) {
  psa_algorithm_t algorithm = PSA_ALG_RSA_PKCS1V15_CRYPT;
  if (padding_mode == 1) {
    psa_algorithm_t digest;
    switch (hash) {
      case MBEDTLS_MD_SHA1: digest = PSA_ALG_SHA_1; break;
      case MBEDTLS_MD_SHA256: digest = PSA_ALG_SHA_256; break;
      case MBEDTLS_MD_SHA384: digest = PSA_ALG_SHA_384; break;
      case MBEDTLS_MD_SHA512: digest = PSA_ALG_SHA_512; break;
      default: return MBEDTLS_ERR_PK_BAD_INPUT_DATA;
    }
    algorithm = PSA_ALG_RSA_OAEP(digest);
  }
  psa_key_attributes_t attributes = PSA_KEY_ATTRIBUTES_INIT;
  int ret = mbedtls_pk_get_psa_attributes(pk,
      decrypt ? PSA_KEY_USAGE_DECRYPT : PSA_KEY_USAGE_ENCRYPT, &attributes);
  if (ret != 0) return ret;
  psa_set_key_algorithm(&attributes, algorithm);
  mbedtls_svc_key_id_t key = MBEDTLS_SVC_KEY_ID_INIT;
  ret = mbedtls_pk_import_into_psa(pk, &attributes, &key);
  psa_reset_key_attributes(&attributes);
  if (ret != 0) return ret;
  psa_status_t status = decrypt
      ? psa_asymmetric_decrypt(key, algorithm, data.address(), data.length(),
          null, 0, output, output_size, output_len)
      : psa_asymmetric_encrypt(key, algorithm, data.address(), data.length(),
          null, 0, output, output_size, output_len);
  psa_destroy_key(key);
  return psa_pk_status_to_mbedtls(status);
}
#endif

static bool pk_is_rsa(const mbedtls_pk_context* pk) {
#if MBEDTLS_VERSION_MAJOR >= 4
  return PSA_KEY_TYPE_IS_RSA(mbedtls_pk_get_key_type(pk));
#else
  return mbedtls_pk_can_do(pk, MBEDTLS_PK_RSA);
#endif
}

static bool pk_is_ec(const mbedtls_pk_context* pk) {
#if MBEDTLS_VERSION_MAJOR >= 4
  return PSA_KEY_TYPE_IS_ECC(mbedtls_pk_get_key_type(pk));
#else
  return mbedtls_pk_can_do(pk, MBEDTLS_PK_ECKEY);
#endif
}

static int generate_rsa_key(mbedtls_pk_context* pk, int bits) {
#if MBEDTLS_VERSION_MAJOR >= 4
  return generate_psa_key(pk, PSA_KEY_TYPE_RSA_KEY_PAIR, bits);
#else
  int ret = mbedtls_pk_setup(pk, mbedtls_pk_info_from_type(MBEDTLS_PK_RSA));
  if (ret == 0) ret = mbedtls_rsa_gen_key(mbedtls_pk_rsa(*pk), rsa_rng, null, bits, 65537);
  return ret;
#endif
}

static bool is_pem(Blob key) {
  return key.length() > 5 && memcmp(key.address(), "-----", 5) == 0;
}

// Helper: parse a DER or PEM key blob into an mbedtls_pk_context.
// For private keys, an optional password blob may be supplied (length 0 = none).
// Returns 0 on success, a non-zero mbedtls error code on failure.
// The caller is responsible for calling mbedtls_pk_free on *pk in all cases.
static int rsa_parse_key_from_blob(mbedtls_pk_context* pk, Blob key, Blob password, bool is_private, Process* process) {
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
    if (!buf) return MBEDTLS_ERR_PK_ALLOC_FAILED;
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
                               pwd, password.length()
#if MBEDTLS_VERSION_MAJOR == 3
                               , rsa_rng, null
#endif
                               );
  } else {
    ret = mbedtls_pk_parse_public_key(pk, parse_buf, parse_len);
  }
  free(buf);  // Safe: free(null) is a no-op.
  return ret;
}

// Helper: export an mbedtls_pk_context to a freshly-allocated ByteArray in DER format.
// Returns null and sets *ret_code to a non-zero mbedtls error on failure.
static ByteArray* rsa_export_der(mbedtls_pk_context* pk, Process* process, bool is_private, int* ret_code) {
  size_t buf_size = is_private ? RSA_PRV_DER_MAX_BYTES : RSA_PUB_DER_MAX_BYTES;
  unsigned char* buf = unvoid_cast<unsigned char*>(malloc(buf_size));
  if (!buf) {
    *ret_code = MBEDTLS_ERR_PK_ALLOC_FAILED;
    return null;
  }

  int ret;
  if (is_private) {
    ret = mbedtls_pk_write_key_der(pk, buf, buf_size);
  } else {
    ret = mbedtls_pk_write_pubkey_der(pk, buf, buf_size);
  }

  if (ret < 0) {
    free(buf);
    *ret_code = ret;
    return null;
  }

  // mbedtls writes DER from the end of the buffer, so the valid bytes start at
  // buf + buf_size - ret. We allocate an external ByteArray so we can hand off
  // the buffer directly without copying.
  ByteArray* result = process->allocate_byte_array(ret, /*force_external*/ true);
  if (result == null) {
    free(buf);
    *ret_code = 0;  // Indicate allocation failure, not mbedtls error.
    return null;
  }
  memcpy(ByteArray::Bytes(result).address(), buf + buf_size - ret, ret);
  free(buf);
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
  static RsaGenerationEventSource* instance() {
    static RsaGenerationEventSource* instance = _new RsaGenerationEventSource();
    return instance;
  }

  AsyncEventThread* thread() {
    if (thread_ == null) {
      thread_ = _new AsyncEventThread("RSA Gen", this);
      if (thread_) thread_->start();
    }
    return thread_;
  }
 private:
  RsaGenerationEventSource() : AsyncEventSource("RsaGeneration") {}
  void on_event(Resource* resource, word data) override;
  AsyncEventThread* thread_ = null;
};

class RsaGenerationResourceGroup : public ResourceGroup {
 public:
  TAG(RsaGenerationResourceGroup);
  explicit RsaGenerationResourceGroup(Process* process)
      : ResourceGroup(process, RsaGenerationEventSource::instance()) {}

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
    if (prv_buf_) free(prv_buf_);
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
    free(prv_buf_); prv_buf_ = null;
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
  RsaGenerationResourceGroup* group = _new RsaGenerationResourceGroup(process);
  if (group == null) FAIL(MALLOC_FAILED);
  proxy->set_external_address(group);
  return proxy;
}

PRIMITIVE(rsa_generate_start) {
  ARGS(RsaGenerationResourceGroup, group, int, bits);
  if (bits != 1024 && bits != 2048 && bits != 3072 && bits != 4096) FAIL(INVALID_ARGUMENT);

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
  thread->enqueue(resource, [](Resource* r) {
    RsaGenerationResource* res = static_cast<RsaGenerationResource*>(r);
    mbedtls_pk_context pk;
    mbedtls_pk_init(&pk);
    int ret = generate_rsa_key(&pk, res->bits());

    if (ret == 0) {
      unsigned char* prv = res->prv_buf();
      unsigned char* pub = res->pub_buf();
      int prv_len = mbedtls_pk_write_key_der(&pk, prv, RSA_PRV_DER_MAX_BYTES);
      int pub_len = mbedtls_pk_write_pubkey_der(&pk, pub, RSA_PUB_DER_MAX_BYTES);
      if (prv_len < 0 || pub_len < 0) {
        ret = prv_len < 0 ? prv_len : pub_len;
      } else {
        // mbedtls writes from the end. Move to start.
        memmove(prv, prv + RSA_PRV_DER_MAX_BYTES - prv_len, prv_len);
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
    res->set_error(ret);
    return (word)1; // Indicate done.
  });

  proxy->set_external_address(resource);
  return proxy;
}

PRIMITIVE(rsa_generate_finish) {
  ARGS(RsaGenerationResource, resource);

  // Guard: if the worker thread is still running, buffers and lengths are
  // not yet finalized. The caller should wait for the resource event first.
  if (resource->is_thread_running()) FAIL(INVALID_STATE);

  if (resource->error() != 0) {
    int err = resource->error();
    resource->resource_group()->unregister_resource(resource);
    resource_proxy->clear_external_address();
    return tls_error(null, process, err);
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

  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = generate_rsa_key(&pk, bits);
  if (ret != 0) return tls_error(null, process, ret);

  int prv_ret, pub_ret;
  ByteArray* prv_der = rsa_export_der(&pk, process, true, &prv_ret);
  ByteArray* pub_der = null;
  if (prv_der != null) {
    pub_der = rsa_export_der(&pk, process, false, &pub_ret);
  }

  if (prv_der == null) {
    if (prv_ret != 0) return tls_error(null, process, prv_ret);
    FAIL(ALLOCATION_FAILED);
  }
  if (pub_der == null) {
    if (pub_ret != 0) return tls_error(null, process, pub_ret);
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

  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, private_key_der, Blob(), true,process);
  if (ret != 0) return tls_error(null, process, ret);
  if (!pk_is_rsa(&pk)) FAIL(INVALID_ARGUMENT);

  uint8_t sig[MBEDTLS_PK_SIGNATURE_MAX_SIZE];
  size_t actual_len = 0;
  ret = mbedtls_pk_sign(&pk, md_alg, digest.address(), digest.length(),
                        sig, sizeof(sig), &actual_len
#if MBEDTLS_VERSION_MAJOR < 4
                        , rsa_rng, null
#endif
                        );

  if (ret != 0) return tls_error(null, process, ret);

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

  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, public_key_der, Blob(), false, process);
  if (ret != 0) return tls_error(null, process, ret);
  if (!pk_is_rsa(&pk)) FAIL(INVALID_ARGUMENT);

  ret = mbedtls_pk_verify(&pk, md_alg, digest.address(), digest.length(), signature.address(), signature.length());

  return BOOL(ret == 0);
}

PRIMITIVE(rsa_get_private_key_der) {
  ARGS(Blob, key, Blob, password);

  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, key, password, true, process);
  if (ret != 0) return tls_error(null, process, ret);
  if (!pk_is_rsa(&pk)) FAIL(INVALID_ARGUMENT);

  int export_ret;
  ByteArray* result = rsa_export_der(&pk, process, true, &export_ret);

  if (result == null) {
    if (export_ret != 0) return tls_error(null, process, export_ret);
    FAIL(ALLOCATION_FAILED);
  }
  return result;
}

PRIMITIVE(rsa_get_public_key_der) {
  ARGS(Blob, key);

  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  // Try parsing as a private key first (which contains the public key).
  // If that fails, try as a public key.
  int ret = rsa_parse_key_from_blob(&pk, key, Blob(), true, process);
  if (ret != 0) {
    ret = rsa_parse_key_from_blob(&pk, key, Blob(), false, process);
  }
  if (ret != 0) return tls_error(null, process, ret);
  if (!pk_is_rsa(&pk)) FAIL(INVALID_ARGUMENT);

  int export_ret;
  ByteArray* result = rsa_export_der(&pk, process, false, &export_ret);

  if (result == null) {
    if (export_ret != 0) return tls_error(null, process, export_ret);
    FAIL(ALLOCATION_FAILED);
  }
  return result;
}

PRIMITIVE(rsa_encrypt) {
  ARGS(Blob, public_key_der, Blob, data, int, padding_mode, int, hash_id);

  if (is_pem(public_key_der)) FAIL(INVALID_ARGUMENT);
  if (padding_mode != RSA_PADDING_PKCS1_V15 && padding_mode != RSA_PADDING_OAEP_V21) FAIL(INVALID_ARGUMENT);

  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, public_key_der, Blob(), false,process);
  if (ret != 0) return tls_error(null, process, ret);
  if (!pk_is_rsa(&pk)) FAIL(INVALID_ARGUMENT);

  mbedtls_md_type_t hash = get_md_alg(hash_id);
#if MBEDTLS_VERSION_MAJOR < 4
  int padding = (padding_mode == RSA_PADDING_OAEP_V21) ? MBEDTLS_RSA_PKCS_V21 : MBEDTLS_RSA_PKCS_V15;
  mbedtls_rsa_set_padding(mbedtls_pk_rsa(pk), padding, hash);

  size_t output_size = mbedtls_pk_get_len(&pk);
#else
  size_t output_size = (mbedtls_pk_get_bitlen(&pk) + 7) / 8;
#endif
  ByteArray* result = process->allocate_byte_array(output_size, /*force_external*/ true);
  if (result == null) FAIL(ALLOCATION_FAILED);

  size_t output_len = 0;
#if MBEDTLS_VERSION_MAJOR >= 4
  ret = rsa_crypt(&pk, false, padding_mode, hash, data,
                  ByteArray::Bytes(result).address(), output_size, &output_len);
#else
  ret = mbedtls_pk_encrypt(&pk, data.address(), data.length(),
                           ByteArray::Bytes(result).address(), &output_len, output_size, rsa_rng, null);
#endif

  if (ret != 0) return tls_error(null, process, ret);

  result->resize_external(process, output_len);
  return result;
}

PRIMITIVE(rsa_decrypt) {
  ARGS(Blob, private_key_der, Blob, data, int, padding_mode, int, hash_id);

  if (is_pem(private_key_der)) FAIL(INVALID_ARGUMENT);
  if (padding_mode != RSA_PADDING_PKCS1_V15 && padding_mode != RSA_PADDING_OAEP_V21) FAIL(INVALID_ARGUMENT);

  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, private_key_der, Blob(), true, process);
  if (ret != 0) return tls_error(null, process, ret);
  if (!pk_is_rsa(&pk)) FAIL(INVALID_ARGUMENT);

  mbedtls_md_type_t hash = get_md_alg(hash_id);
#if MBEDTLS_VERSION_MAJOR < 4
  int padding = (padding_mode == RSA_PADDING_OAEP_V21) ? MBEDTLS_RSA_PKCS_V21 : MBEDTLS_RSA_PKCS_V15;
  mbedtls_rsa_set_padding(mbedtls_pk_rsa(pk), padding, hash);

  size_t output_size = mbedtls_pk_get_len(&pk);
#else
  size_t output_size = (mbedtls_pk_get_bitlen(&pk) + 7) / 8;
#endif
  ByteArray* result = process->allocate_byte_array(output_size, /*force_external*/ true);
  if (result == null) FAIL(ALLOCATION_FAILED);

  size_t output_len = 0;
#if MBEDTLS_VERSION_MAJOR >= 4
  ret = rsa_crypt(&pk, true, padding_mode, hash, data,
                  ByteArray::Bytes(result).address(), output_size, &output_len);
#else
  ret = mbedtls_pk_decrypt(&pk, data.address(), data.length(),
                           ByteArray::Bytes(result).address(), &output_len, output_size, rsa_rng, null);
#endif

  if (ret != 0) return tls_error(null, process, ret);

  result->resize_external(process, output_len);
  return result;
}

static Object* ec_get_der_helper(Process* process, ByteArray* result, Blob key, Blob password, bool is_private) {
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
    return tls_error(null, process, ret);
  }
  if (!pk_is_ec(&pk)) {
    result->resize_external(process, 0);
    FAIL(INVALID_ARGUMENT);
  }

  size_t buf_size = is_private ? RSA_PRV_DER_MAX_BYTES : RSA_PUB_DER_MAX_BYTES;
  unsigned char* buf = unvoid_cast<unsigned char*>(malloc(buf_size));
  if (!buf) FAIL(MALLOC_FAILED);

  if (is_private) {
    ret = mbedtls_pk_write_key_der(&pk, buf, buf_size);
  } else {
    ret = mbedtls_pk_write_pubkey_der(&pk, buf, buf_size);
  }

  if (ret < 0) {
    free(buf);
    result->resize_external(process, 0);
    return tls_error(null, process, ret);
  }

  ASSERT(ret <= ByteArray::Bytes(result).length());
  memcpy(ByteArray::Bytes(result).address(), buf + buf_size - ret, ret);
  free(buf);
  result->resize_external(process, ret);
  return result;
}

PRIMITIVE(ec_generate_key) {
  ARGS(cstring, curve_name);

  const mbedtls_ecp_curve_info* info = mbedtls_ecp_curve_info_from_name(curve_name);
  if (info == null) FAIL(INVALID_ARGUMENT);

  Array* pair = process->object_heap()->allocate_array(2, process->null_object());
  if (pair == null) FAIL(ALLOCATION_FAILED);

  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

#if MBEDTLS_VERSION_MAJOR >= 4
  size_t bits = 0;
  psa_ecc_family_t family = mbedtls_ecc_group_to_psa(info->grp_id, &bits);
  if (family == 0) FAIL(INVALID_ARGUMENT);
  int ret = generate_psa_key(&pk, PSA_KEY_TYPE_ECC_KEY_PAIR(family), bits);
#else
  int ret = mbedtls_pk_setup(&pk, mbedtls_pk_info_from_type(MBEDTLS_PK_ECKEY));
  if (ret != 0) return tls_error(null, process, ret);

  ret = mbedtls_ecp_gen_key(info->grp_id, mbedtls_pk_ec(pk), rsa_rng, null);
#endif
  if (ret != 0) return tls_error(null, process, ret);

  int prv_ret, pub_ret;
  ByteArray* prv_der = rsa_export_der(&pk, process, true, &prv_ret);
  if (prv_der == null) {
    if (prv_ret != 0) return tls_error(null, process, prv_ret);
    FAIL(ALLOCATION_FAILED);
  }

  ByteArray* pub_der = rsa_export_der(&pk, process, false, &pub_ret);
  if (pub_der == null) {
    if (pub_ret != 0) return tls_error(null, process, pub_ret);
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

  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, private_key_der, Blob(), true, process);
  if (ret != 0) return tls_error(null, process, ret);
  if (!pk_is_ec(&pk)) FAIL(INVALID_ARGUMENT);

  uint8_t sig[MBEDTLS_PK_SIGNATURE_MAX_SIZE];
  size_t actual_len = 0;
  ret = mbedtls_pk_sign(&pk, md_alg, digest.address(), digest.length(),
                        sig, sizeof(sig), &actual_len
#if MBEDTLS_VERSION_MAJOR < 4
                        , rsa_rng, null
#endif
                        );

  if (ret != 0) return tls_error(null, process, ret);

  ByteArray* result = process->allocate_byte_array(actual_len);
  if (result == null) FAIL(ALLOCATION_FAILED);
  memcpy(ByteArray::Bytes(result).address(), sig, actual_len);
  return result;
}

PRIMITIVE(ec_verify) {
  ARGS(Blob, public_key_der, Blob, digest, Blob, signature, int, hash_algo_id);

  mbedtls_md_type_t md_alg = get_md_alg(hash_algo_id);
  if (md_alg == MBEDTLS_MD_NONE) FAIL(INVALID_ARGUMENT);

  mbedtls_pk_context pk;
  mbedtls_pk_init(&pk);
  Defer free_pk{ [&pk] { mbedtls_pk_free(&pk); } };

  int ret = rsa_parse_key_from_blob(&pk, public_key_der, Blob(), false, process);
  if (ret != 0) return tls_error(null, process, ret);
  if (!pk_is_ec(&pk)) FAIL(INVALID_ARGUMENT);

  ret = mbedtls_pk_verify(&pk, md_alg, digest.address(), digest.length(), signature.address(), signature.length());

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

  mbedtls_pk_context pk_prv, pk_pub;
  mbedtls_pk_init(&pk_prv);
  mbedtls_pk_init(&pk_pub);
  Defer free_pk_prv{ [&pk_prv] { mbedtls_pk_free(&pk_prv); } };
  Defer free_pk_pub{ [&pk_pub] { mbedtls_pk_free(&pk_pub); } };

  int ret = rsa_parse_key_from_blob(&pk_prv, private_key_der, Blob(), true, process);
  if (ret != 0) {    
    return tls_error(null, process, ret);
  }

  ret = rsa_parse_key_from_blob(&pk_pub, public_key_der, Blob(), false, process);
  if (ret != 0) {
    return tls_error(null, process, ret);
  }

  if (!pk_is_ec(&pk_prv) || !pk_is_ec(&pk_pub)) {
    FAIL(INVALID_ARGUMENT);
  }

#if MBEDTLS_VERSION_MAJOR >= 4
  if (mbedtls_pk_get_bitlen(&pk_prv) != mbedtls_pk_get_bitlen(&pk_pub) ||
      PSA_KEY_TYPE_ECC_GET_FAMILY(mbedtls_pk_get_key_type(&pk_prv)) !=
      PSA_KEY_TYPE_ECC_GET_FAMILY(mbedtls_pk_get_key_type(&pk_pub))) FAIL(INVALID_ARGUMENT);
  psa_key_attributes_t attributes = PSA_KEY_ATTRIBUTES_INIT;
  ret = mbedtls_pk_get_psa_attributes(&pk_prv, PSA_KEY_USAGE_DERIVE, &attributes);
  if (ret != 0) return tls_error(null, process, ret);
  mbedtls_svc_key_id_t key = MBEDTLS_SVC_KEY_ID_INIT;
  ret = mbedtls_pk_import_into_psa(&pk_prv, &attributes, &key);
  psa_reset_key_attributes(&attributes);
  if (ret != 0) return tls_error(null, process, ret);
  size_t glen = 0;
  psa_status_t status = psa_raw_key_agreement(PSA_ALG_ECDH, key,
      pk_pub.pub_raw, pk_pub.pub_raw_len, ByteArray::Bytes(result).address(), GLEN_MAX, &glen);
  psa_destroy_key(key);
  if (status != PSA_SUCCESS) return tls_error(null, process, psa_pk_status_to_mbedtls(status));
#else
  mbedtls_ecp_keypair *ec_prv = mbedtls_pk_ec(pk_prv);
  mbedtls_ecp_keypair *ec_pub = mbedtls_pk_ec(pk_pub);

  if (ec_prv->grp.id == MBEDTLS_ECP_DP_NONE || ec_prv->grp.id != ec_pub->grp.id) {    
    FAIL(INVALID_ARGUMENT);
  }

  mbedtls_ecp_point R;
  mbedtls_ecp_point_init(&R);

  ret = mbedtls_ecp_mul(&ec_prv->grp, &R, &ec_prv->d, &ec_pub->Q, rsa_rng, null);
  if (ret != 0) {
    mbedtls_ecp_point_free(&R);    
    return tls_error(null, process, ret);
  }

  size_t glen = (ec_prv->grp.pbits + 7) / 8;
  ASSERT(glen <= ByteArray::Bytes(result).length());

  ret = mbedtls_mpi_write_binary(&R.X, ByteArray::Bytes(result).address(), glen);
  
  mbedtls_ecp_point_free(&R);

  if (ret != 0) {    
    return tls_error(null, process, ret);
  }

#endif
  result->resize_external(process, glen);
  return result;
}
}

#endif
