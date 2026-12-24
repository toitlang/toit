// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .deadline-queue show DeadlineEntry DeadlineQueue
import .effects show Effects
import .memory-guard show MemoryGuard
import .packet show PacketView
import .wire.arp as arp
import .wire.ethernet as ethernet

NEIGHBOR-INCOMPLETE ::= 1
NEIGHBOR-REACHABLE ::= 2
NEIGHBOR-FAILED ::= 3

NEIGHBOR-DEADLINE-RETRY ::= 1
NEIGHBOR-DEADLINE-REACHABLE-EXPIRY ::= 2
NEIGHBOR-DEADLINE-FAILED-EXPIRY ::= 3

BROADCAST-HARDWARE-ADDRESS ::= #[0xff, 0xff, 0xff, 0xff, 0xff, 0xff]

/** Resource and timing policy for one interface's IPv4 neighbor cache. */
class NeighborPolicy:
  request-interval-us/int
  max-requests/int
  reachable-lifetime-us/int
  failed-cooldown-us/int
  max-entries/int
  max-pending-frames/int
  max-pending-bytes/int

  constructor
      --.request-interval-us=1_000_000
      --.max-requests=3
      --.reachable-lifetime-us=120_000_000
      --.failed-cooldown-us=5_000_000
      --.max-entries=16
      --.max-pending-frames=4
      --.max-pending-bytes=8192:
    if request-interval-us <= 0 or max-requests <= 0 or
        reachable-lifetime-us <= 0 or failed-cooldown-us <= 0 or
        max-entries <= 0 or max-pending-frames <= 0 or max-pending-bytes <= 0:
      throw "INVALID_ARGUMENT"

/** Records delayed link admission after neighbor resolution. */
interface FrameReceipt:
  record-admission frame/ByteArray -> none

/** A frame waiting for its next hop to resolve. */
class PendingFrame_:
  frame/ByteArray
  token/int?
  receipt/FrameReceipt?
  constructor .frame .token .receipt:

/** State for one IPv4 neighbor on the link. */
class NeighborEntry:
  ip-key/int
  ip-address/ByteArray
  state/int := NEIGHBOR-INCOMPLETE
  hardware-address/ByteArray? := null
  attempts/int := 0
  pending_/Deque := Deque
  pending-bytes_/int := 0
  last-used-us/int := 0
  deadline/DeadlineEntry := DeadlineEntry null

  constructor .ip-key address/ByteArray .last-used-us:
    ip-address = address.copy
    deadline.owner = this

  pending-count -> int: return pending_.size

/** Result of an outbound IPv4 submission. */
class SendResult:
  static SENT ::= "sent"
  static QUEUED ::= "queued"
  static REJECTED ::= "rejected"

  status/string
  reason/string?

  constructor .status .reason:

  static SENT-RESULT_ ::= SendResult SENT null
  static QUEUED-RESULT_ ::= SendResult QUEUED null

  static sent -> SendResult: return SENT-RESULT_
  static queued -> SendResult: return QUEUED-RESULT_
  static rejected reason/string -> SendResult: return SendResult REJECTED reason

  is-sent -> bool: return status == SENT
  is-queued -> bool: return status == QUEUED
  is-rejected -> bool: return status == REJECTED

