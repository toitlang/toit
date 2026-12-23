// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Runs a program (fault-injection-input.toit) many times, and lets another
// allocation fail each time. The VM must not crash or hang.
//
// Only debug builds of the VM can do that. With other builds this test does
// nothing.

import expect show *
import host.directory
import host.os
import host.pipe

// The VM collects garbage and tries again when an allocation fails, so a
// single failure must not be visible. A few failures in a row are.
SINGLE-RUNS ::= 20
REPEATED-RUNS ::= 60
REPEATED ::= 4

TIMEOUT-MS ::= 60_000
COUNTED ::= "[counted allocations: "

class Result:
  exit-value/int
  output/string
  constructor .exit-value .output:

// Marked as compiler test so we get the toit.run path.
main args:
  toit-run := args[0]
  input := "tests/fault-injection-input.toit"
  tmp := os.env.get "TMPDIR" or "/tmp"
  dir := directory.mkdtemp "$tmp/fault-injection-"
  try:
    snapshot := "$dir/input.snapshot"
    expect-equals 0 (pipe.run-program [toit-run, "-w", snapshot, input])

    // Count the allocations. None of them fails.
    result := run toit-run snapshot --at=1_000_000_000 --count=1
    expect-equals 0 (pipe.exit-code result.exit-value)
    index := result.output.index-of COUNTED
    if index < 0: return
    index += COUNTED.size
    allocations := int.parse result.output[index..(result.output.index-of "]" index)]
    expect allocations > REPEATED-RUNS

    SINGLE-RUNS.repeat:
      at := 1 + allocations * it / SINGLE-RUNS
      result = run toit-run snapshot --at=at --count=1
      if (pipe.exit-code result.exit-value) != 0: print "Failed at $at: $result.output"
      expect-equals 0 (pipe.exit-code result.exit-value)

    REPEATED-RUNS.repeat:
      at := 2 + allocations * it / REPEATED-RUNS
      result = run toit-run snapshot --at=at --count=REPEATED
      signal := pipe.exit-signal result.exit-value
      if signal: print "Failed at $at: $result.output"
      expect-null signal
  finally:
    directory.rmdir --recursive dir

run toit-run/string snapshot/string --at/int --count/int -> Result:
  process := pipe.fork
      --create-stderr
      toit-run
      [
        toit-run,
        "-Xfail_allocation_at=$at",
        "-Xfail_allocation_count=$count",
        "-Xtrace_failed_allocations",
        snapshot,
      ]
  output := ""
  exception := catch:
    with-timeout --ms=TIMEOUT-MS:
      output = process.stderr.in.read-all.to-string-non-throwing
      return Result process.wait output
  process.kill --hard
  throw "Failure $count times at $at: $exception"
