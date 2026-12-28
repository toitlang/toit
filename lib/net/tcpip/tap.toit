// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import monitor show ResourceState_

import .reactor-link show ReactorLink LinkEvent
import .reactor-wakeup show ReactorWakeup_

// Keep in sync with the native TAP resource states.
TAP-READ_ ::= 1 << 0
TAP-WRITE_ ::= 1 << 1
TAP-CLOSE_ ::= 1 << 2
TAP-ERROR_ ::= 1 << 3

/**
A Linux TAP device exposed as an Ethernet frame link.

Useful for running the stack against the host's own network stack:

```
sudo ip tuntap add dev toit0 mode tap user $USER
sudo ip addr add 10.0.0.1/24 dev toit0
sudo ip link set toit0 up
```
*/
class TapLink extends ReactorLink:
  resource_/ByteArray? := null
  state_/ResourceState_? := null
  wakeup_/ReactorWakeup_? := null
  name/string
  mtu/int
  frame-capacity/int
  initial-event_/bool := false

  constructor interface-name/string --.frame-capacity=1600:
    group := tap-resource-group_
    opened := tap-open_ group interface-name
    resource_ = opened[0]
    name = opened[1]
    mtu = opened[2]
    state_ = ResourceState_ group opened[0]
    add-finalizer this:: close

  is-closed -> bool: return resource_ == null
  next-deadline -> int?: return null

  close -> none:
    resource := resource_
    state := state_
    if not resource or not state: return
    critical-do:
      resource_ = null
      state_ = null
      remove-finalizer this
      if wakeup_: wakeup_.signal
      wakeup_ = null
      state.dispose
      tap-close_ tap-resource-group_ resource

  attach-wakeup wakeup/ReactorWakeup_ -> none:
    state := state_
    if not state: throw "LINK_CLOSED"
    if wakeup_: throw "LINK_ALREADY_OWNED"
    wakeup_ = wakeup
    initial-event_ = true
    state.set-callback --inline:: wakeup.signal_

  detach-wakeup wakeup/ReactorWakeup_ -> none:
    if not wakeup_ or not identical wakeup_ wakeup: return
    wakeup_ = null
    state := state_
    if state: state.set-callback --inline:: null

  poll-event -> LinkEvent?:
    resource := resource_
    state := state_
    if not resource or not state: return null
    if initial-event_:
      initial-event_ = false
      return LinkEvent LinkEvent.LINK-STATE null 0 true 0 0
    state.clear-state TAP-READ_
    frame := tap-read_ resource frame-capacity
    if frame is ByteArray: return LinkEvent LinkEvent.FRAME frame frame.size true 0 0
    return null

  try-transmit frame/ByteArray --length/int=frame.size --generation/int?=null -> bool:
    resource := resource_
    if not resource: throw "LINK_CLOSED"
    written := tap-write_ resource frame 0 length
    return written == length

tap-resource-group_ ::= tap-init_

tap-init_:
  #primitive.tap.init

tap-open_ group name:
  #primitive.tap.open

tap-close_ group resource:
  #primitive.tap.close

// Returns a ByteArray, -1 when nothing is pending, or null at end of file.
tap-read_ resource capacity:
  #primitive.tap.read

tap-write_ resource data from to -> int:
  #primitive.tap.write
