// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Connections that end during their setup, which is common at the edge of the
// range, don't end $Peripheral.accept.

import ble.implementation_.advertising-set
import ble.v2 as ble
import expect show *
import .ble-fixture as fixture
import .ble-next-peripheral-test as peripheral-fixture
import .ble-peripheral-test show reply

main:
  with-timeout --ms=10_000:
    provider := peripheral-fixture.Provider
    provider.install
    responder := task::
      // The reasons are "connection failed to be established" and "remote user
      // terminated".
      lose (provider.radios.receive as fixture.FakeTransport) --reason=0x3e
      lose (provider.radios.receive as fixture.FakeTransport) --reason=0x13
      radio/fixture.FakeTransport := provider.radios.receive
      fixture.initialize-replies radio
      peripheral-fixture.accept radio
      radio.received.add #[4, 5, 4, 0, 0x34, 2, 0x08]
    adapter := ble.Adapter
    try:
      server := ble.GattServer
      service := server.add-service (ble.BleUuid "fff0")
      service.add-characteristic (ble.BleUuid "fff1") --read --value=#[1]
      peripheral := adapter.peripheral server --advertisement=peripheral-fixture.ADVERTISEMENT
      connection := peripheral.accept
      expect-equals ble.DisconnectReason.TIMEOUT connection.wait-closed.code
      connection.close
    finally:
      adapter.close
      responder.cancel
      provider.uninstall

/** Accepts a connection that ends before it was set up. */
lose radio/fixture.FakeTransport --reason/int -> none:
  fixture.initialize-replies radio
  reply radio 0x2006 (advertising-set.parameters)
  reply radio 0x2008 (advertising-set.data peripheral-fixture.RAW-ADVERTISEMENT)
  reply radio 0x2009 (advertising-set.data #[])
  reply radio 0x200a #[1]
  event := fixture.connection-event.copy
  event[7] = 1
  radio.received.add event
  radio.received.add #[4, 5, 4, 0, 0x34, 2, reason]
