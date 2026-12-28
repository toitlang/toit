// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.configuration show Ipv4Configuration
import net.tcpip.effects show *
import net.tcpip.packet show PacketView
import net.tcpip.stack show Stack
import net.tcpip.udp show UdpEndpoint
import net.tcpip.wire.arp as arp
import net.tcpip.wire.ethernet as ethernet

SECOND ::= 1_000_000
PEER ::= #[10, 0, 0, 2]
PEER-MAC ::= #[2, 0, 0, 0, 0, 2]

main:
  test --answers
  test --no-answers
  test-unused
  print "OK"

class Host:
  stack/Stack
  effects/Effects := Effects
  endpoint/UdpEndpoint
  now/int := SECOND

  constructor:
    stack = Stack #[2, 0, 0, 0, 0, 1] --ipv4=(Ipv4Configuration #[10, 0, 0, 1] 24)
    endpoint = stack.udp-bind 5000
    stack.set-link-up true now effects
    send
    answer (take ethernet.ETHERTYPE-ARP).first
    expect-equals 1 (take ethernet.ETHERTYPE-IPV4).size

  send -> none:
    stack.udp-send-to endpoint PEER 9 #[1] now effects

  answer request/ethernet.EthernetFrame -> none:
    reply := arp.build-reply (arp.parse request.payload) PEER-MAC PEER
    frame := ethernet.build stack.hardware-address PEER-MAC ethernet.ETHERTYPE-ARP (PacketView reply)
    stack.handle-frame frame now effects

  /** Takes the pending frames, which must all have the given $type. */
  take type/int -> List:
    result := []
    effects.drain: | effect |
      if effect is TransmitEffect:
        frame := ethernet.parse (PacketView effect.frame --to=effect.length)
        expect-equals type frame.ether-type
        result.add frame
    return result

  advance us/int -> none:
    now += us
    stack.handle-timeouts now effects

/** A neighbor in use is asked again, while the traffic continues. */
test --answers/bool:
  host := Host
  host.advance 100 * SECOND
  host.send
  host.take ethernet.ETHERTYPE-IPV4
  host.advance 20 * SECOND
  3.repeat:
    requests := host.take ethernet.ETHERTYPE-ARP
    expect-equals 1 requests.size
    expect-equals PEER-MAC requests.first.destination
    host.send
    expect-equals 1 (host.take ethernet.ETHERTYPE-IPV4).size
    if answers:
      host.answer requests.first
      host.advance 100 * SECOND
      expect-equals 0 (host.take ethernet.ETHERTYPE-ARP).size
      host.send
      expect-equals 1 (host.take ethernet.ETHERTYPE-IPV4).size
      return
    host.advance SECOND
  // The neighbor is gone.
  expect-equals 0 host.stack.neighbor-count

/** A neighbor that isn't used is forgotten without more traffic. */
test-unused:
  host := Host
  host.advance 120 * SECOND
  expect-equals 0 (host.take ethernet.ETHERTYPE-ARP).size
  expect-equals 0 host.stack.neighbor-count
