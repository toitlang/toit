// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system

main:
  test-sizes
  test-many
  test-arguments

test-sizes:
  [0, 1, 15, 16, 1000, 100_000].do: | size/int |
    check (ByteArray.external size) size
    check (ByteArray.external size --internal) size
    // Debug builds of the VM check the alignment.
    if supports-alignment:
      [1, 2, 4, 8, 16, 128].do:
        check (ByteArray.external size --alignment=it) size
        check (ByteArray.external size --alignment=it --internal) size

check bytes/ByteArray size/int:
  expect-equals size bytes.size
  // The memory is cleared.
  bytes.do: expect-equals 0 it
  if size > 0:
    bytes[size - 1] = 42
    expect-equals 42 bytes[size - 1]
  expect-throw "OUT_OF_BOUNDS": bytes[size]

/** Allocates more than fits into memory, so that the garbage collector has to release it. */
test-many:
  alignment := supports-alignment ? 64 : 1
  10_000.repeat:
    bytes := ByteArray.external 100_000 --alignment=alignment --internal
    bytes[it] = 1

test-arguments:
  expect-throw "OUT_OF_BOUNDS": ByteArray.external -1
  expect-throw "OUT_OF_BOUNDS": ByteArray.external -1 --alignment=16
  expect-throw "OUT_OF_RANGE": ByteArray.external 10 --alignment=0
  expect-throw "OUT_OF_RANGE": ByteArray.external 10 --alignment=-16
  expect-throw "OUT_OF_RANGE": ByteArray.external 10 --alignment=256
  expect-throw "INVALID_ARGUMENT": ByteArray.external 10 --alignment=12
  if not supports-alignment:
    expect-throw "UNIMPLEMENTED": ByteArray.external 10 --alignment=16

supports-alignment -> bool: return system.platform != system.PLATFORM-WINDOWS
