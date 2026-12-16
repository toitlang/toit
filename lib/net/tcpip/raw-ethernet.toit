// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import monitor show ResourceState_

import .reactor-link show ReactorLink LinkEvent
import .reactor-wakeup show ReactorWakeup_

// Keep in sync with the native receive and link notification bit.
RAW-ETHERNET-READY_ ::= 1 << 0

/** An ESP32 Ethernet driver exposed as a raw Ethernet frame link. */
class RawEthernetLink extends ReactorLink:
  resource_/ByteArray? := null
  state_/ResourceState_? := null
  wakeup_/ReactorWakeup_? := null
  observed-generation_/int := -1
  connected_/bool := false
  frame-event_/LinkEvent ::= LinkEvent LinkEvent.FRAME null 0 true 0 0
  mac_/ByteArray := #[]
  mtu_/int := 0

  /** Starts the OpenETH Ethernet driver. */
  constructor.openeth:
    group := raw-ethernet-resource-group_
    opened := raw-ethernet-open_ group
    try:
      resource_ = opened[0]
      mac_ = opened[1]
      mtu_ = opened[2]
      state_ = ResourceState_ group opened[0]
      add-finalizer this:: close
    finally: | is-exception _ |
      if is-exception:
        critical-do --respect-deadline=false:
          if state_: close
          else: raw-ethernet-close_ group opened[0]

  /** The six-byte MAC address of the interface. */
  mac -> ByteArray: return mac_

  /** The IP payload MTU. */
  mtu -> int: return mtu_

  is-closed -> bool: return resource_ == null
  next-deadline -> int?: return null

  /** Closes the Ethernet driver and wakes its owner. */
  close -> none:
    resource := resource_
    state := state_
    if not resource or not state: return
    critical-do --respect-deadline=false:
      resource_ = null
      state_ = null
      remove-finalizer this
      if wakeup_: wakeup_.signal
      wakeup_ = null
      try:
        state.dispose
      finally:
        raw-ethernet-close_ raw-ethernet-resource-group_ resource

  attach-wakeup wakeup/ReactorWakeup_ -> none:
    state := state_
    if not state: throw "LINK_CLOSED"
    if wakeup_: throw "LINK_ALREADY_OWNED"
    wakeup_ = wakeup
    observed-generation_ = -1
    state.set-callback:: wakeup.signal

  detach-wakeup wakeup/ReactorWakeup_ -> none:
    if not wakeup_ or not identical wakeup_ wakeup: return
    wakeup_ = null
    state := state_
    if state: state.set-callback:: null

  poll-event -> LinkEvent?:
    resource := resource_
    state := state_
    if not resource or not state: return null
    // Both receive and link transitions signal the same bit. Check for
    // transitions before reading, even while draining a queued batch.
    if observed-generation_ < 0 or (state.state & RAW-ETHERNET-READY_) != 0:
      state.clear-state RAW-ETHERNET-READY_
      status := raw-ethernet-status_ resource
      generation := status >> 1
      if generation != observed-generation_:
        connected := (status & 1) != 0
        if observed-generation_ >= 0 and connected_ and connected:
          // A disconnect and reconnect were coalesced. End the old link
          // before polling again for the current topology.
          previous-generation := observed-generation_
          observed-generation_ = -1
          connected_ = false
          return LinkEvent LinkEvent.LINK-STATE null 0 false previous-generation 0
        observed-generation_ = generation
        connected_ = connected
        return LinkEvent LinkEvent.LINK-STATE null 0 connected_ generation 0

    if not connected_: return null
    frame := raw-ethernet-read_ resource observed-generation_
    if not frame: return null
    event := frame-event_
    event.frame = frame
    event.length = frame.size
    event.generation = observed-generation_
    return event

  release-frame -> none:
    resource := resource_
    if resource: raw-ethernet-release_ resource

  try-transmit frame/ByteArray --length/int=frame.size --generation/int?=null -> bool:
    resource := resource_
    if not resource: throw "LINK_CLOSED"
    if generation == null: generation = observed-generation_
    return raw-ethernet-write_ resource frame 0 length generation

raw-ethernet-resource-group_ ::= raw-ethernet-init_

raw-ethernet-init_:
  #primitive.raw-ethernet.init

raw-ethernet-open_ group:
  #primitive.raw-ethernet.open

raw-ethernet-close_ group resource -> none:
  #primitive.raw-ethernet.close

raw-ethernet-status_ resource -> int:
  #primitive.raw-ethernet.status

raw-ethernet-read_ resource generation/int -> ByteArray?:
  #primitive.raw-ethernet.read

raw-ethernet-release_ resource -> none:
  #primitive.raw-ethernet.release

raw-ethernet-write_ resource frame/ByteArray from/int to/int generation/int -> bool:
  #primitive.raw-ethernet.write
