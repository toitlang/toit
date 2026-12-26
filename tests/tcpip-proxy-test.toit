// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Exercises the stack through the proxied network service, the way ESP32
// applications reach it.

import expect show *
import monitor
import net
import net.udp show Datagram
import rpc.broker show RpcBroker RpcRequest_
import net.tcpip show *
import net.tcpip.network show TcpSocket_
import net.tcpip.stack show Stack
import net.tcpip.tcp show STATE-CLOSED
import system.api.network show NetworkService NetworkServiceClient
import system.base.network show ProxyingNetworkServiceProvider
import system.services show ServiceResource

class TestProvider extends ProxyingNetworkServiceProvider:
  link/VirtualLink

  constructor .link:
    super "tcpip/test" --major=0 --minor=1
    provides NetworkService.SELECTOR --handler=this --tags=["tcpip-test"]

  proxy-mask -> int:
    return NetworkService.PROXY-ADDRESS | NetworkService.PROXY-RESOLVE |
        NetworkService.PROXY-UDP | NetworkService.PROXY-TCP

  handle index/int arguments/any --gid/int --client/int -> any:
    // Like the ESP32 provider: proxied writes hand their array to the stack.
    if index == NetworkService.SOCKET-READ-INDEX:
      request := RpcRequest_.current
      socket := convert-to-socket_ client arguments
      if socket is TcpSocket_: return (socket as TcpSocket_).serve request
    if index == NetworkService.SOCKET-WRITE-INDEX:
      request := RpcRequest_.current
      socket := convert-to-socket_ client arguments[0]
      data := arguments[1]
      // The argument array belongs to this request and can move into the send buffer.
      if socket is TcpSocket_ and data is ByteArray: return (socket as TcpSocket_).serve request --data=data
    return super index arguments --gid=gid --client=client

  open-network -> net.Interface:
    return StackNetwork "a" link (InterfaceConfig #[2, 0, 0, 0, 0, 1] #[10, 0, 0, 1])
        --tcp-policy=(TcpPolicy --transfer-reads)

  close-network network/net.Interface -> none:
    network.close

class SocketHookProvider extends TestProvider:
  calls/List ::= []
  write-sizes/List ::= []
  bulk-reply/ByteArray? := null

  constructor link/VirtualLink:
    super link

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == NetworkService.SOCKET-WRITE-INDEX:
      write-sizes.add arguments[1].size
    if index == NetworkService.SOCKET-READ-INDEX and not bulk-reply:
      // Keep the first reply to check the provider's ownership after the RPC.
      bulk-reply = (convert-to-socket_ client arguments).read
      return bulk-reply
    return super index arguments --gid=gid --client=client

  udp-open client/int port/int? -> ServiceResource:
    calls.add ["udp-open", port]
    return super client port

  tcp-connect client/int ip/ByteArray port/int -> ServiceResource:
    calls.add ["tcp-connect", ip, port]
    return super client ip port

  tcp-listen client/int port/int -> ServiceResource:
    calls.add ["tcp-listen", port]
    return super client port

/** A link that can fail after the stack has executed a command. */
class FailingLink extends VirtualLink:
  // The link fails once, as soon as this returns true.
  fail-when/Lambda? := null

  next-deadline -> int?:
    if fail-when and fail-when.call:
      fail-when = null
      throw "OUT_OF_MEMORY"
    return super

main:
  link-a := FailingLink
  link-b := VirtualLink
  link-a.connect link-b
  peer := StackNetwork "b" link-b (InterfaceConfig #[2, 0, 0, 0, 0, 2] #[10, 0, 0, 2])
  provider := SocketHookProvider link-a
  provider.install
  try:
    selector := NetworkService.SELECTOR.restrict.allow --tag="tcpip-test"
    client := NetworkServiceClient selector
    client.open
    network := net.open --service=client
    test-echo-and-close network peer provider
    test-accepted-keep-alive network peer
    test-udp network peer
    other-client := NetworkServiceClient selector
    other-client.open
    try:
      expect-not-null (catch: other-client.udp-open network.handle_ null)
      expect-not-null (catch: other-client.tcp-connect network.handle_ #[10, 0, 0, 2] 8080)
      expect-not-null (catch: other-client.tcp-listen network.handle_ 8081)
      expect-not-null (catch: other-client.watch-connectivity_ network.handle_ 1)
    finally:
      other-client.close
    expect-list-equals [
      ["tcp-connect", #[10, 0, 0, 2], 8080],
      ["tcp-listen", 8081],
      ["udp-open", null],
    ] provider.calls
    test-many-waiting-sockets network peer
    test-waiting-writers network peer
    test-close-while-data-arrives (provider.network_ as StackNetwork) peer
    test-failing-command (provider.network_ as StackNetwork) peer link-a
    with-timeout --ms=2000:
      test-connectivity network (provider.network_ as StackNetwork)
    network.close
    expect-throw "NETWORK_CLOSED": network.on-connectivity-changed:: | _ | null
    client.close
  finally:
    provider.uninstall
    peer.close
  print "OK"

test-connectivity network/net.Client stack/StackNetwork:
  events := monitor.Channel 4
  expect network.supports-connectivity-events
  network.on-connectivity-changed:: | state/net.Connectivity | events.send state
  initial/net.Connectivity := events.receive
  expect initial.is-connected
  expect-equals network.address initial.address
  // The application's copy must not affect duplicate detection in either process.
  initial.address.raw[3] = 77
  expect-equals network.address initial.address
  stack.clear-ipv4-configuration
  lost/net.Connectivity := events.receive
  expect lost.link-up
  expect-null lost.address
  expect-not lost.is-connected
  expect-not network.is-closed
  next := net.IpAddress.parse "10.0.0.7"
  stack.set-ipv4-configuration (Ipv4Configuration next.raw 24)
  restored/net.Connectivity := events.receive
  expect-equals next restored.address
  expect restored.is-connected
  network.on-connectivity-changed null

test-echo-and-close network/net.Interface peer/StackNetwork provider/SocketHookProvider:
  server := peer.tcp-listen 8080
  done := monitor.Latch
  task::
    socket := server.accept
    while data := socket.in.read:
      socket.out.write data
    socket.close
    done.set true
  socket := network.tcp-connect "10.0.0.2" 8080
  expect-not socket.keep-alive
  socket.keep-alive = true
  expect socket.keep-alive
  socket.keep-alive = false
  expect-not socket.keep-alive
  socket.no-delay = true
  payload := ByteArray 30_000: it % 251
  received := ByteArray payload.size
  got := 0
  reader := task::
    while got < payload.size:
      data := socket.in.read
      if not data: break
      received.replace got data
      got += data.size
  prefix := ByteArray.external 512
  prefix.replace 0 payload 0 prefix.size
  socket.out.write prefix
  expect-equals 512 prefix.size
  expect-equals payload[..512] prefix
  // A 512-byte reply fits on the Toit heap. Sending a transferable reply
  // empties the provider's array while preserving the original write buffer.
  with-timeout --ms=2000:
    while got < prefix.size: sleep --ms=1
  expect-not-null provider.bulk-reply
  expect provider.bulk-reply.is-empty
  provider.write-sizes.clear
  bulk := ByteArray.external 4096
  bulk-end := prefix.size + bulk.size
  bulk.replace 0 payload prefix.size bulk-end
  socket.out.write bulk
  expect-list-equals [4096] provider.write-sizes
  expect-equals payload[prefix.size..bulk-end] bulk
  provider.write-sizes.clear
  socket.out.write payload bulk-end
  expect provider.write-sizes.size > 1
  expect-equals 4096 provider.write-sizes.first
  expect (provider.write-sizes.every: it <= 4096)
  with-timeout --ms=10_000:
    while got < payload.size: sleep --ms=5
  expect-equals payload received
  socket.close
  done.get
  server.close
  // The provider's stack must release the connection: the proxied close
  // must reach the socket.
  with-timeout --ms=2_000:
    while true:
      states := (provider.network_ as StackNetwork).stack-do: | stack/Stack _ |
        stack.tcp-connections_.map: it.state
      settled := states.every: | state/int | state == STATE-CLOSED
      if settled: break
      sleep --ms=10
  rings := (provider.network_ as StackNetwork).stack-do: | stack/Stack _ |
    stack.tcp-connections_.any: it.receive-queue_.size > 0 or it.send-queue_.size > 0
  expect-not rings

test-accepted-keep-alive network/net.Interface peer/StackNetwork:
  server := network.tcp-listen 8081
  client := peer.tcp-connect "10.0.0.1" 8081
  accepted := server.accept
  expect-not accepted.keep-alive
  accepted.keep-alive = true
  expect accepted.keep-alive
  expect-not client.keep-alive
  accepted.keep-alive = false
  expect-not accepted.keep-alive
  accepted.close
  client.close
  server.close

test-udp network/net.Interface peer/StackNetwork:
  receiver := peer.udp-open --port=7000
  sender := network.udp-open
  destination-bytes := ByteArray.external 4
  destination-bytes.replace 0 #[10, 0, 0, 2]
  destination := net.SocketAddress (net.IpAddress destination-bytes) 7000
  payload := ByteArray.external 512
  payload.fill 0x5a
  connected-payload := ByteArray.external 512
  connected-payload.fill 0xa5
  sender.send (Datagram payload destination)
  expect-equals #[10, 0, 0, 2] destination-bytes
  sender.connect destination
  expect-equals #[10, 0, 0, 2] destination-bytes
  expect-equals 512 (sender.write connected-payload)
  expect-list-equals [512, 512] [payload.size, connected-payload.size]
  expect-equals (ByteArray 512 --initial=0x5a) payload
  expect-equals (ByteArray 512 --initial=0xa5) connected-payload
  expect-equals payload receiver.receive.data
  expect-equals connected-payload receiver.receive.data
  sender.close
  receiver.close

/** Sockets that wait for data must not block the service for others. */
test-many-waiting-sockets network/net.Interface peer/StackNetwork:
  server := peer.tcp-listen 8082
  sockets := []
  accepted := []
  results := []
  // More than the tasks of the broker.
  count := RpcBroker.MAX-TASKS + 4
  count.repeat: | index/int |
    sockets.add (network.tcp-connect "10.0.0.2" 8082)
    accepted.add server.accept
    result := monitor.Latch
    results.add result
    task::
      data := null
      error := catch: data = sockets[index].in.read
      result.set (error or [data])
  sleep --ms=50
  with-timeout --ms=5_000:
    // Another request, and another read that times out.
    network.udp-open.close
    extra := network.tcp-connect "10.0.0.2" 8082
    extra-accepted := server.accept
    expect-throw DEADLINE-EXCEEDED-ERROR: with-timeout --ms=20: extra.in.read
    // The canceled read doesn't take the data.
    extra-accepted.out.write "late"
    expect-equals "late" extra.in.read.to-string
    extra.close
    extra-accepted.close

    count.repeat:
      if it % 3 == 0: accepted[it].out.write #[it]
      else if it % 3 == 1: accepted[it].close
      else: sockets[it].close
    count.repeat:
      expected := it % 3 == 0 ? [#[it]] : [null]
      expect-list-equals expected results[it].get
  sockets.do: it.close
  accepted.do: it.close
  server.close

/** A write that waits continues when the peer reads, and fails when the socket closes. */
test-waiting-writers network/net.Interface peer/StackNetwork:
  server := peer.tcp-listen 8083
  2.repeat: | round/int |
    socket := network.tcp-connect "10.0.0.2" 8083
    accepted := server.accept
    payload := ByteArray 40_000: (it * 3) & 0xff
    result := monitor.Latch
    task::
      error := catch:
        socket.out.write payload
        socket.out.close
      result.set error
    sleep --ms=50
    expect-not result.has-value
    with-timeout --ms=5_000:
      if round == 0:
        received := #[]
        while data := accepted.in.read: received += data
        expect-equals payload received
        expect-null result.get
      else:
        socket.close
        expect-not-null result.get
    socket.close
    accepted.close
  server.close

/** The data of a write that has failed isn't sent later. */
test-failing-command network/StackNetwork peer/StackNetwork link/FailingLink:
  server := peer.tcp-listen 8085
  socket := (network.tcp-connect "10.0.0.2" 8085) as TcpSocket_
  accepted := server.accept
  // Fill the buffers until a write has to wait.
  sent := 0
  while true:
    request := RpcRequest_ -1 -1 0 null:: null
    if not identical request (socket.serve request --data=(ByteArray 1000)):
      sent += 1000
      sleep --ms=5
      continue
    request.fail "canceled"
    socket.remove-waiter_ socket.waiters_
    break
  request := RpcRequest_ -1 -1 0 null:: null
  link.fail-when = :: socket.waiters_ != null
  expect-throw "OUT_OF_MEMORY": socket.serve request --data=(ByteArray 1000: 1)
  // The broker answers with the exception.
  request.fail "OUT_OF_MEMORY"
  received := 0
  with-timeout --ms=5_000:
    while received < sent:
      data := accepted.in.read
      expect (data.every: it == 0)
      received += data.size
  expect-null socket.waiters_
  socket.close
  expect-null accepted.in.read
  accepted.close
  server.close

/**
The reactor yields between the notification of a socket and the answers to its
  requests. Closing the socket at that time must not stop the reactor.
*/
test-close-while-data-arrives network/StackNetwork peer/StackNetwork:
  server := peer.tcp-listen 8084
  socket := (network.tcp-connect "10.0.0.2" 8084) as TcpSocket_
  accepted := server.accept
  request := RpcRequest_ -1 -1 0 null:: null
  expect-identical request (socket.serve request)
  closed := monitor.Latch
  network.reactor_.command: | stack/Stack now/int effects/Effects |
    task::
      socket.close
      closed.set true
    // The task starts to close the socket, and waits for the reactor.
    while socket.connection__: yield
    socket.answer-waiters_ stack now effects
    expect-not request.is-answered
  with-timeout --ms=5_000: closed.get
  expect request.is-answered
  expect-null socket.waiters_
  accepted.close
  server.close
