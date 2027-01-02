// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.tison
import expect show *
import system.services

/**
Tests that data with many maps can be decoded, even if the maps don't fit into
  the new space of the heap.

A single primitive decodes the whole data.
*/

main:
  test-tison
  test-messages

create-maps count/int -> List:
  return List count: {"id": it, "values": {"a": it * 1.5, "b": {:}}}

check-maps count/int maps/List:
  expect-equals count maps.size
  count.repeat:
    expect-equals it maps[it]["id"]
    expect-equals it * 1.5 maps[it]["values"]["a"]
    expect maps[it]["values"]["b"].is-empty

test-tison:
  [10, 100, 400].do: | count/int |
    // Nested lists, as arrays can't have more than about 500 elements.
    data := tison.encode (List 10: create-maps count)
    10.repeat:
      decoded := tison.decode data
      decoded.do: check-maps count it

SELECTOR ::= services.ServiceSelector
    --uuid="5a3d8a7e-0f1f-4e0c-a1f7-3e2c6d0b9a54"
    --major=1
    --minor=0

class MapsProvider extends services.ServiceProvider implements services.ServiceHandler:
  constructor:
    super "decode-many-maps-test" --major=1 --minor=0
    provides SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if arguments is int: return create-maps arguments
    check-maps arguments.size arguments
    return arguments.size

class MapsClient extends services.ServiceClient:
  constructor:
    super SELECTOR

  get count/int -> List: return invoke_ 0 count
  send maps/List -> int: return invoke_ 0 maps

test-messages:
  provider := MapsProvider
  provider.install
  spawn::
    client := MapsClient
    client.open
    [10, 100, 400].do: | count/int |
      check-maps count (client.get count)
      expect-equals count (client.send (create-maps count))
    client.close
  provider.uninstall --wait
