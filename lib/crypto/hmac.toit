// Copyright (C) 2023 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import crypto.sha show Sha224 Sha256 Sha384 Sha512
import crypto.checksum show Checksum checksum

import ..io as io

/**
HMAC keyed hashing for message authentication.
*/
class Hmac extends Checksum:
  hasher_ /Checksum
  final-hasher_ /Checksum

  /**
  Construct an Hmac checksum object.
  The $block-size must be the block size of the underlying hash.
  The $hasher-creator is a lambda that should create a new $Checksum object.
  */
  constructor --block-size/int key/io.Data hasher-creator/Lambda:
    if key.byte-size > block-size:
      key = checksum hasher-creator.call key
    padded := ByteArray block-size
    padded.replace 0 key  // Zero pad and copy.
    block-size.repeat: padded[it] ^= 0x36  // Xor with ipad.
    hasher_ = hasher-creator.call
    hasher_.add padded  // Start with the key xor ipad.
    block-size.repeat: padded[it] ^= 0x6a  // == 0x36 ^ 0x5c  // Xor with opad instead.
    final-hasher_ = hasher-creator.call
    final-hasher_.add padded  // Start with the key xor opad.

  constructor.private_ .final-hasher_ .hasher_:

  add data/io.Data from/int to/int -> none:
    hasher_.add data from to

  get -> ByteArray:
    step-4 := hasher_.get
    final-hasher_.add step-4
    return final-hasher_.get

  /**
  Creates a clone of the HMAC with the same key and the same prefix input.
  Call this immediately after creating the HMAC to save the key setup work and
    obtain an object that is efficient for small inputs.
  */
  clone -> Hmac:
    return Hmac.private_ final-hasher_.clone hasher_.clone

/**
HMAC using Sha-224 as the underlying hash.
*/
class HmacSha224 extends Hmac:
  /**
  Construct an Hmac SHA224 Checksum object.
  */
  constructor key/io.Data:
    super --block-size=Sha224.BLOCK-SIZE key:: Sha224

/**
HMAC using Sha-256 as the underlying hash.
*/
class HmacSha256 extends Hmac:
  /**
  Construct an Hmac SHA256 Checksum object.
  */
  constructor key/io.Data:
    super --block-size=Sha256.BLOCK-SIZE key:: Sha256

/**
HMAC using Sha-384 as the underlying hash.
*/
class HmacSha384 extends Hmac:
  /**
  Construct an Hmac SHA384 Checksum object.
  */
  constructor key/io.Data:
    super --block-size=Sha384.BLOCK-SIZE key:: Sha384

/**
HMAC using Sha-512 as the underlying hash.
*/
class HmacSha512 extends Hmac:
  /**
  Construct an Hmac SHA512 Checksum object.
  */
  constructor key/io.Data:
    super --block-size=Sha512.BLOCK-SIZE key:: Sha512

/**
Computes the HMAC using Sha-224 of the given $data.
The $key is the secret.
*/
hmac-sha224 --key/io.Data data/io.Data -> ByteArray:
  hmac := HmacSha224 key
  hmac.add data
  return hmac.get

/**
Computes the HMAC using Sha-256 of the given $data.
The $key is the secret.
*/
hmac-sha256 --key/io.Data data/io.Data -> ByteArray:
  hmac := HmacSha256 key
  hmac.add data
  return hmac.get

/**
Computes the HMAC using Sha-384 of the given $data.
The $key is the secret.
*/
hmac-sha384 --key/io.Data data/io.Data -> ByteArray:
  hmac := HmacSha384 key
  hmac.add data
  return hmac.get

/**
Computes the HMAC using Sha-512 of the given $data.
The $key is the secret.
*/
hmac-sha512 --key/io.Data data/io.Data -> ByteArray:
  hmac := HmacSha512 key
  hmac.add data
  return hmac.get
