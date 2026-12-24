// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .configuration
import .deadline-queue show DeadlineEntry
import .effects show Effects
import .packet show PacketView
import .stack show Stack BROADCAST-IPV4-ADDRESS
import .wire.dhcp4 as wire

/** Configuration of the SoftAP DHCP server. */
class DhcpServerConfig:
  /** First address of the pool. Defaults to the interface address plus one. */
  pool-first/ByteArray?
  pool-size/int
  lease-seconds/int
  gateways/List?
  dns-servers/List?

  constructor --.pool-first=null --.pool-size=8 --.lease-seconds=7200
      --.gateways=null --.dns-servers=null:
    if not 1 <= pool-size <= 64 or lease-seconds < 60: throw "INVALID_ARGUMENT"
    if gateways and gateways.size > MAX-GATEWAYS: throw "INVALID_ARGUMENT"
    if dns-servers and dns-servers.size > MAX-DNS-SERVERS: throw "INVALID_ARGUMENT"

/** One address of the pool and its current holder. */
class DhcpServerLease:
  address/ByteArray
  hardware-address/ByteArray? := null
  transaction-id/int := 0
  bound/bool := false
  expires-us/int := 0

  constructor .address:

  is-free now-us/int -> bool:
    return hardware-address == null or (not bound and expires-us <= now-us) or expires-us <= now-us

