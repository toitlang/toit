// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Two processes that run out of native memory at the same time must not
// collect the same idle process at the same time
// (gc-concurrent-malloc-failure-input.toit). Both threads used to pick the
// suspended targets of the other one, which crashed the VM.
//
// The input runs with a limit on the native memory, so that malloc fails. The
// race doesn't show in every run, so the input is compiled once and its
// snapshot is run repeatedly.

import expect show *
import host.directory
import host.os
import host.pipe
import system

RUNS ::= 4

// Fits the two byte arrays of the input, but no copy of them.
DATA-LIMIT-KB ::= 850_000

// Marked as compiler test so we get the toit.run path.
main args:
  // Other platforms don't enforce the limit.
  if system.platform != system.PLATFORM-LINUX: return

  toit-run := args[0]
  input := "tests/gc-concurrent-malloc-failure-input.toit"
  tmp := os.env.get "TMPDIR" or "/tmp"
  dir := directory.mkdtemp "$tmp/gc-concurrent-malloc-failure-"
  try:
    snapshot := "$dir/input.snapshot"
    expect-equals 0 (pipe.run-program [toit-run, "-w", snapshot, input])
    // Few malloc arenas, since glibc reserves address space for each of them.
    command := "ulimit -d $DATA-LIMIT-KB; ulimit -c 0; MALLOC_ARENA_MAX=2 exec \"\$0\" \"\$1\""
    RUNS.repeat:
      process := pipe.fork
          --use-path
          --create-stdout
          "sh"
          ["sh", "-c", command, toit-run, snapshot]
      stdout := process.stdout.in.read-all.to-string
      exit-value := process.wait
      expect-null (pipe.exit-signal exit-value)
      expect-equals 0 (pipe.exit-code exit-value)
      expect (stdout.contains "HOG DONE")
  finally:
    directory.rmdir --recursive dir
