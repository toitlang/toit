// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import net
import net.modules.dns as dns
import net.tcpip show InterfaceConfig LinkEvent Stack StackNetwork VirtualLink
import net.udp as udp
import net.wifi as wifi
import system.api.network show NetworkService NetworkServiceClient
import system.api.wifi show WifiServiceClient

import .tcpip-proxy-test show TestProvider
import ..system.extensions.esp32.wifi-tcpip show RawWifiServiceProvider WifiConfiguration_ WifiBudget_ WifiBudgetPolicy_

STATION-ADDRESS ::= #[192, 0, 2, 1]
STATION-PEER ::= #[192, 0, 2, 2]
AP-ADDRESS ::= #[200, 200, 200, 1]
AP-PEER ::= #[200, 200, 200, 2]

main:
  test-memory-pressure
  test-memory-recovery
  test-scan-records
  test-proxy-network-close
  test-proxy-network-close --link-failure
  test-dual-provider --no-ap-first
  test-dual-provider --ap-first
  test-close-while-connecting
  print "OK"

test-memory-pressure:
  normal := WifiBudget_.NORMAL
  constrained := WifiBudget_.CONSTRAINED
  critical := WifiBudget_.CRITICAL
  kib := 1024
  // Either measure can tighten the budget, even with ample total memory.
  expect-equals normal (normal.select --free=(56 * kib) --largest=(32 * kib))
  expect-equals constrained (normal.select --free=(55 * kib) --largest=(48 * kib))
  expect-equals constrained (normal.select --free=(90 * kib) --largest=(31 * kib))
  expect-equals critical (normal.select --free=(90 * kib) --largest=(15 * kib))
  expect-equals critical (constrained.select --free=(31 * kib) --largest=(24 * kib))
  // Require headroom on both measures before reopening the queues.
  expect-equals critical (critical.select --free=(43 * kib) --largest=(32 * kib))
  expect-equals critical (critical.select --free=(90 * kib) --largest=(23 * kib))
  expect-equals constrained (critical.select --free=(44 * kib) --largest=(24 * kib))
  expect-equals constrained (constrained.select --free=(67 * kib) --largest=(48 * kib))
  expect-equals constrained (constrained.select --free=(90 * kib) --largest=(47 * kib))
  expect-equals normal (constrained.select --free=(68 * kib) --largest=(48 * kib))
  expect-equals normal (critical.select --free=(96 * kib) --largest=(80 * kib))

test-memory-recovery:
  normal := WifiBudget_.NORMAL
  constrained := WifiBudget_.CONSTRAINED
  critical := WifiBudget_.CRITICAL
  policy := WifiBudgetPolicy_
  sample := :: | free/int largest/int |
    policy.sample --free=(free * 1024) --largest=(largest * 1024)

  // Two samples after releasing application buffers can restore the full budget.
  expect-equals critical (sample.call 22 12)
  expect-equals critical (sample.call 70 60)
  expect-equals normal (sample.call 70 60)

  // Mixed samples support only the smaller budget until normal headroom persists.
  expect-equals critical (sample.call 22 12)
  expect-equals critical (sample.call 44 24)
  expect-equals constrained (sample.call 70 60)
  expect-equals normal (sample.call 70 60)
  expect-equals critical (sample.call 22 12)
  expect-equals critical (sample.call 70 60)
  expect-equals constrained (sample.call 44 24)
  expect-equals constrained (sample.call 70 60)
  expect-equals normal (sample.call 70 60)

  // Either measure can interrupt recovery and the lower threshold holds normal.
  expect-equals constrained (sample.call 55 48)
  expect-equals constrained (sample.call 68 48)
  expect-equals constrained (sample.call 68 47)
  expect-equals constrained (sample.call 68 48)
  expect-equals constrained (sample.call 67 60)
  expect-equals constrained (sample.call 68 48)
  expect-equals normal (sample.call 68 48)
  expect-equals normal (sample.call 56 32)

