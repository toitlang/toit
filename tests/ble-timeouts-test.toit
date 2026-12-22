// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import ble.implementation_.att
import ble.implementation_.central
import ble.implementation_.connection
import ble.implementation_.hci
import expect show *
import monitor
import .ble-fixture as fixture
import .ble-multilink-test as links

/**
Tests that the host waits as long as the protocol allows before it gives up on
  a link or on the controller.
*/

FIRST ::= 0x234
SECOND ::= 0x235

main:
  with-timeout --ms=30_000:
    Task.group [
      :: unreachable-peer --no-abort,
      :: unreachable-peer --abort,
      :: slow-att-response,
      :: queued-command,
    ]

/**
Ends the link to a peer that is out of range.

The controller waits for the acknowledgment until the supervision timeout, which
  is four seconds here.
*/
unreachable-peer --abort/bool:
  radio := fixture.FakeTransport
  host := central.Central (hci.Controller radio) --link-limit=2 --acl-count=2
  responder := task::
    links.establish radio 1 FIRST
    links.establish radio 2 SECOND
    fixture.status-reply radio (hci.command-packet 0x0406 (connection.disconnect-parameters FIRST))
    sleep --ms=3_700
    links.ended radio FIRST
  try:
    first := host.connect (links.address 1) --address-type=1
    second := host.connect (links.address 2) --address-type=1
    if abort:
      host.abort first
      first.wait-disconnected
    else:
      host.disconnect first
    expect first.has-ended
    expect second.connected
    expect (not radio.closed)
  finally:
    responder.cancel
    host.close

/** The protocol gives a peer 30 seconds to answer. */
slow-att-response:
  radio := fixture.FakeTransport
  host := central.Central (hci.Controller radio)
  responder := task::
    fixture.status-reply radio fixture.create-command
    radio.received.add fixture.connection-event
    fixture.att-sent radio #[0x0a, 3, 0]
    sleep --ms=3_500
    radio.received.add (fixture.att-event #[0x0b, 42])
  try:
    client := att.Client host (host.connect #[1, 2, 3, 4, 5, 6] --address-type=1)
    expect-equals #[42] (client.read 3)
  finally:
    responder.cancel
    host.close

/** The time a command waits for its predecessor does not count. */
queued-command:
  radio := fixture.FakeTransport
  controller := hci.Controller radio
  responder := task::
    expect-equals (hci.command-packet hci.RESET #[]) radio.sent.take
    sleep --ms=600
    radio.received.add #[4, 0x0e, 4, 1, 3, 0x0c, 0]
    fixture.reply radio (hci.command-packet hci.RESET #[]) #[]
  try:
    done := monitor.Latch
    task::
      controller.command hci.RESET
      done.set true
    yield
    controller.command hci.RESET --timeout=(Duration --ms=400)
    done.get
  finally:
    responder.cancel
    controller.close
