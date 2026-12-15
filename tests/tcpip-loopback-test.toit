// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.udp as udp
import net.tcpip show *
import net.tcpip.effects show Effects TransmitEffect UdpErrorEffect
import net.tcpip.tcp show TcpConnection STATE-CLOSED STATE-ESTABLISHED
import net.tcpip.udp show UdpReceivePolicy

LOOPBACK ::= #[127, 0, 0, 1]
ADDRESS ::= #[10, 0, 0, 1]
HARDWARE ::= #[2, 0, 0, 0, 0, 1]

// A loopback socket must also work before the interface has carrier.
class OfflineLink extends VirtualLink:
  poll-event -> LinkEvent?: return null

main:
  test-sockets --unconfigured
  test-sockets --unconfigured --ipv6
  test-sockets --no-unconfigured
  test-address-and-link-changes
  test-simultaneous-close
  test-refused-udp
  print "OK"

test-sockets --unconfigured/bool --ipv6/bool=false:
  link := ipv6 ? OfflineLink : VirtualLink
  peer := VirtualLink
  link.connect peer
  policy := UdpReceivePolicy --max-datagram-size=4096
  network := unconfigured
      ? (StackNetwork.unconfigured "loopback" link HARDWARE --udp-policy=policy)
      : (StackNetwork "loopback" link (InterfaceConfig HARDWARE ADDRESS) --udp-policy=policy)
  address := ipv6 ? (net.IpAddress.parse "::1").raw : (unconfigured ? LOOPBACK : ADDRESS)
  host := ipv6 ? "::1" : (unconfigured ? "localhost" : "10.0.0.1")
  if ipv6: network.enable-ipv6
  try:
    with-timeout --ms=2000:
      listener := network.tcp-listen 8080
      client := network.tcp-connect host 8080
      server := listener.accept
      expect-equals address client.local-address.ip.raw
      expect-equals address client.peer-address.ip.raw
      expect-equals address server.local-address.ip.raw
      expect-equals client.local-address.port server.peer-address.port
      client.out.write "ping"
      expect-equals "ping" server.in.read.to-string
      server.out.write "pong"
      expect-equals "pong" client.in.read.to-string
      client.out.close
      expect-null server.in.read
      server.out.close
      expect-null client.in.read
      client.close
      server.close
      listener.close

      receiver := network.udp-open --port=9000
      sender := network.udp-open
      sender.connect (net.SocketAddress (net.IpAddress address) 9000)
      // Local UDP is independent of the Ethernet MTU.
      payload := ByteArray 4096: it & 0xff
      sender.write payload
      datagram := receiver.receive
      expect-equals payload datagram.data
      expect-equals address datagram.address.ip.raw
      expect-equals address sender.local-address.ip.raw
      expect-equals sender.local-address.port datagram.address.port
      receiver.send (udp.Datagram "echo".to-byte-array datagram.address)
      expect-equals "echo" sender.read.to-string
      receiver.close
      sender.close
  finally:
    network.close
  expect-equals 0 link.transmitted-count

test-address-and-link-changes:
  stack := Stack HARDWARE --ipv4=(Ipv4Configuration ADDRESS 24)
  effects := Effects
  now := 1_000_000
  stack.set-link-up true now effects
  listener := stack.tcp-listen 8000
  local := stack.tcp-connect LOOPBACK 8000 now effects
  own := stack.tcp-connect ADDRESS 8000 now effects
  stack.handle-timeouts now effects
  local-peer := stack.tcp-accept listener
  own-peer := stack.tcp-accept listener
  expect-equals STATE-ESTABLISHED local.state
  expect-equals STATE-ESTABLISHED own.state
  expect-equals LOOPBACK local-peer.local-address
  expect-equals ADDRESS own-peer.local-address

  stack.set-link-up false now effects
  now += 60_000_000
  stack.handle-timeouts now effects
  expect-equals STATE-ESTABLISHED local.state
  expect-equals STATE-ESTABLISHED own.state
  expect-tcp-delivery stack own own-peer now effects

  stack.set-link-up true now effects
  stack.set-ipv4-configuration (Ipv4Configuration #[10, 0, 0, 3] 24) now effects
  expect-equals STATE-CLOSED own.state
  expect-equals STATE-CLOSED own-peer.state
  expect-equals STATE-ESTABLISHED local.state
  expect-tcp-delivery stack local local-peer now effects
  effects.drain: expect (it is not TransmitEffect)
  expect-equals 0 stack.neighbor-count

expect-tcp-delivery stack/Stack sender/TcpConnection receiver/TcpConnection now/int effects/Effects:
  expect-equals 3 (stack.tcp-write sender "hey" now effects)
  stack.handle-timeouts now effects
  expect-equals "hey" (stack.tcp-read receiver now effects).to-string

test-simultaneous-close:
  stack := Stack HARDWARE
  effects := Effects
  now := 1_000_000
  listener := stack.tcp-listen 8000
  client := stack.tcp-connect LOOPBACK 8000 now effects
  stack.handle-timeouts now effects
  server := stack.tcp-accept listener
  stack.tcp-close-write client now effects
  stack.tcp-close-write server now effects
  stack.handle-timeouts now effects
  expect-equals STATE-CLOSED client.state
  expect-equals STATE-CLOSED server.state
  expect-equals 2 stack.time-wait-count
  expect (stack.next-deadline > now)
  stack.handle-timeouts stack.next-deadline effects
  expect-equals 0 stack.time-wait-count
  effects.drain: expect (it is not TransmitEffect)

test-refused-udp:
  stack := Stack HARDWARE
  effects := Effects
  sender := stack.udp-bind 0
  stack.udp-connect sender LOOPBACK 9000
  expect (stack.udp-send sender #[1, 2, 3] 1_000_000 effects).is-sent
  stack.handle-timeouts 1_000_000 effects
  error := effects.take-first
  expect (error is UdpErrorEffect)
  expect-equals "connection-refused" error.reason
  expect-equals LOOPBACK error.destination-address
  expect effects.is-empty
