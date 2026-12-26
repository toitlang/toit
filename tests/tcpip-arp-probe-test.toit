// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.configuration show Ipv4Configuration
import net.tcpip.effects show *
import net.tcpip.neighbors show BROADCAST-HARDWARE-ADDRESS
import net.tcpip.packet show PacketView
import net.tcpip.stack show Stack
import net.tcpip.wire.arp as arp
import net.tcpip.wire.ethernet as ethernet

ADDRESS ::= #[10, 0, 0, 1]
PROBER ::= #[2, 0, 0, 0, 0, 9]
NO-ADDRESS ::= #[0, 0, 0, 0]

/** Another host must be able to find out that our address is taken (RFC 5227). */
main:
  stack := Stack #[2, 0, 0, 0, 0, 1] --ipv4=(Ipv4Configuration ADDRESS 24)
  effects := Effects
  stack.set-link-up true 0 effects
  while effects.take-first: null

  expect-equals FrameResult.REPLIED (probe stack effects ADDRESS).disposition
  effect/TransmitEffect := effects.take-first
  frame := ethernet.parse (PacketView effect.frame)
  expect-equals PROBER frame.destination
  reply := arp.parse frame.payload
  expect-equals arp.OPERATION-REPLY reply.operation
  expect-equals ADDRESS reply.sender-protocol
  expect-equals stack.hardware-address reply.sender-hardware
  expect-equals 0 stack.neighbor-count

  expect-equals FrameResult.DROPPED (probe stack effects #[10, 0, 0, 3]).disposition
  expect-null effects.take-first
  print "OK"

probe stack/Stack effects/Effects address/ByteArray -> FrameResult:
  request := arp.build-request PROBER NO-ADDRESS address
  frame := ethernet.build BROADCAST-HARDWARE-ADDRESS PROBER ethernet.ETHERTYPE-ARP (PacketView request)
  return stack.handle-frame frame 0 effects
