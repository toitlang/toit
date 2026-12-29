// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that the types of fields with the same index aren't mixed, if the objects
  could be null.
*/

main:
  holder := Holder (A 42) (B "str")
  test-a holder
  test-b holder

// The compiler knows that the fields of the holder aren't null. The type
//   propagation thinks that they might be, as all fields are null at first.
test-a holder/Holder:
  holder.a.x = 43
  id holder.a.x  // Expect: smi|null, but not string.

test-b holder/Holder:
  holder.b.y = "other"
  id holder.b.y  // Expect: string|null, but not smi.

id x:
  return x

class Holder:
  a/A
  b/B
  constructor .a .b:

class A:
  x := ?
  constructor .x:

class B:
  y := ?
  constructor .y:
