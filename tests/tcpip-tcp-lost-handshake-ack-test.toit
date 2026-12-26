// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.effects show TransmitEffect
import net.tcpip.tcp show *

import .tcpip-tcp-test show Pair

/** The final ACK of the handshake and the first data segment are lost. */
main:
  pair := Pair
  listener := pair.b.tcp-listen 80
  client := pair.a.tcp-connect #[10, 0, 0, 2] 80 pair.now pair.a-effects
  while client.state == STATE-SYN-SENT: pair.step
  data := ByteArray 2 * 1460: it & 0xff
  pair.a.tcp-write client data pair.now pair.a-effects
  frames := []
  pair.a-effects.drain: if it is TransmitEffect: frames.add it.frame
  expect-equals 3 frames.size
  pair.b.handle-frame frames.last pair.now pair.b-effects
  pair.pump
  expect-equals STATE-ESTABLISHED client.state
  server := pair.b.tcp-accept listener
  expect-not-null server
  received := #[]
  pair.run --until=::
    while chunk := pair.b.tcp-read server pair.now pair.b-effects: received += chunk
    received.size == data.size
  expect-equals data received
  print "OK"
