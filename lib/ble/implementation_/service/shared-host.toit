// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can
// be found in the lib/LICENSE file.

import monitor
import ..central as central
import ..hci as hci
import ...transport as transport

/**
One controller shared by several provider sessions.

Central connections and peripheral sessions of the same provider run on one
  controller and one $central.Central link owner. $Host owns that controller's
  lifetime: sessions $Host.retain it before they start, set up under
  $Host.setup, and $Host.release it when done; the last release closes the
  controller. The provider supplies the transport, the early security policy
  and the link owner through $Factory. Used by `central-provider` and
  `gatt-provider`.
*/

/** Supplies one shared controller and its provider-owned early security policy. */
interface Factory:
  open-transport -> transport.Transport
  controller-ready_ radio/transport.Transport controller/hci.Controller info/hci.Capabilities -> none
  create-shared-host_ controller/hci.Controller info/hci.Capabilities receive-limit/int -> central.Central

/**
Owns one controller lifetime for reserved sessions, independently of their role.

The provider enforces admission bounds before calling $retain. Each session must
  stop its protocol tasks and finish link cleanup before calling $release, once.
  Its setup block must have returned before release. Only the final release
  closes and joins the controller. This class neither admits clients nor stores
  packet queues or application callbacks.
*/
class Host:
  factory_/Factory
  receive-acl-packets_/int
  idle-grace_/Duration?
  setup_/monitor.Mutex ::= monitor.Mutex
  transport_/transport.Transport? := null
  controller_/hci.Controller? := null
  host_/central.Central? := null
  info_/hci.Capabilities? := null
  references_/int := 0
  idle-generation_/int := 0
  idle-timer_/Task? := null
  closed-latch_/monitor.Latch ::= monitor.Latch
  released/bool := false
  closing_/bool := false
  error_ := null
  cleanup-error_ := null

  constructor .factory_ --receive-acl-packets/int=0 --idle-grace/Duration?=null:
    if idle-grace and idle-grace.in-us < 0: throw "INVALID_ARGUMENT"
    receive-acl-packets_ = receive-acl-packets
    idle-grace_ = idle-grace

  /** Reserves a session before its worker starts. */
  retain -> none:
    if released or closing_ or has-failed_:
      throw "GATT_SERVICE_BUSY"
    idle-generation_++
    if idle-timer_:
      idle-timer_.cancel
      idle-timer_ = null
    references_++

  /**
  Whether the controller can't be used anymore.

  It also fails without any call, for example with a hardware error or when a
    command isn't answered.
  */
  has-failed_ -> bool:
    if error_ or cleanup-error_: return true
    if controller_ and controller_.close-error: return true
    return host_ != null and host_.is-closed

  /**
  Initializes once and serializes session establishment using a scoped block.

  Established links continue exchanging traffic while another session sets up.
    The caller supplies its setup deadline, including waiting for this mutex.
  */
  setup [block] -> none:
    setup_.do:
      if error_: throw error_
      if references_ == 0 or closing_ or released: throw "GATT_SERVICE_BUSY"
      if controller_ and controller_.close-error: throw "GATT_SHARED_HOST_FAILED"
      if not host_:
        initialized := false
        try:
          error_ = catch:
            // Keep ownership of whatever opened if a later step fails.
            transport_ = factory_.open-transport
            controller_ = hci.Controller transport_
            info_ = hci.initialize controller_ --receive-acl-packets=receive-acl-packets_
            factory_.controller-ready_ transport_ controller_ info_
            host_ = factory_.create-shared-host_ controller_ info_ 517
          if error_: throw error_
          initialized = true
        finally:
          if not initialized:
            critical-do --no-respect-deadline:
              // Cancellation bypasses catch. Poison initialization before
              // another waiter can open a second transport over this lifetime.
              if not error_: error_ = "GATT_SHARED_HOST_FAILED"
              close-owner_
      block.call host_ info_

  /** Fails all sessions when shared state or cleanup becomes uncertain. */
  fail -> none:
    critical-do --no-respect-deadline:
      idle-generation_++
      if idle-timer_:
        idle-timer_.cancel
        idle-timer_ = null
      error_ = "GATT_SHARED_HOST_FAILED"
      close-owner_

  close-owner_ -> none:
    error := catch:
      if host_: host_.close
      else if controller_: controller_.close
      else if transport_: transport_.close
    cleanup-error_ = cleanup-error_ or error

  /** Releases one cleaned-up session and joins the last controller lifetime. */
  release -> none:
    if references_ == 0: throw "GATT_SHARED_HOST_NOT_RETAINED"
    references_--
    if references_ != 0: return
    if idle-grace_ and idle-grace_.in-us > 0 and host_ and not has-failed_:
      generation := ++idle-generation_
      idle-timer_ = task --background::
        sleep idle-grace_
        if references_ == 0 and idle-generation_ == generation and not closing_ and not released:
          idle-timer_ = null
          catch: close-now_
      return
    close-now_

  /**
  Immediately closes an unreferenced host that failed in its idle grace window.

  Otherwise the next session couldn't start until the end of the window.
  */
  flush-failed -> none:
    if not closing_ and has-failed_: flush-idle

  /** Immediately closes an unreferenced host waiting in its idle grace window. */
  flush-idle -> none:
    if closing_:
      closed-latch_.get
      return
    if references_ != 0 or released: return
    idle-generation_++
    if idle-timer_:
      idle-timer_.cancel
      idle-timer_ = null
    close-now_

  /** Waits for an in-progress idle teardown before opening a replacement host. */
  wait-idle-closed -> none:
    if closing_ and references_ == 0: closed-latch_.get

  close-now_ -> none:
    if closing_:
      closed-latch_.get
      return
    closing_ = true
    critical-do --no-respect-deadline:
      try:
        close-owner_
        error := catch:
          if host_: host_.wait-closed
          else if controller_: controller_.wait-closed
        cleanup-error_ = cleanup-error_ or error or (controller_ and controller_.close-error)
        // Joining workers does not establish that a failed transport close
        // released controller ownership. Keep this lifetime quarantined.
        if cleanup-error_: throw cleanup-error_
        released = true
      finally:
        if not closed-latch_.has-value: closed-latch_.set true
