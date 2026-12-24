// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .configuration
import .deadline-queue show DeadlineEntry
import .effects show Effects
import .packet show PacketView
import .stack show Stack BROADCAST-IPV4-ADDRESS
import .wire.dhcp4 as wire

DHCP-CLIENT-PORT ::= 68
DHCP-SERVER-PORT ::= 67

DHCP-INIT ::= 0
DHCP-SELECTING ::= 1
DHCP-REQUESTING ::= 2
DHCP-PROBING ::= 3
DHCP-BOUND ::= 4
DHCP-RENEWING ::= 5
DHCP-REBINDING ::= 6

dhcp-state-name state/int -> string:
  return ["init", "selecting", "requesting", "probing", "bound", "renewing", "rebinding"][state]

/** Timing policy for the DHCP client. */
class DhcpClientPolicy:
  /** First retransmission interval; doubles up to $maximum-retry-us. */
  initial-retry-us/int
  maximum-retry-us/int
  /** How long to wait for an ARP conflict after an ACK. */
  probe-wait-us/int
  /** Restart delay after a DECLINE. */
  decline-delay-us/int
  /** Restart delay after a server has refused the address that it had offered. */
  nak-delay-us/int
  /** Minimum interval between renewal retransmissions. */
  minimum-renewal-retry-us/int

  constructor
      --.initial-retry-us=2_000_000
      --.maximum-retry-us=64_000_000
      --.probe-wait-us=500_000
      --.decline-delay-us=10_000_000
      --.nak-delay-us=2_000_000
      --.minimum-renewal-retry-us=60_000_000:
    if initial-retry-us < 100_000 or maximum-retry-us < initial-retry-us or
        probe-wait-us < 0 or decline-delay-us < 0 or nak-delay-us < 0 or minimum-renewal-retry-us < 1_000_000:
      throw "INVALID_ARGUMENT"

/** The lease currently held or being acquired. */
class DhcpLease:
  address/ByteArray
  prefix-length/int
  gateways/List
  dns-servers/List
  server/ByteArray
  lease-us/int
  renewal-us/int
  rebinding-us/int
  acquired-us/int

  constructor .address .prefix-length .gateways .dns-servers .server
      .lease-us .renewal-us .rebinding-us .acquired-us:

  expires-us -> int: return acquired-us + lease-us

  configuration -> Ipv4Configuration:
    return Ipv4Configuration address prefix-length --gateways=gateways --dns-servers=dns-servers

