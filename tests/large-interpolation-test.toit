// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Tests string interpolations with so many expressions that the compiler needs
// a large array for them.

main:
  test-simple
  test-formatted

test-simple:
  x := 7
  str := """
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    $x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,$x,
    """
  expect-equals ("7," * 30 + "\n") * 20 str

test-formatted:
  x := 7
  str := """
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    $(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),$(%02d x),
    """
  expect-equals ("07," * 10 + "\n") * 30 str
