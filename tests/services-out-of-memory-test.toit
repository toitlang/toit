// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Checks that resources don't stay open when a client runs out of memory while it
  waits for their handle.

The client runs in a process with a small heap, and uses up the memory until a call
  fails. It then doesn't know the handle of the resource, so it can't close it.
*/

import expect show *
import monitor
import system.services

SELECTOR ::= services.ServiceSelector
    --uuid="a4c9f8f1-64f7-4d0e-8b0b-3c5ac4d7f2f6"
    --major=0
    --minor=1

HEAP ::= 100_000
OOMS ::= 100

class Client extends services.ServiceClient:
  static OPEN ::= 0
  static CLOSE ::= 1
  static REPORT ::= 2

  constructor: super SELECTOR

  open-resource -> int: return invoke_ OPEN null
  close-resource handle/int -> none: invoke_ CLOSE handle
  report ooms/int -> none: invoke_ REPORT ooms

class Resource extends services.ServiceResource:
  constructor provider/services.ServiceProvider client/int:
    super provider client

  on-closed -> none:

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  // The number of times the client ran out of memory. Set once it is done.
  ooms ::= monitor.Latch
  checked ::= monitor.Latch

  constructor:
    super "test/out-of-memory" --major=0 --minor=1
    provides SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == Client.OPEN: return Resource this client
    if index == Client.CLOSE:
      // The client tries again if it runs out of memory, so it could be closed already.
      catch: (resource client arguments).close
      return null
    if index == Client.REPORT:
      ooms.set arguments
      // Keeps the process alive. The resources would be closed if it were gone.
      return checked.get
    unreachable

main:
  provider := Provider
  provider.install
  spawn:: run-client
  expect-equals OOMS (with-timeout --ms=60_000: provider.ooms.get)
  exception := catch:
    with-timeout --ms=5_000:
      while not provider._resources_.is-empty: sleep --ms=10
  left := 0
  provider.resources-do: left++
  print "resources that are still open: $left"
  provider.checked.set null
  expect-null exception
  provider.uninstall

run-client -> none:
  set-max-heap-size_ HEAP
  client := (Client).open as Client
  ooms := 0
  ballast := []
  while ooms < OOMS:
    handle/int? := null
    exception := catch:
      // More than the stack grows by. Otherwise it could always be the closing below
      // that runs out of memory, and never the opening.
      ballast.add (ByteArray 3_000)
      handle = client.open-resource
    if exception: ooms++
    while exception or handle:
      // Makes the list smaller, which doesn't need memory.
      if exception: ballast.resize ballast.size / 2
      exception = null
      if handle: exception = catch: client.close-resource handle
      if not exception: handle = null
  ballast = []
  client.report ooms
  client.close
