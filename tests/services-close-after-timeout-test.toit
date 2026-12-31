// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import system.services

SELECTOR ::= services.ServiceSelector
    --uuid="4f3a1c0e-8d5b-4a57-9d0b-6b3f2f7f5c11"
    --major=1
    --minor=0

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  static OPEN ::= 0
  static OPEN-STUCK ::= 1

  closed-clients/monitor.Channel ::= monitor.Channel 10
  closed-resources/monitor.Channel ::= monitor.Channel 10
  release-stuck/monitor.Latch ::= monitor.Latch

  constructor:
    super "close-after-timeout" --major=1 --minor=0
    provides SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == OPEN: return Resource this client
    if index == OPEN-STUCK: return Resource this client --stuck
    unreachable

  on-closed client/int -> none:
    closed-clients.send client

class Resource extends services.ServiceResource:
  provider_/Provider
  stuck_/bool

  constructor .provider_ client/int --stuck/bool=false:
    stuck_ = stuck
    super provider_ client

  on-closed -> none:
    if stuck_: provider_.release-stuck.get
    provider_.closed-resources.send stuck_

class Client extends services.ServiceClient:
  constructor: super SELECTOR
  open-resource index/int -> int: return invoke_ index null

class Proxy extends services.ServiceResourceProxy:
  constructor client/Client index/int=Provider.OPEN:
    super client (client.open-resource index)

/** Calls the $block in a finally clause, after a timeout. */
after-timeout [block] -> none:
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=1:
      try:
        sleep --ms=1_000
      finally:
        block.call

main:
  provider := Provider
  provider.install

  client := Client
  client.open

  // The provider is told, although the deadline has passed.
  proxy := Proxy client
  after-timeout: proxy.close
  with-timeout --ms=2_000: expect-not provider.closed-resources.receive

  // The same in a critical section, as in most finally clauses.
  proxy = Proxy client
  after-timeout: critical-do: proxy.close
  with-timeout --ms=2_000: expect-not provider.closed-resources.receive

  // A provider that is stuck doesn't block the task forever.
  proxy = Proxy client Provider.OPEN-STUCK
  duration := Duration.of: after-timeout: proxy.close
  expect duration < (Duration --s=20)
  provider.release-stuck.set true

  // Without a timeout, closing waits for the provider.
  proxy = Proxy client
  proxy.close
  client2 := Client
  client2.open
  client2.close
  with-timeout --ms=2_000: provider.closed-clients.receive

  after-timeout: client.close
  with-timeout --ms=2_000: provider.closed-clients.receive

  provider.uninstall
