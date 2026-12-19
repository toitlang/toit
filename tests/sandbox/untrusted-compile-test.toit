// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The compiler's switch for sandboxed programs, `toit.compile --untrusted`
// (docs/format2-migration.md, "Trusted and untrusted compilation"):
// - at -O1 (the default) and -O2 it writes a snapshot with the certificate
//   that a launch requiring a shipped certificate (as devices do) accepts;
// - it refuses -O0 (decision of 2026-12-19);
// - an assignment of a task field's name on a receiver of unknown type
//   compiles and verifies; its store into a task raises INVALID_PROGRAM;
// - it refuses a program the sandbox verifier rejects, as a compile error
//   that names the source, and writes no snapshot (the verifier's check
//   after the compilation): a library function the sandbox doesn't allow
//   (deep sleep) and a trusted snapshot given as input.

import expect show *
import host.file
import .sandbox-util show *

PROGRAM ::= "tests/sandbox/cli/print-main.toit"
SETTER-PROGRAM ::= "tests/sandbox/dynamic-id-setter.toit"
SLEEP-PROGRAM ::= "tests/sandbox/cli/deep-sleep-main.toit"

main args:
  run := args[0]
  compiler := args[1]

  with-tmp-directory: | dir |
    // Accepted at -O1 and -O2, with a certificate.
    ["-O1", "-O2"].do: | level/string |
      snap := "$dir/print$(level).snapshot"
      compiled := run-process [compiler, level, "--untrusted", "-w", snap, PROGRAM]
      if compiled.exit-code != 0: print compiled.output
      expect-equals 0 compiled.exit-code
      result := run-process [run, "--untrusted", snap]
          --timeout-ms=60_000
          --environment={"TOIT_REQUIRE_CERTIFICATE": "1"}
      if result.exit-code != 0: print result.output
      expect-equals 0 result.exit-code
      expect (result.output.contains "hello from the sandbox")
      print "$level: compiled, certified, accepted"

    // -O0 is refused, by toit.compile and by toit.run (which compiles
    // the source itself).
    snap0 := "$dir/print-O0.snapshot"
    refused := run-process [compiler, "-O0", "--untrusted", "-w", snap0, PROGRAM]
    print refused.output
    expect-equals 1 refused.exit-code
    expect (refused.output.contains "need optimization level 1 or 2")
    expect-not (file.is-file snap0)
    refused = run-process [run, "--untrusted", "-O0", PROGRAM]
    expect-equals 1 refused.exit-code
    expect (refused.output.contains "need optimization level 1 or 2")
    print "-O0: refused"

    // An assignment of a task field's name on a receiver of unknown type
    // keeps the task's setter, which stores with the checked STORE_FIELD in
    // a sandboxed program: it compiles and verifies at -O1 and -O2, works
    // on other receivers, and on a task raises INVALID_PROGRAM without
    // changing the task's id.
    ["-O1", "-O2"].do: | level/string |
      snap-setter := "$dir/setter$(level).snapshot"
      setter := run-process [compiler, level, "--untrusted", "-w", snap-setter, SETTER-PROGRAM]
      if setter.exit-code != 0: print setter.output
      expect-equals 0 setter.exit-code
      result := run-process [run, "--untrusted", snap-setter]
          --timeout-ms=60_000
          --environment={"TOIT_REQUIRE_CERTIFICATE": "1"}
      print result.output
      expect-equals 0 result.exit-code
      expect (result.output.contains "counter: 3")
      expect (result.output.contains "task store: INVALID_PROGRAM")
      expect (result.output.contains "task id unchanged: true")
      print "$level: dynamic task-field setter accepted, its store into a task refused"

    // A library function the sandbox doesn't allow (deep sleep, HALT 2):
    // the verifier's check after the compilation names the function and
    // its source position.
    snap-sleep := "$dir/sleep.snapshot"
    sleep := run-process [compiler, "--untrusted", "-w", snap-sleep, SLEEP-PROGRAM]
    print sleep.output
    expect-equals 1 sleep.exit-code
    expect (sleep.output.contains "esp32.toit:")
    expect (sleep.output.contains "error: The sandbox verifier rejects 'deep-sleep'")
    expect-not (file.is-file snap-sleep)
    print "deep sleep: refused with its source position"

    // A trusted snapshot as input: the verifier's check after the
    // compilation rejects it, names the method and points to the switch.
    trusted := "$dir/trusted.snapshot"
    compiled := run-process [compiler, "-w", trusted, PROGRAM]
        --environment={"TOIT_V2_UNCHECKED": "1"}
    expect-equals 0 compiled.exit-code
    resnap := "$dir/resnap.snapshot"
    rejected := run-process [compiler, "--untrusted", "-w", resnap, trusted]
    print rejected.output
    expect-equals 1 rejected.exit-code
    expect (rejected.output.contains "error: The sandbox verifier rejects '")
    expect (rejected.output.contains "compile its source with --untrusted")
    expect-not (file.is-file resnap)
    print "trusted snapshot: refused"
