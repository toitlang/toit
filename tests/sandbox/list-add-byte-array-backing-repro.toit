// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

// REPRODUCER of an open divergence, deliberately not a ctest (no `-test`
// suffix): it passes with TOIT_BYTECODE_FORMAT=1 and with
// TOIT_TRUSTED_CHECKED_LOOP=1 (the C++ primitive) and fails on the port
// (TOIT_BYTECODE_FORMAT=2, trusted or --untrusted). Run it with
// `toit.run tests/sandbox/list-add-byte-array-backing-repro.toit`. Rename
// it back to `-test.toit` when the port follows the C++.
//
// list_add (src/primitive_core.cc) of a `List_` whose backing is not an
// array calls `Interpreter::fast_at` with a put, which also stores into a
// byte array, a byte-array slice, a mutable copy-on-write byte array or
// another list. The verified core's port (prims/array.rs `list_add_large`)
// only follows a `LargeArray_` backing and fails with INVALID_ARGUMENT
// otherwise. Any program can build such a list (`List_.array_` is an
// untyped field). Through `List.add` the difference is hidden: its failure
// block grows the list and stores through the backing's own `[]=`, with the
// same result. A direct call of the primitive sees it: the C++ answers null
// and stores the byte, the port throws INVALID_ARGUMENT.
main:
  bytes := ByteArray 4
  list := List_
  list.array_ = bytes  // Size 0, backing a byte array of 4 bytes.

  // Through List.add: the same on both (fast path or failure block).
  list.add 7
  expect-equals 1 list.size
  expect-identical bytes list.array_
  expect-equals 7 bytes[0]

  // The primitive itself: the C++ stores into the byte array.
  expect-null (list-add_ list 9)
  expect-equals 2 list.size
  expect-equals 9 bytes[1]

list-add_ list value:
  #primitive.core.list-add
