// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import net show IpAddress
import net.tcpip show StackNetwork TapLink

main arguments:
  if arguments.size != 4:
    throw "Usage: tcpip-ipv6-tap-server.toit INTERFACE IPV6_ADDRESS TCP_PORT UDP_PORT"
  link := TapLink arguments[0]
  network := StackNetwork.unconfigured "ipv6-tap" link #[2, 0, 0, 0, 0, 2] --mtu=link.mtu
  try:
    address := IpAddress.parse arguments[1]
    network.enable-ipv6 --address=address
    with-timeout --ms=30_000:
      while not (network.ipv6-addresses.contains address): sleep --ms=10
      listener := network.tcp-listen (int.parse arguments[2])
      receiver := network.udp-open --port=(int.parse arguments[3])
      print "TCPIP_IPV6_TAP_READY"

      datagram := receiver.receive
      if not datagram or not datagram.address.ip.is-ipv6: throw "EXPECTED_IPV6_UDP"
      receiver.send datagram

      connection := listener.accept
      if not connection or not connection.peer-address.ip.is-ipv6: throw "EXPECTED_IPV6_TCP"
      while data := connection.in.read: connection.out.write data
      connection.out.close

      // Wait until Linux has read the echoed TCP stream and its EOF.
      completion := receiver.receive
      if not completion or completion.address != datagram.address or completion.data.to-string != "complete":
        throw "EXPECTED_IPV6_COMPLETION"
      connection.close
      receiver.close
      listener.close
      print "TCPIP_IPV6_TAP_PASS"
  finally:
    try:
      network.close
    finally:
      link.close
