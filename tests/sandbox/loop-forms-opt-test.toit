// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The loop forms of loop-forms.toit, compiled at -O1 (the default) and -O2,
// are accepted by the verifier and compute their results when run
// untrusted: the optimizer neither inlines a block into the library's loop
// nor emits a loop step anywhere else (the rule `loop_calls`: a loop step's
// target is an INVOKE_BLOCK). (-O0 is not covered: at -O0 the compiler
// emits field setters the verifier rejects, independent of loops.)

import expect show *
import .sandbox-util show *

SOURCE ::= "tests/sandbox/loop-forms.toit"

main args:
  run := args[0]
  compiler := args[1]

  with-tmp-directory: | dir |
    ["-O1", "-O2"].do: | level/string |
      snap := "$dir/loop-forms$(level).snapshot"
      compiled := run-process [compiler, level, "--untrusted", "-w", snap, SOURCE]
      expect-equals 0 compiled.exit-code
      result := run-process [run, "--untrusted", snap] --timeout-ms=60_000
      if result.exit-code != 0 or not result.output.contains "LOOP-FORMS-OK":
        print result.output
      expect-equals 0 result.exit-code
      expect (result.output.contains "LOOP-FORMS-OK")
      print "$level: accepted, LOOP-FORMS-OK"
