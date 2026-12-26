// Copyright (C) 2022 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .checksum
import ..io as io
import ..io show BIG-ENDIAN

/**
Secure Hash Algorithm (SHA-224, SHA-256, SHA-384, and SHA-512).

Uses hardware/native primitives in trusted processes and a pure-Toit fallback
  for SHA-224 and SHA-256 in untrusted sandboxes.

See https://en.wikipedia.org/wiki/SHA-256.
*/

use-soft-sha_ := false

/**
Computes the SHA224 hash of the given $data.
*/
sha224 data/io.Data from/int=0 to/int=data.byte-size -> ByteArray:
  return checksum Sha224 data from to

/**
Computes the SHA256 hash of the given $data.
*/
sha256 data/io.Data from/int=0 to/int=data.byte-size -> ByteArray:
  return checksum Sha256 data from to

/**
Computes the SHA384 hash of the given $data.

The $data must be a string or byte array.
*/
sha384 data/io.Data from/int=0 to/int=data.byte-size -> ByteArray:
  return checksum Sha384 data from to

/**
Computes the SHA512 hash of the given $data.

The $data must be a string or byte array.
*/
sha512 data/io.Data from/int=0 to/int=data.byte-size -> ByteArray:
  return checksum Sha512 data from to

/** SHA-224+ hash state. */
class Sha_ extends Checksum:
  sha-state_ := null
  soft_ /SoftSha256_? := null

  /** Constructs an empty SHA-224+ state */
  constructor bits/int:
    group := null
    if bits == 224 or bits == 256:
      if not use-soft-sha_:
        catch --unwind=(: it != "PERMISSION_DENIED" and it != "PRIMITIVE_LOOKUP_FAILED"):
          group = resource-freeing-module_
        if not group: use-soft-sha_ = true
    else:
      group = resource-freeing-module_
    if group:
      sha-state_ = sha-start_ group bits
      add-finalizer this:: finalize-checksum_ this
    else:
      soft_ = SoftSha256_ bits

  constructor.private_ .sha-state_:
    add-finalizer this:: finalize-checksum_ this

  constructor.soft_ .soft_:

  /** See $super. */
  add data/io.Data from/int to/int -> none:
    if soft_:
      soft_.add data from to
      return
    sha-add_ sha-state_ data from to

  /**
  See $super.

  Calculates the SHA224+ hash.
  */
  get -> ByteArray:
    if soft_: return soft_.get
    result := sha-get_ sha-state_
    remove-finalizer this
    return result

  clone -> Sha_:
    if soft_: return Sha_.soft_ soft_.clone
    return Sha_.private_ (sha-clone_ sha-state_)

/** SHA-224 hash state. */
class Sha224 extends Sha_:
  static BLOCK-SIZE ::= 64
  constructor:
    super 224

/** SHA-256 hash state. */
class Sha256 extends Sha_:
  static BLOCK-SIZE ::= 64
  constructor:
    super 256

/** SHA-384 hash state. */
class Sha384 extends Sha_:
  static BLOCK-SIZE ::= 128
  constructor:
    super 384

/** SHA-512 hash state. */
class Sha512 extends Sha_:
  static BLOCK-SIZE ::= 128
  constructor:
    super 512