test-scan-records:
  bssid-a := #[1, 2, 3, 4, 5, 6]
  bssid-b := #[2, 3, 4, 5, 6, 7]
  records := [
    "first".to-byte-array, bssid-a, -30, 0, 1,
    #['a', 0xff], bssid-b, -80, 3, 13,
  ]
  expect-list-equals ["first", bssid-a, -30, 0, 1, "a\ufffd", bssid-b, -80, 3, 13]
      (RawWifiServiceProvider.convert-records_ records)
  expect-list-equals [] (RawWifiServiceProvider.convert-records_ [])

class FailingLink extends VirtualLink:
  failed_/bool := false
  topology_/LinkEvent? := null
  generation_/int := 0

  fail -> none:
    failed_ = true
    wakeup_.signal

  set-link-up up/bool -> none:
    critical-do --respect-deadline=false:
      wakeup_.signal
      topology_ = LinkEvent LinkEvent.LINK-STATE null 0 up ++generation_ 0

  poll-event -> LinkEvent?:
    if failed_: throw "LINK_FAILURE"
    if topology_:
      event := topology_
      topology_ = null
      return event
    return super

  try-transmit frame/ByteArray --length/int=frame.size --generation/int?=null -> bool:
    if failed_: throw "LINK_FAILURE"
    return super frame --length=length --generation=generation

