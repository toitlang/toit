// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Lifetimes in `ble.v2`: links that come and go during other operations,
// closing the adapter, and operations that are canceled halfway.

import ble.v2 as ble
import expect show *
import monitor
import .ble-compat-multi-peripheral-test as multi
import .ble-fixture as fixture
import .ble-multilink-test as links
import .ble-peripheral-test as peripheral
import .ble-service-central-test as central

INPUT ::= 16
ECHO ::= 18
CCCD ::= 19

FLAGS ::= ble.Advertisement --name="T"
PEER ::= ble.Address #[1, 2, 3, 4, 5, 6] --type=ble.Address.RANDOM

main:
  with-timeout --ms=30_000:
    central-leaves-during-notify
    close-adapter-with-connection
    cancel-accept
    cancel-subscribe

accept radio/fixture.FakeTransport peer/int handle/int:
  // The advertising data differs from what $peripheral.setup expects.
  advertise radio
  radio.received.add (multi.connected peer handle)
  peripheral.reply radio 0x200a #[0]
  multi.link-setup radio handle

advertise radio/fixture.FakeTransport:
  while true:
    packet/ByteArray := radio.sent.take
    radio.received.add #[4, 0x0e, 4, 1, packet[1], packet[2], 0]
    if packet[1] == 0x0a and packet[2] == 0x20: return

/** One central leaves while a notification to the other one waits for buffers. */
central-leaves-during-notify:
  provider := multi.TwoProvider
  provider.install
  ready := monitor.Latch
  leave := monitor.Latch
  responder := task::
    radio := provider.radio
    fixture.initialize-replies radio
    accept radio 1 0x234
    accept radio 2 0x235
    [0x234, 0x235].do: | handle/int |
      multi.att-in radio handle #[0x12, CCCD, 0, 1, 0]
      multi.att-out radio handle #[0x13]
    ready.set true
    leave.get
    sleep --ms=100
    // Until now the first central returned no buffers.
    links.ended radio 0x235
    sleep --ms=100
    8.repeat:
      links.completed radio 0x234
      sleep --ms=5
  adapter := ble.Adapter
  try:
    server := ble.GattServer
    service := server.add-service (ble.BleUuid "fff0")
    service.add-characteristic (ble.BleUuid "fff1") --write
    echo := service.add-characteristic (ble.BleUuid "fff2") --notify --read
    peripheral := adapter.peripheral server --advertisement=FLAGS
    2.repeat:
      connection := peripheral.accept
      task --background::
        connection.wait-closed
        connection.close
    ready.get
    leave.set true
    last := 0
    8.repeat: last = echo.notify #[it]
    expect-equals 1 last
  finally:
    responder.cancel
    adapter.close
    provider.uninstall

with-connection [block]:
  provider := central.Provider
  provider.install
  provider.radio.auto-disconnect = true
  responder := task::
    fixture.initialize-replies provider.radio
    fixture.status-reply provider.radio fixture.create-command
    provider.radio.received.add fixture.connection-event
  adapter := ble.Adapter
  try:
    connection := adapter.connect PEER --mtu=23
    block.call provider adapter connection
  finally:
    responder.cancel
    adapter.close
    provider.uninstall

/** Closing the adapter ends its connections. */
close-adapter-with-connection:
  with-connection: | provider adapter/ble.Adapter connection/ble.Connection |
    adapter.close
    expect connection.is-closed
    expect-equals 0 (held-sessions provider)
    expect-throw "BLE_CLOSED": adapter.connect PEER

/** An accept that is canceled at any point leaves no session behind. */
cancel-accept:
  [0, 5, 10, 20, 40, 80].do: | yields/int |
    provider := multi.TwoProvider
    provider.install
    responder := task::
      // The radio closes together with the last session.
      catch --unwind=(: it != "FAKE_CLOSED"):
        fixture.initialize-replies provider.radio
        while true: advertise provider.radio
    adapter := ble.Adapter
    try:
      server := ble.GattServer
      service := server.add-service (ble.BleUuid "fff0")
      10.repeat: service.add-characteristic (ble.BleUuid "fff1") --read
      peripheral := adapter.peripheral server --advertisement=FLAGS
      accepting := task:: peripheral.accept
      yields.repeat: yield
      accepting.cancel
      sleep --ms=100
      expect-equals 0 (held-sessions provider)
    finally:
      responder.cancel
      adapter.close
      provider.uninstall

held-sessions provider -> int:
  return (provider.sessions_.filter: it and not it.is-released).size

/** Nobody gets a canceled subscription, so it must end by itself. */
cancel-subscribe:
  with-connection: | provider adapter/ble.Adapter connection/ble.Connection |
    radio/fixture.FakeTransport := provider.radio
    enabling := monitor.Latch
    disabled := false
    responder := task::
      fixture.gatt-reply radio #[0x10, 1, 0, 255, 255, 0, 0x28] #[0x11, 6, 1, 0, 5, 0, 0xf0, 0xff]
      fixture.gatt-reply radio #[0x10, 6, 0, 255, 255, 0, 0x28] #[1, 0x10, 6, 0, 0x0a]
      fixture.gatt-reply radio #[8, 1, 0, 5, 0, 3, 0x28] #[9, 7, 2, 0, 0x1e, 3, 0, 0xf1, 0xff]
      fixture.gatt-reply radio #[8, 3, 0, 5, 0, 3, 0x28] #[1, 8, 3, 0, 0x0a]
      fixture.gatt-reply radio #[4, 4, 0, 5, 0] #[5, 1, 4, 0, 2, 0x29]
      fixture.gatt-reply radio #[4, 5, 0, 5, 0] #[1, 4, 5, 0, 0x0a]
      fixture.att-sent radio #[0x12, 4, 0, 1, 0]
      enabling.set true
      sleep --ms=50
      radio.received.add (fixture.att-event #[0x13])
      fixture.gatt-reply radio #[0x12, 4, 0, 0, 0] #[0x13]
      disabled = true
    characteristic := (connection.discover-service (ble.BleUuid "fff0")).discover-characteristics[0]
    subscribing := task:: characteristic.subscribe
    enabling.get
    subscribing.cancel
    sleep --ms=200
    // The peer was told that nobody listens, or the link ended.
    expect (disabled or connection.is-closed)
    responder.cancel
