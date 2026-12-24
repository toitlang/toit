// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import ble.implementation_.att
import ble.implementation_.central
import ble.implementation_.hci
import expect show *
import .ble-fixture as fixture
import .ble-hci-receive-flow-test as flow
import .ble-multilink-test as links

/**
Tests that packets about a link that ended, and events with odd content, only
  affect the link they belong to.
*/

FIRST ::= 0x234
SECOND ::= 0x235

main:
  with-timeout --ms=20_000:
    [false, true].do: | receive-flow/bool |
      // LE Connection Update Complete, with success and with an error.
      after-disconnect #[4, 0x3e, 10, 3, 0, 0x34, 2, 24, 0, 0, 0, 0x90, 1] --receive-flow=receive-flow
      after-disconnect #[4, 0x3e, 10, 3, 0x3e, 0x34, 2, 0, 0, 0, 0, 0, 0] --receive-flow=receive-flow
      // Encryption Change and LE Long Term Key Request.
      after-disconnect #[4, 8, 4, 0x3e, 0x34, 2, 0] --receive-flow=receive-flow
      after-disconnect #[4, 0x3e, 13, 5, 0x34, 2, 0, 0, 0, 0, 0, 0, 0, 0, 0, 0] --receive-flow=receive-flow
      // Data.
      after-disconnect #[2, 0x34, 0x22, 5, 0, 1, 0, 4, 0, 0x0a] --receive-flow=receive-flow
    // Host Number Of Completed Packets for a handle that is gone.
    after-disconnect #[4, 0x0e, 4, 1, 0x35, 0x0c, 0x12] --receive-flow
    odd-parameters
    unknown-events
    unknown-channel

with-links --receive-flow/bool=false [block]:
  radio := fixture.FakeTransport
  controller := hci.Controller radio
  responder := task::
    if receive-flow: flow.initialize-radio radio --count=6
    links.establish radio 1 FIRST
    links.establish radio 2 SECOND
  host/central.Central? := null
  try:
    if receive-flow: hci.initialize controller --receive-acl-packets=6
    host = central.Central controller --link-limit=2 --acl-count=2
    first := host.connect (links.address 1) --address-type=1
    second := host.connect (links.address 2) --address-type=1
    block.call radio first second
    // The other link still carries data.
    links.incoming radio SECOND #[1, 0, 4, 0, 0xbb] --start
    expect-equals #[0xbb] second.receive.payload
    expect second.connected
    expect (not radio.closed)
  finally:
    responder.cancel
    if host: host.close
    else: controller.close

after-disconnect packet/ByteArray --receive-flow/bool:
  with-links --receive-flow=receive-flow: | radio/fixture.FakeTransport first/central.Link _ |
    links.ended radio FIRST
    radio.received.add packet
    expect-equals 0x13 first.wait-disconnected

odd-parameters:
  with-links: | radio/fixture.FakeTransport first/central.Link second/central.Link |
    // An interval of 6.25 ms, below the range of the specification.
    radio.received.add #[4, 0x3e, 10, 3, 0, 0x34, 2, 5, 0, 0, 0, 0x90, 1]
    links.incoming radio FIRST #[1, 0, 4, 0, 0xaa] --start
    expect-equals #[0xaa] first.receive.payload
    expect-equals 5 first.parameters.interval

unknown-events:
  with-links: | radio/fixture.FakeTransport _ _ |
    40.repeat:
      radio.received.add #[4, 0xff, 1, it]
      yield

unknown-channel:
  radio := fixture.FakeTransport
  host := central.Central (hci.Controller radio)
  responder := task::
    fixture.status-reply radio fixture.create-command
    radio.received.add fixture.connection-event
    radio.received.add (fixture.att-event #[1, 2] --channel=0x3e)
    fixture.gatt-reply radio #[0x0a, 3, 0] #[0x0b, 42]
  try:
    client := att.Client host (host.connect #[1, 2, 3, 4, 5, 6] --address-type=1)
    expect-equals #[42] (client.read 3)
  finally:
    responder.cancel
    host.close
