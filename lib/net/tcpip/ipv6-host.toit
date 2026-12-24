// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import io show BIG-ENDIAN
import .checksum show ipv6-checksum
import .deadline-queue show DeadlineEntry
import .effects
import .ipv6-reassembly show Ipv6Reassembler
import .memory-guard show MemoryGuard
import .neighbors show FrameReceipt PendingFrame_ SendResult
import .packet show PacketView
import .stack show Stack
import .udp show UdpEndpoint
import .wire.ethernet as ethernet
import .wire.ipv6 as ip
import .wire.tcp as tcp
import .wire.udp as udp

UNSPECIFIED_ ::= #[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,0]
LOOPBACK_ ::= #[0,0,0,0,0,0,0,0,0,0,0,0,0,0,0,1]
ALL-NODES_ ::= #[0xff,2,0,0,0,0,0,0,0,0,0,0,0,0,0,1]
ALL-ROUTERS_ ::= #[0xff,2,0,0,0,0,0,0,0,0,0,0,0,0,0,2]
SECOND_ ::= 1_000_000

link-local_ address/ByteArray -> bool: return address[0] == 0xfe and address[1] & 0xc0 == 0x80

unicast_ address/ByteArray -> bool:
  if address[0] == 0xff or address == UNSPECIFIED_ or address == LOOPBACK_: return false
  // IPv4-mapped addresses must never appear on this link.
  return (BIG-ENDIAN.int64 address 0) != 0 or (BIG-ENDIAN.uint32 address 8) != 0xffff

solicited_ address/ByteArray -> ByteArray:
  return #[0xff,2,0,0,0,0,0,0,0,0,0,1,0xff,address[13],address[14],address[15]]

hardware_ group/ByteArray -> ByteArray:
  return #[0x33,0x33,group[12],group[13],group[14],group[15]]

class Address_:
  ip/ByteArray
  tentative-until/int? := null
  valid-until/int := int.MAX
  preferred-until/int := int.MAX
  automatic/bool
  constructor .ip .tentative-until --.automatic=false:

class Lifetime_:
  address/ByteArray
  until/int := 0
  constructor .address .until:

class Neighbor_:
  address/ByteArray
  hardware/ByteArray? := null
  reachable-until/int := 0
  next-probe/int? := null
  probes/int := 0
  pending/List := []
  bytes/int := 0
  constructor .address:

  fail effects/Effects -> none:
    pending.do: | queued/PendingFrame_ |
      if queued.token != null: effects.send-failed queued.token "host-unreachable"

class Membership_:
  group/ByteArray
  references/int := 1
  report-at/int? := null
  last-reporter/bool := false
  constructor .group:

