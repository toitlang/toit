// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// The loops of 'repeat' and 'do' are intrinsics. They check the block even if
// they never call it.

main args:
  expect-throw "CODE_INVOCATION_FAILED": 0.repeat: | a b | unreachable
  expect-throw "CODE_INVOCATION_FAILED": -1.repeat: | a b c | unreachable
  expect-throw "CODE_INVOCATION_FAILED": 2.repeat: | a b | unreachable
  // The code after the intrinsic reads the first element, so it's a different
  // exception if there is none.
  expect-throw "OUT_OF_BOUNDS": [].do: | a b | unreachable
  expect-throw "CODE_INVOCATION_FAILED": [1].do: | a b | unreachable

  0.repeat: unreachable
  -1.repeat: | a | unreachable
  [].do: unreachable
  [].do: | a | unreachable
  {}.do: unreachable
  {:}.do: | key value | unreachable

  // Loops that aren't empty the first time.
  calls := 0
  3.repeat: | i | i.repeat: calls++
  expect-equals 3 calls
  [[], [1], [], [2, 3]].do: | list | list.do: calls += it
  expect-equals 9 calls

  // The arguments aren't known when compiling.
  args.size.repeat: calls++
  (args.size - 3).repeat: unreachable
  expect-equals 12 calls
