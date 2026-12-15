// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .deadline-queue show DeadlineEntry
import .neighbors show FrameReceipt
import .stack show TokenBucket_
import .tcp show TcpConnection TcpPolicy

/** Resource policy for one TCP listener. */
class TcpListenerPolicy:
  /** Maximum number of established connections waiting for `accept`. */
  backlog/int
  /** Maximum number of half-open (SYN-RECEIVED) connections. */
  max-half-open/int
  /** SYN-ACK retransmissions before a half-open connection is dropped. */
  syn-ack-retransmissions/int
  /** Initial SYN-ACK retransmission interval. */
  syn-ack-timeout-us/int

  constructor --.backlog=4 --.max-half-open=8 --.syn-ack-retransmissions=3
      --.syn-ack-timeout-us=1_000_000:
    if backlog <= 0 or max-half-open <= 0 or syn-ack-retransmissions < 0 or
        syn-ack-timeout-us < 100_000:
      throw "INVALID_ARGUMENT"

/** One half-open passive connection awaiting the handshake's final ACK. */
class TcpSynEntry_ implements FrameReceipt:
  listener/TcpListener
  local-address/ByteArray
  remote-address/ByteArray
  remote-port/int
  iss/int
  irs/int
  peer-mss/int
  sack-permitted/bool
  window/int := 0
  /** Receive window offered in the SYN-ACK, including retransmissions. */
  promised-window/int := 0
  retransmissions/int := 0
  syn-ack-admitted/bool := false
  /** Latest advisory, packed as type, code, and a 16-bit MTU (zero when absent). */
  icmp-error/int? := null
  deadline/DeadlineEntry := DeadlineEntry null

  constructor .listener .local-address .remote-address .remote-port .iss .irs .peer-mss .sack-permitted:
    deadline.owner = this

  record-admission frame/ByteArray -> none:
    syn-ack-admitted = true

/** A passive TCP endpoint owned by a `Stack`. */
class TcpListener:
  local-port/int
  /** Opaque owner reference for the socket layer. */
  owner/any := null
  policy/TcpListenerPolicy
  connection-policy/TcpPolicy
  half-open_/List := []
  accept-queue_/Deque := Deque
  closed_/bool := false

  // Verification stays disabled until the link accepts a cookie SYN-ACK.
  instance_/int
  cookie-epochs_/List? := null
  verification-bucket_/TokenBucket_? := null

  constructor .local-port --.policy --.connection-policy --.instance_=0:

  is-closed -> bool: return closed_
  half-open-count -> int: return half-open_.size
  pending-count -> int: return accept-queue_.size

  /** Whether a new SYN can be admitted. */
  can-admit -> bool:
    return not closed_ and half-open_.size < policy.max-half-open and
        accept-queue_.size < policy.backlog

  /** Removes and returns the oldest established connection, or null. */
  accept -> TcpConnection?:
    if accept-queue_.is-empty: return null
    connection/TcpConnection := accept-queue_.remove-first
    connection.accept-queue_ = null
    return connection

  find-half-open_ remote-address/ByteArray remote-port/int --local-address/ByteArray -> TcpSynEntry_?:
    half-open_.do: | entry/TcpSynEntry_ |
      if entry.remote-port == remote-port and entry.remote-address == remote-address and
          entry.local-address == local-address:
        return entry
    return null
