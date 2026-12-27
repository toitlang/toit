// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Resource policy for one UDP endpoint's receive queue.

The stack drops datagrams that are larger than $max-datagram-size, or that don't
  fit into the queue anymore. The queue is full when it has $max-datagrams, or when
  another datagram would exceed $max-bytes. If $max-bytes is not given, then it is
  big enough for at least one datagram of the maximum size.

Datagrams that don't fit into a frame arrive in fragments. The default
  reassembly policy of a stack accepts up to $MAX-REASSEMBLED-SIZE bytes.
*/
class UdpReceivePolicy:
  static MAX-BYTES-DEFAULT ::= 4096
  /**
  The largest payload that the default reassembly policies accept for IPv4 and for IPv6.
  */
  static MAX-REASSEMBLED-SIZE ::= 8192 - 40 - 8

  max-datagrams/int
  max-bytes/int
  max-datagram-size/int

  constructor
      --.max-datagrams=4
      --.max-datagram-size=1472
      --.max-bytes=(max MAX-BYTES-DEFAULT max-datagram-size):
    if max-datagrams <= 0 or max-bytes <= 0 or
        not 0 <= max-datagram-size <= 0xffff - 28 or
        max-bytes < max-datagram-size:
      throw "INVALID_ARGUMENT"

/** One owned UDP payload and its peer metadata. */
class UdpDatagram:
  source-address/ByteArray
  source-port/int
  destination-address/ByteArray
  destination-port/int
  data/ByteArray

  constructor .source-address .source-port .destination-address .destination-port .data:

/**
An interface-scoped UDP endpoint owned by a `Stack`.

Applications use the stack's `udp-*` methods; the fields here are managed by
  the stack.
*/
class UdpEndpoint:
  local-port/int
  /** Opaque owner reference for the socket layer. */
  owner/any := null
  policy/UdpReceivePolicy
  remote-address_/ByteArray? := null
  remote-port_/int := 0
  broadcast-enabled/bool := false
  reuse-address/bool := false
  reuse-port/bool := false
  memberships_/List := []
  multicast-ttl/int := 1
  multicast-loopback/bool := true
  multicast-interface/int := 0
  queue_/Deque := Deque
  queued-bytes_/int := 0
  closed_/bool := false

  constructor .local-port .policy:

  is-connected -> bool: return remote-address_ != null
  remote-address -> ByteArray?: return remote-address_
  remote-port -> int?: return remote-address_ ? remote-port_ : null
  is-closed -> bool: return closed_
  queued-datagrams -> int: return queue_.size
  queued-bytes -> int: return queued-bytes_
  memberships -> List: return memberships_

  /** Whether a datagram from $source:$port is accepted by this endpoint. */
  accepts source/ByteArray port/int -> bool:
    if not remote-address_: return true
    return port == remote-port_ and source == remote-address_

  /** Whether the receive queue can hold another $payload-size byte datagram. */
  can-enqueue payload-size/int -> bool:
    if payload-size > policy.max-datagram-size: return false
    if queue_.size >= policy.max-datagrams: return false
    return queued-bytes_ + payload-size <= policy.max-bytes

  /** Enqueues $datagram. Returns whether the queue went from empty to non-empty. */
  enqueue datagram/UdpDatagram -> bool:
    was-empty := queue_.is-empty
    queue_.add datagram
    queued-bytes_ += datagram.data.size
    return was-empty

  /** Removes and returns the oldest datagram, or null when empty. */
  dequeue -> UdpDatagram?:
    if queue_.is-empty: return null
    datagram/UdpDatagram := queue_.remove-first
    queued-bytes_ -= datagram.data.size
    return datagram

  clear-queue_ -> none:
    queue_ = Deque
    queued-bytes_ = 0
