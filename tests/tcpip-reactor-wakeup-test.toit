// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import net.tcpip.reactor-wakeup show ReactorWakeup_

main:
  with-timeout --ms=20_000:
    test-signal
    test-deadline
    test-moving-deadlines
    test-earlier-deadline-while-waiting
    test-close
  print "OK"

with-wakeup [block]:
  wakeup := ReactorWakeup_
  try:
    block.call wakeup
  finally:
    wakeup.close

wait wakeup/ReactorWakeup_ --ms/int -> int:
  start := Time.monotonic-us
  wakeup.wait --deadline=(start + ms * 1_000)
  return (Time.monotonic-us - start) / 1_000

/** A signal before the wait isn't lost, and counts once. */
test-signal:
  with-wakeup: | wakeup/ReactorWakeup_ |
    wakeup.signal
    wakeup.signal_
    expect (wait wakeup --ms=5_000) < 2_000
    expect (wait wakeup --ms=50) >= 50
    // Without a deadline, only a signal wakes the reactor.
    task:: wakeup.signal_
    wakeup.wait --deadline=null

test-deadline:
  with-wakeup: | wakeup/ReactorWakeup_ |
    3.repeat: expect (wait wakeup --ms=30) >= 30
    // A deadline in the past.
    expect (wait wakeup --ms=-10) < 2_000

/** The deadline moves away with every signal. The timer isn't changed. */
test-moving-deadlines:
  with-wakeup: | wakeup/ReactorWakeup_ |
    start := Time.monotonic-us
    alarm/int? := null
    20.repeat:
      wakeup.signal
      wakeup.wait --deadline=(start + 100_000 + it * 10_000)
      if alarm: expect-equals alarm wakeup.alarm_
      alarm = wakeup.alarm_
    // The timer wakes the reactor at most once before the deadline.
    deadline := Time.monotonic-us + 200_000
    waits := 0
    while Time.monotonic-us < deadline:
      wakeup.wait --deadline=deadline
      waits++
    expect waits <= 2

/** A command of another task sets an earlier deadline. */
test-earlier-deadline-while-waiting:
  with-wakeup: | wakeup/ReactorWakeup_ |
    task::
      wakeup.arm_ (Time.monotonic-us + 20_000)
    expect (wait wakeup --ms=10_000) < 5_000

/** The reactor might wait once more after another task has closed it. */
test-close:
  wakeup := ReactorWakeup_
  wakeup.close
  expect (wait wakeup --ms=5_000) < 2_000
