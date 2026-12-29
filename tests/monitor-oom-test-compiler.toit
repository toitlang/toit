// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Runs monitor-oom-test.toit with the optimization levels that tests don't
  normally run with.
*/

import host.pipe
import expect show *

// Marked as compiler test so we get the toit.run path.
main args:
  toit-run := args[0]
  ["-O0", "-O2"].do: | level/string |
    output := pipe.backticks toit-run level "tests/monitor-oom-test.toit"
    // On Windows, the lines end with "\r\n".
    lines := (output.split "\n").map: it.trim
    lines.filter --in-place: it != "" and not it.starts-with "Out of memory"
    print "$level:\n  $(lines.join "\n  ")"
    expect-equals "done" lines.last
