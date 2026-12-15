// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import net
import net.tcpip show InterfaceConfig LinkEvent Stack StackNetwork VirtualLink
import system.api.network show NetworkService NetworkServiceClient

import .tcpip-proxy-test show TestProvider
import ..system.extensions.esp32.wifi-tcpip show RawWifiServiceProvider

main:
  test-scan-records
  test-proxy-network-close
  test-proxy-network-close --link-failure
  print "OK"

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

  fail -> none:
    failed_ = true
    wakeup_.signal

  poll-event -> LinkEvent?:
    if failed_: throw "LINK_FAILURE"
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
      task:: accept-finished.set listener.accept
      task:: tcp-finished.set (catch: socket.in.read)
      yield

      if link-failure: link.fail
      else: stack-network.close
      with-timeout --ms=2000:
        expect-null udp-finished.get
        expect-null accept-finished.get
        expect-not-null tcp-finished.get
        expect network-closed.get
      expect network.is-closed
      expect-null receiver.read
      expect-null listener.accept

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
