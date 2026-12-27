// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import rpc.broker show RpcBroker
import system.services

/**
Checks that clients with many blocked calls can't keep other clients from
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

/** Starts a process with many blocked calls. */
spawn-greedy-client -> none:
  spawn::
    client := (Client).open as Client
    // The last few calls are queued.
    (RpcBroker.MAX-TASKS + 4).repeat: task:: catch: client.block

main:
  provider := Provider
  provider.install

  spawn-greedy-client
  // Enough calls that they also go through the queue.
  check-other-client provider --blocked=RpcBroker.MAX-TASKS-PER-PROCESS --parallel-calls=16

  // Two processes together can't use all tasks or all entries of the queue either.
  spawn-greedy-client
  check-other-client provider --blocked=(RpcBroker.MAX-TASKS - RpcBroker.RESERVED-TASKS)
  exit 0

check-other-client provider/Provider --blocked/int --parallel-calls/int=1 -> none:
  with-timeout --ms=10_000:
    while provider.blocked < blocked: sleep --ms=5

  client := (Client).open as Client
  done := monitor.Semaphore
  parallel-calls.repeat: task::
    5.repeat: expect-equals 42 client.fast
    done.up
  with-timeout --ms=5_000: parallel-calls.repeat: done.down
  expect-equals blocked provider.blocked
  client.close
