// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class A:
  operator [] index:
    return 1
  operator []= index value:
    return value

main:
  foo A: 3

foo a/A [block]:
  // The index is used twice. If it is a block, it can't be stored in between.
  a[block] += 4
  a[block]++
  // The result of the block is fine.
  a[block.call] += 4
  unresolved
