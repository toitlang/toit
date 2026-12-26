// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net show IpAddress
import net.tcpip.effects show *
import net.tcpip.stack show Stack
import net.tcpip.tcp show *

CLIENT-ADDRESS ::= (IpAddress.parse "2001:db8::1").raw
SERVER-ADDRESS ::= (IpAddress.parse "2001:db8::2").raw

/** Two IPv6 stacks with an established connection. */
class Pair:
  a/Stack := Stack #[2, 0, 0, 0, 0, 1]
  b/Stack := Stack #[2, 0, 0, 0, 0, 2]
  a-effects/Effects := Effects
  b-effects/Effects := Effects
  now/int := 0
  drop-every/int := 0
  frame-count_/int := 0
  client/TcpConnection? := null
  server/TcpConnection? := null

  constructor:
    a.set-link-up true now a-effects
    b.set-link-up true now b-effects
    a.enable-ipv6 now a-effects --address=CLIENT-ADDRESS
    b.enable-ipv6 now b-effects --address=SERVER-ADDRESS
    5.repeat:
      advance 1_000_000
      pump
    listener := b.tcp-listen 80
    client = a.tcp-connect SERVER-ADDRESS 80 now a-effects
    pump
    server = b.tcp-accept listener

  advance us/int -> none:
    now += us
    a.handle-timeouts now a-effects
    b.handle-timeouts now b-effects

  frames effects/Effects -> List:
    result := []
    effects.drain: if it is TransmitEffect: result.add it.frame
    return result

  pump -> none:
    while true:
      from-a := frames a-effects
      from-b := frames b-effects
      if from-a.is-empty and from-b.is-empty: return
      from-a.do: if not drop_: b.handle-frame it now b-effects
      from-b.do: if not drop_: a.handle-frame it now a-effects

  drop_ -> bool:
    return drop-every > 0 and ++frame-count_ % drop-every == 0

main:
  test-transfer 0
  test-transfer 7
  test-corrupted-frames
  print "OK"

test-transfer drop-every/int:
  pair := Pair
  pair.drop-every = drop-every
  data := ByteArray 50_000: (it * 7 + it / 253) & 0xff
  to-server := #[]
  to-client := #[]
  sent := 0
  returned := 0
  while to-server.size < data.size or to-client.size < data.size:
    expect pair.now < 600_000_000
    if sent < data.size:
      sent += pair.a.tcp-write pair.client data pair.now pair.a-effects --from=sent
    if returned < data.size:
      returned += pair.b.tcp-write pair.server data pair.now pair.b-effects --from=returned
    pair.pump
    while chunk := pair.b.tcp-read pair.server pair.now pair.b-effects: to-server += chunk
    while chunk := pair.a.tcp-read pair.client pair.now pair.a-effects: to-client += chunk
    pair.pump
    pair.advance 10_000
  expect-equals data to-server
  expect-equals data to-client

/** A single wrong bit in a header or in the data must not get through. */
test-corrupted-frames:
  pair := Pair
  pair.a.tcp-write pair.client "hello" pair.now pair.a-effects
  frame := (pair.frames pair.a-effects).first
  expect-equals 14 + 40 + 20 + 5 frame.size
  frame.size.repeat: | index |
    // The source hardware address, the traffic class, the flow label and the
    // hop limit aren't covered by a check.
    if 6 <= index < 12 or 15 <= index < 18 or index == 21: continue.repeat
    8.repeat: | bit |
      if index == 14 and bit < 4: continue.repeat
      corrupted := frame.copy
      corrupted[index] ^= 1 << bit
      pair.b.handle-frame corrupted pair.now pair.b-effects
      expect-equals 0 pair.server.unread-bytes
  // Neither do truncated frames.
  frame.size.repeat:
    pair.b.handle-frame frame[..it].copy pair.now pair.b-effects
    expect-equals 0 pair.server.unread-bytes
  // Padding is fine.
  pair.b.handle-frame (frame + #[1, 2, 3]) pair.now pair.b-effects
  expect-equals "hello" (pair.b.tcp-read pair.server pair.now pair.b-effects).to-string