/**
An RFC 2131 DHCP client for one interface.

The client is owned and driven by a $Stack: it receives server messages
  through $handle, ARP conflicts through $address-conflict and timers
  through $handle-timeout, and it installs the acquired configuration on the
  stack. Address conflict detection uses one ARP probe as ESP-IDF's lwIP does.
*/
class DhcpClient:
  stack_/Stack
  policy/DhcpClientPolicy
  hostname/string?
  state/int := DHCP-INIT
  deadline/DeadlineEntry := DeadlineEntry null
  transaction-id_/int := 0
  started-us_/int := 0
  retry-us_/int := 0
  offer_/DhcpLease? := null
  lease_/DhcpLease? := null

  static DEADLINE-RETRANSMIT_ ::= 1
  static DEADLINE-PROBE_ ::= 2
  static DEADLINE-RENEW_ ::= 3
  static DEADLINE-REBIND_ ::= 4
  static DEADLINE-EXPIRE_ ::= 5
  static DEADLINE-RESTART_ ::= 6

  constructor .stack_ --.policy=DhcpClientPolicy --.hostname=null:
    deadline.owner = this

  lease -> DhcpLease?: return lease_
  is-bound -> bool: return state == DHCP-BOUND or state == DHCP-RENEWING or state == DHCP-REBINDING

  /** The address being probed or held, for ARP conflict detection. */
  candidate-address -> ByteArray?:
    if state == DHCP-PROBING: return offer_.address
    if is-bound: return lease_.address
    return null

  start now-us/int effects/Effects -> none:
    discover_ now-us effects

  /** Releases the lease, if any, and stops all timers. */
  stop now-us/int effects/Effects -> none:
    if is-bound:
      send_ wire.MESSAGE-RELEASE now-us effects
          --client-address=lease_.address
          --server-identifier=lease_.server
          --destination=lease_.server
          --broadcast=false
    unbind_ now-us effects --reason="dhcp-stopped"
    state = DHCP-INIT
    stack_.deadlines_.cancel deadline

  /** Restarts acquisition after link loss. */
  restart now-us/int effects/Effects -> none:
    unbind_ now-us effects --reason="link-down"
    discover_ now-us effects

  discover_ now-us/int effects/Effects -> none:
    state = DHCP-SELECTING
    transaction-id_ = random 0x1_0000_0000
    started-us_ = now-us
    retry-us_ = policy.initial-retry-us
    offer_ = null
    send_ wire.MESSAGE-DISCOVER now-us effects
    arm-retransmit_ now-us

  arm-retransmit_ now-us/int -> none:
    jitter := random (retry-us_ / 4 + 1)
    stack_.deadlines_.arm deadline (now-us + retry-us_ + jitter) DEADLINE-RETRANSMIT_
    retry-us_ = min policy.maximum-retry-us (retry-us_ * 2)

  send_ type/int now-us/int effects/Effects
      --client-address/ByteArray=#[0, 0, 0, 0]
      --requested-address/ByteArray?=null
      --server-identifier/ByteArray?=null
      --destination/ByteArray=BROADCAST-IPV4-ADDRESS
      --broadcast/bool=true -> none:
    seconds := min 0xffff ((now-us - started-us_) / 1_000_000)
    message := wire.build-client type stack_.hardware-address transaction-id_
        --client-address=client-address
        --requested-address=requested-address
        --server-identifier=server-identifier
        --seconds=seconds
        --broadcast=broadcast
        --hostname=hostname
    stack_.dhcp-transmit_ message client-address destination now-us effects

  /** Processes a DHCP server message addressed to this client. */
  handle message/wire.Packet now-us/int effects/Effects -> none:
    if message.op != wire.OP-REPLY or message.transaction-id != transaction-id_: return
    if not message.client-hardware-equals stack_.hardware-address: return
    type := message.option-uint8 wire.OPTION-MESSAGE-TYPE
    if state == DHCP-SELECTING:
      if type != wire.MESSAGE-OFFER: return
      offer := lease-from_ message now-us
      if not offer: return
      offer_ = offer
      state = DHCP-REQUESTING
      retry-us_ = policy.initial-retry-us
      send_ wire.MESSAGE-REQUEST now-us effects
          --requested-address=offer.address
          --server-identifier=offer.server
      arm-retransmit_ now-us
    else if state == DHCP-REQUESTING or state == DHCP-RENEWING or state == DHCP-REBINDING:
      if type == wire.MESSAGE-NAK:
        if state != DHCP-REQUESTING:
          unbind_ now-us effects --reason="dhcp-nak"
          discover_ now-us effects
          return
        // The server refused the address it had just offered. It might do so each time,
        // so don't repeat this as fast as the network allows.
        offer_ = null
        state = DHCP-INIT
        stack_.deadlines_.arm deadline (now-us + policy.nak-delay-us) DEADLINE-RESTART_
        return
      if type != wire.MESSAGE-ACK: return
      lease := lease-from_ message now-us
      if not lease: return
      if state == DHCP-REQUESTING:
        offer_ = lease
        state = DHCP-PROBING
        stack_.dhcp-arp-probe_ lease.address effects
        stack_.deadlines_.arm deadline (now-us + policy.probe-wait-us) DEADLINE-PROBE_
      else if lease.address == lease_.address:
        bind_ lease now-us effects --announce=false
      else:
        // The server moved us to a different address.
        unbind_ now-us effects --reason="dhcp-readdressed"
        offer_ = lease
        state = DHCP-PROBING
        stack_.dhcp-arp-probe_ lease.address effects
        stack_.deadlines_.arm deadline (now-us + policy.probe-wait-us) DEADLINE-PROBE_

  /** Reports that $hardware-address uses the address we are probing or holding. */
  address-conflict hardware-address/ByteArray now-us/int effects/Effects -> none:
    if state == DHCP-PROBING:
      send_ wire.MESSAGE-DECLINE now-us effects
          --requested-address=offer_.address
          --server-identifier=offer_.server
      offer_ = null
      state = DHCP-INIT
      stack_.deadlines_.arm deadline (now-us + policy.decline-delay-us) DEADLINE-RESTART_
    else if is-bound:
      // RFC 5227 section 2.4: cede the address rather than fight for it.
      unbind_ now-us effects --reason="address-conflict"
      discover_ now-us effects

  handle-timeout kind/int now-us/int effects/Effects -> none:
    if kind == DEADLINE-RETRANSMIT_:
      if state == DHCP-SELECTING:
        send_ wire.MESSAGE-DISCOVER now-us effects
        arm-retransmit_ now-us
      else if state == DHCP-REQUESTING:
        if retry-us_ >= policy.maximum-retry-us:
          discover_ now-us effects
          return
        send_ wire.MESSAGE-REQUEST now-us effects
            --requested-address=offer_.address
            --server-identifier=offer_.server
        arm-retransmit_ now-us
      else if state == DHCP-RENEWING:
        send-renewal_ now-us effects
      else if state == DHCP-REBINDING:
        send-rebinding_ now-us effects
    else if kind == DEADLINE-PROBE_:
      if state == DHCP-PROBING: bind_ offer_ now-us effects --announce
    else if kind == DEADLINE-RENEW_:
      if state == DHCP-BOUND:
        state = DHCP-RENEWING
        transaction-id_ = random 0x1_0000_0000
        started-us_ = now-us
        send-renewal_ now-us effects
    else if kind == DEADLINE-REBIND_:
      if state == DHCP-RENEWING or state == DHCP-BOUND:
        state = DHCP-REBINDING
        send-rebinding_ now-us effects
    else if kind == DEADLINE-EXPIRE_:
      if is-bound:
        unbind_ now-us effects --reason="dhcp-expired"
        discover_ now-us effects
    else if kind == DEADLINE-RESTART_:
      if state == DHCP-INIT: discover_ now-us effects

  send-renewal_ now-us/int effects/Effects -> none:
    lease := lease_
    send_ wire.MESSAGE-REQUEST now-us effects
        --client-address=lease.address
        --destination=lease.server
        --broadcast=false
    arm-lease-retry_ now-us (lease.acquired-us + lease.rebinding-us) DEADLINE-REBIND_

  send-rebinding_ now-us/int effects/Effects -> none:
    lease := lease_
    send_ wire.MESSAGE-REQUEST now-us effects --client-address=lease.address
    arm-lease-retry_ now-us lease.expires-us DEADLINE-EXPIRE_

  /** Retransmits halfway to $boundary-us, at least every minute, then fires $kind. */
  arm-lease-retry_ now-us/int boundary-us/int kind/int -> none:
    if boundary-us <= now-us:
      stack_.deadlines_.arm deadline now-us kind
      return
    retry := max policy.minimum-renewal-retry-us ((boundary-us - now-us) / 2)
    if now-us + retry >= boundary-us:
      stack_.deadlines_.arm deadline boundary-us kind
    else:
      stack_.deadlines_.arm deadline (now-us + retry) DEADLINE-RETRANSMIT_

  bind_ lease/DhcpLease now-us/int effects/Effects --announce/bool -> none:
    lease_ = lease
    offer_ = null
    state = DHCP-BOUND
    stack_.dhcp-bound_ lease.configuration now-us effects
    if announce: stack_.dhcp-arp-announce_ lease.address effects
    stack_.deadlines_.arm deadline (lease.acquired-us + lease.renewal-us) DEADLINE-RENEW_

  unbind_ now-us/int effects/Effects --reason/string -> none:
    if lease_:
      lease_ = null
      stack_.dhcp-unbound_ now-us effects --reason=reason
    stack_.deadlines_.cancel deadline

  /** Extracts and validates a lease from an OFFER or ACK. */
  lease-from_ message/wire.Packet now-us/int -> DhcpLease?:
    address := message.your-address
    if not valid-unicast-ipv4-address address: return null
    server := message.option-address wire.OPTION-SERVER-IDENTIFIER
    if not server: server = message.server-address
    if not valid-unicast-ipv4-address server: return null
    lease-seconds := message.option-uint32 wire.OPTION-LEASE-TIME
    if not lease-seconds or lease-seconds == 0: return null
    mask := message.option-address wire.OPTION-SUBNET-MASK
    prefix := mask ? (prefix-length-of_ mask) : (classful-prefix_ address)
    if not prefix: return null
    gateways := []
    routers := message.option-addresses wire.OPTION-ROUTER
    dns := message.option-addresses wire.OPTION-DNS-SERVER
    lease-us := lease-seconds * 1_000_000
    renewal := message.option-uint32 wire.OPTION-RENEWAL-TIME
    rebinding := message.option-uint32 wire.OPTION-REBINDING-TIME
    // Clamp degenerate timers instead of rejecting the lease.
    // A timer of 0 would renew again as soon as the server has answered.
    renewal-us := renewal and renewal > 0 ? renewal * 1_000_000 : lease-us / 2
    rebinding-us := rebinding and rebinding > 0 ? rebinding * 1_000_000 : lease-us * 7 / 8
    if rebinding-us >= lease-us: rebinding-us = lease-us * 7 / 8
    if renewal-us >= rebinding-us: renewal-us = rebinding-us / 2
    // The constructor rejects the network and broadcast addresses of the prefix.
    // Such an answer must not take down the reactor.
    candidate/Ipv4Configuration? := null
    catch: candidate = Ipv4Configuration address prefix
    if not candidate: return null
    if routers:
      routers.do: | router/ByteArray |
        if gateways.size < MAX-GATEWAYS and candidate.is-on-link-unicast router: gateways.add router
    dns-servers := []
    if dns:
      dns.do: | server/ByteArray |
        if dns-servers.size < MAX-DNS-SERVERS and valid-unicast-ipv4-address server: dns-servers.add server
    return DhcpLease address prefix gateways dns-servers server lease-us renewal-us rebinding-us now-us

  static prefix-length-of_ mask/ByteArray -> int?:
    if mask.size != 4: return null
    value := ipv4-key mask
    length := 0
    while length < 32 and (value & (0x8000_0000 >> length)) != 0: length++
    // The mask must be contiguous.
    if value != ((0xffff_ffff << (32 - length)) & 0xffff_ffff): return null
    if length == 0 or length > 30: return null
    return length

  static classful-prefix_ address/ByteArray -> int?:
    first := address[0]
    if first < 128: return 8
    if first < 192: return 16
    if first < 224: return 24
    return null
