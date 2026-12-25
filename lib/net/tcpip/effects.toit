// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .udp show UdpEndpoint
import .configuration show Ipv4Configuration
import .tcp show TcpConnection
import .tcp-listener show TcpListener

/** A request from the stack core to transmit the first $length bytes of $frame. */
class TransmitEffect:
  frame/ByteArray
  length/int
  constructor .frame .length:

/** Reports that an accepted outbound operation could not be completed. */
class SendFailureEffect:
  token/int?
  reason/string
  constructor .token .reason:

/** Reports another host claiming the interface's configured IPv4 address. */
class AddressConflictEffect:
  hardware-address/ByteArray
  constructor .hardware-address:

/** Reports an IPv4 configuration installation or removal. */
class ConfigurationChangedEffect:
  configuration/Ipv4Configuration?
  reason/string
  constructor .configuration .reason:

/** Reports that an endpoint's receive queue became non-empty. */
class UdpReadableEffect:
  endpoint/UdpEndpoint
  constructor .endpoint:

/** Reports terminal closure of a UDP endpoint. */
class UdpClosedEffect:
  endpoint/UdpEndpoint
  constructor .endpoint:

/** Reports an asynchronous network error for a UDP endpoint. */
class UdpErrorEffect:
  endpoint/UdpEndpoint
  reason/string
  destination-address/ByteArray
  destination-port/int
  constructor .endpoint .reason .destination-address .destination-port:

/** Reports completion of an active TCP open. */
class TcpConnectedEffect:
  connection/TcpConnection
  constructor .connection:

/** Reports an empty-to-readable TCP receive transition. */
class TcpReadableEffect:
  connection/TcpConnection
  constructor .connection:

/** Reports that a blocked TCP writer can retry. */
class TcpWritableEffect:
  connection/TcpConnection
  constructor .connection:

/** Reports an advisory ICMPv4 error associated with a TCP connection. */
class TcpNetworkErrorEffect:
  connection/TcpConnection
  icmp-type/int
  icmp-code/int
  quoted-sequence/int
  /** The MTU reported by the ICMP message, when present. */
  next-hop-mtu/int?
  constructor .connection .icmp-type .icmp-code .quoted-sequence .next-hop-mtu:

/** Reports an empty-to-nonempty listener accept queue transition. */
class TcpAcceptableEffect:
  listener/TcpListener
  constructor .listener:

/** Reports terminal closure of a TCP listener. */
class TcpListenerClosedEffect:
  listener/TcpListener
  reason/string
  constructor .listener .reason:

/** Reports ordered peer half-close. */
class TcpEofEffect:
  connection/TcpConnection
  constructor .connection:

/** Reports terminal TCP close or asynchronous failure. */
class TcpClosedEffect:
  connection/TcpConnection
  reason/string
  constructor .connection .reason:

/**
Collects typed effects emitted by stack operations.

The stack core never calls back into the owner; it appends effects here and
  the reactor dispatches them after the operation returns.
*/
class Effects:
  effects_/Deque := Deque
  // The reactor samples the final link and address together after the batch.
  connectivity-changed_/bool := false
  /** Requests notification for every ACK freeing send space, even with no writer waiting. */
  notify-write-progress/bool := false
  /** Requests notification for every delivery of in-order bytes. */
  notify-read-progress/bool := false

  /**
  When set, frames are handed to this block immediately instead of being
    queued. The block returns false when the link rejects the frame. The
    reactor installs the link here so the stack can reuse one frame buffer.
  */
  transmitter/Lambda? := null

  /**
  Transmits the first $length bytes of $frame.

  With $scratch, the buffer is reused by the caller after this call, so a
    queued effect takes a copy.
  */
  transmit frame/ByteArray --length/int=frame.size --scratch/bool=false -> bool:
    if transmitter:
      return (transmitter.call frame length) != false
    if scratch:
      copy := ByteArray length
      copy.replace 0 frame 0 length
      frame = copy
    effects_.add (TransmitEffect frame length)
    return true

  send-failed token/int? reason/string -> none:
    effects_.add (SendFailureEffect token reason)

  address-conflict hardware-address/ByteArray -> none:
    effects_.add (AddressConflictEffect hardware-address.copy)

  configuration-changed configuration/Ipv4Configuration? reason/string -> none:
    connectivity-changed_ = true
    effects_.add (ConfigurationChangedEffect configuration reason)

  udp-readable endpoint/UdpEndpoint -> none:
    effects_.add (UdpReadableEffect endpoint)

  udp-closed endpoint/UdpEndpoint -> none:
    effects_.add (UdpClosedEffect endpoint)

  udp-error endpoint/UdpEndpoint reason/string destination/ByteArray port/int -> none:
    effects_.add (UdpErrorEffect endpoint reason destination.copy port)

  tcp-connected connection/TcpConnection -> none:
    effects_.add (TcpConnectedEffect connection)

  tcp-readable connection/TcpConnection -> none:
    effects_.add (TcpReadableEffect connection)

  tcp-writable connection/TcpConnection -> none:
    effects_.add (TcpWritableEffect connection)

  tcp-network-error connection/TcpConnection --icmp-type/int --icmp-code/int
      --quoted-sequence/int --next-hop-mtu/int? -> none:
    effects_.add (TcpNetworkErrorEffect connection icmp-type icmp-code quoted-sequence next-hop-mtu)

  tcp-acceptable listener/TcpListener -> none:
    effects_.add (TcpAcceptableEffect listener)

  tcp-listener-closed listener/TcpListener reason/string -> none:
    effects_.add (TcpListenerClosedEffect listener reason)

  tcp-eof connection/TcpConnection -> none:
    effects_.add (TcpEofEffect connection)

  tcp-closed connection/TcpConnection reason/string -> none:
    effects_.add (TcpClosedEffect connection reason)

  /** The number of pending effects. */
  size -> int: return effects_.size

  is-empty -> bool: return effects_.is-empty

  /** Removes and returns the first effect, or null when empty. */
  take-first:
    if effects_.is-empty: return null
    return effects_.remove-first

  /** Calls $block for each pending effect and clears the queue. */
  drain [block] -> none:
    while not effects_.is-empty: block.call effects_.remove-first

/** Describes the disposition of one input frame. */
class FrameResult:
  static ACCEPTED ::= "accepted"
  static REPLIED ::= "replied"
  static DROPPED ::= "dropped"

  static ACCEPTED-RESULT_ ::= FrameResult ACCEPTED null
  static REPLIED-RESULT_ ::= FrameResult REPLIED null

  disposition/string
  reason/string?

  constructor .disposition .reason:

  static accepted -> FrameResult: return ACCEPTED-RESULT_
  static replied -> FrameResult: return REPLIED-RESULT_
  static dropped reason/string -> FrameResult: return FrameResult DROPPED reason

  is-accepted -> bool: return disposition == ACCEPTED
  is-replied -> bool: return disposition == REPLIED
  is-dropped -> bool: return disposition == DROPPED
