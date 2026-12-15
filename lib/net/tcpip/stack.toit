// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io
import io show BIG-ENDIAN

import .checksum show internet-checksum-sum_
import .configuration
import .deadline-queue show DeadlineEntry DeadlineQueue
import .dhcp4
import .dhcp4-server
import .effects
import .igmp show IgmpHost
import .ipv4-reassembly show Ipv4Reassembler Ipv4ReassemblyPolicy
import .neighbors
import .packet show PacketView
import .tcp
import .tcp-isn show initial-sequence
import .tcp-listener
import .udp
import .wire.arp as arp
import .wire.dhcp4 as dhcp-wire
import .wire.ethernet as ethernet
import .wire.icmp4 as icmp4
import .wire.igmp as igmp-wire
import .wire.ipv4 as ipv4
import .wire.tcp as tcp-wire
import .wire.udp as udp-wire

BROADCAST-IPV4-ADDRESS ::= #[255, 255, 255, 255]
EPHEMERAL-PORT-FIRST ::= 49152
EPHEMERAL-PORT-LAST ::= 65535

/** Rate limits for ICMP messages the stack originates. */
class IcmpPolicy:
  max-echo-reply-bytes/int
  burst/int
  refill-interval-us/int

  constructor --.max-echo-reply-bytes=1472 --.burst=8 --.refill-interval-us=100_000:
    if max-echo-reply-bytes < 0 or burst <= 0 or refill-interval-us <= 0:
      throw "INVALID_ARGUMENT"

/** A simple token bucket used for ICMP rate limiting. */
class TokenBucket_:
  burst/int
  refill-interval-us/int
  tokens/int := 0
  refilled-us/int := 0
  suppressed/int := 0

  constructor .burst .refill-interval-us:
    tokens = burst

  take now-us/int -> bool:
    if now-us > refilled-us:
      refill := (now-us - refilled-us) / refill-interval-us
      if refill > 0:
        tokens = min burst (tokens + refill)
        refilled-us += refill * refill-interval-us
    if tokens == 0:
      suppressed++
      return false
    tokens--
    return true

