// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// A documented difference between sandboxed and trusted execution
// (docs/sandbox-policy.md): `list_add` of a `List_` whose backing is not an
// `Array_` or `LargeArray_`. The C++ primitive (src/primitive_core.cc)
// stores through `Interpreter::fast_at` into a byte array, a byte-array
// slice, a mutable copy-on-write byte array or another list; the verified
// core's port (verified/core/src/prims/array.rs, `list_add_large`) follows
// only `LargeArray_` backings and fails with INVALID_ARGUMENT, the list
// unchanged (its contract, `list_add_large`, allows that failure).
//
// Runs list-add-backing-cases.toit four ways: format 1 (the C++
// interpreter), format 2 on the checked loop (TOIT_TRUSTED_CHECKED_LOOP=1:
// the C++ primitives), format 2 on the verified loop (the ports) and
// --untrusted (the ports).
//   - Through `List.add` (the "add" lines) all four end in the same state:
//     the result or exception, the size and the backing's contents, for each
//     backing, a value it cannot hold and the growth boundary. The port's
//     failure takes `List.add`'s failure block, which grows the list and
//     stores through the backing's own `[]=`.
//   - A direct call of the primitive (the "direct" lines): the two C++ runs
//     store and answer null (DIRECT-CXX), the two port runs throw
//     INVALID_ARGUMENT and leave the list unchanged (DIRECT-PORT).
//   - A list backed by a chain of 8, 9 or 10 `LargeArray_` objects (the
//     "deep" lines): all four print the same, through `List.add` and
//     directly; a direct call stores for nine levels and fails with
//     INVALID_ARGUMENT for ten (DEEP-DIRECT).

import expect show *

import .sandbox-util show *

SOURCE ::= "tests/sandbox/list-add-backing-cases.toit"
KINDS ::= ["bytes", "slice", "cow", "list"]

/// The direct lines of the C++ primitive for $kind (the stored 300 is the
/// low byte in a byte backing).
direct-cxx kind/string -> List:
  b := kind == "list" ? "list" : "bytes"
  big := kind == "list" ? "300" : "44"
  return [
    "direct $kind 5 => ok null; size 2; backing $b [0, 5, 0, 0]",
    "direct $kind 300 => ok null; size 3; backing $b [0, 5, $big, 0]",
    "direct $kind full => throw INVALID_ARGUMENT; size 4; backing $b [0, 0, 0, 0]",
  ]

/// The direct lines of the port for $kind: nothing changes.
direct-port kind/string -> List:
  b := kind == "list" ? "list" : "bytes"
  return [
    "direct $kind 5 => throw INVALID_ARGUMENT; size 1; backing $b [0, 0, 0, 0]",
    "direct $kind 300 => throw INVALID_ARGUMENT; size 1; backing $b [0, 0, 0, 0]",
    "direct $kind full => throw INVALID_ARGUMENT; size 4; backing $b [0, 0, 0, 0]",
  ]

/// The direct calls on a list backed by a chain of large arrays: nine levels
/// store (the C++ `fast_at` checks MAX_LARGE_ARRAY_DEPTH only for a vector
/// that is no array, the port's `large_slot` likewise), ten fail.
DEEP-DIRECT ::= [
  "deep 8 direct => ok null; size 1; slot 42",
  "deep 9 direct => ok null; size 1; slot 42",
  "deep 10 direct => throw INVALID_ARGUMENT; size 0; slot null",
]

main args:
  run := args[0]
  runs := {
    "format 1": lines run [SOURCE] {"TOIT_BYTECODE_FORMAT": "1", "TOIT_TRUSTED_CHECKED_LOOP": null},
    "checked loop": lines run [SOURCE] {"TOIT_BYTECODE_FORMAT": "2", "TOIT_TRUSTED_CHECKED_LOOP": "1"},
    "format 2": lines run [SOURCE] {"TOIT_BYTECODE_FORMAT": "2", "TOIT_TRUSTED_CHECKED_LOOP": null},
    "untrusted": lines run ["--untrusted", SOURCE, "--paced"] {"TOIT_BYTECODE_FORMAT": null, "TOIT_TRUSTED_CHECKED_LOOP": null},
  }
  reference/List? := null
  deep-reference/List? := null
  runs.do: | name/string output/List |
    expect-equals "done" output.last
    adds := output.filter: it.starts-with "add "
    expect-equals (KINDS.size * 5) adds.size
    if reference == null:
      reference = adds
    else:
      adds.size.repeat:
        if adds[it] != reference[it]: print "$name: $adds[it]\nformat 1: $reference[it]"
        expect-equals reference[it] adds[it]
    directs := output.filter: it.starts-with "direct "
    is-cxx := name == "format 1" or name == "checked loop"
    expected := []
    KINDS.do: expected.add-all (is-cxx ? (direct-cxx it) : (direct-port it))
    expect-equals expected.size directs.size
    expected.size.repeat:
      if directs[it] != expected[it]: print "$name: $directs[it]\nexpected: $expected[it]"
      expect-equals expected[it] directs[it]
    deeps := output.filter: it.starts-with "deep "
    expect-equals 6 deeps.size
    if deep-reference == null:
      deep-reference = deeps
      DEEP-DIRECT.do: expect (deeps.contains it)
    else:
      deeps.size.repeat:
        if deeps[it] != deep-reference[it]: print "$name: $deeps[it]\nformat 1: $deep-reference[it]"
        expect-equals deep-reference[it] deeps[it]
    print "$name: $adds.size add lines and $deeps.size deep lines as format 1; direct calls $(is-cxx ? "store (C++)" : "throw INVALID_ARGUMENT, list unchanged (port)")"

/// The output lines of $run with $arguments in $environment, without the
/// console prefix of a sandbox; it must exit with 0.
lines run/string arguments/List environment/Map -> List:
  result := run-process [run] + arguments --environment=environment --timeout-ms=110_000
  if result.exit-code != 0: print result.output
  expect-equals 0 result.exit-code
  output := result.output.trim
  return (output.split "\n").map: | line/string |
    line.starts-with "[sandbox " ? line[(line.index-of "] ") + 2..] : line
