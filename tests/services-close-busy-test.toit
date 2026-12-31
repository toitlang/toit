// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import rpc.broker show RpcBroker
import system.services

SELECTOR ::= services.ServiceSelector
    --uuid="0b3f1f0c-58a1-4c0b-8a52-5f0ff2c6b8d3"
    --major=1
    --minor=0

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  static OPEN ::= 0
  static WAIT ::= 1
  static OPEN-SLOW ::= 2

  release/monitor.Latch ::= monitor.Latch
  closed-resources/int := 0
  closed-clients/int := 0

  constructor:
    super "close-busy" --major=1 --minor=0
    provides SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == OPEN: return Resource this client
    if index == WAIT: return release.get
    if index == OPEN-SLOW: return SlowResource this client
    unreachable

  on-closed client/int -> none:
    closed-clients++

class Resource extends services.ServiceResource:
  provider_/Provider
  constructor .provider_ client/int: super provider_ client
  on-closed -> none: provider_.closed-resources++

class SlowResource extends Resource:
  constructor provider/Provider client/int: super provider client
  on-closed -> none:
    // Longer than the time that a task waits after its deadline.
    sleep --ms=5_500
    super

class Client extends services.ServiceClient:
  constructor: super SELECTOR
  open-resource index/int -> int: return invoke_ index null
  wait -> none: invoke_ Provider.WAIT null

class Proxy extends services.ServiceResourceProxy:
  constructor client/Client index/int=Provider.OPEN: super client (client.open-resource index)

main:
  provider := Provider
  provider.install

  client := Client
  client.open
  client2 := Client
  client2.open
  proxy := Proxy client

  // Keep the provider so busy that it refuses further requests.
  finished := monitor.Semaphore
  RpcBroker.MAX-REQUESTS.repeat:
    task::
      exception := catch: client.wait
      if exception:
        expect-equals RpcBroker.TOO-MANY-REQUESTS-ERROR exception
      finished.up
  sleep --ms=100
  expect-throw RpcBroker.TOO-MANY-REQUESTS-ERROR: client.wait

  // The closes wait until the provider accepts them.
  2.repeat: | index/int |
    task::
      if index == 0: proxy.close
      else: client2.close
      finished.up
  sleep --ms=100
  expect-equals 0 provider.closed-resources
  expect-equals 0 provider.closed-clients

  provider.release.set null
  with-timeout --ms=10_000: (RpcBroker.MAX-REQUESTS + 2).repeat: finished.down
  expect-equals 1 provider.closed-resources
  expect-equals 1 provider.closed-clients

  // A task with a deadline that is very far away waits as long as necessary.
  slow := Proxy client Provider.OPEN-SLOW
  with-timeout --us=(int.MAX / 2): slow.close
  expect-equals 2 provider.closed-resources

  client.close
  provider.uninstall
