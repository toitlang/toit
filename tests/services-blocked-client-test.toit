// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import rpc.broker show RpcBroker
import system.services

/**
Checks that a client with many blocked calls can't keep other clients from
  being served.
*/

SELECTOR ::= services.ServiceSelector
    --uuid="5b1c7a52-9c44-4a07-8f0f-eb6f1f7a1e0a"
    --major=0
    --minor=1

class Client extends services.ServiceClient:
  constructor: super SELECTOR
  block -> none: invoke_ 0 null
  fast -> int: return invoke_ 1 null

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  blocked/int := 0

  constructor:
    super "test/blocked-client" --major=0 --minor=1
    provides SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == 1: return 42
    blocked++
    (monitor.Latch).get  // Until the request is canceled.
    unreachable

main:
  provider := Provider
  provider.install
  spawn::
    client := (Client).open as Client
    // The last few calls are queued.
    (RpcBroker.MAX-TASKS + 4).repeat: task:: catch: client.block
  with-timeout --ms=10_000:
    while provider.blocked < RpcBroker.MAX-TASKS-PER-PROCESS: sleep --ms=5

  client := (Client).open as Client
  // Enough calls that they also go through the queue.
  done := monitor.Semaphore
  calls := 16
  calls.repeat: task::
    expect-equals 42 client.fast
    done.up
  with-timeout --ms=5_000: calls.repeat: done.down
  expect-equals RpcBroker.MAX-TASKS-PER-PROCESS provider.blocked
  exit 0