class SoftSha256_:
  static BLOCK-SIZE_ ::= 64
  static K_ ::= [
    0x428a2f98, 0x71374491, 0xb5c0fbcf, 0xe9b5dba5, 0x3956c25b, 0x59f111f1, 0x923f82a4, 0xab1c5ed5,
    0xd807aa98, 0x12835b01, 0x243185be, 0x550c7dc3, 0x72be5d74, 0x80deb1fe, 0x9bdc06a7, 0xc19bf174,
    0xe49b69c1, 0xefbe4786, 0x0fc19dc6, 0x240ca1cc, 0x2de92c6f, 0x4a7484aa, 0x5cb0a9dc, 0x76f988da,
    0x983e5152, 0xa831c66d, 0xb00327c8, 0xbf597fc7, 0xc6e00bf3, 0xd5a79147, 0x06ca6351, 0x14292967,
    0x27b70a85, 0x2e1b2138, 0x4d2c6dfc, 0x53380d13, 0x650a7354, 0x766a0abb, 0x81c2c92e, 0x92722c85,
    0xa2bfe8a1, 0xa81a664b, 0xc24b8b70, 0xc76c51a3, 0xd192e819, 0xd6990624, 0xf40e3585, 0x106aa070,
    0x19a4c116, 0x1e376c08, 0x2748774c, 0x34b0bcb5, 0x391c0cb3, 0x4ed8aa4a, 0x5b9cca4f, 0x682e6ff3,
    0x748f82ee, 0x78a5636f, 0x84c87814, 0x8cc70208, 0x90befffa, 0xa4506ceb, 0xbef9a3f7, 0xc67178f2,
  ]

  bits_ /int
  size_ /int := 0
  buffer_ /ByteArray? := ByteArray BLOCK-SIZE_
  w_ /List := List 64: 0
  h0_ /int := 0
  h1_ /int := 0
  h2_ /int := 0
  h3_ /int := 0
  h4_ /int := 0
  h5_ /int := 0
  h6_ /int := 0
  h7_ /int := 0

  constructor .bits_:
    if bits_ == 224:
      h0_ = 0xc1059ed8
      h1_ = 0x367cd507
      h2_ = 0x3070dd17
      h3_ = 0xf70e5939
      h4_ = 0xffc00b31
      h5_ = 0x68581511
      h6_ = 0x64f98fa7
      h7_ = 0xbefa4fa4
    else:
      h0_ = 0x6a09e667
      h1_ = 0xbb67ae85
      h2_ = 0x3c6ef372
      h3_ = 0xa54ff53a
      h4_ = 0x510e527f
      h5_ = 0x9b05688c
      h6_ = 0x1f83d9ab
      h7_ = 0x5be0cd19

  constructor.cloned_ .bits_ .size_ buffer/ByteArray .h0_ .h1_ .h2_ .h3_ .h4_ .h5_ .h6_ .h7_:
    buffer_ = buffer.copy

  clone -> SoftSha256_:
    if not buffer_: throw "ALREADY_CLOSED"
    return SoftSha256_.cloned_ bits_ size_ buffer_ h0_ h1_ h2_ h3_ h4_ h5_ h6_ h7_

  add data/io.Data from/int to/int -> none:
    if not buffer_: throw "ALREADY_CLOSED"
    if not (0 <= from <= to <= data.byte-size): throw "OUT_OF_BOUNDS"
    if from == to: return
    if data is ByteArray:
      add-bytes_ (data as ByteArray) from to
      return
    scratch := ByteArray (min 256 (to - from))
    pos := from
    while pos < to:
      chunk := min scratch.size (to - pos)
      data.write-to-byte-array scratch --at=0 pos (pos + chunk)
      add-bytes_ scratch 0 chunk
      pos += chunk

  add-bytes_ bytes/ByteArray from/int to/int -> none:
    extra := to - from
    if extra <= 0: return
    fullness := size_ & 0x3f
    size_ += extra
    buffer := buffer_
    need := BLOCK-SIZE_ - fullness
    if extra < need:
      buffer.replace fullness bytes from to
      return
    buffer.replace fullness bytes from (from + need)
    process-block_ buffer 0
    pos := from + need
    while pos + BLOCK-SIZE_ <= to:
      process-block_ bytes pos
      pos += BLOCK-SIZE_
    if pos < to:
      buffer.replace 0 bytes pos to

  process-block_ chunk/ByteArray offset/int -> none:
    w := w_
    k := K_
    mask32 := 0xffff_ffff
    16.repeat: | i/int |
      w[i] = BIG-ENDIAN.uint32 chunk (offset + (i << 2))
    for i := 16; i < 64; i++:
      w15 := w[i - 15]
      w2 := w[i - 2]
      s0 := (((w15 >> 7) | (w15 << 25)) ^ ((w15 >> 18) | (w15 << 14)) ^ (w15 >> 3)) & mask32
      s1 := (((w2 >> 17) | (w2 << 15)) ^ ((w2 >> 19) | (w2 << 13)) ^ (w2 >> 10)) & mask32
      w[i] = (w[i - 16] + s0 + w[i - 7] + s1) & mask32

    a := h0_
    b := h1_
    c := h2_
    d := h3_
    e := h4_
    f := h5_
    g := h6_
    h := h7_

    64.repeat: | i/int |
      s1 := (((e >> 6) | (e << 26)) ^ ((e >> 11) | (e << 21)) ^ ((e >> 25) | (e << 7))) & mask32
      ch := (e & f) ^ ((~e) & g)
      temp1 := (h + s1 + ch + k[i] + w[i]) & mask32
      s0 := (((a >> 2) | (a << 30)) ^ ((a >> 13) | (a << 19)) ^ ((a >> 22) | (a << 10))) & mask32
      maj := (a & b) ^ (a & c) ^ (b & c)
      temp2 := (s0 + maj) & mask32

      h = g
      g = f
      f = e
      e = (d + temp1) & mask32
      d = c
      c = b
      b = a
      a = (temp1 + temp2) & mask32

    h0_ = (h0_ + a) & mask32
    h1_ = (h1_ + b) & mask32
    h2_ = (h2_ + c) & mask32
    h3_ = (h3_ + d) & mask32
    h4_ = (h4_ + e) & mask32
    h5_ = (h5_ + f) & mask32
    h6_ = (h6_ + g) & mask32
    h7_ = (h7_ + h) & mask32

  get -> ByteArray:
    if not buffer_: throw "ALREADY_CLOSED"
    bit-len := size_ * 8
    rem := size_ & 0x3f
    pad-zeros := rem < 56 ? (55 - rem) : (119 - rem)
    tail := ByteArray (1 + pad-zeros + 8)
    tail[0] = 0x80
    BIG-ENDIAN.put-int64 tail (1 + pad-zeros) bit-len
    add-bytes_ tail 0 tail.size

    out-len := bits_ == 224 ? 28 : 32
    digest := ByteArray out-len
    BIG-ENDIAN.put-uint32 digest 0 h0_
    BIG-ENDIAN.put-uint32 digest 4 h1_
    BIG-ENDIAN.put-uint32 digest 8 h2_
    BIG-ENDIAN.put-uint32 digest 12 h3_
    BIG-ENDIAN.put-uint32 digest 16 h4_
    BIG-ENDIAN.put-uint32 digest 20 h5_
    BIG-ENDIAN.put-uint32 digest 24 h6_
    if out-len == 32:
      BIG-ENDIAN.put-uint32 digest 28 h7_
    buffer_ = null
    return digest

// Gets a new empty Sha224+ object.
sha-start_ group bits/int:
  #primitive.crypto.sha-start

// Clones a Sha224+ object.
sha-clone_ sha:
  #primitive.crypto.sha-clone

// Adds a UTF-8 string or a byte array to the sha224+ hash.
sha-add_ sha data/io.Data from/int to/int -> none:
  #primitive.crypto.sha-add:
    io.primitive-redo-chunked-io-data_ it data from to: | bytes |
      sha-add_ sha bytes 0 bytes.size

// Rounds off a sha224+ hash and returns the hash.
sha-get_ sha -> ByteArray:
  #primitive.crypto.sha-get
