// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Advertising with the `ble` package does not keep the program running, so that
// a device can still go to deep sleep when its `main` returns.

import ble show *
import .ble-compat-multi-peripheral-test as multi
import .ble-fixture as fixture
import .ble-peripheral-test as connectable

main:
  task --background::
    sleep --ms=5_000
    print "Still running after main returned"
    exit 1
  provider := multi.TwoProvider
  provider.install
  task --background::
    fixture.initialize-replies provider.radio
    connectable.setup provider.radio
  adapter := Adapter
  peripheral := adapter.peripheral
  service := peripheral.add-service (BleUuid "fff0")
  service.add-notification-characteristic (BleUuid "fff1")
  peripheral.deploy
  peripheral.start-advertise --allow-connections --interval=(Duration --ms=100)
      Advertisement --flags=(BLE-ADVERTISE-FLAGS-GENERAL-DISCOVERY | BLE-ADVERTISE-FLAGS-BREDR-UNSUPPORTED)
  // The installed provider would keep this process alive by itself.
  provider.uninstall
