// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/** Coalesces reactor notifications without losing a signal sent before a wait. */
monitor ReactorWakeup_:
  pending_/bool := false

  /** Signals pending work. Safe to call from any task. */
  signal -> none:
    pending_ = true

  /** Waits for a notification or until $deadline (monotonic microseconds). */
  wait --deadline/int? -> none:
    if deadline and deadline <= Time.monotonic-us:
      pending_ = false
      return
    try-await --deadline=deadline: pending_
    pending_ = false
