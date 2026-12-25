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
Tests that no data is lost if a read on a socket that goes through a network
  service is interrupted.

The provider might already have taken the data from its socket at that time.
*/

TAG ::= "interrupted-read-test-$(random 1024)"

main:
  service := ProxyService
  service.install
  client := (NetworkServiceClient (NetworkService.SELECTOR.restrict.allow --tag=TAG)).open
      as NetworkServiceClient
  network := net.open --service=client

  [true, false].do: | cancel/bool |
    test-tcp network service --cancel=cancel
    test-tcp-other-reader network service --cancel=cancel
    test-udp network service --cancel=cancel
  test-timeouts network
  test-stuck-provider network service

  network.close
  service.uninstall

  test-busy-provider-process

/**
Runs the $action in a task that is interrupted while the provider has the data,
  but hasn't answered yet.
*/
interrupt service/ProxyService action/Lambda --cancel/bool -> none:
  done := monitor.Latch
  exception := null
  reader := task::
    try:
      if cancel: action.call
      else: exception = catch: with-timeout --ms=100: action.call
    finally:
      critical-do: done.set Task.current.is-canceled
  service.when-received = ::
    if cancel: reader.cancel
    // The provider has the data, so it isn't interested in the cancelation anymore.
    else: critical-do --no-respect-deadline: sleep --ms=150
  is-canceled := with-timeout --ms=10_000: done.get
  service.when-received = null
  expect-equals cancel is-canceled
  if not cancel: expect-equals DEADLINE-EXCEEDED-ERROR exception

test-tcp network/net.Client service/ProxyService --cancel/bool:
  with-connection network: | socket/tcp.Socket peer/tcp.Socket |
    peer.out.write "first"
    interrupt service --cancel=cancel:: socket.in.read
    peer.out.write "second"
    expect-equals "firstsecond"
        with-timeout --ms=10_000: socket.in.read-string 11

/** Another task already waits for data when the first one is interrupted. */
test-tcp-other-reader network/net.Client service/ProxyService --cancel/bool:
  with-connection network: | socket/tcp.Socket peer/tcp.Socket |
    received := monitor.Latch
    peer.out.write "first"
    interrupt service --cancel=cancel::
      task:: received.set socket.in.read
      socket.in.read
    expect-equals "first" (with-timeout --ms=10_000: received.get).to-string

test-udp network/net.Client service/ProxyService --cancel/bool:
  socket := network.udp-open
  peer := network.udp-open
  address := net.SocketAddress (net.IpAddress #[127, 0, 0, 1]) socket.local-address.port
  peer.send (udp.Datagram "first".to-byte-array address)
  interrupt service --cancel=cancel:: socket.receive
  peer.send (udp.Datagram "second".to-byte-array address)
  ["first", "second"].do: | expected/string |
    datagram := with-timeout --ms=10_000: socket.receive
    expect-equals expected datagram.data.to-string
    expect-equals peer.local-address.port datagram.address.port
  peer.close
  socket.close

/** Polls with short timeouts, while the data arrives slowly. */
test-timeouts network/net.Client:
  with-connection network: | socket/tcp.Socket peer/tcp.Socket |
    SIZE ::= 200
    task::
      SIZE.repeat:
        peer.out.write #[it]
        sleep --ms=1
    received := #[]
    with-timeout --ms=20_000:
      while received.size < SIZE:
        catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
          with-timeout --us=(random 2_000): received += socket.in.read
    expect-equals (ByteArray SIZE: it) received

/**
The provider doesn't answer after an interruption. Nobody knows whether data was lost,
  so the socket can't be used anymore.
*/
test-stuck-provider network/net.Client service/ProxyService:
  with-connection network: | socket/tcp.Socket peer/tcp.Socket |
    peer.out.write "first"
    is-done := monitor.Latch
    service.when-received = ::
      critical-do --no-respect-deadline:
        sleep --ms=6_000
        is-done.set true
    expect-throw DEADLINE-EXCEEDED-ERROR: with-timeout --ms=100: socket.in.read
    service.when-received = null
    peer.out.write "second"
    expect-not-null (catch: with-timeout --ms=5_000: socket.in.read)
    with-timeout --ms=10_000: is-done.get

/**
The process of the provider doesn't run any other task either, so it doesn't answer
  the request to close the socket. The canceled task must not wait for that.
*/
test-busy-provider-process:
  // The tag is random, so the other process must get it from here.
  tag := TAG
  spawn::
    service := ProxyService --tag=tag
    service.when-received = ::
      // Block the whole process.
      end := Time.monotonic-us + 7_000_000
      while Time.monotonic-us < end: null
    service.install
    sleep --ms=12_000
    service.uninstall

  client := NetworkServiceClient (NetworkService.SELECTOR.restrict.allow --tag=TAG)
  client.open --timeout=(Duration --s=10)
  network := net.open --service=client
  // The peer must not depend on the provider.
  server-network := net.open
  server := server-network.tcp-listen 0
  accepted := monitor.Latch
  task:: accepted.set server.accept
  socket := network.tcp-connect "127.0.0.1" server.local-address.port
  peer/tcp.Socket := with-timeout --ms=10_000: accepted.get

  peer.out.write "first"
  done := monitor.Latch
  reader := task::
    try:
      socket.in.read
    finally:
      critical-do: done.set true
  // The provider only starts to block after a moment.
  sleep --ms=100
  start := Time.monotonic-us
  reader.cancel
  with-timeout --ms=10_000: done.get
  duration := Duration --us=(Time.monotonic-us - start)
  expect (Duration --s=4) < duration < (Duration --s=6)
  expect-not-null (catch: socket.in.read)
  // The provider closes its socket when it runs again.
  expect-null (with-timeout --ms=10_000: peer.in.read)

  peer.close
  server.close
  server-network.close
  network.close

with-connection network/net.Client [block] -> none:
  server := network.tcp-listen 0
  accepted := monitor.Latch
  task:: accepted.set server.accept
  socket := network.tcp-connect "localhost" server.local-address.port
  peer/tcp.Socket := with-timeout --ms=10_000: accepted.get
  peer.no-delay = true
  try:
    block.call socket peer
  finally:
    peer.close
    socket.close
    server.close

class ProxyService extends ProxyingNetworkServiceProvider:
  /** Is called after a socket has received something, before the client gets it. */
  when-received/Lambda? := null

  constructor --tag/string=TAG:
    super "system/network/interrupted-read-test" --major=1 --minor=0
    provides NetworkService.SELECTOR
        --handler=this
        --priority=ServiceProvider.PRIORITY-UNPREFERRED
        --tags=[tag]

  proxy-mask -> int:
    return NetworkService.PROXY-TCP | NetworkService.PROXY-UDP

  open-network -> net.Interface:
    return net.open

  close-network network/net.Interface -> none:
    network.close

  handle index/int arguments/any --gid/int --client/int -> any:
    result := super index arguments --gid=gid --client=client
    if index == NetworkService.SOCKET-READ-INDEX or index == NetworkService.UDP-RECEIVE-INDEX:
      if when-received: when-received.call
    return result