/**
The ARP neighbor cache of one interface.

Outbound frames are built with a complete Ethernet header whose destination
  is filled in here once the next hop is known. Frames for unresolved next
  hops are queued per entry, bounded by $NeighborPolicy, and flushed when a
  reply arrives. Resolution failure drops the queue; reliable protocols
  recover through their own retransmission.
*/
class NeighborCache:
  policy/NeighborPolicy
  hardware-address_/ByteArray
  deadlines_/DeadlineQueue
  memory_/MemoryGuard
  entries_/Map := {:}

  constructor .policy --hardware-address/ByteArray --deadlines/DeadlineQueue
      --memory/MemoryGuard=MemoryGuard:
    hardware-address_ = hardware-address
    memory_ = memory
    deadlines_ = deadlines

  size -> int: return entries_.size

  lookup ip-key/int -> NeighborEntry?:
    return entries_.get ip-key

  do [block] -> none:
    entries_.do --values: block.call it

  /**
  Sends the first $length bytes of $frame, an Ethernet frame whose
    destination address is still unset, to the on-link next hop $next-hop.

  $local-address is the interface address used for ARP requests. $token is
    reported in a `SendFailureEffect` if the frame is later dropped. With
    $scratch the caller reuses the buffer, so a queued frame is copied.
  */
  send frame/ByteArray length/int next-hop/ByteArray local-address/ByteArray now-us/int
      effects/Effects --token/int?=null --scratch/bool=true --key/int?=null
      --receipt/FrameReceipt?=null -> SendResult:
    if not key: key = ipv4-key_ next-hop
    entry := entries_.get key
    if entry:
      entry.last-used-us = now-us
      if entry.state == NEIGHBOR-REACHABLE:
        frame.replace 0 entry.hardware-address
        if not effects.transmit frame --length=length --scratch=scratch:
          return SendResult.rejected "link-busy"
        return SendResult.sent
      if entry.state == NEIGHBOR-FAILED:
        return SendResult.rejected "neighbor-unreachable"
      return enqueue_ entry frame length token receipt now-us
    if entries_.size >= policy.max-entries and not evict_ now-us:
      return SendResult.rejected "neighbor-table-full"
    entry = NeighborEntry key next-hop now-us
    entries_[key] = entry
    result := enqueue_ entry frame length token receipt now-us
    send-request_ entry local-address now-us effects
    return result

  /** Records that $hardware-address answers for $ip-address. */
  learn ip-address/ByteArray hardware-address/ByteArray now-us/int effects/Effects
      --create/bool=true -> none:
    key := ipv4-key_ ip-address
    entry := entries_.get key
    if not entry:
      if not create: return
      if entries_.size >= policy.max-entries and not evict_ now-us: return
      entry = NeighborEntry key ip-address now-us
      entries_[key] = entry
    entry.hardware-address = hardware-address.copy
    entry.state = NEIGHBOR-REACHABLE
    entry.attempts = 0
    entry.last-used-us = now-us
    deadlines_.arm entry.deadline (now-us + policy.reachable-lifetime-us) \
        NEIGHBOR-DEADLINE-REACHABLE-EXPIRY
    while not entry.pending_.is-empty:
      pending/PendingFrame_ := entry.pending_.remove-first
      entry.pending-bytes_ -= pending.frame.size
      pending.frame.replace 0 entry.hardware-address
      if effects.transmit pending.frame:
        if pending.receipt: pending.receipt.record-admission pending.frame
      else if pending.token != null:
        effects.send-failed pending.token "link-busy"

  /** Handles a due deadline owned by $entry. */
  handle-deadline entry/NeighborEntry kind/int local-address/ByteArray? now-us/int
      effects/Effects -> none:
    if not identical (entries_.get entry.ip-key) entry: return
    if kind == NEIGHBOR-DEADLINE-RETRY and entry.state == NEIGHBOR-INCOMPLETE:
      if entry.attempts < policy.max-requests and local-address:
        send-request_ entry local-address now-us effects
        return
      drop-pending_ entry "neighbor-unreachable" effects
      entry.state = NEIGHBOR-FAILED
      deadlines_.arm entry.deadline (now-us + policy.failed-cooldown-us) \
          NEIGHBOR-DEADLINE-FAILED-EXPIRY
      return
    if entry.state == NEIGHBOR-REACHABLE and local-address and entry.attempts < policy.max-requests and
        entry.last-used-us > now-us - policy.reachable-lifetime-us:
      // The entry is in use. Ask the neighbor directly, and keep on sending
      // until it doesn't answer anymore.
      send-request_ entry local-address now-us effects
          --destination=entry.hardware-address
          --deadline-kind=NEIGHBOR-DEADLINE-REACHABLE-EXPIRY
      return
    // Unused or failed entries simply expire.
    remove_ entry "neighbor-expired" effects

  /** Drops every entry and pending frame. */
  clear effects/Effects -> none:
    entries_.do --values: | entry/NeighborEntry |
      deadlines_.cancel entry.deadline
      drop-pending_ entry "network-down" effects
    entries_ = {:}

  enqueue_ entry/NeighborEntry frame/ByteArray length/int token/int? receipt/FrameReceipt?
      now-us/int -> SendResult:
    // The first frame is often the only one, for example a SYN or a DNS request.
    reserve := entry.pending_.is-empty ? MemoryGuard.REQUIRED-RESERVE : MemoryGuard.OPTIONAL-RESERVE
    if entry.pending_.size >= policy.max-pending-frames or
        entry.pending-bytes_ + length > policy.max-pending-bytes or
        not memory_.take length now-us --reserve=reserve:
      return SendResult.rejected "neighbor-queue-full"
    copy := ByteArray length
    copy.replace 0 frame 0 length
    entry.pending_.add (PendingFrame_ copy token receipt)
    entry.pending-bytes_ += length
    return SendResult.queued

  send-request_ entry/NeighborEntry local-address/ByteArray now-us/int effects/Effects
      --destination/ByteArray=BROADCAST-HARDWARE-ADDRESS
      --deadline-kind/int=NEIGHBOR-DEADLINE-RETRY -> none:
    request := arp.build-request hardware-address_ local-address entry.ip-address
    effects.transmit (ethernet.build destination hardware-address_ \
        ethernet.ETHERTYPE-ARP (PacketView request))
    entry.attempts++
    deadlines_.arm entry.deadline (now-us + policy.request-interval-us) deadline-kind

  drop-pending_ entry/NeighborEntry reason/string effects/Effects -> none:
    while not entry.pending_.is-empty:
      pending/PendingFrame_ := entry.pending_.remove-first
      if pending.token != null: effects.send-failed pending.token reason
    entry.pending-bytes_ = 0

  remove_ entry/NeighborEntry reason/string effects/Effects -> none:
    deadlines_.cancel entry.deadline
    drop-pending_ entry reason effects
    entries_.remove entry.ip-key

  /** Evicts the least recently used entry without pending frames. */
  evict_ now-us/int -> bool:
    victim/NeighborEntry? := null
    entries_.do --values: | entry/NeighborEntry |
      if entry.pending_.is-empty and (not victim or entry.last-used-us < victim.last-used-us):
        victim = entry
    if not victim: return false
    deadlines_.cancel victim.deadline
    entries_.remove victim.ip-key
    return true

ipv4-key_ address/ByteArray -> int:
  return address[0] << 24 | address[1] << 16 | address[2] << 8 | address[3]
