// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests that default values work when a subclass overrides the method with one
// where the parameter is required.

class A:
  log := []

  positional a=1:
    log.add "A.positional $a"
    return a

  named --a=2:
    log.add "A.named $a"
    return a

  two a=3 b=(a + 1):
    log.add "A.two $a $b"
    return b

class B extends A:
  positional a:
    log.add "B.positional $a"
    return a + 100

  named --a:
    log.add "B.named $a"
    return a + 100

  two a b:
    log.add "B.two $a $b"
    return b + 100

class C extends B:

// Never instantiate 'A'. All instances have the overriding methods.
main:
  test B
  test C

test o/A:
  expect-equals 1 o.positional
  expect-equals 105 (o.positional 5)
  expect-equals 2 o.named
  expect-equals 106 (o.named --a=6)
  expect-equals 4 o.two
  expect-equals 8 (o.two 7)
  expect-equals 109 (o.two 8 9)
  expect-equals [
    "A.positional 1",
    "B.positional 5",
    "A.named 2",
    "B.named 6",
    "A.two 3 4",
    "A.two 7 8",
    "B.two 8 9",
  ] o.log
