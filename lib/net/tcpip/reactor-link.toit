// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .reactor-wakeup show ReactorWakeup_

/** A nonblocking, exclusively owned Ethernet link for the socket reactor. */
abstract class ReactorLink:
  /** Attaches the sole owner; its first poll must report the current topology. */
  abstract attach-wakeup wakeup/ReactorWakeup_ -> none
  /** Releases the notification subscription without closing the link. */
  abstract detach-wakeup wakeup/ReactorWakeup_ -> none
  /** Reports explicit closure, which is terminal for the socket owner. */
  abstract is-closed -> bool
  /** Reports the next absolute link-maintenance deadline, if any. */
  abstract next-deadline -> int?
  /**
  Returns one available event without waiting, servicing due maintenance.

  Frame data belongs to the link. The caller must handle it synchronously
    and call $release-frame before polling again.
  */
  abstract poll-event -> LinkEvent?
  /** Releases a frame after handling, including on failure. */
  release-frame -> none:
  /**
  Transmits the first $length bytes of $frame if the link's topology matches
    $generation. The buffer may be reused by the caller afterwards.
  */
  abstract try-transmit frame/ByteArray --length/int=frame.size --generation/int?=null -> bool

  /**
  Notifies the link that its owner has committed a usable IPv4 configuration.

  The owner calls this only while logically connected, before dispatching
    output. Calls may repeat within $generation; implementations must make
    repeated notifications inexpensive and reject obsolete generations at
    the driver boundary. The default implementation does nothing.
  */
  ipv4-ready --generation/int -> none:


/** A frame or authoritative topology snapshot from a reactor link. */
class LinkEvent:
  static FRAME ::= 0
  static LINK-STATE ::= 1

  kind/int
  frame/ByteArray? := ?
  /** Number of valid bytes in $frame until the caller releases it. */
  length/int := ?
  connected/bool := ?
  generation/int := ?
  disconnect-reason/int

  constructor .kind .frame .length .connected .generation .disconnect-reason:
