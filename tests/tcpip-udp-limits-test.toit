// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net
import net.tcpip show InterfaceConfig StackNetwork UdpReceivePolicy VirtualLink
import net.udp
import net.wifi
import system.api.wifi show WifiServiceClient

import ..system.extensions.esp32.wifi-tcpip show RawWifiServiceProvider WifiConfiguration_

/**
Tests that the limits for received UDP datagrams can be configured.
*/

DEVICE-ADDRESS ::= #[192, 0, 2, 1]
PEER-ADDRESS ::= #[192, 0, 2, 2]

main:
  test-policy
  test-configuration
  test-already-open
  test-default-limits
  test-large-datagrams
  test-many-datagrams

test-policy:
  policy := UdpReceivePolicy
  expect-equals 4 policy.max-datagrams
  expect-equals 4096 policy.max-bytes
  expect-equals 1472 policy.max-datagram-size
  // There is always enough room for one datagram.
  expect-equals 5000 (UdpReceivePolicy --max-datagram-size=5000).max-bytes
  expect-equals 4096 (UdpReceivePolicy --max-datagram-size=100).max-bytes
  expect-throw "INVALID_ARGUMENT": UdpReceivePolicy --max-datagram-size=5000 --max-bytes=4096

configuration limits/Map -> WifiConfiguration_:
  return WifiConfiguration_ (config limits) --no-ap

config limits/Map -> Map:
  result := {wifi.CONFIG-SSID: "test"}
  limits.do: | key value | result[key] = value
  return result

test-configuration:
  policy := (configuration {:}).udp-policy
  expect-equals 4 policy.max-datagrams
  expect-equals 4096 policy.max-bytes
  expect-equals 1472 policy.max-datagram-size

  policy = (configuration {wifi.CONFIG-UDP-MAX-DATAGRAM-SIZE: 8144}).udp-policy
  expect-equals 4 policy.max-datagrams
  expect-equals 8144 policy.max-bytes
  expect-equals 8144 policy.max-datagram-size

  policy = (configuration {
    wifi.CONFIG-UDP-MAX-DATAGRAM-SIZE: 100,
    wifi.CONFIG-UDP-MAX-DATAGRAMS: 20,
    wifi.CONFIG-UDP-MAX-BYTES: 2000,
  }).udp-policy
  expect-equals 20 policy.max-datagrams
  expect-equals 2000 policy.max-bytes
  expect-equals 100 policy.max-datagram-size

  [
    {wifi.CONFIG-UDP-MAX-DATAGRAM-SIZE: 0},
    {wifi.CONFIG-UDP-MAX-DATAGRAM-SIZE: 8145},
    {wifi.CONFIG-UDP-MAX-DATAGRAMS: 0},
    {wifi.CONFIG-UDP-MAX-BYTES: 1471},
  ].do: | invalid/Map |
    expect-not-null (catch: configuration invalid)

test-already-open:
  open := configuration {wifi.CONFIG-UDP-MAX-DATAGRAM-SIZE: 1000, wifi.CONFIG-UDP-MAX-DATAGRAMS: 10}
  // Programs that don't care about the limits can share the network.
  open.check-compatible (configuration {:})
  open.check-compatible
      configuration {wifi.CONFIG-UDP-MAX-DATAGRAM-SIZE: 1000, wifi.CONFIG-UDP-MAX-DATAGRAMS: 5}
  expect-throw "wifi already open with smaller UDP limits":
    open.check-compatible (configuration {wifi.CONFIG-UDP-MAX-DATAGRAM-SIZE: 2000})
  expect-throw "wifi already open with smaller UDP limits":
    open.check-compatible
        configuration {wifi.CONFIG-UDP-MAX-DATAGRAM-SIZE: 1000, wifi.CONFIG-UDP-MAX-DATAGRAMS: 11}

class VirtualWifiProvider extends RawWifiServiceProvider:
  link/VirtualLink ::= VirtualLink

  open-network configuration/WifiConfiguration_ -> net.Interface:
    return StackNetwork "wifi:sta" link (InterfaceConfig #[2, 0, 0, 0, 0, 1] DEVICE-ADDRESS)
        --udp-policy=configuration.udp-policy

/**
Opens the network with the given $limits, sends datagrams with the given $sizes, and
  returns the sizes of the ones that were received.
*/
exchange limits/Map sizes/List -> List:
  provider := VirtualWifiProvider
  peer-link := VirtualLink
  provider.link.connect peer-link
  peer := StackNetwork "peer" peer-link (InterfaceConfig #[2, 0, 0, 0, 0, 2] PEER-ADDRESS)
  provider.install
  client := WifiServiceClient
  try:
    client.open
    network := wifi.Client client --name=null (client.connect (config limits))
    receiver := network.udp-open
    sender := peer.udp-open
    address := net.SocketAddress (net.IpAddress DEVICE-ADDRESS) receiver.local-address.port
    // Makes sure that the peer knows the hardware address. Only a few packets can
    // wait for that.
    sender.send (udp.Datagram #[0] address)
    expect-equals 1 (with-timeout --ms=5_000: receiver.receive.data.size)

    sizes.do: | size/int | sender.send (udp.Datagram (ByteArray size: it & 0xff) address)
    // Gives the network time to deliver everything before the first one is received.
    sleep --ms=100
    result := []
    catch --unwind=(: it != DEADLINE-EXCEEDED-ERROR):
      with-timeout --ms=100:
        while true:
          data := receiver.receive.data
          data.size.repeat: expect-equals (it & 0xff) data[it]
          result.add data.size
    receiver.close
    sender.close
    network.close
    return result
  finally:
    client.close
    provider.uninstall
    peer.close

test-default-limits:
  expect-equals [1472, 1] (exchange {:} [1472, 1473, 1])
  expect-equals [1, 2, 3, 4] (exchange {:} [1, 2, 3, 4, 5, 6])
  expect-equals [1472, 1472] (exchange {:} [1472, 1472, 1472])

test-large-datagrams:
  limits := {wifi.CONFIG-UDP-MAX-DATAGRAM-SIZE: 8144}
  expect-equals [1473] (exchange limits [1473])
  expect-equals [8144] (exchange limits [8144])
  expect-equals [1] (exchange limits [8145, 1])

test-many-datagrams:
  limits := {wifi.CONFIG-UDP-MAX-DATAGRAMS: 10}
  expect-equals [1, 2, 3, 4, 5, 6, 7, 8, 9, 10] (exchange limits [1, 2, 3, 4, 5, 6, 7, 8, 9, 10, 11])
  // The limit for the bytes doesn't change.
  expect-equals [1472, 1472] (exchange limits [1472, 1472, 1472])
  limits[wifi.CONFIG-UDP-MAX-BYTES] = 3 * 1472
  expect-equals [1472, 1472, 1472] (exchange limits [1472, 1472, 1472, 1472])
