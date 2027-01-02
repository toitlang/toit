// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor

/**
Tests that several tasks can wait with $monitor.ResourceState_.wait-until for the same
  resource.
*/
main:
  test-several-tasks
  test-dispose
  test-already-disposed

/** One event ends the wait of all tasks. */
test-several-tasks:
  with-timer: | state/monitor.ResourceState_ timer |
    happened := false
    done := monitor.Semaphore
    3.repeat:
      task::
        state.wait-until: happened
        done.up
    // The tasks are waiting.
    5.repeat: yield
    expect-equals 0 done.count
    happened = true
    fire timer
    with-timeout --ms=5_000:
      3.repeat: done.down

/** Disposing the state ends the wait of all tasks. */
test-dispose:
  with-timer: | state/monitor.ResourceState_ _ |
    done := monitor.Semaphore
    3.repeat:
      task::
        state.wait-until: false
        done.up
    5.repeat: yield
    expect-equals 0 done.count
    state.dispose
    with-timeout --ms=5_000:
      3.repeat: done.down

/** The condition isn't called if the resource is closed. */
test-already-disposed:
  with-timer: | state/monitor.ResourceState_ _ |
    state.dispose
    state.wait-until: unreachable

with-timer [block]:
  timer := Timer_
  state := monitor.ResourceState_ timer-resource-group_ timer.timer_
  try:
    block.call state timer
  finally:
    state.dispose
    timer.close

fire timer/Timer_ -> none:
  timer.arm Time.monotonic-us  // Already due, so it fires right away.
