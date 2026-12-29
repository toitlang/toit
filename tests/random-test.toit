// Copyright (C) 2021 Toitware ApS.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import io show LITTLE-ENDIAN
import .io-utils

main:
  test-largest
  test-similar-seeds
  test-long-seeds
  test-zero-seeds
  test-small-numbers
  test-large-numbers
  test-ranges

test-largest:
  ba := ByteArray 4
  LITTLE-ENDIAN.put-uint32 ba 0 233364196
  set-random-seed ba
  top := random
  // With this seed, the internal call to random will roll 268435455.
  r := random top
  expect-equals
    top - 1
    r

  set-random-seed (FakeData ba)
  top = random
  r = random top
  expect-equals
    top - 1
    r

/** Returns the first numbers after the given $seed. */
numbers seed -> List:
  set-random-seed seed
  return List 4: random 1_000_000

test-similar-seeds:
  // Each of the ten ranges should get about 100 of the first numbers.
  counts := List 10: 0
  1000.repeat:
    set-random-seed "text $it"
    counts[random 10]++
  counts.do: expect 50 < it < 150

  expect-equals (numbers "text") (numbers "text")

test-long-seeds:
  prefix := "a prefix with more than 16 bytes "
  expect-not-equals (numbers "$(prefix)1") (numbers "$(prefix)2")
  // Non-contiguous io.Data seeds must also use all bytes and match raw bytes.
  expect-equals (numbers "$(prefix)1") (numbers (FakeData "$(prefix)1".to-byte-array))
  expect-not-equals
      numbers (FakeData "$(prefix)1".to-byte-array)
      numbers (FakeData "$(prefix)2".to-byte-array)

test-zero-seeds:
  seen := {}
  [0, 1, 4, 8, 16, 17, 32].do: | size/int |
    values := numbers (ByteArray size)
    expect (values.any: it != 0)
    seen.add "$values"
  expect-equals 7 seen.size
  // Different seed lengths must not cancel out against the first chunk.
  expect-not-equals (numbers #[]) (numbers #[0x0f])
  expect-not-equals (numbers #[0]) (numbers #[1, 0])
  expect-not-equals (numbers #[0, 0]) (numbers #[3, 0, 0])

test-small-numbers:
  // A number below 2^28 is made from a single call.
  [1, 2, 10, 1_000_000, 0xfff_ffff, 0x1000_0000].do: | n/int |
    set-random-seed "small"
    expected := List 100: (random.to-float * n / 0x1000_0000).to-int
    set-random-seed "small"
    expect-list-equals expected (List 100: random n)

test-large-numbers:
  expect-equals 0 (random 0)
  expect-equals 0 (random -1)
  expect-equals 0 (random int.MIN)
  set-random-seed "large"
  [0x1000_0001, 1 << 29, 3_000_000_000, 1 << 40, 1 << 62, (1 << 62) + 1, 3 << 61, int.MAX].do: | n/int |
    low-bits := List 8: 0
    quarters := List 4: 0
    4000.repeat:
      value := random n
      expect 0 <= value < n
      low-bits[value & 7]++
      quarters[value / (n / 4 + 1)]++
    // The expected values are 500 and 1000.
    low-bits.do: expect 350 < it < 650
    quarters.do: expect 800 < it < 1200

test-ranges:
  set-random-seed "ranges"
  [[-5, 5], [1 << 40, (1 << 40) + 10], [-(1 << 40), 1 << 40], [int.MIN, 0], [-1, int.MAX], [int.MIN, int.MAX], [-(1 << 62), int.MAX]].do: | range/List |
    start/int := range[0]
    end/int := range[1]
    middle := start / 2 + end / 2
    below := 0
    1000.repeat:
      value := random start end
      expect start <= value < end
      if value < middle: below++
    expect 350 < below < 650
  expect-equals 7 (random 7 8)
  expect-equals 7 (random 7 7)
  expect-equals 7 (random 7 6)
  expect-equals int.MIN (random int.MIN (int.MIN + 1))
  expect-equals (int.MAX - 1) (random (int.MAX - 1) int.MAX)
  expect-equals int.MIN (random int.MIN int.MIN)
  expect-equals int.MAX (random int.MAX int.MAX)
  // Inverted ranges whose difference would underflow signed int64.
  expect-equals 1 (random 1 int.MIN)
  expect-equals 10 (random 10 int.MIN)
  expect-equals int.MAX (random int.MAX (int.MIN + 1))
  expect-equals int.MAX (random int.MAX int.MIN)
