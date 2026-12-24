// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import ble.implementation_.central
import ble.implementation_.hci
import expect show *
import monitor
import .ble-fixture as fixture
import .ble-hci-receive-flow-test as flow
import .ble-multilink-test as links

/**
Tests that an application that is slower than its peer slows the peer down,
  instead of losing the connection.
*/

FIRST ::= 0x234
SECOND ::= 0x235
WINDOW ::= 6

main:
  with-timeout --ms=20_000:
    slow-reader
    slow-reader-with-two-links
    stalled-link

/** A controller that only passes data on while it has credits, as with receive flow control. */
class Radio extends fixture.FakeTransport:
  credits/monitor.Semaphore ::= monitor.Semaphore --count=WINDOW
  available/int := WINDOW

  send packet/ByteArray -> none:
    if packet[0] == 1 and packet[1] == 0x35 and packet[2] == 0x0c:
      available++
      credits.up
      return
    super packet

  data handle/int value/int -> none:
    credits.down
    available--
    links.incoming this handle #[1, 0, 4, 0, value] --start

with-links count/int [block]:
  radio := Radio
  controller := hci.Controller radio
  responder := task::
    flow.initialize-radio radio --count=WINDOW
    links.establish radio 1 FIRST
    if count == 2: links.establish radio 2 SECOND
  host/central.Central? := null
  try:
    hci.initialize controller --receive-acl-packets=WINDOW
    host = central.Central controller --link-limit=count --acl-count=2
    first := host.connect (links.address 1) --address-type=1
    second := count == 2 ? (host.connect (links.address 2) --address-type=1) : null
    block.call radio first second
  finally:
    responder.cancel
    if host: host.close
    else: controller.close

/** The controller holds the data back when the only link reads slowly. */
slow-reader:
  with-links 1: | radio/Radio link/central.Link _ |
    sender := task:: 100.repeat: radio.data FIRST it
    100.repeat:
      expect-equals #[it] link.receive.payload
      if it < 40: sleep --ms=2
    expect link.connected
    // Below the limit of 32 for unread data.
    expect link.receive-high-water <= 16 + WINDOW
    expect-equals WINDOW radio.available
    sender.cancel

/** With two links, the slow one is still not ended, as long as the application reads. */
slow-reader-with-two-links:
  with-links 2: | radio/Radio first/central.Link second/central.Link |
    sender := task:: 40.repeat: radio.data FIRST it
    // Longer than the time after which a stalled link is ended.
    40.repeat:
      expect-equals #[it] first.receive.payload
      if it < 6: sleep --ms=500
    expect first.connected
    radio.data SECOND 42
    expect-equals #[42] second.receive.payload
    expect-equals WINDOW radio.available
    sender.cancel

/** A link that is not read at all must not stop the other one forever. */
stalled-link:
  with-links 2: | radio/Radio first/central.Link second/central.Link |
    (16 + WINDOW).repeat: radio.data FIRST it
    while radio.available > 0 or not second.connected: sleep --ms=1
    expect first.connected
    // Waits for a credit, which only comes back when the first link ends.
    radio.data SECOND 42
    expect-equals #[42] second.receive.payload
    expect-equals "L2CAP_RECEIVE_STALLED" first.error
    expect second.connected
    links.ended radio FIRST
    first.wait-disconnected
    10.repeat:
      radio.data SECOND it
      expect-equals #[it] second.receive.payload
    expect-equals WINDOW radio.available
