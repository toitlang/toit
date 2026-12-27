// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Calls methods that the receivers don't have. Every class has only a few of the
// methods, so many of these calls end up at entries of the dispatch table that
// belong to no method at all.

class A:
  a -> string: return "A.a"
  e x -> string: return "A.e $x"
  only-a -> int: return 1

class B:
  b -> string: return "B.b"
  f x y -> string: return "B.f $x $y"
  only-b -> int: return 2

class C:
  c -> string: return "C.c"
  a -> string: return "C.a"
  only-c -> int: return 3

class D:
  d -> string: return "D.d"
  e x -> string: return "D.e $x"
  only-d -> int: return 4

class E:
  f x y -> string: return "E.f $x $y"
  c -> string: return "E.c"
  only-e -> int: return 5

confuse x -> any: return x

call [block] -> any:
  result := null
  error := catch: result = block.call
  return error or result

main:
  objects := [A, B, C, D, E, 3, 1.5, "text", null, [1], true]
  found := []
  objects.size.repeat: | i/int |
    x := confuse objects[i]
    results := [
      call: x.a,
      call: x.b,
      call: x.c,
      call: x.d,
      call: x.e 1,
      call: x.f 1 2,
      call: x.only-a,
      call: x.only-b,
      call: x.only-c,
      call: x.only-d,
      call: x.only-e,
    ]
    results.do: if it != "LOOKUP_FAILED": found.add it
  expect-equals [
    "A.a", "A.e 1", 1,
    "B.b", "B.f 1 2", 2,
    "C.a", "C.c", 3,
    "D.d", "D.e 1", 4,
    "E.c", "E.f 1 2", 5,
  ] found
