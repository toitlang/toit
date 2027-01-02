// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.pipe
import system

// All writes to a pipe without a reader must fail. On Windows only the first
// one did, and the next one waited forever.

// Marked as compiler test so we get the toit.run path.
main args:
  if args.size == 1 and args[0] == "CHILD": return

  toit-run := args[0]
  process := pipe.fork
      --create-stdin
      toit-run
      [toit-run, system.program-path, "CHILD"]
  process.wait

  with-timeout --ms=10_000:
    3.repeat:
      error := catch: process.stdin.out.write "foo"
      expect-equals "Broken pipe" error
  process.stdin.close
