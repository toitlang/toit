// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import net
import net.tcp
import system.api.network show NetworkService NetworkServiceClient
import system.base.network show ProxyingNetworkServiceProvider
import system.services show ServiceProvider

/**
Tests that a connection isn't lost if an accept on a socket that goes through a
  network service is interrupted.

The provider might already have accepted the connection at that time.
*/

TAG ::= "interrupted-accept-test-$(random 1024)"

main:
  service := ProxyService
  service.install
  client := (NetworkServiceClient (NetworkService.SELECTOR.restrict.allow --tag=TAG)).open
      as NetworkServiceClient
  network := net.open --service=client
  // The peers must not depend on the provider.
  peer-network := net.open

  test-timeout network peer-network service
  test-cancel network peer-network service
  test-close-unclaimed network peer-network service
  test-close-while-interrupted network peer-network service
  test-close-after-timeout network peer-network service
  test-nothing-accepted network peer-network
  test-stuck-provider network peer-network service

  peer-network.close
  network.close
  service.uninstall

/** Connects to the $server, and lets an accept time out before it gets the answer. */
interrupted-accept server/tcp.ServerSocket peer-network/net.Client service/ProxyService -> tcp.Socket:
  // The provider has the connection, so it isn't interested in the cancelation anymore.
  service.when-accepted = :: critical-do --no-respect-deadline: sleep --ms=200
  peer := peer-network.tcp-connect "127.0.0.1" server.local-address.port
  expect-throw DEADLINE-EXCEEDED-ERROR: with-timeout --ms=100: server.accept
  service.when-accepted = null
  return peer

/** Tests that the next accept returns the connection. */
test-timeout network/net.Client peer-network/net.Client service/ProxyService:
  server := network.tcp-listen 0
  peer := interrupted-accept server peer-network service
  expect-exchange server peer
  // The one after that gets a new connection.
  peer = peer-network.tcp-connect "127.0.0.1" server.local-address.port
  expect-exchange server peer
  server.close

test-cancel network/net.Client peer-network/net.Client service/ProxyService:
  server := network.tcp-listen 0
  done := monitor.Latch
  acceptor := task::
    try:
      server.accept
    finally:
      critical-do: done.set true
  service.when-accepted = :: acceptor.cancel
  peer := peer-network.tcp-connect "127.0.0.1" server.local-address.port
  with-timeout --ms=10_000: done.get
  service.when-accepted = null
  expect-exchange server peer
  server.close

/** Tests that a connection that nobody takes is closed with the server. */
test-close-unclaimed network/net.Client peer-network/net.Client service/ProxyService:
  server := network.tcp-listen 0
  peer := interrupted-accept server peer-network service
  server.close
  expect-closed peer

test-close-while-interrupted network/net.Client peer-network/net.Client service/ProxyService:
  server := network.tcp-listen 0
  task::
    sleep --ms=150
    server.close
  peer := interrupted-accept server peer-network service
  expect-closed peer

/** Tests that the connection is closed if the deadline has passed when the server is closed. */
test-close-after-timeout network/net.Client peer-network/net.Client service/ProxyService:
  server := network.tcp-listen 0
  service.when-accepted = :: critical-do --no-respect-deadline: sleep --ms=200
  peer := peer-network.tcp-connect "127.0.0.1" server.local-address.port
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=100:
      try:
        server.accept
      finally:
        server.close
  service.when-accepted = null
  expect-closed peer

/** Tests that an accept can be interrupted when there is no connection. */
test-nothing-accepted network/net.Client peer-network/net.Client:
  server := network.tcp-listen 0
  3.repeat:
    expect-throw DEADLINE-EXCEEDED-ERROR: with-timeout --ms=10: server.accept
  peer := peer-network.tcp-connect "127.0.0.1" server.local-address.port
  expect-exchange server peer
  server.close

/** Tests that the provider closes a connection if the client doesn't wait for it any longer. */
test-stuck-provider network/net.Client peer-network/net.Client service/ProxyService:
  server := network.tcp-listen 0
  service.when-accepted = :: critical-do --no-respect-deadline: sleep --ms=6_000
  peer := peer-network.tcp-connect "127.0.0.1" server.local-address.port
  expect-throw DEADLINE-EXCEEDED-ERROR: with-timeout --ms=100: server.accept
  service.when-accepted = null
  expect-closed peer
  // The server still works.
  peer = peer-network.tcp-connect "127.0.0.1" server.local-address.port
  expect-exchange server peer
  server.close

expect-exchange server/tcp.ServerSocket peer/tcp.Socket:
  socket := with-timeout --ms=5_000: server.accept
  peer.out.write "request"
  expect-equals "request" (with-timeout --ms=5_000: socket.in.read-string 7)
  socket.out.write "response"
  expect-equals "response" (with-timeout --ms=5_000: peer.in.read-string 8)
  socket.close
  peer.close

expect-closed peer/tcp.Socket:
  expect-null (with-timeout --ms=5_000: peer.in.read)
  peer.close

class ProxyService extends ProxyingNetworkServiceProvider:
  /** Is called after a connection has been accepted, before the client gets it. */
  when-accepted/Lambda? := null

  constructor:
    super "system/network/interrupted-accept-test" --major=1 --minor=0
    provides NetworkService.SELECTOR
        --handler=this
        --priority=ServiceProvider.PRIORITY-UNPREFERRED
        --tags=[TAG]

  proxy-mask -> int: return NetworkService.PROXY-TCP
  open-network -> net.Interface: return net.open
  close-network network/net.Interface -> none: network.close

  handle index/int arguments/any --gid/int --client/int -> any:
    result := super index arguments --gid=gid --client=client
    if index == NetworkService.TCP-ACCEPT-INDEX and when-accepted: when-accepted.call
    return result
