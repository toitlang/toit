// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import crypto.adler32 show Adler32
import crypto.crc show Crc32
import expect show *
import monitor
import zlib

import .io-utils

main:
  test-round-trips
  test-gzip-header-chunks
  test-max-length-copy-from-large-chunk
  test-large-uncompressed-write
  test-io-data
  test-close-order

/** Writes the $chunks to the $coder, and returns everything that can be read. */
convert coder chunks/List -> ByteArray:
  done := monitor.Latch
  task --background::
    result := #[]
    exception := catch:
      while data := coder.in.read: result += data
    done.set (exception or result)
  with-timeout --ms=20_000:
    chunks.do: coder.out.write it
    coder.out.close
    result := done.get
    if result is not ByteArray: throw result
    return result
  unreachable

single-bytes data/ByteArray -> List:
  return List data.size: data[it..it + 1]

test-round-trips:
  sizes := [0, 1, 2, 3, 31, 43, 192, 250, 256, 300, 600]
  sizes.do: | size/int |
    [
      ByteArray size: (it * it * 167 + (it >> 3)) & 0xff,
      ByteArray size: (it * it) & 1,
      ByteArray size: 'a',
    ].do: | data/ByteArray |
      [
        zlib.RunLengthZlibEncoder,
        zlib.UncompressedZlibEncoder,
        zlib.UncompressedZlibEncoder --split-writes=false,
      ].do: | encoder |
        encoded := convert encoder [data]
        expect-equals data (convert zlib.BufferingInflater [encoded])
        expect-equals data (convert zlib.BufferingInflater (single-bytes encoded))

      [zlib.RunLengthGzipEncoder, zlib.UncompressedGzipEncoder].do: | encoder |
        encoded := convert encoder [data]
        expect-equals data (convert zlib.GzipDecoder [encoded])
        expect-equals data (convert zlib.GzipDecoder (single-bytes encoded))

test-gzip-header-chunks:
  data := "Hello, World!".to-byte-array
  encoded := convert zlib.UncompressedGzipEncoder [data]
  // Add an extra field, a name, a comment, and a CRC to the header.
  header := encoded[..10].copy
  header[3] = 4 | 8 | 16 | 2
  encoded = header + #[3, 0, 'x', 'y', 'z'] + "name\0comment\0".to-byte-array + #[0x12, 0x34] + encoded[10..]
  expect-equals data (convert zlib.GzipDecoder [encoded])
  expect-equals data (convert zlib.GzipDecoder (single-bytes encoded))

/** Packs bits, least-significant bit first. */
class BitWriter:
  bytes/ByteArray := #[]
  count/int := 0

  add value/int bits/int:
    bits.repeat:
      if count % 8 == 0: bytes += #[0]
      bytes[count / 8] |= ((value >> it) & 1) << (count % 8)
      count++

  /** Huffman codes start with the most-significant bit. */
  add-code code/int bits/int:
    bits.repeat: add ((code >> (bits - 1 - it)) & 1) 1

test-max-length-copy-from-large-chunk:
  // An uncompressed block, followed by a compressed block that repeats 258 bytes.
  data := ByteArray 1000: (it * it * 167 + (it >> 3)) & 0xff
  writer := BitWriter
  writer.add 1 1          // Last block.
  writer.add 1 2          // Fixed Huffman codes.
  writer.add-code 0xc5 8  // Symbol 285: length 258.
  writer.add-code 18 5    // Distance 513 + 8 bits.
  writer.add 87 8         // Distance 600.
  writer.add-code 0 7     // End of block.
  encoded := #[0, 1000 & 0xff, 1000 >> 8, (1000 & 0xff) ^ 0xff, (1000 >> 8) ^ 0xff] + data + writer.bytes
  decoder := zlib.BufferingInflater --zlib-header=false
  expect-equals (data + data[400..658]) (convert decoder [encoded])

test-large-uncompressed-write:
  data := ByteArray 150_000: (it * it * 167 + (it >> 3)) & 0xff
  encoded := convert (zlib.UncompressedZlibEncoder --split-writes=false) [data[..10], data[10..]]
  expect-equals data (convert zlib.BufferingInflater [encoded])

test-io-data:
  data := "Hello, World!".to-byte-array
  encoded := convert zlib.UncompressedZlibEncoder [FakeData data]
  expect-equals data (convert zlib.BufferingInflater [FakeData encoded])

test-close-order:
  // The native resource is freed when the stream has been read, or when both
  // sides are closed. Closing (again) must work in any order.
  encoder/zlib.Encoder? := null
  if (catch: encoder = zlib.Encoder) == "UNIMPLEMENTED": return
  encoder.out.write "hello"
  encoder.out.close
  while encoder.in.read: null
  expect-null encoder.in.read
  encoder.in.close
  encoder.out.close

  encoder = zlib.Encoder
  encoder.out.write "hello"
  encoder.in.close
  encoder.out.close

  encoder = zlib.Encoder
  encoder.out.write "hello"
  encoder.out.close
  encoder.in.close
  expect-throw "READER_CLOSED": encoder.write "foo"
