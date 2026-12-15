// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.stack show Stack
import net.tcpip.configuration show Ipv4Configuration
import net.tcpip.dhcp4 show *
import net.tcpip.dhcp4-server show DhcpServerConfig
import net.tcpip.effects show *
import net.tcpip.packet show PacketView
import net.tcpip.wire.arp as arp
import net.tcpip.wire.ethernet as ethernet

/** A server stack and a client stack on one link. */
class Pair:
  server/Stack
  client/Stack
  server-effects/Effects := Effects
  client-effects/Effects := Effects
  now/int := 1_000_000
  client-events/List := []
  server-events/List := []
  client-frames/List := []

  constructor:
    server = Stack #[2, 0, 0, 0, 0, 1] --ipv4=(Ipv4Configuration #[192, 168, 4, 1] 24)
    client = Stack #[2, 0, 0, 0, 0, 2]
    server.set-link-up true now server-effects
    client.set-link-up true now client-effects

  step -> bool:
    moved := false
    while effect := server-effects.take-first:
      if effect is TransmitEffect:
        moved = true
        client.handle-frame effect.frame now client-effects
      else: server-events.add effect
    while effect := client-effects.take-first:
      if effect is TransmitEffect:
        moved = true
        client-frames.add effect.frame
        server.handle-frame effect.frame now server-effects
      else: client-events.add effect
    return moved

  run --until/Lambda --max-us/int=600_000_000 -> none:
    limit := now + max-us
    while not until.call:
      while step: null
      if until.call: return
      // The condition may have issued commands; deliver their frames before
      // advancing the clock.
      if step: continue
      next := earliest server.next-deadline client.next-deadline
      if not next or next > limit: throw "STALLED at $now"
      if next > now: now = next
      server.handle-timeouts now server-effects
      client.handle-timeouts now client-effects

  earliest x/int? y/int? -> int?:
    if not x: return y
    if not y: return x
    return min x y

main:
  test-acquire-renew-release
  test-conflict-and-decline
  test-no-server
  print "OK"

test-acquire-renew-release:
  pair := Pair
  pair.server.start-dhcp-server pair.now pair.server-effects
      --config=(DhcpServerConfig --pool-size=4 --lease-seconds=600)
  pair.client.start-dhcp pair.now pair.client-effects --hostname="toit-test"
  expect-equals DHCP-SELECTING pair.client.dhcp-state
  start := pair.now
  pair.run --until=:: pair.client.is-ipv4-configured
  expect-equals DHCP-BOUND pair.client.dhcp-state
  config := pair.client.ipv4-configuration
  expect-equals #[192, 168, 4, 2] config.address
  expect-equals 24 config.prefix-length
  expect-equals [#[192, 168, 4, 1]] config.gateways
  expect-equals [#[192, 168, 4, 1]] config.dns-servers
  // One ARP probe and one announcement were sent; binding took the probe wait.
  while pair.step: null
  probes := pair.client-frames.filter: | frame/ByteArray |
    parsed := ethernet.parse (PacketView frame)
    parsed.ether-type == ethernet.ETHERTYPE-ARP
  expect-equals 2 probes.size
  expect (pair.now - start) >= 500_000
  expect (pair.now - start) < 2_000_000
  expect-equals 1 (pair.server.dhcp-server-active-leases pair.now)
  changed := pair.client-events.filter: it is ConfigurationChangedEffect
  expect-equals "dhcp-bound" changed.last.reason
  // The address works: ARP resolution against the server.
  endpoint := pair.client.udp-bind 5000
  pair.client.udp-send-to endpoint #[192, 168, 4, 1] 9 "x".to-byte-array pair.now pair.client-effects
  pair.run --until=:: pair.client.neighbor-count == 1 and pair.server.neighbor-count == 1
  // Renewal at T1 (300 s) keeps the address without re-probing.
  lease := pair.client.dhcp-lease
  acquired := lease.acquired-us
  pair.run --until=:: pair.client.dhcp-state == DHCP-RENEWING
  expect (pair.now >= acquired + 300_000_000)
  pair.run --until=:: pair.client.dhcp-state == DHCP-BOUND
  expect-equals #[192, 168, 4, 2] pair.client.ipv4-configuration.address
  expect (pair.client.dhcp-lease.acquired-us > acquired)
  // Stop releases the lease on the server.
  pair.client.stop-dhcp pair.now pair.client-effects
  expect-not pair.client.is-ipv4-configured
  while pair.step: null
  expect-equals 0 (pair.server.dhcp-server-active-leases pair.now)

test-conflict-and-decline:
  pair := Pair
  pair.server.start-dhcp-server pair.now pair.server-effects --config=(DhcpServerConfig --pool-size=4)
  pair.client.start-dhcp pair.now pair.client-effects
  pair.run --until=:: pair.client.dhcp-state == DHCP-PROBING
  candidate := pair.client.dhcp-lease
  expect-null candidate
  // Another host answers the probe: claims 192.168.4.2.
  reply := arp.build-request #[2, 0, 0, 0, 0, 9] #[192, 168, 4, 2] #[192, 168, 4, 2]
  frame := ethernet.build #[0xff, 0xff, 0xff, 0xff, 0xff, 0xff] #[2, 0, 0, 0, 0, 9] ethernet.ETHERTYPE-ARP (PacketView reply)
  pair.client.handle-frame frame pair.now pair.client-effects
  expect-equals DHCP-INIT pair.client.dhcp-state
  // The DECLINE reaches the server, which blocks the address; the client
  // restarts after the decline delay and gets the next address.
  pair.run --until=:: pair.client.is-ipv4-configured
  expect-equals #[192, 168, 4, 3] pair.client.ipv4-configuration.address

test-no-server:
  pair := Pair
  pair.client.start-dhcp pair.now pair.client-effects
  discovers := 0
  pair.run --max-us=200_000_000 --until=::
    discovers = pair.client-frames.size
    pair.now > 1_000_000 + 130_000_000
  // Backoff 2, 4, 8, 16, 32, 64 seconds (plus jitter): about six retransmissions.
  expect (5 <= discovers <= 8)
  expect-equals DHCP-SELECTING pair.client.dhcp-state
