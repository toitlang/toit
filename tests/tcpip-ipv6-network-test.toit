// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.modules.dns as dns
import net.tcp as tcp
import net.tcpip show InterfaceConfig Ipv4Configuration StackNetwork VirtualLink
import net.udp as udp

IPV4-A ::= #[10, 0, 0, 1]
IPV4-B ::= #[10, 0, 0, 2]
IPV6-A ::= net.IpAddress.parse "fd00::1"
IPV6-B ::= net.IpAddress.parse "fd00::2"

main:
  a-link := VirtualLink
  b-link := VirtualLink
  a-link.connect b-link
  a := StackNetwork "a" a-link (InterfaceConfig #[2, 0, 0, 0, 0, 1] IPV4-A)
  b := StackNetwork.unconfigured "b" b-link #[2, 0, 0, 0, 0, 2]
  try:
    expect-not a.ipv6-enabled
    expect-equals [] b.ipv6-addresses
    a.enable-ipv6 --address=IPV6-A
    b.enable-ipv6 --address=IPV6-B
    expect a.ipv6-enabled
    with-timeout --ms=5000:
      while a.ipv6-addresses.size != 2 or b.ipv6-addresses.size != 2: sleep --ms=10
    expect-equals (net.IpAddress IPV4-A) a.address
    expect-equals IPV6-B b.address
    expect-equals [IPV6-B] (a.resolve "fd00::2")
    with-timeout --ms=5000:
      test-dns a b
      test-dual-stack-sockets a b
      test-multicast a b
    print "OK"
  finally:
    a.close
    b.close

test-dual-stack-sockets a/StackNetwork b/StackNetwork:
  sender := a.udp-open
  receiver := b.udp-open --port=9000
  listener := b.tcp-listen 8080
  expect-equals IPV6-B listener.local-address.ip

  // Link-local UDP uses a link-local source even with a static address.
  local-a/net.IpAddress := a.ipv6-addresses.first
  local-b/net.IpAddress := b.ipv6-addresses.first
  sender.connect (net.SocketAddress local-b 9000)
  expect-equals 1452 sender.mtu
  expect-udp-transfer sender receiver local-a

  client := a.tcp-connect "fd00::2" 8080
  server := listener.accept
  expect-equals IPV6-A client.local-address.ip
  expect-equals IPV6-B server.local-address.ip
  expect-equals IPV6-A server.peer-address.ip
  expect-tcp-transfer client server

  // The existing listener and UDP socket can also receive IPv4 once configured.
  b.set-ipv4-configuration (Ipv4Configuration IPV4-B 24)
  sender.connect (net.SocketAddress (net.IpAddress IPV4-B) 9000)
  expect-equals 1472 sender.mtu
  expect-udp-transfer sender receiver (net.IpAddress IPV4-A)
  v4-client := a.tcp-connect "10.0.0.2" 8080
  v4-server := listener.accept
  expect-equals (net.IpAddress IPV4-B) v4-server.local-address.ip
  expect-tcp-transfer v4-client v4-server
  expect-tcp-transfer client server

  v4-client.close
  v4-server.close
  client.close
  server.close
  listener.close
  sender.close
  receiver.close

expect-udp-transfer sender/udp.Socket receiver/udp.Socket source/net.IpAddress:
  expect-equals source sender.local-address.ip
  sender.write "ping"
  received := receiver.receive
  expect-equals source received.address.ip
  expect-equals "ping" received.data.to-string
  receiver.send (udp.Datagram "pong".to-byte-array received.address)
  expect-equals "pong" sender.read.to-string

expect-tcp-transfer client/tcp.Socket server/tcp.Socket:
  client.out.write "ping"
  expect-equals "ping" server.in.read.to-string
  server.out.write "pong"
  expect-equals "pong" client.in.read.to-string

test-multicast a/StackNetwork b/StackNetwork:
  group := net.IpAddress.parse "ff02::1234"
  receiver := b.udp-open-multicast --port=9001
  receiver.multicast-add-membership group
  sender := a.udp-open
  sender.send (udp.Datagram "multicast".to-byte-array (net.SocketAddress group 9001))
  datagram := receiver.receive
  expect-equals a.ipv6-addresses.first datagram.address.ip
  expect-equals "multicast" datagram.data.to-string
  receiver.multicast-leave-membership group
  receiver.close
  sender.close

test-dns a/StackNetwork b/StackNetwork:
  server := a.udp-open --port=53
  host := "server.example"
  worker := task::
    datagram := server.receive
    query := dns.decode-packet datagram.data
    question/dns.Question := query.questions.first
    expect-equals dns.RECORD-AAAA question.type
    answer := dns.AResource host 60 IPV6-A
    response := dns.create-dns-packet query.questions [answer] --id=query.id --is-response
    server.send (udp.Datagram response datagram.address)
  try:
    resolver := dns.DnsClient [IPV6-A]
    result := dns.dns-lookup-multi host --network=b --client=resolver --no-accept-ipv4 --accept-ipv6
    expect-equals [IPV6-A] result
  finally:
    worker.cancel
    server.close
