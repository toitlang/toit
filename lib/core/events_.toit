// Copyright (C) 2018 Toitware ApS. All rights reserved.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

// TODO(4228): This monitor is used internally for resource managements and
//             should not be part of the public interface.
monitor ResourceState_:
  // These are fields, and not methods, since the methods of a monitor can yield.
  // Users check that a resource is still open and must then be able to use the
  // fields without another task closing the resource in the meantime.
  // Only this class assigns them. They become null when the state is disposed, so
  // users must check again after anything that can yield.
  group := ?
  resource := ?

  constructor .group .resource:
    register-monitor-notifier_ this group resource
    add-finalizer this:: dispose

  /**
  Sets the $callback that is called with the state when the resource is
    notified.

  Notifications happen when the state changes, but also on timeouts and
    task cancelation, so the state may be unchanged.

  The callback runs in a separate task, so it is allowed to block, for
    example by logging through a log service. Callbacks for this resource
    run in order and never concurrently. Notifications that arrive while
    the callback runs lead to one more call with the accumulated state.
  */
  set-callback callback/Lambda -> none:
    callback_ = callback

  wait-for-state bits:
    return wait-for-state_ bits

  /**
  Waits until the $condition block returns true. Returns immediately if the
    resource is closed.

  Calls the $condition block whenever the state might have changed.

  Several tasks can wait at the same time. If they use $clear-state and
    $wait-for-state for the same bits instead, then one task can clear the
    state before the others have seen it.
  */
  wait-until [condition] -> none:
    await: not resource_ or condition.call

  wait:
    return wait-for-state_ 0x3fff_ffff

  clear:
    state_ = 0

  clear-state bits:
    state_ &= ~bits

  dispose:
    if resource:
      unregister-monitor-notifier_ group resource
      resource = null
      group = null
      callback_ = null
      remove-finalizer this

  /**
  Called on timeouts and when the state changes because of the call
    to $register-monitor-notifier_ in the constructor.

  Runs inline in the message processing loop, so it must not block.
  */
  notify_:
    try:
      if resource:
        bits := read-state-if-open_ group resource
        if bits == null:
          // The resource was closed in the VM before this state was disposed
          // (a notification queued before the close arrived after it). Its
          // waiters see it as disposed. Throwing here instead would end the
          // process: the message processing runs in whatever task yields.
          resource = null
        else:
          state_ |= bits
          if callback_: schedule-callback_
    finally:
      // Always call the super implementation to avoid getting
      // into a situation, where timeouts might be ignored.
      super

  schedule-callback_ -> none:
    callback-pending_ = true
    if callback-running_: return
    // Creating a task does not yield, so the new task cannot run before
    // the flag is set.
    task --name="Resource state callback" --no-background:: run-callbacks_
    callback-running_ = true

  run-callbacks_ -> none:
    try:
      while callback-pending_:
        callback-pending_ = false
        callback := callback_
        if not callback: return
        callback.call state_
    finally:
      callback-running_ = false

  wait-for-state_ bits:
    result := null
    if not resource: return 0
    await:
      result = state_ & bits
      // Check if we got some of the right bits or if the resource
      // state was forcibly disposed through [dispose].
      not resource or result != 0
    if not resource: return 0
    return result

  callback_/Lambda? := null
  callback-pending_/bool := false
  callback-running_/bool := false
  state_ := 0

read-state_ module id:
  #primitive.events.read-state

// The state of the resource $id, or null if it was closed (ALREADY_CLOSED).
read-state-if-open_ module id -> int?:
  catch --unwind=(: it != "ALREADY_CLOSED"):
    return read-state_ module id
  return null

register-monitor-notifier_ monitor/__Monitor__? module id -> none:
  #primitive.events.register-monitor-notifier

unregister-monitor-notifier_ module id -> none:
  #primitive.events.unregister-monitor-notifier
