// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests a recursive method with a 'try', where the block that is passed to the
// recursive call never returns normally.

class A:
class B:

log := []

fail -> any: throw "fail"

recursive [block]:
  try:
    block.call A
    recursive: | x |
      // All these calls must be compiled, even though the block always throws.
      if x is A: inner-a
      if x is B: inner-b
      fail
  finally:
    block.call B

inner-a: log.add "inner-a"
inner-b: log.add "inner-b"
outer-a: log.add "outer-a"
outer-b: log.add "outer-b"

main:
  exception := catch:
    recursive: | x |
      if x is A: outer-a
      if x is B: outer-b
  expect-equals "fail" exception
  expect-equals ["outer-a", "inner-a", "inner-b", "outer-b"] log
