// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests that `accept` of the Toit TCP/IP stack behaves like the one of the
// native sockets: it never returns null, and throws if the server socket is
// closed. Applications on the ESP32 reach the stack through the network
// service, so everything is tested with and without it.

import expect show *
import monitor
import net
import net.tcpip show *
import system.api.network show NetworkService NetworkServiceClient
import system.base.network show ProxyingNetworkServiceProvider

class TestProvider extends ProxyingNetworkServiceProvider:
  network/net.Interface

  constructor .network:
    super "tcpip/accept-test" --major=0 --minor=1
    provides NetworkService.SELECTOR --handler=this --tags=["tcpip-accept-test"]

  proxy-mask -> int:
    return NetworkService.PROXY-ADDRESS | NetworkService.PROXY-TCP

  open-network -> net.Interface: return network

  close-network network/net.Interface -> none: network.close

main:
  with-networks: | network peer | test-all network peer
  with-networks: | network peer | test-close-network network
  with-networks: | network peer |
    with-service network: test-all it peer
  with-networks: | network peer |
    with-service network: test-close-network it --stack-network=network
  print "OK"

with-networks [block]:
  link := VirtualLink
  peer-link := VirtualLink
  link.connect peer-link
  network := StackNetwork "a" link (InterfaceConfig #[2, 0, 0, 0, 0, 1] #[10, 0, 0, 1])
  peer := StackNetwork "b" peer-link (InterfaceConfig #[2, 0, 0, 0, 0, 2] #[10, 0, 0, 2])
  try:
    with-timeout --ms=20_000: block.call network peer
  finally:
    network.close
    peer.close

/** Calls the $block with a client that uses the $network through the service. */
with-service network/StackNetwork [block]:
  provider := TestProvider network
  provider.install
  try:
    client := NetworkServiceClient
        NetworkService.SELECTOR.restrict.allow --tag="tcpip-accept-test"
    client.open
    try:
      proxy := net.open --service=client
      block.call proxy
      proxy.close
    finally:
      client.close
  finally:
    provider.uninstall

test-all network/net.Interface peer/net.Interface:
  test-connections network peer
  test-close-while-waiting network
  test-closed network

/** Every `accept` returns a socket, also after the queue was empty. */
test-connections network/net.Interface peer/net.Interface:
  server := network.tcp-listen 0
  port := server.local-address.port
  // Two connections wait for the first `accept`.
  clients := List 2: peer.tcp-connect "10.0.0.1" port
  sleep --ms=20
  2.repeat:
    socket/any := server.accept
    expect-not-null socket
    socket.close
  // There are no more connections, so that `accept` waits.
  accepted := monitor.Latch
  task:: accepted.set server.accept
  sleep --ms=20
  expect-not accepted.has-value
  clients.add (peer.tcp-connect "10.0.0.1" port)
  socket/any := accepted.get
  expect-not-null socket
  socket.close
  clients.do: it.close
  server.close

/** Closing the server socket ends all waiting calls. */
test-close-while-waiting network/net.Interface:
  server := network.tcp-listen 0
  results := []
  2.repeat: task:: results.add (catch: server.accept)
  sleep --ms=20
  expect results.is-empty
  server.close
  while results.size < 2: sleep --ms=1
  expect-list-equals ["NOT_CONNECTED", "NOT_CONNECTED"] results

test-closed network/net.Interface:
  server := network.tcp-listen 0
  server.close
  2.repeat: expect-throw "NOT_CONNECTED": server.accept

/** Closing the network closes its server sockets. */
test-close-network network/net.Interface --stack-network/StackNetwork?=null:
  server := network.tcp-listen 0
  result := monitor.Latch
  task:: result.set (catch: server.accept)
  sleep --ms=20
  if stack-network: stack-network.close
  else: network.close
  expect-equals "NOT_CONNECTED" result.get
  expect-throw "NOT_CONNECTED": server.accept
  server.close
