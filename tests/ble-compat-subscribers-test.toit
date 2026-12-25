// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// `LocalCharacteristic.write` reaches every central in the way it subscribed
// to: with notifications or indications, and cut to its MTU.

import ble show *
import expect show *
import monitor
import .ble-compat-multi-peripheral-test as multi
import .ble-fixture as fixture
import .ble-multilink-test as links
import .ble-peripheral-test as peripheral

VALUE ::= 16
CCCD ::= 17

main:
  with-timeout --ms=15_000:
    provider := multi.TwoProvider
    provider.install
    subscribed := monitor.Latch
    finished := monitor.Latch
    responder := task::
      radio := provider.radio
      fixture.initialize-replies radio
      [0x234, 0x235].do: | handle/int |
        peripheral.setup radio
        radio.received.add (multi.connected (handle & 3) handle)
        peripheral.reply radio 0x200a #[0]
        multi.link-setup radio handle
      // The first central accepts longer packets, and wants indications.
      multi.att-in radio 0x234 #[2, 100, 0]
      multi.att-out radio 0x234 #[3, 0, 1]
      multi.att-in radio 0x234 #[0x12, CCCD, 0, 2, 0]
      multi.att-out radio 0x234 #[0x13]
      multi.att-in radio 0x235 #[0x12, CCCD, 0, 1, 0]
      multi.att-out radio 0x235 #[0x13]
      subscribed.set true
      long := ByteArray 40: it
      multi.att-out radio 0x234 (#[0x1d, VALUE, 0] + long)
      // The second one doesn't wait for the confirmation of the first.
      multi.att-out radio 0x235 (#[0x1b, VALUE, 0] + long[..20])
      multi.att-in radio 0x234 #[0x1e]
      // The whole value is still there for reads.
      multi.att-in radio 0x235 #[0x0c, VALUE, 0, 20, 0]
      multi.att-out radio 0x235 (#[0x0d] + long[20..])
      finished.set true
    adapter := Adapter
    try:
      role := adapter.peripheral
      service := role.add-service (BleUuid "fff0")
      characteristic := service.add-characteristic (BleUuid "fff1")
          --properties=(CHARACTERISTIC-PROPERTY-READ | CHARACTERISTIC-PROPERTY-NOTIFY | CHARACTERISTIC-PROPERTY-INDICATE)
          --permissions=CHARACTERISTIC-PERMISSION-READ
          --value=#[1]
      role.deploy
      role.start-advertise --allow-connections --interval=(Duration --ms=100)
          Advertisement --flags=(BLE-ADVERTISE-FLAGS-GENERAL-DISCOVERY | BLE-ADVERTISE-FLAGS-BREDR-UNSUPPORTED)
      subscribed.get
      characteristic.write (ByteArray 40: it)
      finished.get
    finally:
      adapter.close
      responder.cancel
      provider.uninstall
