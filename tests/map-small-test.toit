// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.tison
import expect show *

/**
Tests small maps and sets, which don't have an index.
*/

main:
  test-no-index
  test-keys-of-different-types
  test-same-hash
  test-nested-changes
  test-remove-while-iterating
  test-deserialized

test-no-index -> none:
  20.repeat: | size/int |
    map := {:}
    set := {}
    size.repeat:
      map["key-$it"] = it
      set.add "key-$it"
      // Overwriting doesn't add a new entry.
      map["key-$it"] = it
      set.add "key-$it"
    expect-equals size map.size
    expect-equals size set.size
    if size <= 4:
      expect-null map.index_
      expect-null set.index_
    size.repeat:
      expect-equals it map["key-$it"]
      expect (set.contains "key-$it")
    expect-not (map.contains "key-$size")
    expect-not (set.contains "key-$size")
    expect-null (map.get "key-$size")
    expect-equals (List size: it) map.values
    if size <= 4:
      expect-null map.index_
      expect-null set.index_

class A:
  x/int
  constructor .x:
  hash-code -> int: return 1000 + x
  operator == other -> bool: return x == other.x

class B:
  y/int
  constructor .y:
  hash-code -> int: return 2000 + y
  operator == other -> bool: return y == other.y

// The equality operators of A and B throw when they get an object of the other class.
test-keys-of-different-types -> none:
  map := {:}
  map[A 1] = "a1"
  map["str"] = "str"
  map[B 1] = "b1"
  map[499] = 499
  expect-equals 4 map.size
  expect-equals "a1" map[A 1]
  expect-equals "b1" map[B 1]
  expect-equals "str" map["str"]
  expect-equals 499 map[499]
  expect-not (map.contains (A 2))

class SameHash:
  id/int
  constructor .id:
  hash-code -> int: return 42
  operator == other -> bool: return other is SameHash and other.id == id

test-same-hash -> none:
  map := {:}
  10.repeat:
    map[SameHash it] = it
    (it + 1).repeat: expect-equals it map[SameHash it]
    expect-equals (it + 1) map.size

// The blocks can change the map, so that it gets an index.
test-nested-changes -> none:
  5.repeat: | before/int |
    10.repeat: | nested/int |
      map := {:}
      before.repeat: map[it] = it
      result := map.get "new" --init=:
        nested.repeat: map[100 + it] = it
        "value"
      expect-equals "value" result
      expect-equals (before + nested + 1) map.size
      expect-equals "value" map["new"]
      before.repeat: expect-equals it map[it]
      nested.repeat: expect-equals it map[100 + it]

      map = {:}
      before.repeat: map[it] = it
      map.update "new" --if-absent=(:
        nested.repeat: map[100 + it] = it
        "value")
        : unreachable
      expect-equals (before + nested) map.keys.size - 1
      expect-equals "value" map["new"]
      before.repeat: expect-equals it map[it]
      nested.repeat: expect-equals it map[100 + it]

test-remove-while-iterating -> none:
  6.repeat: | size/int |
    map := {:}
    size.repeat: map[it] = it
    seen := []
    map.do: | key value |
      seen.add key
      map.remove key
      expect-not (map.contains key)
    expect-equals (List size: it) seen
    expect map.is-empty

    set := {}
    size.repeat: set.add it
    seen = []
    set.do:
      seen.add it
      set.remove it
    expect-equals (List size: it) seen

test-deserialized -> none:
  10.repeat: | size/int |
    original := {:}
    size.repeat: original["$it"] = it
    map := tison.decode (tison.encode original)
    size.repeat: expect-equals it map["$it"]
    expect-not (map.contains "new")
    map["new"] = "x"
    expect-equals size + 1 map.size
    expect-equals "x" map["new"]
    map.remove "new"
    expect-equals "$original" "$map"
