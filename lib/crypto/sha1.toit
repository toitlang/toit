// Copyright (C) 2020 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .checksum
import ..io as io
import ..io show BIG-ENDIAN

/**
Secure Hash Algorithm 1 (SHA-1).

Uses hardware/native primitives in trusted processes and a pure-Toit fallback
  in untrusted sandboxes.

See https://en.wikipedia.org/wiki/SHA-1.
*/

use-soft-sha1_ := false

/**
Calculates the SHA-1 hash of the given $data.
*/
sha1 data/io.Data from/int=0 to/int=data.byte-size -> ByteArray:
  return checksum Sha1 data from to

/** SHA-1 hash state. */
class Sha1 extends Checksum:
  static BLOCK-SIZE ::= 64

  sha1-state_ := null
  soft_ /SoftSha1_? := null

  /** Constructs an empty SHA-1 state. */
  constructor:
    group := null
    if not use-soft-sha1_:
      catch --unwind=(: it != "PERMISSION_DENIED" and it != "PRIMITIVE_LOOKUP_FAILED"):
        group = resource-freeing-module_
      if not group: use-soft-sha1_ = true
    if group:
      sha1-state_ = sha1-start_ group
      add-finalizer this:: finalize-checksum_ this
    else:
      soft_ = SoftSha1_

  constructor.private_ .sha1-state_:
    add-finalizer this:: finalize-checksum_ this

  constructor.soft_ .soft_:

  /** See $super. */
  add data/io.Data from/int to/int -> none:
    if soft_:
      soft_.add data from to
      return
    sha1-add_ sha1-state_ data from to

  /**
  See $super.

  Calculates the SHA1 hash.
  */
  get -> ByteArray:
    if soft_: return soft_.get
    remove-finalizer this
    return sha1-get_ sha1-state_

  clone -> Sha1:
    if soft_: return Sha1.soft_ soft_.clone
    return Sha1.private_ (sha1-clone_ sha1-state_)

class SoftSha1_:
  static BLOCK-SIZE_ ::= 64

  size_ /int := 0
  buffer_ /ByteArray? := ByteArray BLOCK-SIZE_
  w_ /List := List 80: 0
  h0_ /int := 0x67452301
  h1_ /int := 0xefcdab89
  h2_ /int := 0x98badcfe
  h3_ /int := 0x10325476
  h4_ /int := 0xc3d2e1f0

  constructor:

  constructor.cloned_ .size_ buffer/ByteArray .h0_ .h1_ .h2_ .h3_ .h4_:
    buffer_ = buffer.copy

  clone -> SoftSha1_:
    if not buffer_: throw "ALREADY_CLOSED"
    return SoftSha1_.cloned_ size_ buffer_ h0_ h1_ h2_ h3_ h4_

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
    mask32 := 0xffff_ffff
    16.repeat: | i/int |
      w[i] = BIG-ENDIAN.uint32 chunk (offset + (i << 2))
    for i := 16; i < 80; i++:
      x := w[i - 3] ^ w[i - 8] ^ w[i - 14] ^ w[i - 16]
      w[i] = ((x << 1) | (x >> 31)) & mask32

    a := h0_
    b := h1_
    c := h2_
    d := h3_
    e := h4_

    80.repeat: | i/int |
      f := 0
      k := 0
      if i < 20:
        f = (b & c) | ((~b) & d)
        k = 0x5a827999
      else if i < 40:
        f = b ^ c ^ d
        k = 0x6ed9eba1
      else if i < 60:
        f = (b & c) | (b & d) | (c & d)
        k = 0x8f1bbcdc
      else:
        f = b ^ c ^ d
        k = 0xca62c1d6
      rot5 := ((a << 5) | (a >> 27)) & mask32
      temp := (rot5 + f + e + k + w[i]) & mask32
      e = d
      d = c
      c = ((b << 30) | (b >> 2)) & mask32
      b = a
      a = temp

    h0_ = (h0_ + a) & mask32
    h1_ = (h1_ + b) & mask32
    h2_ = (h2_ + c) & mask32
    h3_ = (h3_ + d) & mask32
    h4_ = (h4_ + e) & mask32

  get -> ByteArray:
    if not buffer_: throw "ALREADY_CLOSED"
    bit-len := size_ * 8
    rem := size_ & 0x3f
    pad-zeros := rem < 56 ? (55 - rem) : (119 - rem)
    tail := ByteArray (1 + pad-zeros + 8)
    tail[0] = 0x80
    BIG-ENDIAN.put-int64 tail (1 + pad-zeros) bit-len
    add-bytes_ tail 0 tail.size

    digest := ByteArray 20
    BIG-ENDIAN.put-uint32 digest 0 h0_
    BIG-ENDIAN.put-uint32 digest 4 h1_
    BIG-ENDIAN.put-uint32 digest 8 h2_
    BIG-ENDIAN.put-uint32 digest 12 h3_
    BIG-ENDIAN.put-uint32 digest 16 h4_
    buffer_ = null
    return digest

// Gets a new empty Sha1 object.
sha1-start_ group:
  #primitive.crypto.sha1-start

// Clones a Sha1 object.
sha1-clone_ sha1:
  #primitive.crypto.sha1-clone

// Adds a UTF-8 string or a byte array to the sha1 hash.
sha1-add_ sha1 data/io.Data from/int to/int -> none:
  #primitive.crypto.sha1-add:
    io.primitive-redo-chunked-io-data_ it data from to: | bytes |
      sha1-add_ sha1 bytes 0 bytes.size

// Rounds off a sha1 hash.
sha1-get_ sha1 -> ByteArray:
  #primitive.crypto.sha1-get