/**
IPv6 state on one Ethernet interface. Only the stack reactor touches this state.
The timers share one heap entry. The address, route, group and neighbor tables
  are small and bounded, so they can be scanned when a deadline changes.
*/
class Ipv6Host:
  stack_/Stack
  mtu/int := 1280
  static_/ByteArray?
  link_/ByteArray := ByteArray 16
  reassembler_/Ipv6Reassembler := Ipv6Reassembler
  deadline_/DeadlineEntry := DeadlineEntry null
  addresses_/List := []
  prefixes_/List := []
  routers_/List := []
  servers_/List := []
  neighbors_/List := []
  groups_/List := []
  solicitation_/int? := null
  solicitations_/int := 0
  identification_/int := random 0x1_0000_0000

  constructor stack/Stack address/ByteArray?:
    if stack.mtu < 1280 or (address and (address.size != 16 or not (unicast_ address) or (link-local_ address))):
      throw "INVALID_ARGUMENT"
    stack_ = stack
    mtu = stack.mtu
    static_ = address and address.copy
    deadline_.owner = this
    mac := stack.hardware-address
    link_[0] = 0xfe
    link_[1] = 0x80
    link_.replace 8 mac 0 3
    link_[8] ^= 2
    link_[11] = 0xff
    link_[12] = 0xfe
    link_.replace 13 mac 3 6

  addresses -> List:
    result := []
    addresses_.do: | entry/Address_ |
      if not entry.tentative-until: result.add entry.ip.copy
    return result

  has-global-address -> bool:
    addresses_.do: | entry/Address_ |
      if not entry.tentative-until and entry.ip != link_: return true
    return false

  dns-servers -> List: return servers_.map: | entry/Lifetime_ | entry.address.copy

  find_ address/ByteArray -> Address_?:
    addresses_.do: | entry/Address_ | if entry.ip == address: return entry
    return null

  owns address/ByteArray -> bool:
    if address == LOOPBACK_: return true
    entry := find_ address
    return entry != null and not entry.tentative-until

  set-link-up up/bool now/int effects/Effects -> none:
    if not up:
      neighbors_.do: | entry/Neighbor_ | entry.fail effects
      neighbors_.clear
      addresses_.do: | entry/Address_ | leave (solicited_ entry.ip) effects
      reassembler_.clear
      addresses_.clear
      prefixes_.clear
      routers_.clear
      servers_.clear
      groups_.do: | membership/Membership_ |
        membership.report-at = null
        membership.last-reporter = false
      solicitation_ = null
      stack_.deadlines_.cancel deadline_
      mtu = stack_.mtu
      return
    solicitations_ = 0
    solicitation_ = now + SECOND_
    groups_.do: | membership/Membership_ | membership.report-at = now + SECOND_
    add-address_ link_ now effects
    if static_: add-address_ static_ now effects
    schedule_

  add-address_ address/ByteArray now/int effects/Effects --automatic/bool=false -> Address_:
    entry := Address_ address (now + SECOND_) --automatic=automatic
    addresses_.add entry
    join (solicited_ address) now effects --automatic
    solicit_ address UNSPECIFIED_ null effects
    return entry

  next-hop_ destination/ByteArray -> ByteArray?:
    if link-local_ destination: return destination
    prefix := BIG-ENDIAN.int64 destination 0
    if static_ and (BIG-ENDIAN.int64 static_ 0) == prefix: return destination
    prefixes_.do: | entry/Lifetime_ |
      if (BIG-ENDIAN.int64 entry.address 0) == prefix: return destination
    if not routers_.is-empty: return routers_[0].address
    return null

  source-for destination/ByteArray -> ByteArray?:
    if owns destination: return destination
    if not stack_.link-up: return null
    if (link-local_ destination) or (destination[0] == 0xff and destination[1] & 15 <= 2):
      return (owns link_) ? link_ : null
    if destination[0] != 0xff and (not (unicast_ destination) or not (next-hop_ destination)): return null
    best/Address_? := null
    addresses_.do: | entry/Address_ |
      if entry.tentative-until or entry.ip == link_: continue.do
      if not best or (entry.preferred-until > 0 and
          (best.preferred-until == 0 or (BIG-ENDIAN.int64 entry.ip 0) == (BIG-ENDIAN.int64 destination 0))):
        best = entry
    return best and best.ip

  schedule_ -> none:
    earliest := min (solicitation_ or int.MAX) (reassembler_.next-deadline or int.MAX)
    addresses_.do: | entry/Address_ |
      if entry.tentative-until: earliest = min earliest entry.tentative-until
      if entry.preferred-until != 0: earliest = min earliest entry.preferred-until
      earliest = min earliest entry.valid-until
    prefixes_.do: | entry/Lifetime_ | earliest = min earliest entry.until
    routers_.do: | entry/Lifetime_ | earliest = min earliest entry.until
    servers_.do: | entry/Lifetime_ | earliest = min earliest entry.until
    neighbors_.do: | entry/Neighbor_ |
      if entry.next-probe: earliest = min earliest entry.next-probe
    groups_.do: | membership/Membership_ |
      if membership.report-at: earliest = min earliest membership.report-at
    if earliest == int.MAX: stack_.deadlines_.cancel deadline_
    else: stack_.deadlines_.arm deadline_ earliest 0

  handle-timeout now/int effects/Effects -> none:
    while expiry := reassembler_.take-expired now:
      if expiry.quote and (stack_.icmp-bucket_.take now):
        error_ (PacketView expiry.quote) 3 1 0 now effects
    addresses_ = addresses_.filter: | entry/Address_ |
      if entry.valid-until <= now:
        leave (solicited_ entry.ip) effects
        stack_.abort-tcp-connections_ "address-changed" now effects: | local _ | local != entry.ip
        continue.filter false
      if entry.tentative-until and entry.tentative-until <= now: entry.tentative-until = null
      if entry.preferred-until <= now: entry.preferred-until = 0
      true
    prefixes_ = prefixes_.filter: | entry/Lifetime_ | entry.until > now
    servers_ = servers_.filter: | entry/Lifetime_ | entry.until > now
    routers_ = routers_.filter: | entry/Lifetime_ | entry.until > now
    if solicitation_ and solicitation_ <= now:
      solicitation_ = null
      if owns link_:
        request := ByteArray 16
        request[0] = 133
        mac-option_ request 8 1
        control_ link_ ALL-ROUTERS_ request effects
        if ++solicitations_ < 3: solicitation_ = now + 4 * SECOND_
    groups_.do: | membership/Membership_ |
      if membership.report-at and membership.report-at <= now:
        membership.report-at = null
        report_ membership effects
    neighbors_ = neighbors_.filter: | entry/Neighbor_ |
      if not entry.next-probe or entry.next-probe > now: continue.filter true
      if entry.probes >= stack_.neighbor-policy.max-requests:
        entry.fail effects
        // Prefer the other routers, but keep this one for its lifetime. It may
        // just be restarting, and doesn't have to advertise itself again soon.
        unreachable := routers_.filter: | router/Lifetime_ | router.address == entry.address
        routers_ = (routers_.filter: | router/Lifetime_ | router.address != entry.address) + unreachable
        continue.filter false
      probe_ entry now effects
      true
    schedule_

  // --- Transmit and neighbor resolution ---------------------------------

  udp-send endpoint/UdpEndpoint destination/ByteArray port/int data/ByteArray now/int
      effects/Effects token/int? -> SendResult:
    source := source-for destination
    if not source: return SendResult.rejected "no-route"
    size := data.size + udp.HEADER-SIZE
    if size > 0xffff: return SendResult.rejected "message-too-long"
    hops := stack_.ttl
    if destination[0] == 0xff:
      hops = endpoint.multicast-ttl
      if endpoint.multicast-loopback: stack_.loop-back-multicast_ endpoint destination port data now effects
      if hops == 0 or destination[1] & 15 == 1: return SendResult.sent
    if size + 40 > mtu or (owns destination):
      datagram := udp.build source destination endpoint.local-port port (PacketView data)
      return send source destination ip.PROTOCOL-UDP datagram now effects --token=token --hops=hops
    buffer := stack_.tx-frame_
    udp.write buffer source destination endpoint.local-port port (PacketView data) --at=54
    ip.write-header buffer source destination ip.PROTOCOL-UDP --at=14 --payload-size=size --hop-limit=hops
    return transmit destination (54 + size) now effects --token=token

  send source/ByteArray destination/ByteArray protocol/int payload/ByteArray now/int effects/Effects
      --hardware/ByteArray?=null --receipt/FrameReceipt?=null --token/int?=null --hops/int=stack_.ttl -> SendResult:
    if owns destination:
      if source != destination: return SendResult.rejected "no-route"
      if not stack_.can-enqueue-loopback_ (payload.size + 40) now: return SendResult.rejected "loopback-queue-full"
      stack_.queue-loopback_ (ip.build source destination protocol (PacketView payload) --hop-limit=hops) now
      return SendResult.sent
    buffer := stack_.tx-frame_
    if payload.size + 40 > mtu:
      if protocol == ip.PROTOCOL-TCP: return SendResult.rejected "message-too-long"
      identification_ = (identification_ + 1) & 0xffff_ffff
      offset := 0
      while offset < payload.size:
        count := min ((mtu - 48) & ~7) (payload.size - offset)
        more := offset + count < payload.size
        ip.write-header buffer source destination ip.PROTOCOL-FRAGMENT --at=14
            --payload-size=(count + 8)
            --hop-limit=hops
        buffer[54] = protocol
        buffer[55] = 0
        BIG-ENDIAN.put-uint16 buffer 56 (offset | (more ? 1 : 0))
        BIG-ENDIAN.put-uint32 buffer 58 identification_
        buffer.replace 62 payload offset (offset + count)
        result := transmit destination (62 + count) now effects --hardware=hardware --token=token
        if result.is-rejected or not more: return result
        offset += count
    ip.write-header buffer source destination protocol --at=14 --payload-size=payload.size --hop-limit=hops
    buffer.replace 54 payload
    return transmit destination (54 + payload.size) now effects --hardware=hardware --receipt=receipt --token=token

  transmit destination/ByteArray length/int now/int effects/Effects --receipt/FrameReceipt?=null
      --hardware/ByteArray?=null --token/int?=null -> SendResult:
    frame := stack_.tx-frame_
    if owns destination:
      if stack_.enqueue-loopback_ (PacketView frame --from=14 --to=length) now: return SendResult.sent
      return SendResult.rejected "loopback-queue-full"
    if not stack_.link-up: return SendResult.rejected "network-down"
    if destination[0] == 0xff: hardware = hardware_ destination
    if not hardware:
      hop := next-hop_ destination
      if not hop: return SendResult.rejected "no-route"
      entry := neighbor_ hop
      if not entry: entry = new-neighbor_ hop effects
      hardware = entry.hardware
      if not hardware:
        policy := stack_.neighbor-policy
        reserve := entry.pending.is-empty ? MemoryGuard.REQUIRED-RESERVE : MemoryGuard.OPTIONAL-RESERVE
        if entry.pending.size >= policy.max-pending-frames or entry.bytes + length > policy.max-pending-bytes or
            not stack_.memory.take length now --reserve=reserve:
          return SendResult.rejected "neighbor-queue-full"
        copy := (PacketView frame --to=length).copy
        entry.pending.add (PendingFrame_ copy token receipt)
        entry.bytes += length
        if not entry.next-probe:
          probe_ entry now effects
          schedule_
        return SendResult.queued
      if entry.reachable-until <= now and not entry.next-probe:
        entry.next-probe = now + 5 * SECOND_
        schedule_
    ethernet.write-header frame hardware stack_.hardware-address ethernet.ETHERTYPE-IPV6
    if effects.transmit frame --length=length --scratch: return SendResult.sent
    return SendResult.rejected "link-busy"

  neighbor_ address/ByteArray -> Neighbor_?:
    neighbors_.do: | entry/Neighbor_ | if entry.address == address: return entry
    return null

  new-neighbor_ address/ByteArray effects/Effects -> Neighbor_:
    if neighbors_.size >= stack_.neighbor-policy.max-entries:
      oldest/Neighbor_ := neighbors_.remove --at=0
      oldest.fail effects
    entry := Neighbor_ address.copy
    neighbors_.add entry
    return entry

  probe_ entry/Neighbor_ now/int effects/Effects -> none:
    entry.probes++
    entry.next-probe = now + stack_.neighbor-policy.request-interval-us
    source := source-for entry.address
    if not source and (owns link_): source = link_
    if source: solicit_ entry.address source entry.hardware effects

  learn_ address/ByteArray mac/ByteArray now/int effects/Effects --solicited/bool=false -> none:
    entry := neighbor_ address
    if not entry: entry = new-neighbor_ address effects
    entry.hardware = mac
    entry.next-probe = null
    entry.probes = 0
    entry.reachable-until = solicited ? now + 30 * SECOND_ : now
    entry.pending.do: | queued/PendingFrame_ |
      ethernet.write-header queued.frame mac stack_.hardware-address ethernet.ETHERTYPE-IPV6
      if effects.transmit queued.frame:
        if queued.receipt: queued.receipt.record-admission queued.frame
      else if queued.token != null: effects.send-failed queued.token "link-busy"
    entry.pending.clear
    entry.bytes = 0
    schedule_

  // --- Receive ----------------------------------------------------------

  handle frame/ethernet.EthernetFrame? bytes/PacketView now/int effects/Effects -> FrameResult:
    packet := ip.parse bytes
    if not packet or packet.hop-limit == 0: return stack_.drop_ "invalid-ipv6"
    destination := packet.destination
    source := packet.source
    multicast := destination[0] == 0xff
    if frame:
      if not (frame.destination-equals (multicast ? (hardware_ destination) : stack_.hardware-address)):
        return stack_.drop_ "ethernet-not-for-us"
      if (frame.source-equals stack_.hardware-address) or frame.source[0] & 1 != 0:
        return stack_.drop_ "invalid-ethernet-source"
      if destination == LOOPBACK_ or (owns source) or (source != UNSPECIFIED_ and not (unicast_ source)):
        return stack_.drop_ "invalid-ipv6-address"
    else if source != destination: return stack_.drop_ "invalid-ipv6-loopback"
    if multicast:
      if destination != ALL-NODES_ and not (membership_ destination): return stack_.drop_ "ipv6-not-for-us"
    else if not (owns destination): return stack_.drop_ "ipv6-not-for-us"
    fragmented := packet.identification != null
    if packet.fragmented:
      if not stack_.memory.take packet.payload.size now: return stack_.drop_ "out-of-memory"
      result := reassembler_.accept packet now
      schedule_
      if result.status == "dropped": return stack_.drop_ result.reason
      if not result.packet: return FrameResult.accepted
      packet = ip.parse (PacketView result.packet)
      if not packet: return stack_.drop_ "invalid-ipv6-fragments"
    if packet.protocol == ip.PROTOCOL-ICMP6:
      return icmp_ frame packet source destination fragmented now effects
    if source == UNSPECIFIED_: return stack_.drop_ "invalid-ipv6-source"
    if packet.protocol == ip.PROTOCOL-UDP:
      return stack_.deliver-datagram_ frame packet source destination now effects
          --quote=null
          --broadcast=multicast
    if packet.protocol == ip.PROTOCOL-TCP and not multicast:
      segment := tcp.parse packet.payload
      if not segment or not (segment.checksum-valid source destination): return stack_.drop_ "invalid-tcp"
      return stack_.deliver-segment_ frame segment source destination now effects
    if packet.protocol == ip.PROTOCOL-NO-NEXT-HEADER: return FrameResult.accepted
    if not multicast and packet.header-length == 40 and (stack_.icmp-bucket_.take now):
      return error_ (packet.bytes_.subview 0 --to=packet.total-length) 4 1 6 now effects
    return stack_.drop_ "unsupported-ipv6-protocol"

  icmp_ frame/ethernet.EthernetFrame? packet/ip.Packet source/ByteArray destination/ByteArray
      fragmented/bool now/int effects/Effects -> FrameResult:
    message := packet.payload
    if message.size < 8 or (ipv6-checksum source destination ip.PROTOCOL-ICMP6 message) != 0:
      return stack_.drop_ "invalid-icmp6"
    type := message.byte-at 0
    code := message.byte-at 1
    if source == UNSPECIFIED_ and type != 135 and type != 131: return stack_.drop_ "invalid-ipv6-source"
    if 133 <= type <= 137:
      if not frame or packet.hop-limit != 255 or code != 0 or fragmented: return stack_.drop_ "invalid-nd"
      if type == 134: return advertise-router_ message source now effects
      if type == 135 or type == 136: return discover_ frame message source destination now effects
    if 130 <= type <= 132:
      if not frame or code != 0 or packet.hop-limit != 1: return stack_.drop_ "invalid-mld"
      return mld_ packet source destination now
    if type == 128 and code == 0:
      if message.size - 8 > stack_.icmp-policy.max-echo-reply-bytes or not (stack_.icmp-bucket_.take now):
        return FrameResult.accepted
      local := destination[0] == 0xff ? (source-for source) : destination
      if not local: return stack_.drop_ "no-route"
      response := message.copy
      response[0] = 129
      checksum_ local source response
      send local source ip.PROTOCOL-ICMP6 response now effects --hardware=(frame ? frame.source : null)
      return FrameResult.replied
    if type >= 1 and type <= 4 and destination[0] != 0xff:
      return advisory_ message destination effects
    return FrameResult.accepted

  port-unreachable packet/ip.Packet now/int effects/Effects -> FrameResult:
    return error_ (packet.bytes_.subview 0 --to=packet.total-length) 1 4 0 now effects

  error_ quote/PacketView type/int code/int detail/int now/int effects/Effects -> FrameResult:
    remote := (quote.subview 8 --to=24).copy
    local := (quote.subview 24 --to=40).copy
    if not (owns local) or remote == UNSPECIFIED_: return FrameResult.accepted
    size := min 1232 quote.size
    message := ByteArray (8 + size)
    message[0] = type
    message[1] = code
    BIG-ENDIAN.put-uint32 message 4 detail
    quote.copy-to message --at=8 --to=size
    checksum_ local remote message
    send local remote ip.PROTOCOL-ICMP6 message now effects
    return FrameResult.replied

  advisory_ message/PacketView local/ByteArray effects/Effects -> FrameResult:
    // The local TCP sender uses no extension headers. A truncated quote
    // must still include both ports and the complete sequence number.
    quote := message.subview 8
    if quote.size < 48 or (quote.byte-at 0) >> 4 != 6 or not ((quote.subview 8 --to=24).equals-bytes local):
      return stack_.drop_ "invalid-icmp6-quote"
    type := message.byte-at 0
    code := message.byte-at 1
    size := 40 + (quote.uint16 4)
    reported := type == 2 ? (message.uint32 4) : null
    if (type == 1 and code > 7) or (type == 3 and code > 1) or (type == 4 and code > 2):
      return stack_.drop_ "invalid-icmp6-code"
    if type == 2 and (code != 0 or reported < 1280 or reported >= size):
      return stack_.drop_ "invalid-icmp6-mtu"
    remote := (quote.subview 24 --to=40).copy
    local-port := quote.uint16 40
    remote-port := quote.uint16 42
    if (quote.byte-at 6) == ip.PROTOCOL-UDP and size >= 48 and type == 1 and code == 4:
      endpoint := stack_.select-udp-endpoint_ local-port remote remote-port
      if endpoint and endpoint.is-connected: effects.udp-error endpoint "connection-refused" remote remote-port
    if (quote.byte-at 6) == ip.PROTOCOL-TCP and size >= 60:
      connection := stack_.find-tcp-connection_ remote remote-port local-port --local-address=local
      sequence := quote.uint32 44
      if connection and (connection.has-flight sequence --total-length=size):
        effects.tcp-network-error connection --icmp-type=type --icmp-code=code
            --quoted-sequence=sequence
            --next-hop-mtu=reported
        if reported: connection.reduce-path-mtu reported --sequence=sequence --total-length=size
    return FrameResult.accepted

  // --- ICMPv6 and Neighbor Discovery ------------------------------------

  checksum_ source/ByteArray destination/ByteArray message/ByteArray -> none:
    BIG-ENDIAN.put-uint16 message 2 0
    value := ipv6-checksum source destination ip.PROTOCOL-ICMP6 (PacketView message)
    BIG-ENDIAN.put-uint16 message 2 value

  control_ source/ByteArray destination/ByteArray message/ByteArray effects/Effects
      --hardware/ByteArray?=null -> none:
    checksum_ source destination message
    frame := ip.build source destination ip.PROTOCOL-ICMP6 (PacketView message) --hop-limit=255 --headroom=14
    ethernet.write-header frame (hardware or (hardware_ destination)) stack_.hardware-address ethernet.ETHERTYPE-IPV6
    effects.transmit frame

  mac-option_ message/ByteArray at/int kind/int -> none:
    message[at] = kind
    message[at + 1] = 1
    message.replace (at + 2) stack_.hardware-address

  solicit_ target/ByteArray source/ByteArray mac/ByteArray? effects/Effects -> none:
    request := ByteArray (source == UNSPECIFIED_ ? 24 : 32)
    request[0] = 135
    request.replace 8 target
    if source != UNSPECIFIED_: mac-option_ request 24 1
    control_ source (mac ? target : (solicited_ target)) request effects --hardware=mac

  options-valid_ message/PacketView at/int -> bool:
    while at < message.size:
      length := message.byte-at (at + 1)
      if not length or length == 0: return false
      kind := message.byte-at at
      if kind == 1 or kind == 2:
        if length != 1 or at + 8 > message.size or (message.byte-at (at + 2)) & 1 != 0: return false
      at += length * 8
    return at == message.size

  discover_ frame/ethernet.EthernetFrame message/PacketView source/ByteArray destination/ByteArray
      now/int effects/Effects -> FrameResult:
    if message.size < 24 or not (options-valid_ message 24): return stack_.drop_ "invalid-nd"
    target := (message.subview 8 --to=24).copy
    if not (unicast_ target): return stack_.drop_ "invalid-nd-target"
    request := (message.byte-at 0) == 135
    mac/ByteArray? := null
    at := 24
    while at < message.size:
      if (message.byte-at at) == (request ? 1 : 2):
        mac = (message.subview (at + 2) --to=(at + 8)).copy
      at += 8 * (message.byte-at (at + 1))
    flags := message.byte-at 4
    solicited := flags & 0x40 != 0
    if request:
      if (source == UNSPECIFIED_ and mac) or
          ((source == UNSPECIFIED_ or destination[0] == 0xff) and destination != (solicited_ target)):
        return stack_.drop_ "invalid-ns"
    else if solicited and destination[0] == 0xff: return stack_.drop_ "invalid-na"
    entry := find_ target
    if entry and entry.tentative-until:
      if not request or source == UNSPECIFIED_:
        addresses_.remove entry
        leave (solicited_ target) effects
        effects.address-conflict frame.source
        schedule_
      return FrameResult.accepted
    if request:
      if not entry: return FrameResult.accepted
      if mac: learn_ source mac now effects
      reply := ByteArray 32
      reply[0] = 136
      reply[4] = source == UNSPECIFIED_ ? 0x20 : 0x60
      reply.replace 8 target
      mac-option_ reply 24 2
      if source == UNSPECIFIED_: control_ target ALL-NODES_ reply effects
      else: control_ target source reply effects --hardware=frame.source
      return FrameResult.replied
    neighbor := neighbor_ target
    if not neighbor or (not mac and not neighbor.hardware): return FrameResult.accepted
    if mac and neighbor.hardware and mac != neighbor.hardware and flags & 0x20 == 0:
      neighbor.reachable-until = now
      return FrameResult.accepted
    learn_ target (mac or neighbor.hardware) now effects --solicited=solicited
    if flags & 0x80 == 0: routers_ = routers_.filter: | router/Lifetime_ | router.address != target
    return FrameResult.accepted

  // --- Router advertisements, SLAAC and recursive DNS servers ------------

  remember_ table/List address/ByteArray seconds/int now/int -> none:
    table.do: | entry/Lifetime_ |
      if entry.address != address: continue.do
      if seconds == 0: table.remove entry
      else: entry.until = now + seconds * SECOND_
      return
    if seconds != 0 and table.size < 4: table.add (Lifetime_ address (now + seconds * SECOND_))

  advertise-router_ message/PacketView source/ByteArray now/int effects/Effects -> FrameResult:
    if not (link-local_ source) or message.size < 16 or not (options-valid_ message 16):
      return stack_.drop_ "invalid-ra"
    lifetime := message.uint16 6
    remember_ routers_ source lifetime now
    if lifetime > 0: solicitation_ = null
    at := 16
    while at < message.size:
      kind := message.byte-at at
      size := 8 * (message.byte-at (at + 1))
      if kind == 1:
        learn_ source (message.subview (at + 2) --to=(at + 8)).copy now effects
      else if kind == 3 and size == 32 and (message.byte-at (at + 2)) == 64:
        prefix := ByteArray 16
        message.copy-to prefix --from=(at + 16) --to=(at + 24)
        if not (link-local_ prefix) and prefix[0] != 0xff and prefix != UNSPECIFIED_:
          flags := message.byte-at (at + 3)
          valid := message.uint32 (at + 4)
          preferred := message.uint32 (at + 8)
          if flags & 0x80 != 0: remember_ prefixes_ prefix.copy valid now
          if flags & 0x40 != 0 and preferred <= valid:
            prefix.replace 8 link_ 8 16
            configure_ prefix valid preferred now effects
      else if kind == 5 and size == 8:
        offered := message.uint32 (at + 4)
        if 1280 <= offered <= stack_.mtu and offered != mtu:
          mtu = offered
          stack_.tcp-connections_.do: | connection |
            if connection.local-address.size == 16: connection.limit-mss_ (mtu - 60)
      else if kind == 25 and size >= 24 and (size - 8) % 16 == 0:
        seconds := message.uint32 (at + 4)
        offset := at + 8
        while offset < at + size:
          server := (message.subview offset --to=(offset + 16)).copy
          if unicast_ server: remember_ servers_ server seconds now
          offset += 16
      at += size
    schedule_
    return FrameResult.accepted

  configure_ address/ByteArray valid/int preferred/int now/int effects/Effects -> none:
    current := find_ address
    if not current:
      if valid == 0 or addresses_.size >= 6: return
      current = add-address_ address now effects --automatic
      current.valid-until = now + valid * SECOND_
    else if current.automatic:
      // RFC 4862 section 5.5.3(e) limits unauthenticated lifetime reductions.
      until := now + valid * SECOND_
      if valid > 7200 or until > current.valid-until: current.valid-until = until
      else: current.valid-until = min current.valid-until (now + 7200 * SECOND_)
    else: return
    current.preferred-until = preferred == 0 ? 0 : now + preferred * SECOND_

  // --- Multicast Listener Discovery (MLDv1) -----------------------------

  membership_ group/ByteArray -> Membership_?:
    groups_.do: | membership/Membership_ | if membership.group == group: return membership
    return null

  join group/ByteArray now/int effects/Effects --automatic/bool=false -> none:
    if group == ALL-NODES_: return
    membership := membership_ group
    if membership:
      membership.references++
      return
    // Reserve room for the solicited-node groups of all interface addresses.
    if not automatic and groups_.size >= 18: throw "QUOTA_EXCEEDED"
    membership = Membership_ group.copy
    groups_.add membership
    if stack_.link-up:
      report_ membership effects
      membership.report-at = now + SECOND_
      schedule_

  leave group/ByteArray effects/Effects -> none:
    membership := membership_ group
    if not membership: return
    membership.references--
    if membership.references == 0:
      groups_.remove membership
      if membership.last-reporter and stack_.link-up: report_ membership effects --done
      schedule_

  report_ membership/Membership_ effects/Effects --done/bool=false -> none:
    if membership.group[1] & 15 <= 1: return
    destination := done ? ALL-ROUTERS_ : membership.group
    source := (owns link_) ? link_ : UNSPECIFIED_
    response := ByteArray 24
    response[0] = done ? 132 : 131
    response.replace 8 membership.group
    checksum_ source destination response
    payload := ByteArray 32
    // Hop-by-Hop header with a Router Alert option and two-byte PadN.
    payload.replace 0 #[58,0,5,2,0,0,1,0]
    payload.replace 8 response
    frame := ip.build source destination ip.PROTOCOL-HOP-BY-HOP (PacketView payload) --hop-limit=1 --headroom=14
    ethernet.write-header frame (hardware_ destination) stack_.hardware-address ethernet.ETHERTYPE-IPV6
    membership.last-reporter = effects.transmit frame

  mld_ packet/ip.Packet source/ByteArray destination/ByteArray now/int -> FrameResult:
    message := packet.payload
    if message.size < 24 or (packet.header.byte-at 6) != ip.PROTOCOL-HOP-BY-HOP or
        not (link-local_ source): return stack_.drop_ "invalid-mld"
    at := 42
    end := 48 + 8 * (packet.header.byte-at 41)
    found := false
    while at < end:
      kind := packet.header.byte-at at
      if kind == 0:
        at++
        continue
      size := packet.header.byte-at (at + 1)
      if kind == 5 and size == 2 and (packet.header.uint16 (at + 2)) == 0: found = true
      at += size + 2
    if not found: return stack_.drop_ "invalid-mld"
    group := (message.subview 8 --to=24).copy
    if (message.byte-at 0) == 130:
      if destination != (group == UNSPECIFIED_ ? ALL-NODES_ : group): return stack_.drop_ "invalid-mld"
      delay := (message.uint16 4) * 1000
      groups_.do: | membership/Membership_ |
        if group != UNSPECIFIED_ and group != membership.group: continue.do
        response := now + (random (delay + 1))
        membership.report-at = min response (membership.report-at or int.MAX)
    else if (message.byte-at 0) == 131 and group == destination:
      membership := membership_ group
      if membership:
        membership.report-at = null
        membership.last-reporter = false
    schedule_
    return FrameResult.accepted
