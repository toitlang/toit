// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io
import zlib

import ...tools.pkg.git.pack

/**
Tests that a pack file that ends too early leads to an error.
*/

BLOB ::= 3

main:
  data := ByteArray 1000: it * it
  compressed := compress data

  pack := io.Buffer
  pack.write "PACK"
  pack.big-endian.write-int32 2  // Version.
  pack.big-endian.write-int32 1  // Number of objects.
  pack.write-byte ((BLOB << 4) | (data.size & 0xf) | 0x80)
  pack.write-byte (data.size >> 4)
  header-size := pack.size
  pack.write compressed

  ref-hash := "0" * 40
  [1, 10, compressed.size / 2].do: | size/int |
    exception := catch: Pack pack.bytes[..header-size + size] ref-hash
    expect-equals "Premature end of pack file" exception

compress data/ByteArray -> ByteArray:
  encoder := zlib.Encoder
  task::
    encoder.out.write data
    encoder.out.close
  result := io.Buffer
  while chunk := encoder.in.read: result.write chunk
  return result.bytes
