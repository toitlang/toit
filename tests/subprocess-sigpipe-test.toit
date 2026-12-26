// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.pipe
import system

// The VM ignores SIGPIPE, but its subprocesses must get the default behavior.
// Otherwise programs like 'yes' complain when the reader of a pipe goes away.

main:
  if system.platform == system.PLATFORM-WINDOWS: return

  // The inner shell is killed by the signal.
  output := pipe.backticks "sh" "-c" "sh -c 'kill -PIPE \$\$; echo alive'; echo done"
  expect-equals "done\n" output

  // A failing exec is still reported.
  expect-not-null (catch: pipe.backticks "/no/such/program")
