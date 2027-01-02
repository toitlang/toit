// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io

class TestReader extends io.Reader:
  chunks_/List
  index_/int := 0

  constructor .chunks_:

  read_ -> ByteArray?:
    if index_ == chunks_.size: return null
    return chunks_[index_++]

main:
  test-skip-up-to-range
  test-read-string-empty-chunk
  test-processed-after-clear

/** Splits the $data into chunks of random sizes. */
split data/ByteArray -> List:
  result := []
  position := 0
  while position < data.size:
    size := min (data.size - position) (random 4)  // May be empty.
    result.add data[position..position + size]
    position += size
  return result

test-skip-up-to-range:
  2000.repeat:
    data := ByteArray (random 12): random 6
    start := data.is-empty ? 0 : random data.size
    // The delimiter 9 is never there.
    delimiter := (random 5) == 0 ? 9 : random 6
    to := random 14
    throw-if-absent := (random 2) == 0

    reader := TestReader (split data)
    if (random 2) == 0: reader.try-ensure-buffered (random 12)
    reader.skip start

    range-end := min data.size (start + to)
    index := data.index-of delimiter --from=start --to=range-end
    expected-end := index >= 0 ? index + 1 : range-end
    if index < 0 and throw-if-absent:
      expect-throw io.Reader.UNEXPECTED-END-OF-READER:
        reader.skip-up-to delimiter --to=to --throw-if-absent
    else:
      expect-equals (expected-end - start)
          reader.skip-up-to delimiter --to=to --throw-if-absent=throw-if-absent
    expect-equals expected-end reader.processed
    reader.buffer-all
    expect-equals (data.size - expected-end) reader.buffered-size
    expect-equals data[expected-end..] (reader.read-bytes reader.buffered-size)

test-read-string-empty-chunk:
  reader := TestReader [#[], #[], "hello".to-byte-array, #[]]
  expect-equals "hello" reader.read-string
  expect-null reader.read-string

test-processed-after-clear:
  reader := TestReader [#[1, 2, 3], #[4, 5]]
  reader.skip 2
  expect-equals 2 reader.processed
  reader.clear
  expect-equals 2 reader.processed
  expect-equals #[4, 5] reader.read
  expect-equals 4 reader.processed
