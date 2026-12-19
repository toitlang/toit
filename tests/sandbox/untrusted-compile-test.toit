// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The compiler's switch for sandboxed programs, `toit.compile --untrusted`
// (docs/format2-migration.md, "Trusted and untrusted compilation"):
// - at every optimization level (-O0, -O1 the default, -O2) it writes a
//   snapshot with the certificate that a launch requiring a shipped
//   certificate (as devices do) accepts, and the program runs; toit.run
//   --untrusted compiles and runs a source at -O0 too;
// - an assignment of a task field's name on a receiver of unknown type
//   compiles and verifies at every level; its store into a task raises
//   INVALID_PROGRAM;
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
    // Accepted at every level, with a certificate. (Until branch
    // compiler/untrusted-task-stores -O0 output kept the task's setter
    // `id_=` with an unchecked store the verifier rejects; -O0 was refused
    // from then until branch compiler/untrusted-o0.)
    ["-O0", "-O1", "-O2"].do: | level/string |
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

    // toit.run compiles the source itself, also at -O0.
    from-source := run-process [run, "--untrusted", "-O0", PROGRAM]
        --timeout-ms=60_000
    if from-source.exit-code != 0: print from-source.output
    expect-equals 0 from-source.exit-code
    expect (from-source.output.contains "hello from the sandbox")
    print "-O0: toit.run --untrusted compiled and ran the source"

    // An assignment of a task field's name on a receiver of unknown type
    // keeps the task's setter (at -O0 the library's own
    // RpcSynchronizer_.send keeps it in every program), which stores with
    // the checked STORE_FIELD in a sandboxed program: it compiles and
    // verifies at every level, works on other receivers, and on a task
    // raises INVALID_PROGRAM without changing the task's id.
    ["-O0", "-O1", "-O2"].do: | level/string |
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
    // its source position, at -O0 as at the default level.
    ["-O0", "-O1"].do: | level/string |
      snap-sleep := "$dir/sleep$(level).snapshot"
      sleep := run-process [compiler, level, "--untrusted", "-w", snap-sleep, SLEEP-PROGRAM]
      print sleep.output
      expect-equals 1 sleep.exit-code
      expect (sleep.output.contains "esp32.toit:")
      expect (sleep.output.contains "error: The sandbox verifier rejects 'deep-sleep'")
      expect-not (file.is-file snap-sleep)
      print "$level: deep sleep refused with its source position"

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
