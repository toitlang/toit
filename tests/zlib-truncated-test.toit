// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io
import monitor
import zlib

main:
  data := ByteArray 5_000: (it * it) >> 3

  gzip := compress zlib.RunLengthGzipEncoder data
  test data gzip --footer-size=8: zlib.GzipDecoder

  zlib-data := compress zlib.RunLengthZlibEncoder data
  test data zlib-data --footer-size=4: zlib.BufferingInflater
  test data zlib-data --footer-size=4: zlib.CopyingInflater

  // The native decoder isn't available on all platforms.
  native/zlib.Decoder? := null
  catch --unwind=(: it != "UNIMPLEMENTED"): native = zlib.Decoder
  if native:
    native.out.close
    test data zlib-data --footer-size=4: zlib.Decoder
    test-consumed

  test-many-windows

compress encoder/zlib.Coder_ data/ByteArray -> ByteArray:
  task::
    encoder.out.write data
    encoder.out.close
  return encoder.in.read-all

test data/ByteArray compressed/ByteArray --footer-size/int [create]:
  // Complete, in different chunk sizes.
  [1, 100, compressed.size].do: | chunk-size/int |
    expect-equals data (decompress create.call compressed chunk-size)

  // Truncated in the header, in the data and in the footer.
  [0, 1, compressed.size / 2, compressed.size - footer-size, compressed.size - 1].do: | size/int |
    [7, compressed.size].do: | chunk-size/int |
      expect-throw io.Reader.UNEXPECTED-END-OF-READER:
        decompress create.call compressed[..size] chunk-size

  // Data after the end of the stream is ignored, and doesn't block the writer.
  [1, 100, compressed.size, compressed.size + 1000].do: | chunk-size/int |
    expect-equals data
        decompress create.call (compressed + (ByteArray 1000: it)) chunk-size

/**
Decompresses the $compressed data, which is written in chunks of $chunk-size.

Checks that the writer finishes, even though the reader isn't closed.
*/
decompress decoder/zlib.Coder_ compressed/ByteArray chunk-size/int -> ByteArray:
  with-timeout --ms=10_000:
    writer-done := monitor.Latch
    task::
      for i := 0; i < compressed.size; i += chunk-size:
        decoder.out.write compressed[i..min compressed.size (i + chunk-size)]
      decoder.out.close
      writer-done.set true
    result := decoder.in.read-all
    writer-done.get
    return result
  unreachable

/**
Tests that the native decoder reports how many bytes belong to the stream.

The entries of a Git pack are only separated that way.
*/
test-consumed:
  [0, 1, 5_000, 16_383, 16_384, 16_385, 32_768, 100_000].do: | size/int |
    data := ByteArray size: (it * it) >> 3
    compressed := compress zlib.Encoder data
    input := compressed + (ByteArray 1000: it)
    decoder := zlib.Decoder
    written := 0
    result := io.Buffer
    while true:
      written += decoder.out.try-write input[written..]
      result.write (decoder.in.read --no-wait)
      if result.size >= size: break
    expect-equals data result.bytes
    expect-equals compressed.size written
    decoder.out.close

/** Tests looking back over many small blocks while old ones are dropped. */
test-many-windows:
  data := ByteArray 100_000: (it / 100) & 0xff
  compressed := compress zlib.RunLengthZlibEncoder data
  expect-equals data
      decompress (zlib.BufferingInflater --window-size=512) compressed 1000
