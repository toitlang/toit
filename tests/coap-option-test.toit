// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import coap.option show Option
import expect show *

main:
  test-uint 0 #[]
  test-uint 1 #[1]
  test-uint 0xff #[0xff]
  test-uint 0x100 #[1, 0]
  test-uint 0xffff #[0xff, 0xff]
  // Block options have at most 3 bytes.
  test-uint 0x1_0000 #[1, 0, 0]
  test-uint 0xff_ffff #[0xff, 0xff, 0xff]
  test-uint 0x100_0000 #[1, 0, 0, 0]
  test-uint 0xffff_ffff #[0xff, 0xff, 0xff, 0xff]
  test-uint 0x1_0000_0005 #[1, 0, 0, 0, 5]
  test-uint int.MAX #[0x7f, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff, 0xff]
  expect-throw "OUT_OF_RANGE": Option.uint 1 -1

test-uint value/int expected/ByteArray:
  option := Option.uint 1 value
  expect-equals expected option.value
  expect-equals value option.as-uint
