// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import ble.implementation_.central
import ble.implementation_.hci
import ble.implementation_.receive-bounds show ReceiveBounds
import expect show *
import .ble-fixture as fixture
import .ble-hci-receive-flow-test as flow
import .ble-multilink-test as links

/**
Tests that the controller gets back the credits of packets that were not
  processed yet when their link ended.
*/

WINDOW ::= 6
HANDLE ::= 0x234

class Radio extends fixture.FakeTransport implements ReceiveBounds:
  /** The credits that the controller has. It never takes any back on its own. */
  credits/int := WINDOW

  max-packet-size -> int: return 1029
  receive-queue-capacity -> int?: return 16
  keeps-credits-of-ended-links -> bool: return true

  send packet/ByteArray -> none:
    if packet[0] == 1 and packet[1] == 0x35 and packet[2] == 0x0c:
      expect-equals 1 packet[4]
      expect-equals HANDLE (packet[5] | packet[6] << 8)
      credits += packet[7] | packet[8] << 8
      return
    super packet

  data value/int -> none:
    credits--
    links.incoming this HANDLE #[1, 0, 4, 0, value] --start

main:
  with-timeout --ms=20_000:
    radio := Radio
    controller := hci.Controller radio
    host/central.Central? := null
    responder := task::
      flow.initialize-radio radio --count=WINDOW
      5.repeat: links.establish radio 1 HANDLE
    try:
      hci.initialize controller --receive-acl-packets=WINDOW
      host = central.Central controller --link-limit=1 --acl-count=2
      5.repeat: | round/int |
        link := host.connect (links.address 1) --address-type=1
        // Without a pause the host sees the end of the link before it
        // processes the data. The last packet arrives after the end.
        round.repeat: radio.data it
        links.ended radio HANDLE
        radio.data 42
        link.wait-disconnected
        while radio.credits != WINDOW: sleep --ms=1
    finally:
      responder.cancel
      if host: host.close
      else: controller.close
