// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import log
import net
import net.tcpip show RawEthernetLink StackNetwork TcpPolicy UdpReceivePolicy
import net.tcpip.network show TcpSocket_
import system
import system.api.ethernet show EthernetService
import system.api.network show NetworkService
import system.base.network show ProxyingNetworkServiceProvider
import system.services show ServiceProvider

/**
Provides OpenETH networking on the ESP32 through the Toit TCP/IP stack.

Call $install before opening the network with `net.ethernet.open` or $net.open.
*/
class EthernetServiceProvider extends ProxyingNetworkServiceProvider:
  static CONNECT-TIMEOUT_ ::= Duration --s=10
  static DHCP-TIMEOUT_ ::= Duration --s=16

  logger_/log.Logger ::= log.default.with-name "ethernet"
  udp-policy_/UdpReceivePolicy

  /**
  Creates a provider for the OpenETH MAC on QEMU.

  The $udp-policy limits the UDP datagrams that each socket receives.
  */
  constructor.mac-openeth --udp-policy/UdpReceivePolicy=UdpReceivePolicy:
    udp-policy_ = udp-policy
    super "system/ethernet/esp32" --major=0 --minor=2
    provides NetworkService.SELECTOR
        --handler=this
        --priority=ServiceProvider.PRIORITY-PREFERRED
        --tags=[NetworkService.TAG-ETHERNET]
    provides EthernetService.SELECTOR
        --handler=this
        --tags=[NetworkService.TAG-ETHERNET]

  proxy-mask -> int:
    return NetworkService.PROXY-ADDRESS | NetworkService.PROXY-RESOLVE |
        NetworkService.PROXY-UDP | NetworkService.PROXY-TCP

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == NetworkService.SOCKET-WRITE-INDEX:
      // The argument array can move from the RPC request to the send buffer.
      socket := convert-to-socket_ client arguments[0]
      data := arguments[1]
      if socket is TcpSocket_ and data is ByteArray:
        return (socket as TcpSocket_).write-owned data
    return super index arguments --gid=gid --client=client

  connect client/int -> List:
    connection := super client
    // Closing a service client while link setup waits can precede registration of its resource.
    if (pid --client=client) == null:
      (resource client connection[0]).close
      throw "Network closed"
    return connection

  open-network -> net.Interface:
    link := RawEthernetLink.openeth
    network/EthernetStackNetwork_? := null
    try:
      network = EthernetStackNetwork_ link --udp-policy=udp-policy_
      logger_.debug "connecting"
      if not (network.wait-for-link --timeout=CONNECT-TIMEOUT_): throw "CONNECT_FAILED"
      logger_.debug "connected"
      network.start-dhcp --hostname=system.hostname
      if not (network.wait-for-ipv4 --timeout=DHCP-TIMEOUT_): throw "IP_ASSIGN_FAILED"
      logger_.info "network address dynamically assigned through dhcp" --tags={"ip": network.address}
      return network
    finally: | is-exception _ |
      if is-exception:
        critical-do --respect-deadline=false:
          catch --trace:
            if network: network.close
            else: link.close

  close-network network/net.Interface -> none:
    network.close

class EthernetStackNetwork_ extends StackNetwork:
  ethernet-link_/RawEthernetLink

  constructor .ethernet-link_ --udp-policy/UdpReceivePolicy:
    super.unconfigured "ethernet" ethernet-link_ ethernet-link_.mac
        --mtu=ethernet-link_.mtu
        --tcp-policy=(TcpPolicy --transfer-reads)
        --udp-policy=udp-policy

  close -> none:
    critical-do --respect-deadline=false:
      try:
        super
      finally:
        ethernet-link_.close
