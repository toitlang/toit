// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.ubjson
import expect show *

main:
  test-round-trip
  test-typed-collections
  test-constant-elements
  test-bad-sizes
  test-type-without-size
  test-encoder-after-error

test-round-trip:
  [
    null, true, false, 0, 255, -128, 32767, 0x7fff_ffff, 0x7fff_ffff_ffff_ffff,
    1.5, "", "foo", #[], #[1, 2, 3], [], [1, [2, [3]]], {:},
    {"a": 1, "b": {"c": [null, true, false]}},
  ].do:
    expect-structural-equals it (ubjson.decode (ubjson.encode it))

test-typed-collections:
  expect-equals [1, 2] (ubjson.decode #['[', '$', 'i', '#', 'U', 2, 1, 2])
  expect-equals [] (ubjson.decode #['[', '$', 'i', '#', 'U', 0])
  expect-equals #[1, 2] (ubjson.decode #['[', '$', 'U', '#', 'U', 2, 1, 2])
  expect-equals [1, 2] (ubjson.decode #['[', 'i', 1, 'i', 2, ']'])
  map := ubjson.decode #['{', '$', 'i', '#', 'U', 1, 'U', 1, 'a', 2]
  expect-structural-equals {"a": 2} map
  map = ubjson.decode #['{', '$', 'Z', '#', 'U', 1, 'U', 1, 'a']
  expect-structural-equals {"a": null} map

test-constant-elements:
  expect-equals [null, null, null] (ubjson.decode #['[', '$', 'Z', '#', 'U', 3])
  expect-equals [true, true] (ubjson.decode #['[', '$', 'T', '#', 'U', 2])
  expect-equals [false] (ubjson.decode #['[', '$', 'F', '#', 'U', 1])
  expect-equals 512 (ubjson.decode #['[', '$', 'Z', '#', 'I', 2, 0]).size

  // The elements don't take any space in the input.
  ['Z', 'T', 'F'].do:
    expect-invalid #['[', '$', it, '#', 'l', 0, 0x10, 0, 0]
    expect-invalid #['[', '$', it, '#', 'L', 0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]

  // The limit is for the whole input, and not for each list.
  many := #['[', '#', 'U', 10]
  10.repeat: many += #['[', '$', 'Z', '#', 'I', 1, 0]
  expect-invalid many

test-bad-sizes:
  // Negative.
  expect-invalid #['[', '#', 'i', 0xff, 'Z', ']']
  expect-invalid #['[', '$', 'U', '#', 'i', 0xff, 1, ']']
  expect-invalid #['[', '$', 'Z', '#', 'i', 0xff, 'Z', ']']
  expect-invalid #['{', '#', 'i', 0xff, '}']
  expect-invalid #['S', 'i', 0xff]
  // Bigger than the input.
  expect-invalid #['[', '#', 'U', 2, 'Z']
  expect-invalid #['[', '$', 'U', '#', 'U', 2, 1]
  expect-invalid #['{', '#', 'U', 3, 'U', 0]
  expect-invalid #['S', 'U', 2, 'a']

test-type-without-size:
  expect-invalid #['[', '$', 'i', 1, 2, ']']
  expect-invalid #['{', '$', 'i', 'U', 1, 'a', 2, '}']

test-encoder-after-error:
  encoder := ubjson.Encoder
  expect-throw ubjson.INVALID-OBJECT-ERROR: encoder.encode [1, Object]
  encoder.encode 1
  expect-equals #['U', 1] encoder.to-byte-array

expect-invalid bytes/ByteArray:
  expect-throw ubjson.INVALID-INPUT-ERROR: ubjson.decode bytes
