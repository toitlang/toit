// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// `LocalCharacteristic.write` reaches every central in the way it subscribed
// to: with notifications or indications, and cut to its MTU. A central that
// leaves or confirms late doesn't keep later values from arriving.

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
  notify-and-indicate
  central-leaves-during-write
  late-confirmation

/**
Runs $application with a characteristic that supports notifications and
  indications, and $centrals with two centrals, handles 0x234 and 0x235.
*/
run centrals/Lambda application/Lambda -> none:
  with-timeout --ms=15_000:
    provider := multi.TwoProvider
    provider.install
    finished := monitor.Latch
    responder := task::
      radio := provider.radio
      fixture.initialize-replies radio
      [0x234, 0x235].do: | handle/int |
        peripheral.setup radio
        radio.received.add (multi.connected (handle & 3) handle)
        peripheral.reply radio 0x200a #[0]
        multi.link-setup radio handle
      centrals.call radio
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
      application.call characteristic
      finished.get
    finally:
      adapter.close
      responder.cancel
      provider.uninstall

subscribe radio/fixture.FakeTransport handle/int configuration/int -> none:
  multi.att-in radio handle #[0x12, CCCD, 0, configuration, 0]
  multi.att-out radio handle #[0x13]

notify-and-indicate:
  subscribed := monitor.Latch
  run
      :: | radio/fixture.FakeTransport |
        // The first central accepts longer packets, and wants indications.
        multi.att-in radio 0x234 #[2, 100, 0]
        multi.att-out radio 0x234 #[3, 0, 1]
        subscribe radio 0x234 2
        subscribe radio 0x235 1
        subscribed.set true
        long := ByteArray 40: it
        multi.att-out radio 0x234 (#[0x1d, VALUE, 0] + long)
        // The second one doesn't wait for the confirmation of the first.
        multi.att-out radio 0x235 (#[0x1b, VALUE, 0] + long[..20])
        multi.att-in radio 0x234 #[0x1e]
        // The whole value is still there for reads.
        multi.att-in radio 0x235 #[0x0c, VALUE, 0, 20, 0]
        multi.att-out radio 0x235 (#[0x0d] + long[20..])
      :: | characteristic/LocalCharacteristic |
        subscribed.get
        characteristic.write (ByteArray 40: it)

central-leaves-during-write:
  subscribed := monitor.Latch
  // The controller of the fixture has four buffers for each central.
  count := 5
  run
      :: | radio/fixture.FakeTransport |
        subscribe radio 0x234 1
        subscribe radio 0x235 1
        subscribed.set true
        // The first central is slow: its packets stay in the controller, until
        // the last write has to wait for a buffer.
        (count - 1).repeat: | i/int |
          expect-equals #[0x1b, VALUE, 0, i] radio.sent.take[9..]
          multi.att-out radio 0x235 #[0x1b, VALUE, 0, i]
        // Meanwhile the second one leaves.
        links.ended radio 0x235
        sleep --ms=100
        links.completed radio 0x234
        while true:
          packet := radio.sent.take
          // Skip the commands that advertise for the next central.
          if packet[0] != 2: continue
          expect-equals 0x34 packet[1]
          expect-equals #[0x1b, VALUE, 0, count - 1] packet[9..]
          break
      :: | characteristic/LocalCharacteristic |
        subscribed.get
        count.repeat: characteristic.write #[it]

late-confirmation:
  subscribed := monitor.Latch
  gave-up := monitor.Latch
  run
      :: | radio/fixture.FakeTransport |
        subscribe radio 0x234 2
        subscribed.set true
        multi.att-out radio 0x234 #[0x1d, VALUE, 0, 1]
        gave-up.get
        // Only one indication may be under way. The next one waits.
        sleep --ms=50
        multi.att-in radio 0x234 #[0x1e]
        multi.att-out radio 0x234 #[0x1d, VALUE, 0, 2]
        multi.att-in radio 0x234 #[0x1e]
        // Two tasks write at the same time.
        received := {}
        2.repeat:
          packet := radio.sent.take
          links.completed radio 0x234
          expect-equals #[0x1d, VALUE, 0] packet[9..12]
          received.add packet[12]
          multi.att-in radio 0x234 #[0x1e]
        expect-equals {3, 4} received
      :: | characteristic/LocalCharacteristic |
        subscribed.get
        catch: with-timeout --ms=50: characteristic.write #[1]
        gave-up.set true
        characteristic.write #[2]
        done := monitor.Semaphore
        [3, 4].do: | value/int |
          task::
            characteristic.write #[value]
            done.up
        2.repeat: done.down
