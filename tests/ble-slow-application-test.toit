// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import ble.v2 as ble
import expect show *
import monitor
import .ble-compat-multi-peripheral-test as multi
import .ble-fixture as fixture
import .ble-next-peripheral-test as next

/**
Tests that a peer that writes faster than the application handles the values
  has to wait, instead of losing its connection.
*/

FIRST ::= 0x234

main:
  with-timeout --ms=20_000:
    slow-on-write

/** An `on-write` handler may take longer than the timeout of the other handlers. */
slow-on-write:
  provider := multi.TwoProvider
  provider.install
  done := monitor.Latch
  responder := task::
    failure := catch --trace:
      radio := provider.radio
      fixture.initialize-replies radio
      while true:
        packet/ByteArray := radio.sent.take
        radio.received.add #[4, 0x0e, 4, 1, packet[1], packet[2], 0]
        if packet[1] == 0x0a: break
      radio.received.add (multi.connected 1 FIRST)
      fixture.reply radio #[1, 0x0a, 0x20, 1, 0] #[]
      multi.link-setup radio FIRST
      4.repeat:
        multi.att-in radio FIRST #[0x12, 16, 0, it]
        multi.att-out radio FIRST #[0x13]
    done.set failure
  adapter := ble.Adapter
  try:
    server := ble.GattServer
    service := server.add-service (ble.BleUuid "fff0")
    written := []
    service.add-characteristic (ble.BleUuid "fff1") --write
        --on-write=:: | _ value/ByteArray |
          written.add value
          sleep --ms=300
    peripheral := adapter.peripheral server --advertisement=next.ADVERTISEMENT
        --handler-timeout=(Duration --ms=100)
    connection := peripheral.accept
    expect-null done.get
    while written.size < 4: sleep --ms=10
    expect-equals [#[0], #[1], #[2], #[3]] written
    expect (not connection.is-closed)
  finally:
    responder.cancel
    adapter.close
    provider.uninstall
