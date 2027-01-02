// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.pipe
import system

// A program must exit when its processes are done, even if it has started
// subprocesses that are still running.

SUBPROCESS-SECONDS ::= 30

// Marked as compiler test so we get the toit.run path.
main args:
  if system.platform == system.PLATFORM-WINDOWS: return

  if args[0] == "WAITED" or args[0] == "NOT-WAITED":
    // The subprocess must not keep the output of the test open.
    process := pipe.fork "sh" ["sh", "-c", "exec sleep $SUBPROCESS-SECONDS > /dev/null 2>&1"]
    if args[0] == "WAITED":
      catch: with-timeout --ms=100: process.wait
    return

  toit-run := args[0]
  ["WAITED", "NOT-WAITED"].do: | mode/string |
    5.repeat:
      duration := Duration.of:
        exit-code := pipe.run-program [toit-run, system.program-path, mode]
        expect-equals 0 exit-code
      expect duration < (Duration --s=SUBPROCESS-SECONDS - 5)
