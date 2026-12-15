// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can be
// found in the tests/LICENSE file.

import expect show *
import net
import net.modules.dns as dns
import net.tcp as tcp
import net.tcpip show InterfaceConfig StackNetwork VirtualLink
import net.udp as udp
import system.api.network show NetworkService NetworkServiceClient
import tls

import .tcpip-proxy-test show TestProvider
import .tls-no-net-test show TEST-LOCALHOST-CERT-DIRECTLY-SIGNED TEST-LOCALHOST-KEY-DIRECTLY-SIGNED TEST-ROOT-CERT

CLIENT-ADDRESS ::= #[192, 0, 2, 1]
PEER-ADDRESS ::= #[192, 0, 2, 2]
DNS-HOST ::= "lookup.stack.test"
TLS-HOST ::= "tls.stack.test"
TEST-TIMEOUT ::= Duration --s=5

class ConsumerProvider extends TestProvider:
  constructor link/VirtualLink:
    super link

  open-network -> net.Interface:
    return open-client-network link

open-client-network link/VirtualLink -> StackNetwork:
  config := InterfaceConfig #[2, 0, 0, 0, 0, 1] CLIENT-ADDRESS --dns-servers=[PEER-ADDRESS]
  return StackNetwork "consumer" link config

main:
  test-consumers --no-proxied
  test-consumers --proxied
  print "OK"

test-consumers --proxied/bool:
  client-link := VirtualLink
  peer-link := VirtualLink
  client-link.connect peer-link
  peer := StackNetwork "peer" peer-link (InterfaceConfig #[2, 0, 0, 0, 0, 2] PEER-ADDRESS)
  try:
    if proxied:
      provider := ConsumerProvider client-link
      provider.install
      try:
        client := NetworkServiceClient (NetworkService.SELECTOR.restrict.allow --tag="tcpip-test")
        client.open
        try:
          exercise-consumers (net.open --service=client) peer
        finally:
          client.close
      finally:
        provider.uninstall
    else:
      exercise-consumers (open-client-network client-link) peer
  finally:
    peer.close

exercise-consumers network/net.Interface peer/StackNetwork -> none:
  dns-server := peer.udp-open --port=53
  tls-server := peer.tcp-listen 0
  payload := ByteArray 4096: it & 0xff
  dns-task := task::
    serve-lookup dns-server DNS-HOST
    serve-lookup dns-server TLS-HOST
  tls-task := task::
    serve-tls tls-server.accept payload
  try:
    with-timeout TEST-TIMEOUT:
      // Exercise the DNS client's UDP path directly and the resolver used by TCP connect.
      resolver := dns.DnsClient [(net.IpAddress PEER-ADDRESS)]
      address := dns.dns-lookup DNS-HOST --network=network --client=resolver
      expect-equals PEER-ADDRESS address.raw
      raw := network.tcp-connect TLS-HOST tls-server.local-address.port
      socket := tls.Socket.client raw --server-name="localhost" --root-certificates=[TEST-ROOT-CERT]
          --handshake-timeout=TEST-TIMEOUT
      try:
        socket.keep-alive = true
        expect raw.keep-alive
        socket.handshake
        socket.out.write payload
        expect (socket.in.try-ensure-buffered payload.size)
        expect-equals payload (socket.in.read-bytes payload.size)
        expect-null socket.in.read
      finally:
        socket.close
  finally:
    dns-task.cancel
    tls-task.cancel
    tls-server.close
    dns-server.close
    network.close

serve-lookup server/udp.Socket host/string -> none:
  datagram := server.receive
  expect-equals CLIENT-ADDRESS datagram.address.ip.raw
  query := dns.decode-packet datagram.data
  expect-not query.is-response
  expect-equals 1 query.questions.size
  question/dns.Question := query.questions.first
  expect-equals host question.name
  expect-equals dns.RECORD-A question.type
  answer := dns.AResource host 60 (net.IpAddress PEER-ADDRESS)
  response := dns.create-dns-packet query.questions [answer] --id=query.id --is-response
  server.send (udp.Datagram response datagram.address)

serve-tls raw/tcp.Socket payload/ByteArray -> none:
  certificate := tls.Certificate TEST-LOCALHOST-CERT-DIRECTLY-SIGNED TEST-LOCALHOST-KEY-DIRECTLY-SIGNED
  socket := tls.Socket.server raw --certificate=certificate --handshake-timeout=TEST-TIMEOUT
  try:
    expect (socket.in.try-ensure-buffered payload.size)
    expect-equals payload (socket.in.read-bytes payload.size)
    socket.out.write payload
    socket.out.close
  finally:
    socket.close
