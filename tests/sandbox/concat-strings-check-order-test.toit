// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// concat_strings (src/primitive_core.cc) first checks that every element
// is a string or a string slice (WRONG_OBJECT_TYPE), and only then sums the
// parts' lengths (OUT_OF_RANGE above the largest smi). The verified core's
// port checked and summed in one pass: when the running length passed the
// largest smi before an element that is not a string, it failed with
// OUT_OF_RANGE instead. Reachable on a 32-bit VM (largest smi 2^30 - 1):
// 256 references to one 4 MB string sum to 2^30 bytes. On a 64-bit VM the
// sum stays below the largest smi and both fail with WRONG_OBJECT_TYPE.
main:
  part := "x" * (1 << 22)
  parts := Array_ 258 part
  parts[257] = 0
  expect-throw "WRONG_OBJECT_TYPE": concat-strings_ parts

concat-strings_ array:
  #primitive.core.concat-strings
