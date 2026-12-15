// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .reactor-wakeup show ReactorWakeup_
import .reactor-link show ReactorLink LinkEvent

/** An explicitly pumped, deterministic in-memory raw link. */
class VirtualLink extends ReactorLink:
  peer_/VirtualLink? := null
  received_ := Deque
  transmitted-count_/int := 0
  wakeup_/ReactorWakeup_? := null
  initial-event_/bool := true

  /** Attaches the sole reactor notification sink. */
  attach-wakeup wakeup/ReactorWakeup_ -> none:
    if wakeup_: throw "LINK_ALREADY_OWNED"
    wakeup_ = wakeup
    initial-event_ = true

  is-closed -> bool: return false
  next-deadline -> int?: return null

  poll-event -> LinkEvent?:
    if initial-event_:
      event := LinkEvent LinkEvent.LINK-STATE null 0 true 0 0
      initial-event_ = false
      return event
    frame := receive
    return frame ? (LinkEvent LinkEvent.FRAME frame frame.size true 0 0) : null

  /** Detaches $wakeup without disturbing a different owner's subscription. */
  detach-wakeup wakeup/ReactorWakeup_ -> none:
    if not wakeup_: return
    if not identical wakeup_ wakeup: throw "LINK_NOT_OWNED"
    wakeup_ = null

  /** Enqueues an inbound $frame and notifies the reactor, if attached. */
  enqueue frame/ByteArray -> none:
    VirtualLink.enqueue-to_ this frame

  static enqueue-to_ link/VirtualLink frame/ByteArray -> none:
    // Signal before publication: failure entering the monitor must not leave
    // a queued frame with no wakeup. The critical region prevents the reader
    // consuming the signal before the frame is published.
    critical-do --respect-deadline=false:
      if link.wakeup_: link.wakeup_.signal
      link.received_.add frame

  /** Connects this link bidirectionally to $peer. */
  connect peer/VirtualLink -> none:
    peer_ = peer
    peer.peer_ = this

  /**
  Transfers $frame to the peer queue without invoking peer code.

  The caller must not mutate $frame after this call.
  */
  transmit frame/ByteArray -> none:
    if not peer_: throw "LINK_NOT_CONNECTED"
    transmitted-count_++
    VirtualLink.enqueue-to_ peer_ frame

  /** Copies the frame to the peer; virtual links have no transmit pressure. */
  try-transmit frame/ByteArray --length/int=frame.size --generation/int?=null -> bool:
    copy := ByteArray length
    copy.replace 0 frame 0 length
    transmit copy
    return true

  /** Returns and removes the oldest received frame, or null when empty. */
  receive -> ByteArray?:
    if received_.is-empty: return null
    return received_.remove-first

  /** Returns the number of received frames waiting to be pumped. */
  pending -> int: return received_.size

  /** Returns the number of frames transmitted by this endpoint. */
  transmitted-count -> int: return transmitted-count_