test-proxy-network-close --link-failure/bool=false:
  link := FailingLink
  peer-link := VirtualLink
  link.connect peer-link
  peer := StackNetwork "peer" peer-link (InterfaceConfig #[2, 0, 0, 0, 0, 2] #[10, 0, 0, 2])
  provider := TestProvider link
  provider.install
  try:
    selector := NetworkService.SELECTOR.restrict.allow --tag="tcpip-test"
    client := NetworkServiceClient selector
    client.open
    try:
      network := net.open --service=client
      stack-network := provider.network_ as StackNetwork
      test-connect-timeout stack-network
      network-closed := monitor.Latch
      network.on-closed:: network-closed.set true
      receiver := network.udp-open
      listener := network.tcp-listen 0
      peer-server := peer.tcp-listen 0
      socket := network.tcp-connect "10.0.0.2" peer-server.local-address.port
      peer-socket := peer-server.accept
      tcp-finished := monitor.Latch
      udp-finished := monitor.Latch
      accept-finished := monitor.Latch
      task:: udp-finished.set receiver.receive
      task:: accept-finished.set (catch: listener.accept)
      task:: tcp-finished.set (catch: socket.in.read)
      yield

      if link-failure: link.fail
      else: stack-network.close
      with-timeout --ms=2000:
        expect-null udp-finished.get
        expect-equals "NOT_CONNECTED" accept-finished.get
        expect-not-null tcp-finished.get
        expect network-closed.get
      expect network.is-closed
      expect-null receiver.read
      expect-throw "NOT_CONNECTED": listener.accept

      receiver.close
      listener.close
      socket.close
      network.close
      peer-socket.close
      peer-server.close
      expect-null provider.network_
    finally:
      client.close
  finally:
    provider.uninstall
    peer.close

test-connect-timeout network/StackNetwork:
  error := catch:
    with-timeout --ms=25:
      network.tcp-connect (net.SocketAddress (net.IpAddress #[10, 0, 0, 3]) 40000)
  expect-equals DEADLINE-EXCEEDED-ERROR error
  expect (network.stack-do: | stack/Stack _ | stack.tcp-connections_.is-empty)

class VirtualWifiProvider extends RawWifiServiceProvider:
  station-link/FailingLink ::= FailingLink
  ap-link/FailingLink ::= FailingLink
  fail-station-open/bool := false

  open-network configuration/WifiConfiguration_ -> net.Interface:
    if configuration.ap:
      return StackNetwork "wifi:ap" ap-link
          InterfaceConfig #[2, 0, 0, 0, 0, 3] AP-ADDRESS --dns-servers=[AP-PEER]
    if fail-station-open: throw "TEST_STATION_OPEN_FAILED"
    return StackNetwork "wifi:sta" station-link
        InterfaceConfig #[2, 0, 0, 0, 0, 1] STATION-ADDRESS --dns-servers=[STATION-PEER]

  ap-info network/net.Interface -> List:
    if network.name == "wifi:ap": throw "wifi is AP mode or not initialized"
    return ["upstream", #[2, 0, 0, 0, 0, 2], -45, 0, 1]

test-dual-provider --ap-first/bool:
  provider := VirtualWifiProvider
  station-peer := open-peer provider.station-link STATION-PEER #[2, 0, 0, 0, 0, 2]
  ap-peer := open-peer provider.ap-link AP-PEER #[2, 0, 0, 0, 0, 4]
  provider.install
  client := WifiServiceClient
  other-client := WifiServiceClient
  try:
    client.open
    other-client.open
    station-config := {wifi.CONFIG-SSID: "upstream"}
    ap-config := {wifi.CONFIG-SSID: "local"}
    ap := null
    if ap-first:
      ap = wifi.Client client --name=null (client.establish ap-config)
      provider.fail-station-open = true
      expect-throw "TEST_STATION_OPEN_FAILED": client.connect station-config
      expect-equals AP-ADDRESS ap.address.raw
      provider.fail-station-open = false
    station := wifi.Client client --name=null (client.connect station-config)
    if not ap: ap = wifi.Client client --name=null (client.establish ap-config)

    expect-equals STATION-ADDRESS station.address.raw
    expect-equals AP-ADDRESS ap.address.raw
    expect-equals "upstream" station.access-point.ssid
    expect-throw "wifi is AP mode or not initialized": ap.access-point
    expect-throw "wifi already connected with different credentials":
      client.connect {wifi.CONFIG-SSID: "different"}
    expect-throw "wifi already established on channel 1":
      client.establish {wifi.CONFIG-SSID: "local", wifi.CONFIG-CHANNEL: 2}
    expect-not-null (catch: other-client.address station.handle_)
    expect-not-null (catch: other-client.udp-open ap.handle_ null)
    expect-not-null (catch: other-client.ap-info station.handle_)

    with-timeout --ms=5000:
      test-interface station station-peer
      test-interface ap ap-peer
      if ap-first:
        ap.close
        expect-null provider.ap-state_.module
        expect-not station.is-closed
        test-interface station station-peer
      else:
        additional-station := wifi.Client other-client --name=null (other-client.connect station-config)
        test-station-connectivity provider station additional-station ap
        expect-null provider.station-state_.module
        expect-not ap.is-closed
        test-interface ap ap-peer
    station.close
    ap.close
    expect-null provider.station-state_.module
    expect-null provider.ap-state_.module
  finally:
    other-client.close
    client.close
    provider.uninstall
    station-peer.close
    ap-peer.close

test-station-connectivity provider/VirtualWifiProvider station/wifi.Client
    additional-station/wifi.Client ap/wifi.Client:
  station-events := monitor.Channel 4
  additional-events := monitor.Channel 4
  ap-events := monitor.Channel 4
  station-closed := monitor.Latch
  additional-closed := monitor.Latch
  station.on-closed:: station-closed.set true
  additional-station.on-closed:: additional-closed.set true

  registering-task := Task.current
  station.on-connectivity-changed:: | state/net.Connectivity |
    expect-not-identical registering-task Task.current
    expect (station-events.try-send state)
  expect-throw "ALREADY_IN_USE": station.on-connectivity-changed:: | _ | null
  additional-station.on-connectivity-changed:: | state/net.Connectivity |
    expect (additional-events.try-send state)
  ap.on-connectivity-changed:: | state/net.Connectivity |
    expect (ap-events.try-send state)
  expect-connectivity station-events STATION-ADDRESS --link-up
  expect-connectivity additional-events STATION-ADDRESS --link-up
  expect-connectivity ap-events AP-ADDRESS --link-up

  provider.station-link.set-link-up false
  expect-connectivity station-events STATION-ADDRESS --no-link-up
  expect-connectivity additional-events STATION-ADDRESS --no-link-up
  expect-not station-closed.has-value
  expect-not additional-closed.has-value

  provider.station-link.set-link-up true
  expect-connectivity station-events STATION-ADDRESS --link-up
  expect-connectivity additional-events STATION-ADDRESS --link-up
  expect-null (ap-events.receive --no-blocking)

  additional-station.on-connectivity-changed null
  provider.station-link.set-link-up false
  expect-connectivity station-events STATION-ADDRESS --no-link-up
  provider.station-link.set-link-up true
  expect-connectivity station-events STATION-ADDRESS --link-up
  expect-throw DEADLINE-EXCEEDED-ERROR:
    with-timeout --ms=50: additional-events.receive
  expect-not station.is-closed
  expect-not additional-station.is-closed
  expect-not station-closed.has-value
  expect-not additional-closed.has-value

  provider.station-link.fail
  expect station-closed.get
  expect additional-closed.get
  expect station.is-closed
  expect additional-station.is-closed

  provider.ap-link.set-link-up false
  expect-connectivity ap-events AP-ADDRESS --no-link-up
  provider.ap-link.set-link-up true
  expect-connectivity ap-events AP-ADDRESS --link-up
  expect-null (station-events.receive --no-blocking)

expect-connectivity events/monitor.Channel address/ByteArray --link-up/bool:
  state/net.Connectivity := events.receive
  expect-equals link-up state.link-up
  expect-equals (net.IpAddress address) state.address
  expect-equals link-up state.is-connected

open-peer link/VirtualLink address/ByteArray mac/ByteArray -> StackNetwork:
  peer-link := VirtualLink
  link.connect peer-link
  return StackNetwork "peer" peer-link (InterfaceConfig mac address)

test-interface network/net.Interface peer/StackNetwork:
  dns-server := peer.udp-open --port=53
  task::
    datagram := dns-server.receive
    if datagram:
      query := dns.decode-packet datagram.data
      answer := dns.AResource "peer.test" 60 peer.address
      response := dns.create-dns-packet query.questions [answer] --id=query.id --is-response
      dns-server.send (udp.Datagram response datagram.address)
  try:
    expect-list-equals [peer.address] (network.resolve "peer.test")
  finally:
    dns-server.close

  sender := network.udp-open
  receiver := peer.udp-open
  multicast-group := net.IpAddress #[239, 0, 0, 42]
  multicast := (network as udp.MulticastInterface).udp-open-multicast --port=9000
  try:
    multicast.multicast-add-membership multicast-group
    sender.send (udp.Datagram #[1] receiver.local-address)
    expect-equals network.address receiver.receive.address.ip
    expect-equals network.address multicast.multicast-interface
    receiver.send (udp.Datagram #[2] (net.SocketAddress multicast-group 9000))
    expect-equals #[2] multicast.receive.data
  finally:
    multicast.close
    receiver.close
    sender.close

  peer-server := peer.tcp-listen 0
  listener := network.tcp-listen peer-server.local-address.port
  try:
    socket := network.tcp-connect peer-server.local-address
    accepted := peer-server.accept
    expect-equals network.address accepted.peer-address.ip
    accepted.close
    socket.close

    socket = peer.tcp-connect listener.local-address
    accepted = listener.accept
    expect-equals peer.address accepted.peer-address.ip
    accepted.close
    socket.close
  finally:
    listener.close
    peer-server.close

class SlowWifiProvider extends VirtualWifiProvider:
  started/monitor.Latch ::= monitor.Latch
  proceed/monitor.Latch ::= monitor.Latch

  open-network configuration/WifiConfiguration_ -> net.Interface:
    started.set true
    proceed.get
    return super configuration

/** The interface must not stay on for a client that gave up while it was opened. */
test-close-while-connecting:
  provider := SlowWifiProvider
  provider.install
  client := WifiServiceClient
  try:
    client.open
    finished := monitor.Latch
    task:: finished.set (catch: client.connect {wifi.CONFIG-SSID: "upstream"})
    provider.started.get
    client.close
    provider.proceed.set true
    with-timeout --ms=2000:
      expect-not-null finished.get
      while provider.station-state_.module: sleep --ms=5
  finally:
    client.close
    provider.uninstall
