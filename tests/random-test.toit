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

test-largest:
  ba := ByteArray 4
  LITTLE-ENDIAN.put-uint32 ba 0 19851305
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

test-zero-seeds:
  seen := {}
  [0, 1, 4, 8, 16, 17, 32].do: | size/int |
    values := numbers (ByteArray size)
    expect (values.any: it != 0)
    seen.add "$values"
  expect-equals 7 seen.size