/**
A minimal RFC 2131 DHCP server for a SoftAP interface.

Leases are held in memory only; the pool is bounded and expired leases are
  reused. The server answers DISCOVER, REQUEST, DECLINE, RELEASE and INFORM.
*/
class DhcpServer:
  static OFFER-LIFETIME-US_ ::= 60_000_000

  stack_/Stack
  config/DhcpServerConfig
  address_/ByteArray
  prefix-length_/int
  leases_/List
  deadline/DeadlineEntry := DeadlineEntry null

  constructor .stack_ .config interface-config/Ipv4Configuration:
    address_ = interface-config.address
    prefix-length_ = interface-config.prefix-length
    first := config.pool-first or next-address_ address_
    leases_ = List config.pool-size: DhcpServerLease (offset-address_ first it)
    leases_.do: | lease/DhcpServerLease |
      if not interface-config.is-on-link-unicast lease.address: throw "INVALID_ARGUMENT"
    deadline.owner = this

  /** Number of currently bound leases. */
  bound-count now-us/int -> int:
    count := 0
    leases_.do: | lease/DhcpServerLease |
      if lease.bound and lease.expires-us > now-us: count++
    return count

  lease-for hardware-address/ByteArray -> DhcpServerLease?:
    leases_.do: | lease/DhcpServerLease |
      if lease.hardware-address == hardware-address: return lease
    return null

  handle message/wire.Packet source-hardware/ByteArray now-us/int effects/Effects -> none:
    if message.op != wire.OP-REQUEST or message.hardware-type != wire.HARDWARE-ETHERNET or
        message.hardware-length != 6:
      return
    chaddr := message.client-hardware-address
    if chaddr != source-hardware: return
    // Replies echo the client identifier in one option. A longer one, split
    // over several options, doesn't fit.
    client-identifier := message.option wire.OPTION-CLIENT-IDENTIFIER
    if client-identifier and client-identifier.size > 255: return
    type := message.option-uint8 wire.OPTION-MESSAGE-TYPE
    if type == wire.MESSAGE-DISCOVER:
      lease := allocate_ chaddr (message.option-address wire.OPTION-REQUESTED-ADDRESS) now-us
      if not lease: return
      lease.transaction-id = message.transaction-id
      lease.bound = false
      lease.expires-us = now-us + OFFER-LIFETIME-US_
      reply_ wire.MESSAGE-OFFER message lease now-us effects
    else if type == wire.MESSAGE-REQUEST:
      server := message.option-address wire.OPTION-SERVER-IDENTIFIER
      lease := lease-for chaddr
      if server and server != address_:
        // The client chose another server; release our offer.
        if lease and not lease.bound: release_ lease
        return
      requested := message.option-address wire.OPTION-REQUESTED-ADDRESS
      client := message.client-address
      if not requested and client != #[0, 0, 0, 0]: requested = client
      if not lease or not requested or lease.address != requested:
        nak_ message now-us effects
        return
      lease.bound = true
      lease.expires-us = now-us + config.lease-seconds * 1_000_000
      reply_ wire.MESSAGE-ACK message lease now-us effects
      arm_ now-us
    else if type == wire.MESSAGE-DECLINE:
      lease := lease-for chaddr
      if lease:
        // Block the declined address for a while under a dummy holder.
        lease.hardware-address = #[0, 0, 0, 0, 0, 0]
        lease.bound = true
        lease.expires-us = now-us + config.lease-seconds * 1_000_000
        arm_ now-us
    else if type == wire.MESSAGE-RELEASE:
      lease := lease-for chaddr
      if lease and lease.address == message.client-address: release_ lease
    else if type == wire.MESSAGE-INFORM:
      reply_ wire.MESSAGE-ACK message null now-us effects

  handle-timeout now-us/int effects/Effects -> none:
    leases_.do: | lease/DhcpServerLease |
      if lease.hardware-address and lease.expires-us <= now-us: release_ lease
    arm_ now-us

  arm_ now-us/int -> none:
    earliest/int? := null
    leases_.do: | lease/DhcpServerLease |
      if lease.hardware-address and (not earliest or lease.expires-us < earliest):
        earliest = lease.expires-us
    if earliest: stack_.deadlines_.arm deadline earliest 0
    else: stack_.deadlines_.cancel deadline

  stop -> none:
    stack_.deadlines_.cancel deadline

  allocate_ chaddr/ByteArray requested/ByteArray? now-us/int -> DhcpServerLease?:
    existing := lease-for chaddr
    if existing: return existing
    if requested:
      leases_.do: | lease/DhcpServerLease |
        if lease.address == requested and lease.is-free now-us:
          lease.hardware-address = chaddr
          return lease
    leases_.do: | lease/DhcpServerLease |
      if lease.is-free now-us:
        lease.hardware-address = chaddr
        return lease
    return null

  release_ lease/DhcpServerLease -> none:
    lease.hardware-address = null
    lease.bound = false
    lease.expires-us = 0

  reply_ type/int request/wire.Packet lease/DhcpServerLease? now-us/int effects/Effects -> none:
    mask := ByteArray 4
    mask-value := (0xffff_ffff << (32 - prefix-length_)) & 0xffff_ffff
    4.repeat: mask[it] = (mask-value >> (24 - 8 * it)) & 0xff
    reply := wire.build-server type request address_
        --your-address=(lease ? lease.address : #[0, 0, 0, 0])
        --subnet-mask=mask
        --routers=(config.gateways or [address_])
        --dns-servers=(config.dns-servers or [address_])
        --lease-seconds=(lease ? config.lease-seconds : null)
        --renewal-seconds=(lease ? config.lease-seconds / 2 : null)
        --rebinding-seconds=(lease ? config.lease-seconds * 7 / 8 : null)
    transmit_ reply request lease now-us effects

  nak_ request/wire.Packet now-us/int effects/Effects -> none:
    reply := wire.build-server wire.MESSAGE-NAK request address_
    transmit_ reply request null now-us effects --broadcast

  /** RFC 2131 section 4.1 reply addressing for directly connected clients. */
  transmit_ reply/ByteArray request/wire.Packet lease/DhcpServerLease? now-us/int
      effects/Effects --broadcast/bool=false -> none:
    client := request.client-address
    if client != #[0, 0, 0, 0] and not broadcast:
      stack_.dhcp-server-transmit_ reply client request.client-hardware-address effects
    else if broadcast or (request.flags & 0x8000) != 0 or not lease:
      stack_.dhcp-server-transmit_ reply BROADCAST-IPV4-ADDRESS null effects
    else:
      stack_.dhcp-server-transmit_ reply lease.address request.client-hardware-address effects

next-address_ address/ByteArray -> ByteArray:
  return offset-address_ address 1

offset-address_ address/ByteArray offset/int -> ByteArray:
  key := (ipv4-key address) + offset
  result := ByteArray 4
  4.repeat: result[it] = (key >> (24 - 8 * it)) & 0xff
  return result
