// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that resources and clients are closed if the provider is so busy that it only
  handles the request after the client has stopped waiting for it.
*/

import expect show *
import monitor
import rpc.broker show RpcBroker
import system.services

SELECTOR ::= services.ServiceSelector
    --uuid="5d0f2c1e-6f0b-4d0c-9f43-1c1b6f7d2e90"
    --major=1
    --minor=0

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  static OPEN ::= 0
  static WAIT ::= 1

  release/monitor.Latch := monitor.Latch
  closed-resources/int := 0
  closed-clients/int := 0

  constructor:
    super "close-late" --major=1 --minor=0
    provides SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == OPEN: return Resource this client
    if index == WAIT: return release.get
    unreachable

  on-closed client/int -> none:
    closed-clients++

class Resource extends services.ServiceResource:
  provider_/Provider
  constructor .provider_ client/int: super provider_ client
  on-closed -> none: provider_.closed-resources++

class Client extends services.ServiceClient:
  constructor: super SELECTOR
  open-resource -> int: return invoke_ Provider.OPEN null
  wait -> none: invoke_ Provider.WAIT null

class Proxy extends services.ServiceResourceProxy:
  constructor client/Client: super client client.open-resource

/** Calls the $block while the provider is busy, in a finally clause after a timeout. */
late provider/Provider client/Client [block] -> none:
  provider.release = monitor.Latch
  finished := monitor.Semaphore
  // Enough for all tasks of the provider, but few enough that it accepts more requests.
  count := RpcBroker.MAX-TASKS + 2
  expect count < RpcBroker.MAX-REQUESTS
  count.repeat:
    task::
      client.wait
      finished.up
  sleep --ms=100
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=1:
      try:
        sleep --ms=1_000
      finally:
        block.call
  provider.release.set null
  count.repeat: finished.down

main:
  provider := Provider
  provider.install
  busy-client := Client
  busy-client.open
  client := Client
  client.open

  proxy := Proxy client
  late provider busy-client: proxy.close
  expect proxy.is-closed
  with-timeout --ms=2_000: while provider.closed-resources == 0: sleep --ms=10
  expect-equals 1 provider.closed-resources

  late provider busy-client: client.close
  with-timeout --ms=2_000: while provider.closed-clients == 0: sleep --ms=10
  expect-equals 1 provider.closed-clients

  busy-client.close
  provider.uninstall
