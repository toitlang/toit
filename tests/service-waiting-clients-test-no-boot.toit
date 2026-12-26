// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests that a new service is announced to all clients that wait for it, even if
// the first ones stop waiting while the others are still being told.

import expect show *
import system.api.service-discovery show ServiceDiscoveryService

import ..system.services

UUID ::= "0f0a1b6e-6c38-4b11-8f5f-2f5f0c9f6f0d"

class TestResource extends DiscoveryResource:
  told/bool := false

  constructor manager/SystemServiceManager client/int:
    super UUID manager client
    (manager.waiting_.get UUID --init=: []).add this

  notify_ notification/any --close/bool=false -> none:
    told = true
    super notification --close=close

main:
  manager := SystemServiceManager
  pid := Process.current.id
  // The clients are in this process.
  selector := ServiceDiscoveryService.SELECTOR
  client := (manager._manager_.open pid 0 selector.uuid selector.major selector.minor)[0]
  resources := List 5: TestResource manager client

  // Like a client that learns about the service and closes its discovery.
  task::
    while not (resources.every: it.is-closed):
      resources.do: if it.told and not it.is-closed: it.close
      yield

  manager.listen pid [1, UUID, "test", 1, 0, 50, []]
  resources.do: expect it.told
  with-timeout --ms=10_000:
    while not (resources.every: it.is-closed): sleep --ms=1
  expect-not (manager.waiting_.contains UUID)
  exit 0  // The installed service provider keeps the process alive.
