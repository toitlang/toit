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
  // Finishes even if the request is canceled. Waits until $finish is called.
  static CRITICAL ::= 0
  // Never notices that the request is canceled. Waits until $finish is called.
  static BUSY ::= 1
  // Returns immediately, wrapped in a list.
  static FAST ::= 2
  // Throws after creating the resource.
  static THROW ::= 3
  // Returns a value that can't be sent.
  static UNSERIALIZABLE ::= 4

  // Whether opening a client waits until $finish is called.
  slow-open/bool := false

  // The state of the current request. The tests decide when it finishes, so that
  // they don't depend on how long a sleep takes on a busy machine.
  started_/monitor.Latch := monitor.Latch
  may-finish_/monitor.Latch := monitor.Latch

  constructor:
    super "test/abandoned-resource" --major=0 --minor=1
    provides SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == CRITICAL:
      started_.set null
      critical-do: may-finish_.get
    if index == BUSY:
      may-finish := may-finish_
      started_.set null
      while not may-finish.has-value: yield
    resource := Resource this client
    if index == THROW: throw "handler failed"
    if index == UNSERIALIZABLE: return [resource.serialize-for-rpc, this]
    return [resource.serialize-for-rpc]

  on-opened client/int -> none:
    if slow-open: may-finish_.get

  /** Waits until the handler of a slow request is running. */
  wait-until-started -> none:
    with-timeout --ms=5_000: started_.get

  /** Lets the current slow request finish, and prepares for the next one. */
  finish -> none:
    may-finish_.set null
    // Give the handler time to create its resource.
    sleep --ms=50
    started_ = monitor.Latch
    may-finish_ = monitor.Latch

  wait-until-no-clients -> none:
    with-timeout --ms=5_000:
      while not _clients_.is-empty: sleep --ms=5
    expect _manager_.clients_.is-empty
    expect _manager_.open-requests_.is-empty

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
  test-failure provider Provider.THROW
  test-failure provider Provider.UNSERIALIZABLE
  test-open-timeout provider
  test-late-open-cancel provider
  test-delivered provider
  provider.wait-until-no-clients
  provider.uninstall

test-client-death provider/Provider index/int:
  spawn::
    client := (Client).open as Client
    task::
      sleep --ms=30
      exit 0
    client.op index
  provider.wait-until-started
  // Give the client time to exit.
  sleep --ms=200
  provider.finish
  provider.wait-until-no-resources

test-timeout provider/Provider index/int:
  client := (Client).open as Client
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=30: client.op index
  provider.finish
  provider.wait-until-no-resources
  client.close

test-close provider/Provider index/int:
  client := (Client).open as Client
  done := monitor.Latch
  task::
    done.set (catch: client.op index)
  provider.wait-until-started
  client.close
  provider.finish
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

/** The request fails after the resource was created. */
test-failure provider/Provider index/int:
  client := (Client).open as Client
  expect-not-null (catch: client.op index)
  sleep --ms=50
  provider.wait-until-no-resources
  client.close

/** The client gives up while it is opened. */
test-open-timeout provider/Provider:
  provider.slow-open = true
  client := Client
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=30: client.open
  provider.finish
  provider.wait-until-no-clients
  provider.slow-open = false

/** The client gives up while the reply with the id of the client is on its way. */
test-late-open-cancel provider/Provider:
  gave-up := 0
  300.repeat: | i/int |
    client := Client
    exception := catch:
      with-timeout (Duration --us=i * 5): client.open
    if exception:
      gave-up++
      // The deadline can also strike when the client is already open.
      client.close
      provider.wait-until-no-clients
    else:
      client.close
  expect gave-up > 0

/** A resource that the client got stays open. */
test-delivered provider/Provider:
  client := (Client).open as Client
  client.op Provider.FAST
  sleep --ms=50
  expect-equals 1 provider._resources_.size
  client.close
  provider.wait-until-no-resources
