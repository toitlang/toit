// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// Calls methods on objects that don't have them. Native code jumps through the
// dispatch table without checking it first, so these calls get to the empty
// slots of the table, or to the methods of other classes. There are many
// classes without the methods, because we can't choose the slots they get.
//
// Below the receiver on the stack is always an object that has the method, so
// the call succeeds if anything confuses the two.

class Target:
  none: return "none"
  one a: return "one"
  two a b: return "two"
  operator + other: return "plus"
  operator [] index: return "at"
  operator []= index value: return "at-put"

class A:
class B:
class C:
class D:
class E:
class F:
class G:
class H:
class I:
class J:
class K:
class L:

receivers -> List:
  return [A, B, C, D, E, F, G, H, I, J, K, L, null, true, 1, 1 << 62, 1.5, "text", [], {:}, #[]]

main:
  target/any := Target
  expect-equals "none" target.none
  expect-equals "one" (target.one 1)
  expect-equals "two" (target.two 1 2)

  receivers.do: | receiver/any |
    expect-missing: | target | receiver.none
    expect-missing: | target | receiver.one target
    expect-missing: | target | receiver.two target target

  // These have bytecodes of their own.
  receivers[..12].do: | receiver/any |
    expect-missing: | target | receiver + target
    expect-missing: | target | receiver[target]
    expect-missing: | target | receiver[target] = target

expect-missing [block]:
  expect-equals "LOOKUP_FAILED" (catch: block.call Target)
