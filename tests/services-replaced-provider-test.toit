// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system.services

/**
Tests that a client finds a service, even if another provider of it stopped or was
  uninstalled after the client got the list of providers.
*/

SELECTOR ::= services.ServiceSelector
    --uuid="7a5b8f86-30a1-4bd5-9a5e-55f1d6c4b0de"
    --major=0
    --minor=1

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  constructor:
    super "test/replaced" --major=0 --minor=1
    provides SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    return arguments

class Client extends services.ServiceClient:
  constructor: super SELECTOR
  echo x/int -> int: return invoke_ 0 x

main:
  test-replaced-provider --uninstall
  test-replaced-provider --no-uninstall

test-replaced-provider --uninstall/bool:
  provider := Provider
  provider.install
  // The provider is gone, because it was uninstalled, or because its process stopped.
  // Process ids are small integers, which only have 31 bits on 32-bit platforms.
  pid := uninstall ? Process.current.id : 0x3fff_fff0
  gone := [pid, 1234, "gone", 0, 1, services.ServiceProvider.PRIORITY-PREFERRED, null]
  service := [
    Process.current.id, provider._ids_[0], "ok", 0, 1, services.ServiceProvider.PRIORITY-NORMAL, null
  ]

  // Without another provider, the client must wait for one, or report the service as absent.
  client := Client
  expect-null (client.find-service_ gone)
  expect-identical client (client.find-service_ gone + service)
  expect-equals 42 (client.echo 42)
  client.close
  provider.uninstall
