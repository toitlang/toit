// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .configuration
import .deadline-queue
import .dhcp4
import .dhcp4-server
import .effects
import .igmp
import .neighbors
import .network
import .packet
import .raw-ethernet
import .raw-wifi
import .reactor-link
import .stack
import .tcp
import .tcp-listener
import .tap
import .udp
import .virtual-link

export DeadlineEntry DeadlineQueue Effects FrameResult
export InterfaceConfig Ipv4Configuration Ipv4Route Ipv4RouteSelection
export IcmpPolicy NeighborPolicy PacketCursor PacketView SendResult Stack
export DhcpClient DhcpClientPolicy DhcpLease DhcpServer DhcpServerConfig
export IgmpHost
export TcpConnection TcpPolicy TcpListener TcpListenerPolicy
export UdpDatagram UdpEndpoint UdpReceivePolicy
export StackNetwork ReactorLink LinkEvent VirtualLink RawEthernetLink RawWifiLink RawWifiStatistics TapLink

/**
A TCP/IP stack written in Toit.

The stack provides Ethernet, IPv4, ARP, IPv6 with neighbor discovery and
  autoconfiguration, ICMP, UDP with broadcast and multicast (IGMP and MLD),
  TCP, a DHCP client and a small DHCP server. $Stack is the
  synchronous protocol core; $StackNetwork runs it on a $ReactorLink and
  exposes ordinary `net` sockets.
*/
