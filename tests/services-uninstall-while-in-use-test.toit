// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import system.services

/**
Tests that providers can be uninstalled while others open and use their services.
*/

SELECTOR ::= services.ServiceSelector
    --uuid="5c0d9a1e-7d0b-4bb5-8a52-0d9c3f1e6b27"
    --major=0
    --minor=1

SELECTOR-2 ::= services.ServiceSelector
    --uuid="f3a7b0c2-1c5e-4d5f-9a55-b7f0c1d2e3a4"
    --major=0
    --minor=1

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  static CREATE ::= 0

  resource-count/int := 0
  close-ms/int := 0
  on-client-closed/Lambda? := null

  constructor:
    super "test/uninstall-while-in-use" --major=0 --minor=1
    provides SELECTOR --handler=this
    provides SELECTOR-2 --handler=this

  on-closed client/int -> none:
    if on-client-closed: on-client-closed.call

  handle index/int arguments/any --gid/int --client/int -> any:
    return Resource this client

class Resource extends services.ServiceResource:
  provider_/Provider

  constructor .provider_ client/int:
    provider_.resource-count++
    super provider_ client

  on-closed -> none:
    if provider_.close-ms > 0: sleep --ms=provider_.close-ms
    provider_.resource-count--

class Client extends services.ServiceClient:
  constructor selector/services.ServiceSelector=SELECTOR: super selector
  create -> services.ServiceResourceProxy:
    return Proxy this (invoke_ Provider.CREATE null)

class Proxy extends services.ServiceResourceProxy:
  constructor client/services.ServiceClient handle/int: super client handle

main:
  test-open-while-closing
  test-uninstall-twice
  test-uninstall-when-client-closes

expect-reusable provider/Provider -> none:
  expect-null ((Client).open --if-absent=: null)
  expect-null ((Client SELECTOR-2).open --if-absent=: null)
  expect-equals 0 provider.resource-count
  provider.close-ms = 0
  provider.on-client-closed = null
  provider.install
  client := (Client).open as Client
  client.create
  provider.uninstall
  expect-equals 0 provider.resource-count

/** Clients that are opened while others are being closed must not be forgotten. */
test-open-while-closing:
  provider := Provider
  provider.close-ms = 200
  provider.install
  client := (Client).open as Client
  // Keep the proxy, so that its finalizer doesn't close the resource.
  proxy := client.create
  done := monitor.Latch
  task::
    exception := catch: provider.uninstall
    done.set exception
  sleep --ms=50
  // The services can't be found anymore, although not all clients are closed yet.
  expect-equals 1 provider.resource-count
  expect-null ((Client).open --if-absent=: null)
  expect-null ((Client SELECTOR-2).open --if-absent=: null)
  expect-null (with-timeout --ms=5_000: done.get)
  proxy.close
  client.close
  expect-reusable provider

test-uninstall-twice:
  provider := Provider
  provider.close-ms = 100
  provider.install
  proxies := List 2: ((Client).open as Client).create
  results := monitor.Channel 3
  3.repeat: task::
    exception := catch: provider.uninstall
    results.send exception
  with-timeout --ms=5_000: 3.repeat: expect-null results.receive
  proxies.do: it.close
  expect-reusable provider

test-uninstall-when-client-closes:
  provider := Provider
  provider.install
  provider.on-client-closed = :: provider.uninstall
  proxies := List 2: ((Client).open as Client).create
  with-timeout --ms=5_000: provider.uninstall
  proxies.do: it.close
  expect-reusable provider
