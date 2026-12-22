// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import system.services

/**
Checks that resources don't stay open when a client never gets their handle,
  because it gave up on the request, was closed, or is gone.
*/

SELECTOR ::= services.ServiceSelector
    --uuid="5b1c7a52-9c44-4a07-8f0f-eb6f1f7a1e0b"
    --major=0
    --minor=1

class Client extends services.ServiceClient:
  constructor: super SELECTOR
  op index/int -> any: return invoke_ index null

class Resource extends services.ServiceResource:
  constructor provider/services.ServiceProvider client/int:
    super provider client

  on-closed -> none:

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  // Finishes even if the request is canceled.
  static CRITICAL ::= 0
  // Never notices that the request is canceled.
  static BUSY ::= 1
  // Returns immediately, wrapped in a list.
  static FAST ::= 2

  constructor:
    super "test/abandoned-resource" --major=0 --minor=1
    provides SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == CRITICAL: critical-do: sleep --ms=100
    if index == BUSY:
      end := Time.monotonic-us + 100_000
      while Time.monotonic-us < end: yield
    resource := Resource this client
    return [resource.serialize-for-rpc]

  wait-until-no-resources -> none:
    with-timeout --ms=5_000:
      while not _resources_.is-empty: sleep --ms=5

main:
  provider := Provider
  provider.install
  [Provider.CRITICAL, Provider.BUSY].do: | index/int |
    test-client-death provider index
    test-timeout provider index
    test-close provider index
  test-late-cancel provider
  test-delivered provider
  provider.uninstall

test-client-death provider/Provider index/int:
  spawn::
    client := (Client).open as Client
    task::
      sleep --ms=30
      exit 0
    client.op index
  sleep --ms=300
  provider.wait-until-no-resources

test-timeout provider/Provider index/int:
  client := (Client).open as Client
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=30: client.op index
  sleep --ms=200
  provider.wait-until-no-resources
  client.close

test-close provider/Provider index/int:
  client := (Client).open as Client
  done := monitor.Latch
  task::
    done.set (catch: client.op index)
  sleep --ms=30
  client.close
  expect-equals "Client closed" done.get
  provider.wait-until-no-resources

/** The client gives up while the reply is on its way. */
test-late-cancel provider/Provider:
  client := (Client).open as Client
  gave-up := 0
  200.repeat: | i/int |
    exception := catch:
      with-timeout (Duration --us=i * 5): client.op Provider.FAST
    if exception:
      gave-up++
      provider.wait-until-no-resources
    else:
      // The test client doesn't close the resource it got.
      provider.resources-do: it.close
  expect gave-up > 0
  client.close

/** A resource that the client got stays open. */
test-delivered provider/Provider:
  client := (Client).open as Client
  client.op Provider.FAST
  sleep --ms=50
  expect-equals 1 provider._resources_.size
  client.close
  provider.wait-until-no-resources
