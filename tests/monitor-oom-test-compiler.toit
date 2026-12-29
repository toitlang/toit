// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that monitors keep working when tasks run out of memory while they
  use them (see monitor-oom-input.toit).

The code that unlocks a monitor and wakes the waiting tasks makes calls. If those had
  to grow the stack while the heap was full, they failed: the monitor stayed
  locked, or the waiting tasks were never woken.

The program runs at all optimization levels, since they differ in what is a call
  and in how much stack the calls need.
*/

import host.pipe
import expect show *

// Marked as compiler test so we get the toit.run path.
main args:
  toit-run := args[0]
  ["-O0", "-O1", "-O2"].do: | level/string |
    output := pipe.backticks toit-run level "tests/monitor-oom-input.toit"
    // On Windows, the lines end with "\r\n".
    lines := (output.split "\n").map: it.trim
    lines.filter --in-place: it != "" and not it.starts-with "Out of memory"
    print "$level:\n  $(lines.join "\n  ")"
    expect-equals "done" lines.last