/**
The protocol core of one Ethernet/IPv4 interface.

The core is synchronous: every entry point runs to completion, mutates
  protocol state, and appends typed effects to the supplied $Effects. It never
  reads the clock, sleeps, or calls back into the owner. The owner (see
  `StackNetwork`) delivers frames, commands and due deadlines from one task.
*/
class Stack:
  hardware-address/ByteArray
  mtu/int
  ttl/int
  neighbor-policy/NeighborPolicy
  icmp-policy/IcmpPolicy
  udp-policy/UdpReceivePolicy

  ipv4_/Ipv4Configuration? := null
  link-up_/bool := false
  deadlines_/DeadlineQueue := DeadlineQueue
  neighbors_/NeighborCache
  reassembler_/Ipv4Reassembler
  reassembly-deadline_/DeadlineEntry := DeadlineEntry null
  link-down-deadline_/DeadlineEntry := DeadlineEntry null
  /** How long connections survive a link loss before they are aborted. */
  static LINK-DOWN-ABORT-US_ ::= 30_000_000
  icmp-bucket_/TokenBucket_ := TokenBucket_ 1 1
  udp-endpoints_/List := []
  tcp-connections_/List := []
  /** Compact records of closed connections still in TIME-WAIT, oldest first. */
  time-waits_/List := []
  chunk-pool_/ChunkPool_ := ChunkPool_
  static MAX-TIME-WAITS_ ::= 16
  // Bumped whenever the IPv4 configuration changes; invalidates route caches.
  configuration-generation_/int := 0
  tcp-listeners_/List := []
  tcp-policy/TcpPolicy
  tcp-listener-policy/TcpListenerPolicy
  dhcp_/DhcpClient? := null
  dhcp-server_/DhcpServer? := null
  igmp_/IgmpHost? := null
  isn-key_/ByteArray := ByteArray 16: random 256
  reset-bucket_/TokenBucket_ := TokenBucket_ 8 100_000
  identification_/int := (random 0x10000)
  drop-counts_/Map := {:}
  // Every outgoing frame is built here and handed to the link before the
  // next one is built; links and queued effects copy what they retain.
  tx-frame_/ByteArray := #[]

  constructor.with-config config/InterfaceConfig
      --neighbor-policy/NeighborPolicy=NeighborPolicy
      --reassembly-policy/Ipv4ReassemblyPolicy=Ipv4ReassemblyPolicy
      --icmp-policy/IcmpPolicy=IcmpPolicy
      --udp-policy/UdpReceivePolicy=UdpReceivePolicy
      --tcp-policy/TcpPolicy=TcpPolicy
      --tcp-listener-policy/TcpListenerPolicy=TcpListenerPolicy:
    return Stack config.hardware-address
        --mtu=config.mtu
        --ttl=config.ttl
        --ipv4=config.ipv4-configuration
        --neighbor-policy=neighbor-policy
        --reassembly-policy=reassembly-policy
        --icmp-policy=icmp-policy
        --udp-policy=udp-policy
        --tcp-policy=tcp-policy
        --tcp-listener-policy=tcp-listener-policy

  constructor hardware-address/ByteArray
      --mtu/int=1500
      --ttl/int=64
      --ipv4/Ipv4Configuration?=null
      --.neighbor-policy=NeighborPolicy
      --reassembly-policy/Ipv4ReassemblyPolicy=Ipv4ReassemblyPolicy
      --.icmp-policy=IcmpPolicy
      --.udp-policy=UdpReceivePolicy
      --.tcp-policy=TcpPolicy
      --.tcp-listener-policy=TcpListenerPolicy:
    validate-link-configuration_ hardware-address ttl mtu
    this.hardware-address = hardware-address.copy
    this.mtu = mtu
    this.ttl = ttl
    tx-frame_ = ByteArray (mtu + ethernet.ETHERNET-HEADER-SIZE)
    ipv4_ = ipv4
    neighbors_ = NeighborCache neighbor-policy --hardware-address=this.hardware-address --deadlines=deadlines_
    reassembler_ = Ipv4Reassembler --policy=reassembly-policy
    reassembly-deadline_.owner = this
    link-down-deadline_.owner = this
    icmp-bucket_ = TokenBucket_ icmp-policy.burst icmp-policy.refill-interval-us

  // --- Link and configuration -------------------------------------------

  link-up -> bool: return link-up_

  /**
  Reports link availability. Link loss drops all pending output; TCP
    connections survive a loss shorter than $LINK-DOWN-ABORT-US_ so that
    a Wi-Fi reassociation keeping the same address is transparent.
  */
  set-link-up up/bool now-us/int effects/Effects -> none:
    if up == link-up_: return
    link-up_ = up
    if not up:
      neighbors_.clear effects
      reassembler_.clear
      deadlines_.cancel reassembly-deadline_
      deadlines_.arm link-down-deadline_ (now-us + LINK-DOWN-ABORT-US_) DEADLINE-LINK-DOWN_
      if dhcp_: dhcp_.restart now-us effects
    else:
      deadlines_.cancel link-down-deadline_
      if dhcp_: dhcp_.restart now-us effects
    if up and igmp_ and ipv4_: igmp_.report-all now-us effects

  /** Aborts every TCP connection and half-open entry with $reason. */
  abort-tcp-connections_ reason/string now-us/int effects/Effects -> none:
    connections := tcp-connections_
    tcp-connections_ = []
    connections.do: | connection/TcpConnection |
      if connection.state != STATE-CLOSED:
        connection.effects_ = effects
        connection.abort reason now-us effects
      deadlines_.cancel connection.deadline
    tcp-listeners_.do: | listener/TcpListener |
      listener.half-open_.do: | entry/TcpSynEntry_ | deadlines_.cancel entry.deadline
      listener.half-open_ = []
    time-waits_.do: | entry/TimeWaitEntry_ | deadlines_.cancel entry.deadline
    time-waits_ = []

  ipv4-configuration -> Ipv4Configuration?: return ipv4_
  is-ipv4-configured -> bool: return ipv4_ != null

  /** Installs $configuration, replacing any previous one. */
  set-ipv4-configuration configuration/Ipv4Configuration now-us/int effects/Effects
      --reason/string="configured" -> none:
    previous := ipv4_
    ipv4_ = configuration
    configuration-generation_++
    if not previous or previous.address != configuration.address:
      neighbors_.clear effects
      reassembler_.clear
      // Connections bound to another address cannot continue.
      if (tcp-connections_.any: it.local-address != configuration.address):
        abort-tcp-connections_ "address-changed" now-us effects
      if igmp_ and link-up_: igmp_.report-all now-us effects
    effects.configuration-changed configuration reason

  /** Removes the IPv4 configuration. Sockets keep their bindings. */
  clear-ipv4-configuration now-us/int effects/Effects --reason/string="unconfigured" -> none:
    if not ipv4_: return
    ipv4_ = null
    configuration-generation_++
    neighbors_.clear effects
    reassembler_.clear
    effects.configuration-changed null reason

  /** Replaces the DNS server list of the current configuration. */
  set-ipv4-dns-servers servers/List now-us/int effects/Effects -> none:
    config := ipv4_
    if not config: throw "NETWORK_UNCONFIGURED"
    replacement := Ipv4Configuration config.address config.prefix-length
        --gateways=config.gateways
        --dns-servers=servers
        --routes=config.routes
    set-ipv4-configuration replacement now-us effects --reason="dns-changed"

  /** Drops all sockets and protocol state. Used when the owner shuts down. */
  discard-all now-us/int effects/Effects --send-resets/bool=true -> none:
    udp-endpoints_.do: | endpoint/UdpEndpoint |
      endpoint.closed_ = true
      endpoint.clear-queue_
      endpoint.memberships_ = []
      effects.udp-closed endpoint
    udp-endpoints_ = []
    tcp-connections_.do: | connection/TcpConnection |
      if connection.state != STATE-CLOSED:
        connection.effects_ = effects
        if send-resets: connection.abort "network-down" now-us effects
        else: connection.enter-closed_ "network-down" effects
    tcp-connections_ = []
    time-waits_ = []
    tcp-listeners_.do: | listener/TcpListener |
      listener.closed_ = true
      listener.half-open_ = []
      listener.accept-queue_.clear
      effects.tcp-listener-closed listener "network-down"
    tcp-listeners_ = []
    neighbors_.clear effects
    reassembler_.clear
    deadlines_.clear

  // --- Timers -------------------------------------------------------------

  /** The earliest absolute deadline in microseconds, or null. */
  next-deadline -> int?: return deadlines_.next-deadline

  /** Runs every deadline that is due at $now-us. */
  handle-timeouts now-us/int effects/Effects -> none:
    while entry := deadlines_.pop-due now-us:
      owner := entry.owner
      if owner is NeighborEntry:
        neighbors_.handle-deadline owner entry.kind (ipv4_ ? ipv4_.address : null) now-us effects
      else if identical owner this:
        handle-own-deadline_ entry.kind now-us effects
      else:
        handle-deadline_ owner entry.kind now-us effects

  static DEADLINE-REASSEMBLY_ ::= 1
  static DEADLINE-LINK-DOWN_ ::= 2

  handle-own-deadline_ kind/int now-us/int effects/Effects -> none:
    if kind == DEADLINE-REASSEMBLY_:
      while expiry := reassembler_.take-expired now-us:
        if expiry.quote: send-reassembly-timeout_ expiry.quote now-us effects
      arm-reassembly-deadline_
    else if kind == DEADLINE-LINK-DOWN_ and not link-up_:
      abort-tcp-connections_ "network-down" now-us effects

  handle-deadline_ owner kind/int now-us/int effects/Effects -> none:
    if owner is DhcpClient:
      if identical owner dhcp_: owner.handle-timeout kind now-us effects
    else if owner is DhcpServer:
      if identical owner dhcp-server_: owner.handle-timeout now-us effects
    else if owner is IgmpHost:
      if identical owner igmp_: owner.handle-timeout now-us effects
    else if owner is TcpConnection:
      connection/TcpConnection := owner
      connection.effects_ = effects
      connection.handle-timeout now-us effects
      finish-tcp_ connection now-us effects
    else if owner is TcpSynEntry_:
      handle-syn-entry-timeout_ owner now-us effects
    else if owner is TimeWaitEntry_:
      time-waits_.remove owner
    else:
      throw "INVALID_DEADLINE_OWNER"

  arm-reassembly-deadline_ -> none:
    deadline := reassembler_.next-deadline
    if deadline: deadlines_.arm reassembly-deadline_ deadline DEADLINE-REASSEMBLY_
    else: deadlines_.cancel reassembly-deadline_

  // --- Statistics --------------------------------------------------------

  neighbor-count -> int: return neighbors_.size
  deadline-count -> int: return deadlines_.size
  drop-count reason/string -> int: return drop-counts_.get reason --if-absent=: 0
  ipv4-reassembly-datagrams -> int: return reassembler_.datagrams
  ipv4-reassembly-bytes -> int: return reassembler_.retained-bytes
  icmp-suppressed-count -> int: return icmp-bucket_.suppressed

  // --- Input --------------------------------------------------------------

  /** Processes one received Ethernet frame. */
  handle-frame frame/ByteArray now-us/int effects/Effects -> FrameResult:
    return handle-view (PacketView frame) now-us effects

  handle-view frame/PacketView now-us/int effects/Effects -> FrameResult:
    if not link-up_: return drop_ "network-down"
    if handle-fast_ frame now-us effects: return FrameResult.accepted
    ethernet-frame := ethernet.parse frame
    if not ethernet-frame: return drop_ "truncated-ethernet"
    ether-type := ethernet-frame.ether-type
    if ether-type == ethernet.ETHERTYPE-ARP:
      if not ethernet-frame.destination-equals hardware-address and
          not ethernet-frame.destination-equals BROADCAST-HARDWARE-ADDRESS:
        return drop_ "ethernet-not-for-us"
      return handle-arp_ ethernet-frame now-us effects
    if ether-type == ethernet.ETHERTYPE-IPV4:
      return handle-ipv4_ ethernet-frame now-us effects
    return drop_ "unsupported-ethertype"

  /**
  Handles the common case without intermediate objects: an unfragmented,
    option-free IPv4 TCP segment from a unicast source, addressed to this
    interface, for an established connection, carrying only ACK and PSH.

  Returns false when the frame needs the general path, which repeats every
    check; nothing has been changed in that case.
  */
  handle-fast_ frame/PacketView now-us/int effects/Effects -> bool:
    config := ipv4_
    if not config: return false
    data := frame.data_
    at := frame.from_
    size := frame.to_ - at
    if size < 54: return false
    if data[at + 12] != 0x08 or data[at + 13] != 0x00: return false
    hardware := hardware-address
    if data[at] != hardware[0] or data[at + 1] != hardware[1] or
        data[at + 2] != hardware[2] or data[at + 3] != hardware[3] or
        data[at + 4] != hardware[4] or data[at + 5] != hardware[5]:
      return false
    if (data[at + 6] & 1) != 0: return false
    ip := at + 14
    if data[ip] != 0x45 or data[ip + 9] != tcp-wire.PROTOCOL-NUMBER or data[ip + 8] == 0: return false
    // No reserved bit, no more-fragments, offset zero; don't-fragment is fine.
    if (data[ip + 6] & 0xbf) != 0 or data[ip + 7] != 0: return false
    total-length := data[ip + 2] << 8 | data[ip + 3]
    if total-length < 40 or total-length > size - 14 or total-length > mtu: return false
    address := config.address
    if data[ip + 16] != address[0] or data[ip + 17] != address[1] or
        data[ip + 18] != address[2] or data[ip + 19] != address[3]:
      return false
    if (internet-checksum-sum_ data ip (ip + 20) 0) != 0xffff: return false
    tcp := ip + 20
    if data[tcp + 12] >> 4 != 5: return false
    flags := data[tcp + 13]
    if (flags & ~(tcp-wire.FLAG-ACK | tcp-wire.FLAG-PSH)) != 0 or (flags & tcp-wire.FLAG-ACK) == 0:
      return false
    // Match the connection on ports and address bytes: no 32-bit key, which
    // would be a large integer on 32-bit targets.
    connection := find-tcp-connection-in-frame_ data (ip + 12)
        (data[tcp] << 8 | data[tcp + 1])
        (data[tcp + 2] << 8 | data[tcp + 3])
    if not connection or connection.state != STATE-ESTABLISHED: return false
    end := ip + total-length
    if (tcp-wire.segment-checksum_ data (ip + 12) data tcp end) != 0: return false
    sequence := BIG-ENDIAN.uint32 data (tcp + 4)
    acknowledgment := BIG-ENDIAN.uint32 data (tcp + 8)
    window := data[tcp + 14] << 8 | data[tcp + 15]
    connection.effects_ = effects
    if not connection.handle-fast data (tcp + 20) (end - tcp - 20) sequence acknowledgment window now-us effects:
      return false
    finish-tcp_ connection now-us effects
    return true

  handle-arp_ frame/ethernet.EthernetFrame now-us/int effects/Effects -> FrameResult:
    packet := arp.parse frame.payload
    if not packet: return drop_ "truncated-arp"
    if packet.hardware-type != arp.HARDWARE-ETHERNET or
        packet.protocol-type != arp.PROTOCOL-IPV4 or
        packet.hardware-size != 6 or packet.protocol-size != 4:
      return drop_ "unsupported-arp-format"
    operation := packet.operation
    if operation != arp.OPERATION-REQUEST and operation != arp.OPERATION-REPLY:
      return drop_ "unsupported-arp-operation"
    sender-hardware := packet.sender-hardware
    if not valid-unicast-hardware-address sender-hardware or
        sender-hardware == hardware-address:
      return drop_ "invalid-arp-sender"
    sender-protocol := packet.sender-protocol
    target-protocol := packet.target-protocol

    if handle-arp-address-detection_ sender-hardware sender-protocol target-protocol now-us effects:
      return FrameResult.accepted

    config := ipv4_
    if not config: return drop_ "network-unconfigured"
    if sender-protocol == config.address:
      effects.address-conflict sender-hardware
      return FrameResult.accepted
    for-us := target-protocol == config.address
    if not valid-unicast-ipv4-address sender-protocol or
        not config.is-on-link-unicast sender-protocol:
      return for-us ? FrameResult.accepted : (drop_ "arp-not-for-us")
    // Learn from any ARP naming us; refresh existing entries from any ARP.
    neighbors_.learn sender-protocol sender-hardware now-us effects --create=for-us
    if operation == arp.OPERATION-REQUEST and for-us:
      reply := arp.build-reply packet hardware-address config.address
      effects.transmit (ethernet.build sender-hardware hardware-address \
          ethernet.ETHERTYPE-ARP (PacketView reply))
      return FrameResult.replied
    return for-us ? FrameResult.accepted : (drop_ "arp-not-for-us")

  // DHCP address conflict detection. Returns true when the ARP packet was
  // consumed by the client.
  handle-arp-address-detection_ sender-hardware/ByteArray sender-protocol/ByteArray
      target-protocol/ByteArray now-us/int effects/Effects -> bool:
    client := dhcp_
    if not client: return false
    candidate := client.candidate-address
    if not candidate: return false
    claims := sender-protocol == candidate
    probes := client.state == DHCP-PROBING and target-protocol == candidate and
        sender-protocol == #[0, 0, 0, 0]
    if not claims and not probes: return false
    client.address-conflict sender-hardware now-us effects
    return true

  handle-ipv4_ frame/ethernet.EthernetFrame now-us/int effects/Effects -> FrameResult:
    packet := ipv4.parse frame.payload
    if not packet: return drop_ "invalid-ipv4"
    fragmentation := packet.fragmentation
    fragmented := (fragmentation & 0x3fff) != 0
    if (fragmentation & 0x8000) != 0 or (fragmented and (fragmentation & 0x4000) != 0):
      return drop_ "invalid-fragment-flags"
    if not packet.checksum-valid: return drop_ "invalid-ipv4-checksum"
    if error := packet.options-error: return drop_ error
    if packet.ttl == 0: return drop_ "expired-ipv4"
    if packet.total-length > mtu: return drop_ "ipv4-exceeds-mtu"
    source-hardware := frame.source
    if not valid-unicast-hardware-address source-hardware or
        source-hardware == hardware-address:
      return drop_ "invalid-ipv4-source-hardware"

    protocol := packet.protocol
    // Unconfigured-address protocols (DHCP) run before address checks.
    if not fragmented and protocol == ipv4.PROTOCOL-UDP:
      result := handle-unconfigured-udp_ frame packet now-us effects
      if result: return result

    config := ipv4_
    if not config: return drop_ "network-unconfigured"
    destination-key := packet.destination-key
    for-us := destination-key == config.address-key
    broadcast := not for-us and config.is-local-broadcast-key destination-key
    multicast := not for-us and not broadcast and igmp-wire.is-group destination-key
    if for-us:
      if not frame.destination-equals hardware-address: return drop_ "ipv4-not-for-us"
    else if broadcast:
      if protocol != ipv4.PROTOCOL-UDP: return drop_ "broadcast-ipv4"
    else if multicast:
      if not accepts-multicast_ destination-key protocol:
        return drop_ "multicast-not-for-us"
      if not frame.destination-equals (igmp-wire.ethernet-address destination-key):
        return drop_ "multicast-not-for-us"
    else:
      return drop_ "ipv4-not-for-us"
    source-key := packet.source-key
    if source-key == config.address-key:
      effects.address-conflict source-hardware
      return drop_ "ipv4-source-conflict"
    if protocol == ipv4.PROTOCOL-IGMP:
      return handle-igmp_ frame packet now-us effects
    if not config.is-valid-source-key source-key: return drop_ "invalid-ipv4-source"

    quote/PacketView? := null
    if fragmented:
      result := reassembler_.accept frame.payload now-us
      arm-reassembly-deadline_
      if result.status == "dropped": return drop_ (result.reason or "invalid-fragment")
      if not result.packet: return FrameResult.accepted
      packet = ipv4.parse (PacketView result.packet)
      if not packet: return drop_ "invalid-reassembled-ipv4"
      quote = PacketView result.quote
    if protocol == ipv4.PROTOCOL-UDP:
      return handle-udp_ frame packet now-us effects --quote=quote --broadcast=(broadcast or multicast)
    if protocol == ipv4.PROTOCOL-ICMP:
      return handle-icmp4_ frame packet now-us effects
    return handle-transport_ frame packet now-us effects

  handle-transport_ frame/ethernet.EthernetFrame packet/ipv4.Packet now-us/int
      effects/Effects -> FrameResult:
    if packet.protocol == tcp-wire.PROTOCOL-NUMBER:
      return handle-tcp_ frame packet now-us effects
    return drop_ "unsupported-ipv4-protocol"

  handle-igmp_ frame/ethernet.EthernetFrame packet/ipv4.Packet now-us/int
      effects/Effects -> FrameResult:
    host := igmp_
    if not host: return drop_ "igmp-disabled"
    if packet.ttl != 1 or (packet.fragmentation & 0x3fff) != 0:
      return drop_ "invalid-igmp-envelope"
    message := igmp-wire.parse packet.payload
    if not message or not message.valid: return drop_ "invalid-igmp"
    if message.type == igmp-wire.TYPE-LEAVE: return FrameResult.accepted
    destination := ipv4-key packet.destination
    expected := message.type == igmp-wire.TYPE-QUERY and message.group == 0
        ? igmp-wire.ALL-SYSTEMS
        : message.group
    if destination != expected or not host.contains destination or
        not frame.destination-equals (igmp-wire.ethernet-address destination):
      return drop_ "igmp-not-for-us"
    host.handle message now-us effects
    return FrameResult.accepted

  accepts-multicast_ group/int protocol/int -> bool:
    host := igmp_
    if not host: return false
    if protocol == ipv4.PROTOCOL-IGMP: return host.contains group
    return protocol == ipv4.PROTOCOL-UDP and group != igmp-wire.ALL-SYSTEMS and host.contains group

  handle-unconfigured-udp_ frame/ethernet.EthernetFrame packet/ipv4.Packet now-us/int
      effects/Effects -> FrameResult?:
    datagram := udp-wire.parse packet.payload
    if not datagram: return null
    if dhcp_ and datagram.source-port == DHCP-SERVER-PORT and
        datagram.destination-port == DHCP-CLIENT-PORT:
      if not frame.destination-equals hardware-address and
          not frame.destination-equals BROADCAST-HARDWARE-ADDRESS:
        return drop_ "ethernet-not-for-us"
      if not datagram.checksum-valid packet.source packet.destination:
        return drop_ "invalid-udp-checksum"
      message := dhcp-wire.parse datagram.payload
      if not message: return drop_ "invalid-dhcp"
      dhcp_.handle message now-us effects
      return FrameResult.accepted
    return handle-dhcp-server-udp_ frame packet datagram now-us effects

  handle-dhcp-server-udp_ frame/ethernet.EthernetFrame packet/ipv4.Packet
      datagram/udp-wire.Packet now-us/int effects/Effects -> FrameResult?:
    server := dhcp-server_
    if not server or datagram.source-port != DHCP-CLIENT-PORT or
        datagram.destination-port != DHCP-SERVER-PORT:
      return null
    if not frame.destination-equals hardware-address and
        not frame.destination-equals BROADCAST-HARDWARE-ADDRESS:
      return drop_ "ethernet-not-for-us"
    destination := packet.destination
    if destination != BROADCAST-IPV4-ADDRESS and (not ipv4_ or destination != ipv4_.address):
      return drop_ "invalid-dhcp-destination"
    if not datagram.checksum-valid packet.source destination:
      return drop_ "invalid-udp-checksum"
    message := dhcp-wire.parse datagram.payload
    if not message: return drop_ "invalid-dhcp"
    server.handle message frame.source now-us effects
    return FrameResult.accepted

  handle-icmp4_ frame/ethernet.EthernetFrame packet/ipv4.Packet now-us/int
      effects/Effects -> FrameResult:
    message := icmp4.parse packet.payload
    if not message: return drop_ "truncated-icmp4"
    if not message.checksum-valid: return drop_ "invalid-icmp4-checksum"
    type := message.type
    if type == icmp4.TYPE-DESTINATION-UNREACHABLE or
        type == icmp4.TYPE-TIME-EXCEEDED or
        type == icmp4.TYPE-PARAMETER-PROBLEM:
      return handle-icmp-error_ message now-us effects
    if type != icmp4.TYPE-ECHO-REQUEST or message.code != 0:
      return drop_ "unsupported-icmp4-message"
    if packet.payload.size > icmp-policy.max-echo-reply-bytes:
      return drop_ "icmp4-echo-too-large"
    if not icmp-bucket_.take now-us: return FrameResult.accepted
    reply := icmp4.build-echo-reply message
    // Reply directly to the requesting hardware address; no ARP needed.
    transmit-ipv4-to-hardware_ frame.source packet.source ipv4.PROTOCOL-ICMP reply effects
    return FrameResult.replied

  handle-icmp-error_ message/icmp4.Packet now-us/int effects/Effects -> FrameResult:
    config := ipv4_
    quote := message.error-quote
    if not quote: return drop_ "invalid-icmp4-quote"
    quoted := ipv4.parse-quote quote
    if not quoted or not quoted.checksum-valid or not quoted.source-equals config.address:
      return drop_ "invalid-icmp4-quote"
    prefix := quoted.payload-prefix
    if prefix.size < 8: return drop_ "invalid-icmp4-quote"
    if quoted.protocol == ipv4.PROTOCOL-UDP:
      if message.type != icmp4.TYPE-DESTINATION-UNREACHABLE: return FrameResult.accepted
      local-port := prefix.uint16 0
      remote-port := prefix.uint16 2
      remote := quoted.destination
      endpoint := select-udp-endpoint_ local-port remote remote-port
      if endpoint and endpoint.is-connected:
        effects.udp-error endpoint "connection-refused" remote remote-port
      return FrameResult.accepted
    return handle-transport-icmp-error_ message quoted now-us effects

  handle-transport-icmp-error_ message/icmp4.Packet quoted/ipv4.QuotedPacket now-us/int
      effects/Effects -> FrameResult:
    if quoted.protocol != tcp-wire.PROTOCOL-NUMBER: return drop_ "unsupported-icmp4-error"
    prefix := quoted.payload-prefix
    local-port := prefix.uint16 0
    remote-port := prefix.uint16 2
    sequence := prefix.uint32 4
    connection := find-tcp-connection_ (ipv4-key quoted.destination) remote-port local-port
    if not connection: return FrameResult.accepted
    connection.effects_ = effects
    // Only act on errors quoting outstanding data.
    if not (serial-in-flight_ connection sequence): return FrameResult.accepted
    if message.type == icmp4.TYPE-DESTINATION-UNREACHABLE:
      code := message.code
      if code == 4:
        next-hop-mtu := message.next-hop-mtu
        if next-hop-mtu: connection.reduce-path-mtu next-hop-mtu now-us
      else if connection.state == STATE-SYN-SENT and (code == 0 or code == 1 or code == 2 or code == 3):
        connection.abort "connection-refused" now-us effects
    finish-tcp_ connection now-us effects
    return FrameResult.accepted

  static serial-in-flight_ connection/TcpConnection sequence/int -> bool:
    una := connection.send-una_
    distance := (sequence - una) & 0xffff_ffff
    return distance < ((connection.send-next_ - una) & 0xffff_ffff) or sequence == una

  handle-udp_ frame/ethernet.EthernetFrame packet/ipv4.Packet now-us/int effects/Effects
      --quote/PacketView? --broadcast/bool -> FrameResult:
    datagram := udp-wire.parse packet.payload
    if not datagram: return drop_ "invalid-udp"
    source := packet.source
    destination := packet.destination
    if not datagram.checksum-valid source destination: return drop_ "invalid-udp-checksum"
    payload := datagram.payload
    source-port := datagram.source-port
    destination-port := datagram.destination-port
    if broadcast:
      // Deliver to every matching endpoint; bounded per endpoint.
      group := igmp-wire.is-group (ipv4-key destination) ? (ipv4-key destination) : null
      delivered := false
      matched := false
      data/ByteArray? := null
      udp-endpoints_.do: | endpoint/UdpEndpoint |
        if endpoint.local-port != destination-port: continue.do
        if group:
          if not endpoint.memberships_.contains group: continue.do
        else if not endpoint.broadcast-enabled and not endpoint.reuse-address:
          // Plain sockets still receive broadcast on their port; keep it simple.
          null
        if not endpoint.accepts source source-port: continue.do
        matched = true
        if not endpoint.can-enqueue payload.size: continue.do
        if not data: data = payload.copy
        deliver-udp_ endpoint (UdpDatagram source source-port destination destination-port data) effects
        delivered = true
      if matched and not delivered: return drop_ "udp-receive-queue-full"
      return FrameResult.accepted

    endpoint := select-udp-endpoint_ destination-port source source-port
    if not endpoint:
      if frame.destination-equals BROADCAST-HARDWARE-ADDRESS: return FrameResult.accepted
      if not icmp-bucket_.take now-us: return FrameResult.accepted
      message := icmp4.build-destination-unreachable (quote or packet.quote-for-error) --code=3
      transmit-ipv4-to-hardware_ frame.source source ipv4.PROTOCOL-ICMP message effects
      return FrameResult.replied
    if not endpoint.can-enqueue payload.size: return drop_ "udp-receive-queue-full"
    deliver-udp_ endpoint (UdpDatagram source source-port destination destination-port payload.copy) effects
    return FrameResult.accepted

  deliver-udp_ endpoint/UdpEndpoint datagram/UdpDatagram effects/Effects -> none:
    if endpoint.enqueue datagram: effects.udp-readable endpoint

  /** Selects the best unicast endpoint for a datagram: connected match first. */
  select-udp-endpoint_ local-port/int remote/ByteArray remote-port/int -> UdpEndpoint?:
    best/UdpEndpoint? := null
    udp-endpoints_.do: | endpoint/UdpEndpoint |
      if endpoint.local-port != local-port: continue.do
      if endpoint.is-connected:
        if endpoint.accepts remote remote-port: return endpoint
      else if not best:
        best = endpoint
    return best

  // --- Output -------------------------------------------------------------

  static IP-OFFSET_ ::= 14
  static TRANSPORT-OFFSET_ ::= 34

  /** Allocates the next IPv4 identification value. */
  next-identification_ -> int:
    result := identification_
    identification_ = (result + 1) & 0xffff
    return result

  /**
  Sends $payload as an IPv4 packet to $destination.

  The packet is routed and, when needed, queued for ARP resolution. Payloads
    larger than the MTU are fragmented unless $dont-fragment is set.
  */
  send-ipv4 destination/ByteArray protocol/int payload/ByteArray now-us/int effects/Effects
      --token/int?=null --ttl/int=this.ttl --dont-fragment/bool=false
      --source/ByteArray?=null -> SendResult:
    config := ipv4_
    if not link-up_: return SendResult.rejected "network-down"
    if not config and not source: return SendResult.rejected "network-unconfigured"
    source = source or config.address
    if payload.size + ipv4.MINIMUM-HEADER-SIZE > mtu:
      if dont-fragment: return SendResult.rejected "message-too-long"
      return send-fragments_ source destination protocol payload now-us effects --token=token --ttl=ttl
    tx := tx-frame_
    tx.replace TRANSPORT-OFFSET_ payload
    ipv4.write-header tx source destination protocol
        --at=IP-OFFSET_
        --payload-size=payload.size
        --identification=next-identification_
        --ttl=ttl
        --dont-fragment=dont-fragment
    return transmit-frame_ destination (TRANSPORT-OFFSET_ + payload.size) now-us effects --token=token

  /**
  Transmits the IPv4 packet that $tx-frame_ holds (headers written, length
    $length), resolving the Ethernet destination for $destination.
  */
  transmit-frame_ destination/ByteArray length/int now-us/int effects/Effects
      --token/int?=null -> SendResult:
    config := ipv4_
    tx := tx-frame_
    if destination == BROADCAST-IPV4-ADDRESS or (config and config.is-local-broadcast destination):
      ethernet.write-header tx BROADCAST-HARDWARE-ADDRESS hardware-address ethernet.ETHERTYPE-IPV4
      effects.transmit tx --length=length --scratch
      return SendResult.sent
    destination-key := ipv4-key destination
    if igmp-wire.is-group destination-key:
      ethernet.write-header tx (igmp-wire.ethernet-address destination-key) hardware-address ethernet.ETHERTYPE-IPV4
      effects.transmit tx --length=length --scratch
      return SendResult.sent
    if not config: return SendResult.rejected "network-unconfigured"
    route := config.select-route destination mtu
    if not route: return SendResult.rejected "no-route"
    ethernet.write-header tx BROADCAST-HARDWARE-ADDRESS hardware-address ethernet.ETHERTYPE-IPV4
    return neighbors_.send tx length route.next-hop config.address now-us effects --token=token

  send-fragments_ source/ByteArray destination/ByteArray protocol/int payload/ByteArray now-us/int
      effects/Effects --token/int? --ttl/int -> SendResult:
    config := ipv4_
    fragments := ipv4.build-fragments source destination protocol (PacketView payload)
        --identification=next-identification_
        --ttl=ttl
        --mtu=mtu
        --headroom=ethernet.ETHERNET-HEADER-SIZE
    result := SendResult.sent
    fragments.do: | fragment/ByteArray |
      if destination == BROADCAST-IPV4-ADDRESS or (config and config.is-local-broadcast destination):
        ethernet.write-header fragment BROADCAST-HARDWARE-ADDRESS hardware-address ethernet.ETHERTYPE-IPV4
        effects.transmit fragment
      else:
        if not config: return SendResult.rejected "network-unconfigured"
        route := config.select-route destination mtu
        if not route: return SendResult.rejected "no-route"
        ethernet.write-header fragment BROADCAST-HARDWARE-ADDRESS hardware-address ethernet.ETHERTYPE-IPV4
        result = neighbors_.send fragment fragment.size route.next-hop config.address now-us effects
            --token=token
            --no-scratch
        if result.is-rejected: return result
    return result

  /** Transmits an IPv4 packet straight to a known hardware address. */
  transmit-ipv4_ hardware/ByteArray source/ByteArray destination/ByteArray protocol/int
      payload/ByteArray effects/Effects --ttl/int=this.ttl -> SendResult:
    if payload.size + ipv4.MINIMUM-HEADER-SIZE > mtu:
      fragments := ipv4.build-fragments source destination protocol (PacketView payload)
          --identification=next-identification_
          --ttl=ttl
          --mtu=mtu
          --headroom=ethernet.ETHERNET-HEADER-SIZE
      fragments.do: | fragment/ByteArray |
        ethernet.write-header fragment hardware hardware-address ethernet.ETHERTYPE-IPV4
        effects.transmit fragment
      return SendResult.sent
    tx := tx-frame_
    tx.replace TRANSPORT-OFFSET_ payload
    ipv4.write-header tx source destination protocol
        --at=IP-OFFSET_
        --payload-size=payload.size
        --identification=next-identification_
        --ttl=ttl
    ethernet.write-header tx hardware hardware-address ethernet.ETHERTYPE-IPV4
    effects.transmit tx --length=(TRANSPORT-OFFSET_ + payload.size) --scratch
    return SendResult.sent

  transmit-ipv4-to-hardware_ hardware/ByteArray destination/ByteArray protocol/int
      payload/ByteArray effects/Effects -> none:
    config := ipv4_
    if not link-up_ or not config: return
    transmit-ipv4_ hardware config.address destination protocol payload effects

  /**
  Transmits the complete frame of $length bytes that $connection built into
    $tx-frame_. Segments are never fragmented; a segment that cannot be sent
    now is simply dropped and recovered by retransmission.
  */
  tcp-transmit_ connection/TcpConnection length/int now-us/int effects/Effects -> none:
    config := ipv4_
    if not link-up_ or not config: return
    route := connection.route_
    if not route or connection.route-generation_ != configuration-generation_:
      route = config.select-route connection.remote-address mtu
      if not route: return
      connection.route_ = route
      connection.route-generation_ = configuration-generation_
    neighbors_.send tx-frame_ length route.next-hop config.address now-us effects
        --key=route.next-hop-key

  send-reassembly-timeout_ quote/ByteArray now-us/int effects/Effects -> none:
    config := ipv4_
    if not link-up_ or not config: return
    prefix := PacketView quote
    source := (prefix.subview 12 --to=16).copy
    if not config.is-valid-source source or
        not (prefix.subview 16 --to=20).equals-bytes config.address:
      return
    if not icmp-bucket_.take now-us: return
    message := icmp4.build-time-exceeded prefix --code=1
    send-ipv4 source ipv4.PROTOCOL-ICMP message now-us effects


  // --- DHCP client ---------------------------------------------------------

  dhcp-state -> int?: return dhcp_ ? dhcp_.state : null
  dhcp-lease -> DhcpLease?: return dhcp_ ? dhcp_.lease : null

  /** Starts DHCP address acquisition, replacing any static configuration. */
  start-dhcp now-us/int effects/Effects --policy/DhcpClientPolicy=DhcpClientPolicy
      --hostname/string?=null -> none:
    if dhcp_: throw "ALREADY_STARTED"
    clear-ipv4-configuration now-us effects --reason="dhcp-started"
    dhcp_ = DhcpClient this --policy=policy --hostname=hostname
    if link-up_: dhcp_.start now-us effects

  /** Stops DHCP, releasing the lease and the configuration. */
  stop-dhcp now-us/int effects/Effects -> none:
    client := dhcp_
    if not client: return
    dhcp_ = null
    client.stop now-us effects

  dhcp-transmit_ message/ByteArray source/ByteArray destination/ByteArray now-us/int
      effects/Effects -> none:
    if not link-up_: return
    datagram := udp-wire.build source destination DHCP-CLIENT-PORT DHCP-SERVER-PORT (PacketView message)
    if destination == BROADCAST-IPV4-ADDRESS:
      transmit-ipv4_ BROADCAST-HARDWARE-ADDRESS source destination ipv4.PROTOCOL-UDP datagram effects
    else:
      send-ipv4 destination ipv4.PROTOCOL-UDP datagram now-us effects --source=source

  dhcp-arp-probe_ address/ByteArray effects/Effects -> none:
    if not link-up_: return
    probe := arp.build-request hardware-address #[0, 0, 0, 0] address
    effects.transmit (ethernet.build BROADCAST-HARDWARE-ADDRESS hardware-address \
        ethernet.ETHERTYPE-ARP (PacketView probe))

  dhcp-arp-announce_ address/ByteArray effects/Effects -> none:
    if not link-up_: return
    announcement := arp.build-request hardware-address address address
    effects.transmit (ethernet.build BROADCAST-HARDWARE-ADDRESS hardware-address \
        ethernet.ETHERTYPE-ARP (PacketView announcement))

  dhcp-bound_ configuration/Ipv4Configuration now-us/int effects/Effects -> none:
    set-ipv4-configuration configuration now-us effects --reason="dhcp-bound"

  dhcp-unbound_ now-us/int effects/Effects --reason/string -> none:
    clear-ipv4-configuration now-us effects --reason=reason


  // --- DHCP server ---------------------------------------------------------

  dhcp-server-active-leases now-us/int -> int:
    return dhcp-server_ ? (dhcp-server_.bound-count now-us) : 0

  /** Starts a DHCP server on the current static configuration. */
  start-dhcp-server now-us/int effects/Effects --config/DhcpServerConfig=DhcpServerConfig -> none:
    if dhcp-server_: throw "ALREADY_STARTED"
    if dhcp_ or not ipv4_: throw "NETWORK_UNCONFIGURED"
    dhcp-server_ = DhcpServer this config ipv4_

  stop-dhcp-server -> none:
    server := dhcp-server_
    if not server: return
    dhcp-server_ = null
    server.stop

  dhcp-server-transmit_ reply/ByteArray destination/ByteArray hardware/ByteArray?
      effects/Effects -> none:
    config := ipv4_
    if not link-up_ or not config: return
    datagram := udp-wire.build config.address destination DHCP-SERVER-PORT DHCP-CLIENT-PORT (PacketView reply)
    transmit-ipv4_ (hardware or BROADCAST-HARDWARE-ADDRESS) config.address destination \
        ipv4.PROTOCOL-UDP datagram effects

  // --- UDP ------------------------------------------------------------------

  udp-endpoint-count -> int: return udp-endpoints_.size

  /** Binds a UDP endpoint to $port. Port 0 selects an ephemeral port. */
  udp-bind port/int --policy/UdpReceivePolicy=udp-policy
      --reuse-address/bool=false --reuse-port/bool=false -> UdpEndpoint:
    if not 0 <= port <= 0xffff: throw "INVALID_ARGUMENT"
    if port == 0:
      port = select-ephemeral-port_: | candidate | not udp-port-in-use_ candidate
    else:
      udp-endpoints_.do: | endpoint/UdpEndpoint |
        if endpoint.local-port != port: continue.do
        // Shared bindings require both sides to opt in.
        if not (reuse-port and endpoint.reuse-port) and
            not (reuse-address and endpoint.reuse-address):
          throw "ADDRESS_IN_USE"
    endpoint := UdpEndpoint port policy
    endpoint.reuse-address = reuse-address
    endpoint.reuse-port = reuse-port
    udp-endpoints_.add endpoint
    return endpoint

  udp-port-in-use_ port/int -> bool:
    return udp-endpoints_.any: it.local-port == port

  select-ephemeral-port_ [is-free] -> int:
    range := EPHEMERAL-PORT-LAST - EPHEMERAL-PORT-FIRST + 1
    start := random range
    range.repeat: | offset |
      candidate := EPHEMERAL-PORT-FIRST + (start + offset) % range
      if is-free.call candidate: return candidate
    throw "RESOURCE_EXHAUSTED"

  udp-connect endpoint/UdpEndpoint address/ByteArray port/int -> none:
    require-udp-endpoint_ endpoint
    if address.size != 4 or not 0 < port <= 0xffff: throw "INVALID_ARGUMENT"
    endpoint.remote-address_ = address.copy
    endpoint.remote-port_ = port

  udp-set-broadcast endpoint/UdpEndpoint enabled/bool -> none:
    require-udp-endpoint_ endpoint
    endpoint.broadcast-enabled = enabled

  udp-set-multicast endpoint/UdpEndpoint --ttl/int=1 --loopback/bool=true -> none:
    require-udp-endpoint_ endpoint
    if not 0 <= ttl <= 255: throw "INVALID_ARGUMENT"
    endpoint.multicast-ttl = ttl
    endpoint.multicast-loopback = loopback

  /** Sends $data to the connected peer of $endpoint. */
  udp-send endpoint/UdpEndpoint data/ByteArray now-us/int effects/Effects
      --token/int?=null -> SendResult:
    require-udp-endpoint_ endpoint
    if not endpoint.is-connected: return SendResult.rejected "not-connected"
    return udp-send-to endpoint endpoint.remote-address_ endpoint.remote-port_ data now-us effects --token=token

  /** Sends $data from $endpoint to $address:$port. */
  udp-send-to endpoint/UdpEndpoint address/ByteArray port/int data/ByteArray now-us/int
      effects/Effects --token/int?=null -> SendResult:
    require-udp-endpoint_ endpoint
    if address.size != 4 or not 0 < port <= 0xffff: return SendResult.rejected "invalid-argument"
    if endpoint.is-connected and not endpoint.accepts address port:
      return SendResult.rejected "invalid-argument"
    config := ipv4_
    if not config: return SendResult.rejected "network-unconfigured"
    key := ipv4-key address
    broadcast := address == BROADCAST-IPV4-ADDRESS or config.is-local-broadcast address
    if broadcast and not endpoint.broadcast-enabled: return SendResult.rejected "permission-denied"
    hops := ttl
    if igmp-wire.is-group key:
      hops = endpoint.multicast-ttl
      if endpoint.multicast-loopback: loop-back-multicast_ endpoint address port data effects
    datagram := udp-wire.build config.address address endpoint.local-port port (PacketView data)
    return send-ipv4 address ipv4.PROTOCOL-UDP datagram now-us effects
        --token=token
        --ttl=hops

  loop-back-multicast_ sender/UdpEndpoint address/ByteArray port/int data/ByteArray effects/Effects -> none:
    group := ipv4-key address
    config := ipv4_
    udp-endpoints_.do: | endpoint/UdpEndpoint |
      if endpoint.local-port != port or not endpoint.memberships_.contains group: continue.do
      if not endpoint.accepts config.address sender.local-port: continue.do
      if not endpoint.can-enqueue data.size: continue.do
      deliver-udp_ endpoint (UdpDatagram config.address sender.local-port address port data.copy) effects

  /** Removes and returns the oldest queued datagram, or null. */
  udp-receive endpoint/UdpEndpoint -> UdpDatagram?:
    require-udp-endpoint_ endpoint
    return endpoint.dequeue

  udp-queued-datagrams endpoint/UdpEndpoint -> int: return endpoint.queued-datagrams
  udp-queued-bytes endpoint/UdpEndpoint -> int: return endpoint.queued-bytes

  /** Closes $endpoint and releases its queue and memberships. */
  udp-close endpoint/UdpEndpoint now-us/int effects/Effects -> none:
    if endpoint.closed_: return
    endpoint.memberships_.do: | group/int | multicast-leave_ endpoint group now-us effects
    endpoint.memberships_ = []
    endpoint.closed_ = true
    endpoint.clear-queue_
    udp-endpoints_.remove endpoint

  /** Joins multicast $group (an IPv4 address key) on behalf of $endpoint. */
  udp-join-multicast endpoint/UdpEndpoint group/int now-us/int effects/Effects -> none:
    require-udp-endpoint_ endpoint
    if not igmp-wire.is-group group: throw "INVALID_ARGUMENT"
    if endpoint.memberships_.contains group: throw "ADDRESS_IN_USE"
    if endpoint.memberships_.size >= 8: throw "QUOTA_EXCEEDED"
    multicast-join_ endpoint group now-us effects
    endpoint.memberships_.add group

  udp-leave-multicast endpoint/UdpEndpoint group/int now-us/int effects/Effects -> none:
    require-udp-endpoint_ endpoint
    if not endpoint.memberships_.contains group: throw "INVALID_ARGUMENT"
    endpoint.memberships_.remove group
    multicast-leave_ endpoint group now-us effects

  multicast-join_ endpoint/UdpEndpoint group/int now-us/int effects/Effects -> none:
    if not igmp_: throw "INVALID_STATE"
    igmp_.join group now-us effects

  multicast-leave_ endpoint/UdpEndpoint group/int now-us/int effects/Effects -> none:
    if igmp_: igmp_.leave group now-us effects

  // --- IGMP ------------------------------------------------------------------

  igmp -> IgmpHost?: return igmp_

  /** Enables multicast group membership on this interface. */
  enable-igmp -> none:
    if not igmp_: igmp_ = IgmpHost this

  igmp-transmit_ type/int group/int effects/Effects -> none:
    config := ipv4_
    if not link-up_ or not config: return
    packet := igmp-wire.build-ipv4 config.address type group --identification=next-identification_
    destination := type == igmp-wire.TYPE-LEAVE ? igmp-wire.ALL-ROUTERS : group
    frame := ethernet.build (igmp-wire.ethernet-address destination) hardware-address \
        ethernet.ETHERTYPE-IPV4 (PacketView packet)
    effects.transmit frame

  require-udp-endpoint_ endpoint/UdpEndpoint -> none:
    if endpoint.closed_: throw "ALREADY_CLOSED"


  // --- TCP ------------------------------------------------------------------

  tcp-connection-count -> int: return tcp-connections_.size
  tcp-listener-count -> int: return tcp-listeners_.size
  tcp-contains-connection connection/TcpConnection -> bool:
    return tcp-connections_.contains connection

  local-mss_ -> int: return mtu - 40

  /** Like $find-tcp-connection_, matching the remote address bytes at $data[$at..]. */
  find-tcp-connection-in-frame_ data/ByteArray at/int remote-port/int local-port/int -> TcpConnection?:
    tcp-connections_.do: | connection/TcpConnection |
      if connection.local-port == local-port and connection.remote-port == remote-port and
          connection.state != STATE-CLOSED:
        address := connection.remote-address
        if data[at] == address[0] and data[at + 1] == address[1] and
            data[at + 2] == address[2] and data[at + 3] == address[3]:
          return connection
    return null

  find-tcp-connection_ remote-key/int remote-port/int local-port/int -> TcpConnection?:
    tcp-connections_.do: | connection/TcpConnection |
      if connection.state != STATE-CLOSED and connection.local-port == local-port and
          connection.remote-port == remote-port and connection.remote-key == remote-key:
        return connection
    return null

  find-tcp-listener_ port/int -> TcpListener?:
    tcp-listeners_.do: | listener/TcpListener |
      if listener.local-port == port: return listener
    return null

  tcp-port-in-use_ port/int -> bool:
    if find-tcp-listener_ port: return true
    if (time-waits_.any: it.local-port == port): return true
    return tcp-connections_.any: it.local-port == port

  time-wait-count -> int: return time-waits_.size

  /** Records $connection's tuple in TIME-WAIT for 2 MSL; the oldest entry yields when full. */
  enter-time-wait_ connection/TcpConnection now-us/int -> none:
    if time-waits_.size >= MAX-TIME-WAITS_:
      oldest/TimeWaitEntry_ := time-waits_.remove --at=0
      deadlines_.cancel oldest.deadline
    entry := TimeWaitEntry_ connection.remote-key connection.remote-address connection.remote-port
        connection.local-port
        connection.receive-next_
        connection.send-next_
        connection.policy.msl-us
    time-waits_.add entry
    deadlines_.arm entry.deadline (now-us + 2 * entry.msl-us) 0

  find-time-wait_ remote-key/int remote-port/int local-port/int -> TimeWaitEntry_?:
    time-waits_.do: | entry/TimeWaitEntry_ |
      if entry.local-port == local-port and entry.remote-port == remote-port and
          entry.remote-key == remote-key:
        return entry
    return null

  /** RFC 9293 TIME-WAIT processing for a segment matching $entry. */
  handle-time-wait-segment_ entry/TimeWaitEntry_ segment/tcp-wire.Packet source/ByteArray
      now-us/int effects/Effects -> FrameResult?:
    flags := segment.flags
    if (flags & tcp-wire.FLAG-RST) != 0:
      if segment.sequence-number == entry.receive-next: drop-time-wait_ entry
      return FrameResult.accepted
    if (flags & tcp-wire.FLAG-SYN) != 0 and (flags & tcp-wire.FLAG-ACK) == 0:
      // RFC 6191: a new SYN beyond the old stream may reuse the tuple.
      if serial-less_ entry.receive-next segment.sequence-number:
        drop-time-wait_ entry
        return null  // Continue with the listener.
      send-time-wait-ack_ entry source now-us effects
      return FrameResult.replied
    if (flags & tcp-wire.FLAG-ACK) == 0: return FrameResult.accepted
    // Retransmitted FIN: acknowledge and restart the timer.
    send-time-wait-ack_ entry source now-us effects
    deadlines_.arm entry.deadline (now-us + 2 * entry.msl-us) 0
    return FrameResult.replied

  send-time-wait-ack_ entry/TimeWaitEntry_ source/ByteArray now-us/int effects/Effects -> none:
    config := ipv4_
    if not config: return
    ack := tcp-wire.build config.address source entry.local-port entry.remote-port
        entry.send-next
        entry.receive-next
        tcp-wire.FLAG-ACK
        0
        (PacketView #[])
    send-ipv4 source tcp-wire.PROTOCOL-NUMBER ack now-us effects --dont-fragment

  drop-time-wait_ entry/TimeWaitEntry_ -> none:
    deadlines_.cancel entry.deadline
    time-waits_.remove entry

  static serial-less_ first/int second/int -> bool:
    delta := (second - first) & 0xffff_ffff
    return delta != 0 and delta < 0x8000_0000

  /** Starts an active open to $address:$port. */
  tcp-connect address/ByteArray port/int now-us/int effects/Effects
      --local-port/int=0 --policy/TcpPolicy=tcp-policy -> TcpConnection:
    config := ipv4_
    if not config: throw "NETWORK_UNCONFIGURED"
    if address.size != 4 or not 0 < port <= 0xffff: throw "INVALID_ARGUMENT"
    if not config.select-route address mtu: throw "NO_ROUTE"
    if local-port == 0:
      local-port = select-ephemeral-port_: | candidate | not tcp-port-in-use_ candidate
    else if find-tcp-connection_ (ipv4-key address) port local-port:
      throw "ADDRESS_IN_USE"
    connection := TcpConnection this policy config.address local-port address.copy port --local-mss=local-mss_
    iss := initial-sequence isn-key_ config.address local-port address port now-us
    tcp-connections_.add connection
    connection.effects_ = effects
    connection.open-active iss now-us
    finish-tcp_ connection now-us effects
    return connection

  /** Listens on $port. Port 0 selects an ephemeral port. */
  tcp-listen port/int --policy/TcpListenerPolicy=tcp-listener-policy
      --connection-policy/TcpPolicy=tcp-policy -> TcpListener:
    if not 0 <= port <= 0xffff: throw "INVALID_ARGUMENT"
    if port == 0:
      port = select-ephemeral-port_: | candidate | not tcp-port-in-use_ candidate
    else if find-tcp-listener_ port:
      throw "ADDRESS_IN_USE"
    listener := TcpListener port --policy=policy --connection-policy=connection-policy
    tcp-listeners_.add listener
    return listener

  /** Returns the next established connection of $listener, or null. */
  tcp-accept listener/TcpListener -> TcpConnection?:
    return listener.accept

  /** Closes $listener; pending connections are reset. */
  tcp-close-listener listener/TcpListener now-us/int effects/Effects --reason/string="closed" -> none:
    if listener.closed_: return
    listener.closed_ = true
    tcp-listeners_.remove listener
    listener.half-open_.do: | entry/TcpSynEntry_ | deadlines_.cancel entry.deadline
    listener.half-open_ = []
    while connection := listener.accept:
      connection.effects_ = effects
      connection.abort "listener-closed" now-us effects
      finish-tcp_ connection now-us effects
    effects.tcp-listener-closed listener reason

  tcp-write connection/TcpConnection data/io.Data now-us/int effects/Effects
      --from/int=0 --to/int=data.byte-size -> int:
    connection.effects_ = effects
    count := connection.write data from to now-us effects
    finish-tcp_ connection now-us effects
    return count

  /** Queues $data without copying; see $TcpConnection.write-owned. */
  tcp-write-owned connection/TcpConnection data/ByteArray now-us/int effects/Effects -> bool:
    connection.effects_ = effects
    result := connection.write-owned data now-us effects
    finish-tcp_ connection now-us effects
    return result

  tcp-read connection/TcpConnection now-us/int effects/Effects --max-size/int=1460 -> ByteArray?:
    connection.effects_ = effects
    result := connection.read --max-size=max-size now-us effects
    finish-tcp_ connection now-us effects
    return result

  tcp-close-write connection/TcpConnection now-us/int effects/Effects -> none:
    connection.effects_ = effects
    connection.close-write now-us effects
    finish-tcp_ connection now-us effects

  tcp-close connection/TcpConnection now-us/int effects/Effects -> none:
    connection.effects_ = effects
    connection.close now-us effects
    finish-tcp_ connection now-us effects

  tcp-abort connection/TcpConnection now-us/int effects/Effects --reason/string="aborted" -> none:
    connection.effects_ = effects
    connection.abort reason now-us effects
    finish-tcp_ connection now-us effects

  tcp-set-keepalive connection/TcpConnection value/bool now-us/int effects/Effects -> none:
    connection.effects_ = effects
    connection.set-keepalive value now-us
    finish-tcp_ connection now-us effects

  tcp-set-no-delay connection/TcpConnection value/bool now-us/int effects/Effects -> none:
    connection.effects_ = effects
    connection.no-delay = value
    if value:
      connection.send-pending_ now-us effects
      finish-tcp_ connection now-us effects

  /** Re-arms the connection timer and reaps closed connections. */
  finish-tcp_ connection/TcpConnection now-us/int effects/Effects -> none:
    if connection.state == STATE-CLOSED:
      deadlines_.cancel connection.deadline
      tcp-connections_.remove connection
      if tcp-connections_.is-empty: chunk-pool_.trim
      return
    deadline := connection.next-deadline
    if deadline: deadlines_.arm connection.deadline deadline 0
    else: deadlines_.cancel connection.deadline

  handle-tcp_ frame/ethernet.EthernetFrame packet/ipv4.Packet now-us/int
      effects/Effects -> FrameResult:
    segment := tcp-wire.parse packet.payload
    if not segment: return drop_ "invalid-tcp"
    if not segment.checksum-valid-in packet: return drop_ "invalid-tcp-checksum"
    if segment.source-port == 0 or segment.destination-port == 0: return drop_ "invalid-tcp-port"
    flags := segment.flags
    connection := find-tcp-connection_ packet.source-key segment.source-port segment.destination-port
    if connection:
      connection.effects_ = effects
      connection.handle segment now-us effects
      finish-tcp_ connection now-us effects
      return FrameResult.accepted
    source := packet.source
    time-wait := find-time-wait_ packet.source-key segment.source-port segment.destination-port
    if time-wait:
      result := handle-time-wait-segment_ time-wait segment source now-us effects
      if result: return result
    listener := find-tcp-listener_ segment.destination-port
    if listener:
      entry := listener.find-half-open_ source segment.source-port
      if entry: return handle-syn-entry-segment_ listener entry segment source now-us effects
      if (flags & tcp-wire.FLAG-RST) != 0: return FrameResult.accepted
      if (flags & tcp-wire.FLAG-ACK) == 0:
        if (flags & tcp-wire.FLAG-SYN) != 0:
          return handle-listener-syn_ listener segment source now-us effects
        return drop_ "tcp-listener-non-syn"
    if (flags & tcp-wire.FLAG-RST) != 0: return FrameResult.accepted
    // RFC 9293 3.10.7.1: no connection exists; reset.
    if not reset-bucket_.take now-us: return FrameResult.accepted
    send-tcp-reset_ segment source frame.source now-us effects
    return FrameResult.replied

  send-tcp-reset_ segment/tcp-wire.Packet source/ByteArray source-hardware/ByteArray
      now-us/int effects/Effects -> none:
    config := ipv4_
    reset/ByteArray := ?
    if (segment.flags & tcp-wire.FLAG-ACK) != 0:
      reset = tcp-wire.build config.address source segment.destination-port segment.source-port
          segment.acknowledgment-number
          0
          tcp-wire.FLAG-RST
          0
          (PacketView #[])
    else:
      acknowledgment := (segment.sequence-number + segment.sequence-length) & 0xffff_ffff
      reset = tcp-wire.build config.address source segment.destination-port segment.source-port
          0
          acknowledgment
          (tcp-wire.FLAG-RST | tcp-wire.FLAG-ACK)
          0
          (PacketView #[])
    transmit-ipv4-to-hardware_ source-hardware source tcp-wire.PROTOCOL-NUMBER reset effects

  handle-listener-syn_ listener/TcpListener segment/tcp-wire.Packet source/ByteArray
      now-us/int effects/Effects -> FrameResult:
    config := ipv4_
    if not listener.can-admit: return drop_ "tcp-listener-full"
    if not config.select-route source mtu: return drop_ "tcp-no-return-route"
    iss := initial-sequence isn-key_ config.address listener.local-port source segment.source-port now-us
    entry := TcpSynEntry_ listener source.copy segment.source-port iss segment.sequence-number
        (segment.maximum-segment-size or DEFAULT-IPV4-MSS)
        segment.sack-permitted
    entry.window = segment.window
    listener.half-open_.add entry
    send-syn-ack_ entry now-us effects
    return FrameResult.replied

  send-syn-ack_ entry/TcpSynEntry_ now-us/int effects/Effects -> none:
    config := ipv4_
    if not config: return
    segment := tcp-wire.build config.address entry.remote-address entry.listener.local-port entry.remote-port
        entry.iss
        ((entry.irs + 1) & 0xffff_ffff)
        (tcp-wire.FLAG-SYN | tcp-wire.FLAG-ACK)
        entry.listener.connection-policy.receive-capacity
        (PacketView #[])
        --maximum-segment-size=local-mss_
        --sack-permitted=entry.sack-permitted
    send-ipv4 entry.remote-address tcp-wire.PROTOCOL-NUMBER segment now-us effects --dont-fragment
    timeout := entry.listener.policy.syn-ack-timeout-us << entry.retransmissions
    deadlines_.arm entry.deadline (now-us + timeout) 0

  handle-syn-entry-timeout_ entry/TcpSynEntry_ now-us/int effects/Effects -> none:
    listener := entry.listener
    if not listener.half-open_.contains entry: return
    if entry.retransmissions >= listener.policy.syn-ack-retransmissions:
      listener.half-open_.remove entry
      return
    entry.retransmissions++
    send-syn-ack_ entry now-us effects

  handle-syn-entry-segment_ listener/TcpListener entry/TcpSynEntry_ segment/tcp-wire.Packet
      source/ByteArray now-us/int effects/Effects -> FrameResult:
    flags := segment.flags
    expected-sequence := (entry.irs + 1) & 0xffff_ffff
    expected-ack := (entry.iss + 1) & 0xffff_ffff
    if (flags & tcp-wire.FLAG-RST) != 0:
      if segment.sequence-number == expected-sequence: drop-syn-entry_ entry
      return FrameResult.accepted
    if (flags & tcp-wire.FLAG-SYN) != 0 and (flags & tcp-wire.FLAG-ACK) == 0:
      if segment.sequence-number == entry.irs:
        // Retransmitted SYN: resend the SYN-ACK.
        send-syn-ack_ entry now-us effects
        return FrameResult.replied
      // RFC 9293 3.10.7.4: a new SYN returns a passive open to LISTEN.
      drop-syn-entry_ entry
      return FrameResult.accepted
    if (flags & tcp-wire.FLAG-ACK) == 0: return FrameResult.accepted
    if segment.acknowledgment-number != expected-ack or segment.sequence-number != expected-sequence:
      if not reset-bucket_.take now-us: return FrameResult.accepted
      config := ipv4_
      reset := tcp-wire.build config.address source listener.local-port segment.source-port
          segment.acknowledgment-number
          0
          tcp-wire.FLAG-RST
          0
          (PacketView #[])
      send-ipv4 source tcp-wire.PROTOCOL-NUMBER reset now-us effects --dont-fragment
      return FrameResult.replied
    // Handshake complete.
    drop-syn-entry_ entry
    if listener.accept-queue_.size >= listener.policy.backlog:
      return drop_ "tcp-listener-full"
    config := ipv4_
    connection := TcpConnection this listener.connection-policy config.address listener.local-port
        entry.remote-address
        entry.remote-port
        --local-mss=local-mss_
    connection.effects_ = effects
    connection.open-passive entry.iss entry.irs
        --peer-mss=entry.peer-mss
        --window=segment.window
        --sack-permitted=entry.sack-permitted
        now-us
    tcp-connections_.add connection
    was-empty := listener.accept-queue_.is-empty
    listener.accept-queue_.add connection
    if was-empty: effects.tcp-acceptable listener
    if segment.payload.size > 0 or (flags & tcp-wire.FLAG-FIN) != 0:
      connection.handle segment now-us effects
    finish-tcp_ connection now-us effects
    return FrameResult.accepted

  drop-syn-entry_ entry/TcpSynEntry_ -> none:
    deadlines_.cancel entry.deadline
    entry.listener.half-open_.remove entry

  // --- Helpers ------------------------------------------------------------

  drop_ reason/string -> FrameResult:
    drop-counts_.update reason --init=0: it + 1
    return FrameResult.dropped reason

/** A closed connection's tuple, kept for 2 MSL. */
class TimeWaitEntry_:
  remote-key/int
  remote-address/ByteArray
  remote-port/int
  local-port/int
  receive-next/int
  send-next/int
  msl-us/int
  deadline/DeadlineEntry := DeadlineEntry null

  constructor .remote-key .remote-address .remote-port .local-port .receive-next .send-next .msl-us:
    deadline.owner = this
