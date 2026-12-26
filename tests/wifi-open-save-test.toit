// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that $wifi.open doesn't leave the network open when the credentials
  can't be saved.
*/

import expect show *
import monitor
import net.wifi
import system.api.network show NetworkService
import system.api.wifi show WifiService
import system.services show ServiceHandler ServiceProvider ServiceResource

main:
  provider := FakeWifiProvider
  provider.install
  try:
    with-timeout --ms=10_000:
      test-success provider
      test-failing-save provider
      test-cancel-while-saving provider
  finally:
    provider.uninstall

test-success provider/FakeWifiProvider:
  network := wifi.open --ssid="ssid" --password="password" --save
  expect-equals 1 provider.open-networks
  expect-equals 1 provider.saved
  network.close
  expect-equals 0 provider.open-networks

test-failing-save provider/FakeWifiProvider:
  provider.on-configure = :: throw "FLASH_FULL"
  expect-throw "FLASH_FULL":
    wifi.open --ssid="ssid" --password="password" --save
  expect-equals 0 provider.open-networks

test-cancel-while-saving provider/FakeWifiProvider:
  saving := monitor.Latch
  done := monitor.Latch
  provider.on-configure = ::
    saving.set true
    sleep --ms=5_000
  opener := task::
    try:
      wifi.open --ssid="ssid" --password="password" --save
    finally:
      critical-do: done.set true
  saving.get
  opener.cancel
  done.get
  expect-equals 0 provider.open-networks

class FakeNetwork extends ServiceResource:
  provider_/FakeWifiProvider

  constructor .provider_ client/int:
    super provider_ client
    provider_.open-networks++

  on-closed -> none:
    provider_.open-networks--

class FakeWifiProvider extends ServiceProvider implements ServiceHandler:
  open-networks/int := 0
  saved/int := 0
  on-configure/Lambda? := null

  constructor:
    super "test/wifi" --major=1 --minor=0
    provides WifiService.SELECTOR --handler=this

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == WifiService.CONNECT-INDEX:
      return [(FakeNetwork this client).serialize-for-rpc, NetworkService.PROXY-NONE, "fake"]
    if index == WifiService.CONFIGURE-INDEX:
      if on-configure: on-configure.call
      saved++
      return null
    unreachable
