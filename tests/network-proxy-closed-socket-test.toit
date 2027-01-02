// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import net
import net.tcp
import net.udp
import system.api.network show NetworkService NetworkServiceClient
import system.base.network show ProxyingNetworkServiceProvider
import system.services show ServiceProvider

/**
Tests that sockets that go through a network service behave like other sockets
  when they are used after, or while, the program closes them.
*/

TAG ::= "closed-socket-test-$(random 1024)"

main:
  test net.open
  service := ProxyService
  service.install
  client := (NetworkServiceClient (NetworkService.SELECTOR.restrict.allow --tag=TAG)).open
      as NetworkServiceClient
  test (net.open --service=client)
  service.uninstall

test network/net.Client:
  test-tcp network
  test-tcp-server network
  test-udp network
  test-close-while-waiting network
  network.close

test-tcp network/net.Client:
  with-connection network: | socket/tcp.Socket |
    socket.close
    expect-not-connected: socket.read
    expect-not-connected: socket.in.read
    expect-not-connected: socket.write "x"
    expect-not-connected: socket.out.write "x"
    expect-not-connected: socket.no-delay
    expect-not-connected: socket.no-delay = true
    expect-not-connected: socket.local-address
    expect-not-connected: socket.peer-address
    // Nothing to do anymore.
    socket.out.close
    socket.close

test-tcp-server network/net.Client:
  server := network.tcp-listen 0
  server.close
  expect-not-connected: server.accept
  expect-not-connected: server.local-address
  server.close

test-udp network/net.Client:
  socket := network.udp-open
  address := net.SocketAddress (net.IpAddress #[127, 0, 0, 1]) 9
  socket.close
  expect-not-connected: socket.receive
  expect-not-connected: socket.send (udp.Datagram #[1] address)
  expect-not-connected: socket.connect address
  expect-not-connected: socket.broadcast
  expect-not-connected: socket.broadcast = true
  expect-not-connected: socket.local-address
  socket.close

/** Closes sockets, while a different task waits for them. */
test-close-while-waiting network/net.Client:
  with-connection network: | socket/tcp.Socket |
    expect-equals "NOT_CONNECTED"
        result-when-closed socket: socket.read

  server := network.tcp-listen 0
  expect-equals "NOT_CONNECTED"
      result-when-closed server: server.accept

  socket := network.udp-open
  expect-null
      result-when-closed socket: socket.receive

/** Returns the result of the block, or the exception. */
result-when-closed socket/any [block] -> any:
  task::
    sleep --ms=50
    socket.close
  result := null
  exception := catch: with-timeout --ms=5_000: result = block.call
  return exception or result

with-connection network/net.Client [block] -> none:
  server := network.tcp-listen 0
  accepted := monitor.Latch
  task:: accepted.set server.accept
  socket := network.tcp-connect "localhost" server.local-address.port
  try:
    block.call socket
  finally:
    socket.close
    accepted.get.close
    server.close

expect-not-connected [block]:
  expect-throw "NOT_CONNECTED" block

class ProxyService extends ProxyingNetworkServiceProvider:
  constructor:
    super "system/network/closed-socket-test" --major=1 --minor=0
    provides NetworkService.SELECTOR
        --handler=this
        --priority=ServiceProvider.PRIORITY-UNPREFERRED
        --tags=[TAG]

  proxy-mask -> int:
    return NetworkService.PROXY-TCP | NetworkService.PROXY-UDP

  open-network -> net.Interface:
    return net.open

  close-network network/net.Interface -> none:
    network.close
