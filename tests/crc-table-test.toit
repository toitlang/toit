// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import crypto.crc show Crc
import expect show *

import .io-utils

/** Compares the table-driven CRCs with a bit-by-bit computation. */
main:
  data := ByteArray 300: (it * 167 + (it >> 3)) & 0xff
  for width := 3; width <= 64; width++:
    mask := width == 64 ? -1 : (1 << width) - 1
    polynomial := 0x9A6C_9329_AC4B_C9B5 & mask
    [0, 0x1234_5678_9ABC_DEF0 & mask, mask].do: | initial-state/int |
      crc := Crc.little-endian width --polynomial=polynomial --initial-state=initial-state
      expected := little-endian-crc width polynomial initial-state data
      check crc expected width data
      if width >= 8:
        crc = Crc.big-endian width --polynomial=polynomial --initial-state=initial-state
        expected = big-endian-crc width polynomial initial-state data
        check crc expected width data

check crc/Crc expected/int width/int data/ByteArray:
  [data, FakeData data].do:
    copy := crc.clone
    copy.add it 0 100
    copy.add it 100 101
    copy.add it 101 data.size
    expect-equals expected copy.sum_
  expect-equals 256 * (width <= 8 ? 1 : width <= 16 ? 2 : width <= 32 ? 4 : 8) crc.table_.size

little-endian-crc width/int polynomial/int sum/int data/ByteArray -> int:
  data.do: | byte |
    sum ^= byte
    8.repeat: sum = (sum & 1) == 0 ? sum >>> 1 : (sum >>> 1) ^ polynomial
  return sum

big-endian-crc width/int polynomial/int sum/int data/ByteArray -> int:
  hi-bit := 1 << (width - 1)
  mask := width == 64 ? -1 : (1 << width) - 1
  data.do: | byte |
    sum ^= byte << (width - 8)
    8.repeat: sum = ((sum & hi-bit) == 0 ? sum << 1 : (sum << 1) ^ polynomial) & mask
  return sum
