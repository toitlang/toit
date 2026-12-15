// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the examples/LICENSE file.

import esp32.espnow
import net
import net.tcp
import net.udp
import net.wifi

import .softap-bench-common as bench
import .wifi-test-config show *

CHANNEL ::= 6
PORT ::= 9001
AP-ADDRESS ::= net.SocketAddress (net.IpAddress #[200, 200, 200, 1]) PORT

class DualWifiConfig:
  a/WifiConfig
  b/WifiConfig

  constructor:
    config := load-wifi-config
    a = WifiConfig config --ssid-key="A_SSID" --password-key="A_PASSWORD"
    b = WifiConfig config --ssid-key="B_SSID" --password-key="B_PASSWORD"
    if a.ssid == b.ssid or a.password == b.password:
      throw "The test networks must have distinct SSIDs and passwords"

class TestAp:
  network_/net.Interface
  messages/udp.Socket
  listener_/tcp.ServerSocket

  constructor .network_ .messages .listener_:

  static open config/WifiConfig -> TestAp:
    network := wifi.establish --ssid=config.ssid --password=config.password --channel=CHANNEL
    opened := false
    try:
      messages := network.udp-open --port=PORT
      listener := network.tcp-listen PORT
      if messages.local-address != AP-ADDRESS or listener.local-address != AP-ADDRESS:
        throw "Unexpected SoftAP UDP or TCP listener address"
      ap := TestAp network messages listener
      opened = true
      return ap
    finally:
      if not opened: network.close

  close -> none:
    network_.close

  exchange --phase/string --station/string --ap/string -> net.SocketAddress:
    request := "$phase $station"
    reply := "$phase $ap"
    peer := receive-udp messages --expected=request
    send-udp messages peer reply
    tcp-serve_ listener_ --request=request --reply=reply --peer-ip=peer.ip
        --transfer=(phase == "ESPNOW_ACTIVE")
    return peer

class TestStation:
  network_/net.Interface
  messages/udp.Socket

  constructor .network_ .messages:

  static open config/WifiConfig -> TestStation:
    network := wifi.open --ssid=config.ssid --password=config.password
    opened := false
    try:
      if network.access-point.channel != CHANNEL: throw "Unexpected station Wi-Fi channel"
      if network.address == AP-ADDRESS.ip: throw "Station has the SoftAP IPv4 address"
      station := TestStation network (network.udp-open --port=PORT)
      opened = true
      return station
    finally:
      if not opened: network.close

  close -> none:
    network_.close

  exchange --phase/string --station/string --ap/string -> none:
    request := "$phase $station"
    reply := "$phase $ap"
    send-udp messages AP-ADDRESS request
    receive-udp messages --expected=reply --from=AP-ADDRESS
    socket := network_.tcp-connect AP-ADDRESS
    try:
      if socket.peer-address != AP-ADDRESS or socket.local-address.ip != network_.address:
        throw "Unexpected station TCP socket address"
      socket.out.write request
      if phase == "ESPNOW_ACTIVE":
        samples := bench.HeapSamples
        bench.write-transfer socket bench.make-chunk --heap=samples
        samples.report --side=station --phase="dual-upload" --round=1
      socket.out.close
      expect-tcp_ socket reply
    finally:
      socket.close

send-udp socket/udp.Socket address/net.SocketAddress message/string -> none:
  socket.send (udp.Datagram message.to-byte-array address)

receive-udp socket/udp.Socket --expected/string --from/net.SocketAddress?=null -> net.SocketAddress:
  packet := socket.receive
  if not packet or packet.data.to-string != expected:
    throw "UDP identity check failed for '$expected'"
  if packet.address.port != PORT or (from and packet.address != from):
    throw "UDP source check failed for '$expected'"
  return packet.address

tcp-serve_ listener/tcp.ServerSocket --request/string --reply/string
    --peer-ip/net.IpAddress --transfer/bool -> none:
  socket := listener.accept
  if not socket: throw "TCP listener closed"
  try:
    if socket.local-address != AP-ADDRESS or socket.peer-address.ip != peer-ip:
      throw "Unexpected SoftAP TCP socket address"
    expect-tcp_ socket request --transfer=transfer
    socket.out.write reply
    socket.out.close
  finally:
    socket.close

expect-tcp_ socket/tcp.Socket message/string --transfer/bool=false -> none:
  data := socket.in.read-bytes message.byte-size
  if data.to-string != message: throw "TCP identity check failed for '$message'"
  if transfer:
    samples := bench.HeapSamples
    bench.read-transfer socket --heap=samples
    samples.report --side="AP" --phase="dual-download" --round=1
  if socket.in.read: throw "Trailing TCP data for '$message'"

open-espnow --channel/int=CHANNEL -> espnow.Service:
  conflict := catch:
    (espnow.Service --channel=(CHANNEL + 1)).close
  if not conflict: throw "Conflicting ESP-NOW channel accepted"
  service := espnow.Service --channel=channel
  ready := false
  try:
    service.add-peer espnow.BROADCAST-ADDRESS
    ready = true
    return service
  finally:
    if not ready: service.close

send-espnow service/espnow.Service message/string -> none:
  // Broadcast frames have no link-layer acknowledgment.
  3.repeat:
    service.send message --address=espnow.BROADCAST-ADDRESS
    sleep --ms=50

receive-espnow service/espnow.Service --expected/string -> espnow.Address:
  while true:
    packet := service.receive
    if packet and packet.data.to-string == expected: return packet.address

run-test --side/string [block] -> none:
  error := catch --trace:
    with-timeout --ms=180_000: block.call
  if error:
    print "DUAL_FAIL side=$side $error"
  else:
    print "DUAL_DONE side=$side"
  sleep --ms=180_000
