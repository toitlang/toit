// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.tison
import expect show *
import monitor
import system.services show ServiceClient ServiceHandler ServiceProvider ServiceSelector

// Lists with more than 500 elements, and maps with more than 250 entries, are
// backed by several arrays. Test that they can be encoded and sent like
// smaller ones.

SIZES ::= [499, 500, 501, 999, 1000, 1001, 2500]

main:
  test-lists
  test-slices
  test-decoded
  test-very-large
  test-maps
  test-nested
  test-malformed
  test-service

round-trip object/any -> any:
  return tison.decode (tison.encode object)

test-lists:
  SIZES.do: | size |
    fixed := List size: it
    expect-equals fixed (round-trip fixed)
    growable := []
    size.repeat: growable.add "$it"
    expect-equals growable (round-trip growable)
    array := Array_ size 7
    expect-equals (List size 7) (round-trip array)

test-slices:
  list := []
  2500.repeat: list.add it
  array := round-trip list
  [list, array].do: | source |
    [[0, 0], [0, 1], [0, 500], [499, 501], [500, 1000], [1, 2499], [777, 2500], [2500, 2500]].do: | range |
      slice := source[range[0]..range[1]]
      expect-equals (List (range[1] - range[0]): range[0] + it) (round-trip slice)

test-decoded:
  // The decoded list must work like other lists.
  decoded := round-trip (List 1234: 1234 - it)
  expect-equals 1234 decoded.size
  sum := 0
  decoded.do: sum += it
  expect-equals (1234 * 1235 / 2) sum
  decoded.sort --in-place
  expect-equals 1 decoded.first
  expect-equals 1234 decoded.last
  decoded[600] = "foo"
  expect-equals "foo" decoded[600]
  expect-throw "OUT_OF_BOUNDS": decoded[1234]
  expect-equals 1235 (decoded + [1]).size

test-very-large:
  // More than 500 arrays.
  size := 500 * 500 + 3
  decoded := round-trip (List size: it)
  expect-equals size decoded.size
  size.repeat: if decoded[it] != it: throw "Bad element $it: $decoded[it]"

test-maps:
  [249, 250, 251, 500, 501, 1500].do: | size |
    map := {:}
    size.repeat: map[it] = "$it"
    decoded := round-trip map
    expect-equals size decoded.size
    expect-equals map.keys decoded.keys
    size.repeat: expect-equals "$it" decoded[it]
    // Remove entries, so that there are holes in the backing.
    (size / 3).repeat: map.remove it * 2
    decoded = round-trip map
    expect-structural-equals map decoded
    decoded["new"] = 1
    expect-equals 1 decoded["new"]
    expect-equals map.size + 1 decoded.size
    map.do --keys: decoded.remove it
    expect-structural-equals { "new": 1 } decoded

test-nested:
  object := List 600: [it, it + 0.5, { "x": "$it" }]
  expect-structural-equals object (round-trip object)
  object = List 3: List 700: it
  expect-structural-equals object (round-trip object)

test-malformed:
  // The fields of the arrays are ordinary instance fields. The encoder must
  // not trust them.
  vector := Array_ 2
  vector[0] = Array_ 500 1
  vector[1] = Array_ 100 1
  valid := LargeArray_.internal_ vector 600
  expect-equals (List 600 1) (round-trip valid)

  expect-encoding-fails (LargeArray_.internal_ vector 1_000_000)
  expect-encoding-fails (LargeArray_.internal_ vector 1001)
  expect-encoding-fails (LargeArray_.internal_ vector 700)
  expect-encoding-fails (LargeArray_.internal_ vector -1)
  expect-encoding-fails (LargeArray_.internal_ (Array_ 0) 600)
  expect-encoding-fails (LargeArray_.internal_ valid 600)
  expect-encoding-fails (List_.private_ 600 601)
  vector[1] = null
  expect-encoding-fails valid
  vector[1] = valid
  expect-encoding-fails valid

  // Large arrays with a single arraylet don't exist. Otherwise, a chain of them
  // could use up the native stack.
  chain/Array_ := Array_ 1
  200_000.repeat: chain = LargeArray_.internal_ chain 1
  expect-encoding-fails chain

expect-encoding-fails object:
  expect-throw "WRONG_OBJECT_TYPE": tison.encode object

interface EchoService:
  static SELECTOR ::= ServiceSelector
      --uuid="bd3a5d0c-0d86-4b6c-b4a3-dd5a48fd21e2"
      --major=1
      --minor=0
  static ECHO-INDEX ::= 0
  static CHILD-DONE-INDEX ::= 1

class EchoProvider extends ServiceProvider implements ServiceHandler:
  child-result ::= monitor.Latch

  constructor:
    super "test/echo" --major=1 --minor=0
    provides EchoService.SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == EchoService.CHILD-DONE-INDEX:
      child-result.set arguments
      return null
    return arguments

class EchoClient extends ServiceClient:
  constructor: super EchoService.SELECTOR
  echo object/any -> any: return invoke_ EchoService.ECHO-INDEX object
  child-done size/int -> none: invoke_ EchoService.CHILD-DONE-INDEX size

test-service:
  provider := EchoProvider
  provider.install
  client := EchoClient
  client.open
  list := List 1500: "$it"
  expect-equals list (client.echo list)
  map := {:}
  400.repeat: map["key-$it"] = it
  expect-structural-equals map (client.echo map)

  // The arguments of a process are a message, too.
  arguments := List 777: it
  spawn:: child arguments
  expect-equals 777 provider.child-result.get

  client.close
  provider.uninstall

child arguments/List:
  if arguments != (List 777: it): throw "Bad arguments"
  client := EchoClient
  client.open
  client.child-done arguments.size
  client.close
