// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

main:
  test-uninstall-while-active
  test-process-end

/** The profiler can be uninstalled without stopping it first. */
test-uninstall-while-active:
  3.repeat:
    Profiler.install true
    expect-throw "ALREADY_EXISTS": Profiler.install true
    Profiler.start
    work
    Profiler.uninstall
    expect-throw "ALREADY_CLOSED": Profiler.stop
    expect-throw "ALREADY_CLOSED": Profiler.uninstall

/** A process may end while its profiler is active. */
test-process-end:
  5.repeat:
    process := spawn::
      Profiler.install true
      Profiler.start
      work
    // The priority of a process is only available while the process exists.
    with-timeout --ms=10_000:
      while (catch: process.priority) == null: sleep --ms=5

work -> int:
  sum := 0
  10_000.repeat: sum += it
  return sum
