// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import .ip-address show IpAddress

/** A snapshot of local connectivity. It makes no claim about Internet reachability. */
class Connectivity:
  /** Whether the interface's link is up. */
  link-up/bool ::= ?
  address-bytes_/ByteArray? ::= ?

  constructor.internal_ .link-up address/ByteArray?:
    address-bytes_ = address and address.copy

  /**
  The preferred local IP address, or null while unconfigured.

  A static address can remain configured while the link is down.
  */
  address -> IpAddress?:
    return address-bytes_ and (IpAddress address-bytes_.copy)

  /** Whether the link is up and a local address is configured. */
  is-connected -> bool: return link-up and address-bytes_ != null

// A provider can register one observer per network handle without taking
// over the application's own callback on a directly used interface.
interface ConnectivitySource_:
  add-connectivity-listener_ listener/ConnectivityListener_ -> none
  remove-connectivity-listener_ listener/ConnectivityListener_ -> none

// Never invoke application code inside the reactor lock or the system
// message handler. Bound a slow listener to one task and one pending update.
class ConnectivityListener_:
  callback_/Lambda? := ?
  last_/Connectivity? := null
  pending_/bool := false
  running_/bool := false

  constructor .callback_:

  is-cancelled -> bool: return callback_ == null

  cancel -> none:
    callback_ = null
    pending_ = false

  update up/bool address/ByteArray? -> none:
    if not callback_: return
    if last_ and last_.link-up == up and last_.address-bytes_ == address: return
    last_ = Connectivity.internal_ up address
    pending_ = true
    if running_: return
    running_ = true
    try:
      task --background:: run_
    finally: | failed _ |
      // Without memory for the task, the next update must try again.
      if failed:
        running_ = false
        last_ = null

  run_ -> none:
    try:
      while pending_:
        pending_ = false
        catch --trace: callback_.call last_
    finally:
      running_ = false
