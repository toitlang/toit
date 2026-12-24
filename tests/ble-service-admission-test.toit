// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import ble.implementation_.service.api as api
import ble.implementation_.service.provider as rpc
import ble.service.client as clients
import expect show *
import monitor

/**
Tests the admission of sessions and of waiting calls, without a controller.
*/

main:
  with-timeout --ms=20_000:
    concurrent-open:: | client/clients.Client | client.call_ api.OPEN-SCAN []
    concurrent-open:: | client/clients.Client | client.adapter-info
    waiting-calls api.WAIT-DISCONNECTED 14
    waiting-calls api.CENTRAL-SUBSCRIPTION-NEXT 12

class Provider extends rpc.Provider:
  hold/bool := false
  flushing/monitor.Latch ::= monitor.Latch
  release/monitor.Latch ::= monitor.Latch
  created/int := 0
  blocked/int := 0

  // As if closing the cached controller took some time.
  flush-idle-controller_ -> none:
    if not hold: return
    hold = false
    flushing.set true
    release.get

  create-session_ client/int -> rpc.Session:
    return Session this client

  create-scan_ client/int arguments/List -> rpc.Session:
    created++
    return Session this client

  adapter-info -> List:
    with-idle-controller_: created++
    return []

class Session extends rpc.Session:
  provider_/Provider
  ended_/monitor.Latch ::= monitor.Latch

  constructor .provider_ client/int:
    super provider_ client

  invoke index/int arguments/List -> any:
    if index == api.MTU: return 23
    provider_.blocked++
    try:
      return ended_.get
    finally:
      provider_.blocked--

  on-closed -> none:
    super
    if not ended_.has-value: ended_.set 0

/** While one client closes the idle controller, another one must not get it. */
concurrent-open open/Lambda:
  provider := Provider
  provider.install
  first := clients.Client
  second := clients.Client
  first.open
  second.open
  provider.hold = true
  opened := monitor.Latch
  task --background:: opened.set (catch: open.call first)
  provider.flushing.get
  expect-throw "GATT_SERVICE_BUSY": second.call_ api.OPEN-SCAN []
  expect-throw "GATT_SERVICE_BUSY": second.adapter-info
  provider.release.set true
  expect-null opened.get
  expect-equals 1 provider.created
  first.close
  // The refused calls and the first client left nothing behind.
  second.call_ api.OPEN-SCAN []
  second.close
  provider.uninstall

/** Waiting calls must not use up the workers all services share. */
waiting-calls index/int limit/int:
  provider := Provider
  provider.install
  waiting := clients.Client
  other := clients.Client
  waiting.open
  other.open
  handle/int := waiting.invoke_ api.OPEN null
  results := monitor.Channel 20
  waiters := List 20:
    task --background:: results.send (catch: waiting.call_ index [handle])
  // Exactly the calls above the limit fail; the others wait.
  (20 - limit).repeat: expect-equals "GATT_SERVICE_WAIT_LIMIT" results.receive
  expect-equals 0 results.size
  // Other calls of the same and of other clients are still served.
  with-timeout --ms=2_000:
    expect-equals 23 (waiting.call_ api.MTU [handle])
    expect-equals [] other.bonded-peers
  // A canceled call makes room for another one.
  waiters.do: it.cancel
  while provider.blocked > 0: sleep --ms=1
  replacement := task --background:: results.send (catch: waiting.call_ index [handle])
  while provider.blocked == 0: sleep --ms=1
  // Closing the client ends the wait.
  waiting.close
  while provider.blocked > 0: sleep --ms=1
  replacement.cancel
  other.close
  provider.uninstall
