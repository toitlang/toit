// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import ble.implementation_.central
import ble.implementation_.connection
import ble.implementation_.hci
import expect show *
import monitor
import .ble-fixture as fixture
import .ble-multilink-test as links

/**
Tests that an interrupted operation leaves neither an unknown link behind, nor
  ends a link without need.
*/

main:
  with-timeout --ms=10_000:
    connect --cancel
    connect --no-cancel
    wait-for-credit

/** Interrupts the PHY request, which is the last step of connecting. */
connect --cancel/bool:
  radio := fixture.FakeTransport
  radio.auto-features = #[1, 1, 0, 0, 0, 0, 0, 0]
  host := central.Central (hci.Controller radio) --phy-2m
  requested := monitor.Latch
  responder := task::
    links.establish radio 1 0x234
    // LE Set PHY, answered after the caller gave up.
    expect-equals #[1, 0x32, 0x20] radio.sent.take[..3]
    requested.set true
    sleep --ms=100
    radio.received.add #[4, 15, 4, 0, 1, 0x32, 0x20]
    fixture.status-reply radio (hci.command-packet 0x0406 (connection.disconnect-parameters 0x234))
    links.ended radio 0x234
    links.establish radio 2 0x235
    expect-equals #[1, 0x32, 0x20] radio.sent.take[..3]
    radio.received.add #[4, 15, 4, 0, 1, 0x32, 0x20]
  try:
    if cancel:
      ended := monitor.Latch
      connecting := task::
        try:
          host.connect (links.address 1) --address-type=1
        finally:
          critical-do: ended.set true
      requested.get
      connecting.cancel
      ended.get
    else:
      expect-throw DEADLINE-EXCEEDED-ERROR:
        host.connect (links.address 1) --address-type=1 --timeout=(Duration --ms=50)
    // The only link slot is free again.
    link := host.connect (links.address 2) --address-type=1
    expect link.connected
  finally:
    responder.cancel
    host.close

/** Interrupts a sender that waits for the controller's first free buffer. */
wait-for-credit:
  radio := fixture.FakeTransport
  host := central.Central (hci.Controller radio) --acl-count=1
  responder := task:: links.establish radio 1 0x234
  try:
    link := host.connect (links.address 1) --address-type=1
    host.send link 4 #[1]
    expect-equals #[1] radio.sent.take[9..]
    expect-throw DEADLINE-EXCEEDED-ERROR:
      with-timeout --ms=20: host.send link 4 #[2]
    expect link.connected
    links.completed radio 0x234
    host.send link 4 #[3]
    expect-equals #[3] radio.sent.take[9..]
  finally:
    responder.cancel
    host.close
