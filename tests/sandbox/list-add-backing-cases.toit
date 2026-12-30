// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The cases of list-add-byte-array-backing-test.toit (not a test itself):
// a `List_` whose backing is not an `Array_` or `LargeArray_` (any program
// can set the untyped field `array_`), for four backings: a byte array, a
// byte-array slice, a mutable copy-on-write byte array and another list.
// Prints one line "<case> => <state>" per step.
//   "add ..." lines: through `List.add`; every format must print the same.
//   "direct ..." lines: `#primitive.core.list-add` called directly; the C++
//     primitive (format 1, the checked loop) stores through
//     `Interpreter::fast_at`, the port (format 2, --untrusted) throws
//     INVALID_ARGUMENT and leaves the list unchanged.
//   "deep ..." lines: a list backed by a chain of 8, 9 or 10 `LargeArray_`
//     objects, through `List.add` and directly; every format must print the
//     same (nine levels store, ten fail).
// --paced: wait between lines (the console budget of --untrusted runs).

PACED := false

main args:
  PACED = args.contains "--paced"
  ["bytes", "slice", "cow", "list"].do: | kind |
    // Through List.add: a value the backing holds, a value it cannot hold,
    // then up to and across the growth boundary (the backing full).
    list := make kind 0
    out "add $kind 7" (run: list.add 7) list
    out "add $kind 300" (run: list.add 300) list
    out "add $kind string" (run: list.add "x") list
    out "add $kind fill" (run: while list.size < 4: list.add list.size) list
    out "add $kind across" (run: list.add 9) list
    // The primitive itself, with room and without.
    direct := make kind 1
    out "direct $kind 5" (run: list-add_ direct 5) direct
    out "direct $kind 300" (run: list-add_ direct 300) direct
    full := make kind 4
    out "direct $kind full" (run: list-add_ full 6) full
  // A list backed by a chain of m `LargeArray_` objects (each one's vector
  // the next, the deepest one's vector an `Array_`): the C++ `fast_at` and
  // the port both follow nine, so every format prints the same "deep" lines.
  [8, 9, 10].do: | m |
    [false, true].do: | direct |
      c := chain m
      list := List_
      list.array_ = c[0]
      list.size_ = 0
      outcome := run:
        if direct: list-add_ list 42
        else: list.add 42
      out-line "deep $m $(direct ? "direct" : "add") => $outcome; size $list.size_; slot $(c[1][0])"
  out-line "done"

/// A chain of $m large arrays of size 1 over the one-slot array `x0`:
///   [the outermost large array, x0].
chain m/int -> List:
  x0 := Array_ 1 null
  v := x0
  m.repeat:
    w := Array_ 1 null
    w[0] = v
    v = w
  l := LargeArray_.internal_ v 1
  (m - 1).repeat: l = LargeArray_.internal_ l (it + 2)
  return [l, x0]

/// A list of size $size whose backing of 4 slots is of the given $kind.
make kind/string size/int -> List_:
  backing := null
  if kind == "bytes":
    backing = ByteArray 4
  else if kind == "slice":
    backing = (ByteArray 8)[2..6]
    if backing is not ByteArraySlice_: throw "not a slice"
  else if kind == "cow":
    cow := CowByteArray_ (ByteArray 4) as ByteArray_
    cow[0] = 0  // Now mutable: the C++ fast_at stores only into a mutable one.
    backing = cow
  else:
    inner := List_
    4.repeat: inner.add 0
    backing = inner
  list := List_
  list.array_ = backing
  list.size_ = size
  return list

/// Runs $block: "ok <result>" or "throw <exception>".
run [block] -> string:
  exception := catch:
    result := block.call
    return "ok $(result == null ? "null" : result)"
  return "throw $exception"

out name/string outcome/string list/List_ -> none:
  backing := list.array_
  contents := []
  backing.size.repeat: contents.add backing[it]
  kind := backing is List_ ? "list" : "bytes"
  out-line "$name => $outcome; size $list.size; backing $kind $contents"

out-line line/string -> none:
  print line
  if PACED: sleep --ms=20

list-add_ list value:
  #primitive.core.list-add
