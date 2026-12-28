// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Coalesces reactor notifications without losing a signal sent before a wait.

Almost every segment moves the deadline of its connection further away. The
  timer keeps running until the earliest time that was requested since it
  fired, instead of being changed for every segment. At worst, the reactor
  wakes up once too early, and then sleeps until the current deadline.
*/
monitor ReactorWakeup_:
  pending_/bool := false
  timer_/Timer_ := Timer_
  // When the timer fires, or null if it is not armed.
  alarm_/int? := null

  constructor:
    timer_.set-target this

  /** Signals pending work. Safe to call from any task. */
  signal -> none:
    signal_

  /**
  Variant of $signal that neither takes the lock nor yields, for callers that
    process messages. The woken task runs when the current task suspends.
  */
  signal_ -> none:
    pending_ = true
    resume_ --state-changed

  /**
  Ensures that the reactor wakes up at $deadline (monotonic microseconds) or
    earlier. Doesn't wake it now.
  */
  arm_ deadline/int -> none:
    if alarm_ and alarm_ <= deadline: return
    timer_.arm deadline
    alarm_ = deadline

  /** Waits for a notification or until $deadline (monotonic microseconds). */
  wait --deadline/int? -> none:
    if deadline: arm_ deadline
    await: pending_ or (alarm_ and Time.monotonic-us >= alarm_)
    if not pending_: alarm_ = null
    pending_ = false

  /** Releases the timer. If the reactor waits once more, it returns immediately. */
  close -> none:
    alarm_ = 0
    timer_.close
