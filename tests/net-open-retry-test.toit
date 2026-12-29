// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import system.api.network show NetworkService
import system.services show ServiceHandler ServiceProvider

/**
Tests that $net.open finds a network service that is installed after an
  earlier call failed.

This happens on devices where a container provides Ethernet. The WiFi service is
  always installed, but can't connect if there are no credentials.
*/
main:
  // Has precedence over the network service of the host.
  wifi := FakeProvider "wifi" --priority=ServiceProvider.PRIORITY-PREFERRED-WEAKLY
      --error="wifi ssid not provided"
  wifi.install
  expect-throw "wifi ssid not provided": net.open
  expect-throw "wifi ssid not provided": net.open

  ethernet := FakeProvider "ethernet" --priority=ServiceProvider.PRIORITY-PREFERRED
  ethernet.install
  network := net.open
  expect-equals "ethernet" network.name
  expect-equals 1 ethernet.connected

  // The service is remembered.
  network2 := net.open
  expect-equals "ethernet" network2.name
  expect-equals 2 ethernet.connected

  // A failure doesn't affect networks that are already open.
  ethernet.error = "no cable"
  expect-throw "no cable": net.open
  expect-not network.is-closed
  expect-equals "1.2.3.4" network.address.stringify

  network2.close
  network.close
  ethernet.uninstall
  wifi.uninstall

class FakeProvider extends ServiceProvider implements ServiceHandler:
  network-name/string
  error/string? := null
  connected/int := 0

  constructor .network-name --priority/int --.error/string?=null:
    super "test/$network-name" --major=1 --minor=0
    provides NetworkService.SELECTOR --handler=this --priority=priority

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == NetworkService.CONNECT-INDEX:
      if error: throw error
      return [connected++, NetworkService.PROXY-ADDRESS, network-name]
    if index == NetworkService.ADDRESS-INDEX:
      return #[1, 2, 3, 4]
    unreachable
