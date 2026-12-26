// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import monitor
import net.udp as udp
import net.tcpip show *
import net.tcpip.dhcp4-server show DhcpServerConfig
import net.tcpip.network show TcpSocket_

/** Two socket-level networks over a virtual link. */
class Networks:
  a/StackNetwork
  b/StackNetwork
  link-a/VirtualLink := VirtualLink
  link-b/VirtualLink := VirtualLink

  constructor --dhcp/bool=false:
    link-a.connect link-b
    a = StackNetwork "a" link-a (InterfaceConfig #[2, 0, 0, 0, 0, 1] #[10, 0, 0, 1])
    if dhcp:
      b = StackNetwork.unconfigured "b" link-b #[2, 0, 0, 0, 0, 2]
    else:
      b = StackNetwork "b" link-b (InterfaceConfig #[2, 0, 0, 0, 0, 2] #[10, 0, 0, 2])

  close -> none:
    a.close
    b.close

main:
  test-tcp
  with-timeout --ms=5000: test-owned-write-after-wakeup
  test-keep-alive
  test-udp
  test-multicast
  test-dhcp
  with-timeout --ms=5000: test-connectivity
  with-timeout --ms=2000: test-busy-connectivity-listener
  test-close-wakes-readers
  test-concurrent-receivers
  test-concurrent-accepts
  test-udp-error-is-reported-once
  print "OK"

test-tcp:
  networks := Networks
  try:
    server := networks.b.tcp-listen 8080
    done := monitor.Latch
    task::
      socket := server.accept
      expect-not-null socket
      total := 0
      while data := socket.in.read:
        total += data.size
        socket.out.write data
      socket.out.close
      socket.close
      done.set total
    client := networks.a.tcp-connect (net.SocketAddress (net.IpAddress #[10, 0, 0, 2]) 8080)
    expect-equals 8080 client.peer-address.port
    payload := ByteArray 50_000: it & 0xff
    received := ByteArray payload.size
    got := 0
    reader := task::
      while data := client.in.read:
        received.replace got data
        got += data.size
    client.out.write payload
    client.out.close
    with-timeout --ms=10_000:
      while got < payload.size: sleep --ms=5
    expect-equals payload received
    expect-equals payload.size done.get
    client.close
    server.close
  finally:
    networks.close

/** Rechecks ownership when a larger send budget wakes a blocked writer. */
test-owned-write-after-wakeup:
  networks := Networks
  try:
    server := networks.b.tcp-listen 8080
    client := (networks.a.tcp-connect "10.0.0.2" 8080) as TcpSocket_
    accepted := server.accept
    connection := client.connection_
    // Close the peer's receive window so that the next writes stay queued.
    client.out.write (ByteArray 5840)
    while connection.send-window_ != 0 or connection.unacknowledged-bytes != 0:
      sleep --ms=1
    networks.a.stack-do: | stack now effects |
      stack.set-tcp-buffer-limits now effects --bytes=1460
    write := :: | data/ByteArray |
      networks.a.stack-do: | stack now effects | stack.tcp-write-owned connection data now effects
    expect-equals 1460 (write.call (ByteArray 2048))
    payload := ByteArray.external 1024
    done := monitor.Latch
    task::
      while (write.call payload) == 0:
        client.signal_.clear-writable
        client.signal_.wait-writable
      done.set payload.size
    while not connection.blocked-write-size_ > 0: sleep --ms=1
    networks.a.stack-do: | stack now effects |
      stack.set-tcp-buffer-limits now effects --bytes=2920
    expect-equals 1024 done.get
    expect-identical payload connection.send-queue_.tail-chunk_.bytes
    client.close
    accepted.close
    server.close
  finally:
    networks.close

test-keep-alive:
  networks := Networks
  try:
    server := networks.b.tcp-listen 8080
    client := networks.a.tcp-connect "10.0.0.2" 8080
    accepted := server.accept

    expect-not client.keep-alive
    expect-not accepted.keep-alive
    connection := (client as TcpSocket_).connection_
    expect-not (networks.a.stack-do: connection.deadline.is-armed)

    client.keep-alive = true
    expect client.keep-alive
    expect-not accepted.keep-alive
    expect (networks.a.stack-do: connection.deadline.is-armed)

    client.keep-alive = false
    expect-not client.keep-alive
    expect-not (networks.a.stack-do: connection.deadline.is-armed)

    client.close
    accepted.close
    server.close
  finally:
    networks.close

test-udp:
  networks := Networks
  try:
    receiver := networks.b.udp-open --port=7000
    sender := networks.a.udp-open
    sender.send (udp.Datagram "ping".to-byte-array (net.SocketAddress (net.IpAddress #[10, 0, 0, 2]) 7000))
    datagram := receiver.receive
    expect-equals "ping" datagram.data.to-string
    expect-equals #[10, 0, 0, 1] datagram.address.ip.raw
    receiver.send (udp.Datagram "pong".to-byte-array datagram.address)
    expect-equals "pong" sender.receive.data.to-string
    // Connected socket API.
    sender.connect (net.SocketAddress (net.IpAddress #[10, 0, 0, 2]) 7000)
    sender.write "again".to-byte-array
    expect-equals "again" receiver.read.to-string
    receiver.close
    sender.close
  finally:
    networks.close

test-multicast:
  networks := Networks
  try:
    group := net.IpAddress #[224, 0, 0, 251]
    receiver := networks.b.udp-open-multicast --port=5353 --reuse-port
    receiver.multicast-add-membership group
    sender := networks.a.udp-open-multicast
    sender.send (udp.Datagram "mdns".to-byte-array (net.SocketAddress group 5353))
    datagram := receiver.receive
    expect-equals "mdns" datagram.data.to-string
    receiver.close
    sender.close
  finally:
    networks.close

test-dhcp:
  networks := Networks --dhcp
  try:
    events := monitor.Channel 4
    expect (networks.b.wait-for-link --timeout=(Duration --s=2))
    networks.b.on-connectivity-changed:: | state/net.Connectivity | events.send state
    with-timeout --ms=2000: expect-connectivity events --link-up null
    networks.a.start-dhcp-server --config=(DhcpServerConfig --pool-size=2)
    networks.b.start-dhcp --hostname="b"
    expect (networks.b.wait-for-ipv4 --timeout=(Duration --s=10))
    expect-equals #[10, 0, 0, 2] networks.b.address.raw
    with-timeout --ms=2000: expect-connectivity events --link-up networks.b.address
    expect-equals "bound" networks.b.dhcp-state
    expect-equals ["10.0.0.1"] networks.b.dns-servers
    // Sockets work on the acquired address.
    server := networks.a.tcp-listen 9000
    client := networks.b.tcp-connect (net.SocketAddress (net.IpAddress #[10, 0, 0, 1]) 9000)
    accepted := server.accept
    client.out.write "hi"
    expect-equals "hi" accepted.in.read.to-string
    client.close
    accepted.close
    server.close
    networks.b.stop-dhcp
    with-timeout --ms=2000: expect-connectivity events --link-up null
    expect-not networks.b.is-closed
  finally:
    networks.close

/** A virtual link with controllable carrier. */
class ConnectivityLink extends VirtualLink:
  up_/bool := false
  changed_/bool := true
  generation_/int := 0

  set-up up/bool -> none:
    up_ = up
    generation_++
    changed_ = true
    wakeup_.signal

  poll-event -> LinkEvent?:
    if not changed_: return null
    changed_ = false
    return LinkEvent LinkEvent.LINK-STATE null 0 up_ generation_ 0

test-connectivity:
  link := ConnectivityLink
  link.connect VirtualLink
  mac := #[2, 0, 0, 0, 0, 1]
  original := net.IpAddress.parse "10.0.0.1"
  replacement := net.IpAddress.parse "10.0.0.2"
  network := StackNetwork "connectivity" link (InterfaceConfig mac original.raw)
  events := monitor.Channel 8
  closed := monitor.Latch
  caller := Task.current
  try:
    network.on-closed:: closed.set true
    network.on-connectivity-changed:: | state/net.Connectivity |
      expect-not-identical caller Task.current
      expect-equals state.link-up network.is-link-up
      events.send state
    expect-throw "ALREADY_IN_USE": network.on-connectivity-changed:: | _ | null
    expect-connectivity events --no-link-up original

    link.set-up true
    expect-connectivity events --link-up original
    link.set-up false
    expect-connectivity events --no-link-up original
    link.set-up true
    expect-connectivity events --link-up original

    network.set-ipv4-configuration (Ipv4Configuration replacement.raw 24)
    expect-connectivity events --link-up replacement
    network.set-ipv4-configuration (Ipv4Configuration replacement.raw 16)
    expect-no-connectivity-event events
    network.clear-ipv4-configuration
    expect-connectivity events --link-up null

    ipv6 := net.IpAddress.parse "fd00::1"
    network.enable-ipv6 --address=ipv6
    expect-connectivity events --link-up ipv6
    network.set-ipv4-configuration (Ipv4Configuration original.raw 24)
    expect-connectivity events --link-up original
    network.clear-ipv4-configuration
    expect-connectivity events --link-up ipv6

    network.on-connectivity-changed null
    network.set-ipv4-configuration (Ipv4Configuration replacement.raw 24)
    expect-no-connectivity-event events
    network.on-connectivity-changed:: | state/net.Connectivity | events.send state
    expect-connectivity events --link-up replacement

    expect-not closed.has-value
    network.close
    expect closed.get
    expect-no-connectivity-event events
  finally:
    network.close

expect-connectivity events/monitor.Channel --link-up/bool address/net.IpAddress?:
  state/net.Connectivity := events.receive
  expect-equals link-up state.link-up
  expect-equals address state.address
  expect-equals (link-up and address != null) state.is-connected

expect-no-connectivity-event events/monitor.Channel:
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=25: events.receive

test-busy-connectivity-listener:
  networks := Networks
  network := networks.a
  try:
    expect (network.wait-for-link --timeout=(Duration --s=1))
    entered := monitor.Latch
    resume := monitor.Latch
    finish := monitor.Latch
    events := monitor.Channel 4
    network.on-connectivity-changed:: | state/net.Connectivity |
      if not entered.has-value:
        entered.set true
        resume.get
      else:
        events.send state
        finish.get
    entered.get
    // A blocked callback must not hold up the reactor or create concurrent deliveries.
    network.clear-ipv4-configuration
    latest := net.IpAddress.parse "10.0.0.7"
    network.set-ipv4-configuration (Ipv4Configuration latest.raw 24)
    yield
    expect-null (events.receive --no-blocking)
    resume.set true
    expect-connectivity events --link-up latest
    // Keep the second invocation blocked so the next change stays pending
    // even if the configuration command yields before it returns.
    network.clear-ipv4-configuration
    network.on-connectivity-changed null
    finish.set true
    expect-no-connectivity-event events
  finally:
    networks.close

test-close-wakes-readers:
  networks := Networks
  try:
    server := networks.b.tcp-listen 8081
    client := networks.a.tcp-connect (net.SocketAddress (net.IpAddress #[10, 0, 0, 2]) 8081)
    accepted := server.accept
    // Peer close ends the stream.
    accepted.close
    expect-null client.in.read
    client.close
    // Closing a listener wakes accept.
    result := monitor.Latch
    task:: result.set (catch: server.accept)
    sleep --ms=20
    server.close
    expect-equals "NOT_CONNECTED" result.get
  finally:
    networks.close

/** Two waiting receivers must both wake up when two datagrams arrive together. */
test-concurrent-receivers:
  networks := Networks
  try:
    receiver := networks.b.udp-open --port=7001
    sender := networks.a.udp-open
    sender.connect (net.SocketAddress (net.IpAddress #[10, 0, 0, 2]) 7001)
    // The first datagram resolves the hardware address.
    sender.write "first"
    expect-equals "first" receiver.receive.data.to-string
    received := []
    2.repeat: task:: received.add receiver.receive.data.to-string
    sleep --ms=20
    // There is no yield between the writes, so both arrive in one pass.
    sender.write "a"
    sender.write "b"
    with-timeout --ms=2000: while received.size < 2: sleep --ms=5
    expect (received.contains "a")
    expect (received.contains "b")
    receiver.close
    sender.close
  finally:
    networks.close

/** Two waiting accepts must both wake up when two connections arrive together. */
test-concurrent-accepts:
  networks := Networks
  try:
    server := networks.b.tcp-listen 8082
    accepted := []
    2.repeat: task:: accepted.add server.accept
    sleep --ms=20
    clients := []
    2.repeat: task:: clients.add (networks.a.tcp-connect "10.0.0.2" 8082)
    with-timeout --ms=2000: while accepted.size < 2: sleep --ms=5
    accepted.do: expect-not-null it
    while clients.size < 2: sleep --ms=5
    clients.do: it.close
    accepted.do: it.close
    server.close
  finally:
    networks.close

/** An unreachable port must not disable a connected UDP socket for good. */
test-udp-error-is-reported-once:
  networks := Networks
  try:
    socket := networks.a.udp-open
    socket.connect (net.SocketAddress (net.IpAddress #[10, 0, 0, 2]) 7002)
    socket.write "nobody listens"
    expect-throw "connection-refused": with-timeout --ms=2000: socket.receive
    // The peer starts listening. The same socket must work now.
    peer := networks.b.udp-open --port=7002
    socket.write "hello"
    datagram := with-timeout --ms=2000: peer.receive
    peer.send (udp.Datagram "answer".to-byte-array datagram.address)
    answer := with-timeout --ms=2000:
      sleep --ms=20
      socket.receive
    expect-equals "answer" answer.data.to-string
    task::
      sleep --ms=50
      peer.send (udp.Datagram "later".to-byte-array datagram.address)
    expect-equals "later" (with-timeout --ms=2000: socket.receive).data.to-string
    peer.close
    socket.close
  finally:
    networks.close
