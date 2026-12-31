// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import system.services

/**
Tests that services are cleaned up completely when the task that does it is
  interrupted, or when the client process ends in the meantime.
*/

SELECTOR ::= services.ServiceSelector
    --uuid="0b8a3a05-3e2b-4f8e-9d0c-6a1f5b7c2d41"
    --major=0
    --minor=1

SELECTOR-2 ::= services.ServiceSelector
    --uuid="d2f1d9a6-51c4-4c0a-8d3b-0e9b7a5c6f12"
    --major=0
    --minor=1

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  client-count/int := 0
  resource-count/int := 0
  /** The time it takes to close a resource. For example a network that has to say goodbye. */
  close-ms/int := 100

  constructor:
    super "test/interrupted-cleanup" --major=0 --minor=1
    provides SELECTOR --handler=this
    provides SELECTOR-2 --handler=this

  on-opened client/int -> none: client-count++
  on-closed client/int -> none: client-count--

  handle index/int arguments/any --gid/int --client/int -> any:
    return Resource this client

class Resource extends services.ServiceResource:
  provider_/Provider

  constructor .provider_ client/int:
    provider_.resource-count++
    super provider_ client

  on-closed -> none:
    sleep --ms=provider_.close-ms
    provider_.resource-count--

class Client extends services.ServiceClient:
  constructor selector/services.ServiceSelector=SELECTOR: super selector
  create -> services.ServiceResourceProxy: return Proxy this (invoke_ 0 null)

class Proxy extends services.ServiceResourceProxy:
  constructor client/services.ServiceClient handle/int: super client handle

main:
  test-uninstall-in-canceled-task
  test-uninstall-after-timeout
  test-uninstall-with-slow-close
  test-interrupted-install
  test-client-death --close-client
  test-client-death --no-close-client

expect-no-service -> none:
  expect-null ((Client).open --if-absent=: null)
  expect-null ((Client SELECTOR-2).open --if-absent=: null)

/** The provider can be installed, and nothing is left of an earlier one. */
expect-installable provider/Provider -> none:
  expect-no-service
  provider.install
  [SELECTOR, SELECTOR-2].do: | selector/services.ServiceSelector |
    client := (Client selector).open
    client.close
  provider.uninstall
  expect-no-service

test-uninstall-in-canceled-task:
  provider := Provider
  done := monitor.Latch
  service-task := task::
    try:
      provider.install
      sleep --ms=10_000
    finally:
      try:
        provider.uninstall
      finally:
        critical-do: done.set true
  sleep --ms=50
  service-task.cancel
  with-timeout --ms=5_000: done.get
  expect-installable provider

test-uninstall-after-timeout:
  provider := Provider
  exception := catch:
    with-timeout --ms=20:
      provider.install
      try:
        sleep --ms=10_000
      finally:
        provider.uninstall
  expect-equals DEADLINE-EXCEEDED-ERROR exception
  expect-installable provider

/** Closing the resources takes longer than the time that is left after a timeout. */
test-uninstall-with-slow-close:
  provider := Provider
  provider.close-ms = 5_500
  exception := catch:
    with-timeout --ms=100:
      provider.install
      ((Client).open as Client).create
      try:
        sleep --ms=10_000
      finally:
        provider.uninstall
  expect-equals DEADLINE-EXCEEDED-ERROR exception
  expect-installable provider

test-interrupted-install:
  // It takes different paths, depending on when the task is canceled.
  10.repeat: | yields/int |
    provider := Provider
    done := monitor.Latch
    is-installed := false
    install-task := task::
      try:
        provider.install
        is-installed = true
      finally:
        critical-do: done.set true
    yields.repeat: yield
    install-task.cancel
    with-timeout --ms=5_000: done.get
    if is-installed: provider.uninstall
    expect-installable provider

/** The client process ends while the provider is closing its client or resource. */
test-client-death --close-client/bool:
  provider := Provider
  provider.install
  spawn:: client-main --close-client=close-client
  with-timeout --ms=5_000:
    while provider.resource-count != 2: sleep --ms=5
    while provider.resource-count + provider.client-count > 0: sleep --ms=5
  provider.uninstall

client-main --close-client/bool -> none:
  client := (Client).open as Client
  resource := client.create
  client.create
  sleep --ms=50
  task::
    if close-client: client.close
    else: resource.close
  sleep --ms=30
  exit 0
