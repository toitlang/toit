// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io
import monitor

/**
Tests $io.Reader methods that read many bytes into one object.

They read directly into the result, so that they only need memory for the result
  and some chunks.
*/

class TestReader extends io.Reader:
  static CHARS ::= 26

  left_/int := ?
  chunk-size_/int
  content-size/int?
  // If set, blocks once this number of bytes is left.
  block-at_/int? := ?
  count_/int := 0
  max-buffered/int := 0

  constructor .left_ --chunk-size/int=496 --.content-size=null --block-at/int?=null:
    chunk-size_ = chunk-size
    block-at_ = block-at

  unblock -> none:
    block-at_ = null

  read_ -> ByteArray?:
    max-buffered = max max-buffered buffered-size
    if left_ == block-at_: (monitor.Latch).get
    if left_ == 0: return null
    size := min left_ chunk-size_
    left_ -= size
    return ByteArray size: 'a' + (count_++ % CHARS)

expected size/int --from/int=0 -> ByteArray:
  return ByteArray size: 'a' + ((it + from) % TestReader.CHARS)

main:
  [1, 511, 512, 513, 5000, 20_000].do: | size/int |
    [1, 7, 496, 4000].do: | chunk-size/int |
      test-read-bytes size chunk-size
      test-read-string size chunk-size
      test-read-all size chunk-size
  test-timeout
  test-invalid-utf-8
  test-buffering
  test-single-chunk

test-read-bytes size/int chunk-size/int -> none:
  reader := TestReader (size + 10) --chunk-size=chunk-size
  // Leaves the rest of the first chunk in the buffer.
  expect-equals (expected 1) (reader.read-bytes 1)
  expect-equals (expected size - 1 --from=1) (reader.read-bytes size - 1)
  expect-equals size reader.processed

  // A failed read doesn't consume anything.
  expect-throw io.Reader.UNEXPECTED-END-OF-READER: reader.read-bytes 3000
  expect-equals size reader.processed
  expect-equals 10 reader.buffered-size
  expect-equals (expected 10 --from=size) (reader.read-bytes 10)
  expect-null reader.read

test-read-string size/int chunk-size/int -> none:
  reader := TestReader size --chunk-size=chunk-size
  expect-equals (expected size).to-string (reader.read-string size)
  expect-null reader.read

test-read-all size/int chunk-size/int -> none:
  // The content size may be wrong.
  [size, size + 5000, null, max 0 (size - 700)].do: | content-size/int? |
    reader := TestReader size --chunk-size=chunk-size --content-size=content-size
    expect-equals (expected 1) (reader.read-bytes 1)
    expect-equals (expected size - 1 --from=1) (reader.read-all or #[])
    expect-equals size reader.processed
    expect-null reader.read

test-timeout -> none:
  test-timeout: | reader/io.Reader | reader.read-bytes 5000
  test-timeout: | reader/io.Reader | (reader.read-string 5000).to-byte-array
  test-timeout: | reader/io.Reader | reader.read-all

// A read that times out doesn't lose any data.
test-timeout [block] -> none:
  reader := TestReader 5000 --content-size=5000 --block-at=(5000 - 496 * 3)
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=20: block.call reader
  expect-equals 0 reader.processed
  reader.unblock
  expect-equals (expected 5000) (block.call reader)

test-invalid-utf-8 -> none:
  bytes := ByteArray 5000: 'a'
  bytes[4000] = 0xff
  reader := io.Reader bytes
  expect-throw "ILLEGAL_UTF_8": reader.read-string 5000
  expect-equals bytes (reader.read-bytes 5000)

// The bytes must go directly to the result. If all of them were buffered first, then
// twice the memory would be needed.
test-buffering -> none:
  test-buffering: | reader/io.Reader | reader.read-bytes 20_000
  test-buffering: | reader/io.Reader | (reader.read-string 20_000).to-byte-array
  test-buffering: | reader/io.Reader | reader.read-all

test-buffering [block] -> none:
  reader := TestReader 20_000 --content-size=20_000
  expect-equals (expected 20_000) (block.call reader)
  expect reader.max-buffered <= 496

// If the reader provides all the bytes at once, then they aren't copied.
test-single-chunk -> none:
  test-single-chunk: | reader/io.Reader size/int | reader.read-bytes size
  test-single-chunk: | reader/io.Reader | reader.read-all

test-single-chunk [block] -> none:
  bytes := ByteArray 20_000
  result := block.call (io.Reader bytes) bytes.size
  expect-equals 20_000 result.size
  bytes[1000] = 42
  expect-equals 42 result[1000]
