// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import monitor

/**
Timers wake the sleeping tasks in the order of their deadlines.

Each task takes its deadline when it starts to sleep, so the deadlines
  depend on when the tasks get to run, which on a loaded machine is late
  and in any order (the C++ VM runs on real time, the spec on a virtual
  clock). The wake order is therefore checked against the deadlines the
  tasks slept until, not against fixed names. A task whose deadline had
  passed before it could sleep doesn't sleep at all; it is left out of the
  order check (the separation of the deadlines makes that a stall of 100 ms
  between two statements).
*/
main:
  // [name, deadline, slept] in the order the tasks woke.
  woken := []
  latch := monitor.Latch
  [["slow", 300], ["fast", 100], ["medium", 200]].do: | entry |
    task::
      deadline := Time.monotonic-us + entry[1] * 1_000
      // Sleeps until exactly this deadline (sleep --ms would take its own).
      slept := Time.monotonic-us < deadline
      sleeper_.sleep-until_ deadline
      woken.add [entry[0], deadline, slept]
      if woken.size == 3: latch.set true
  latch.get
  print "woken: $woken.size"
  sleepers := woken.filter: it[2]
  in-order := true
  for i := 1; i < sleepers.size; i++:
    if sleepers[i - 1][1] > sleepers[i][1]: in-order = false
  print "in deadline order: $in-order"

  // with-timeout fires when the block takes too long.
  result := catch:
    with-timeout --ms=5:
      sleep --ms=100
  print result

  start := Time.monotonic-us
  sleep --ms=50
  elapsed := Time.monotonic-us - start
  print (elapsed >= 50_000)
