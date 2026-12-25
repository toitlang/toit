// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Two processes run out of native memory at the same time, and need the garbage
// of an idle process (gc-concurrent-cross-process-input.toit). Only one of them
// can collect the idle process. The other one used to give up before that
// collection was done.

import expect show *
import host.directory
import host.os
import host.pipe
import system

// Fits the two byte arrays that the input needs, but not the garbage and
// one of them.
DATA-LIMIT-KB ::= 420_000

// Marked as compiler test so we get the toit.run path.
main args:
  // Other platforms don't enforce the limit.
  if system.platform != system.PLATFORM-LINUX: return

  toit-run := args[0]
  input := "tests/gc-concurrent-cross-process-input.toit"
  tmp := os.env.get "TMPDIR" or "/tmp"
  dir := directory.mkdtemp "$tmp/gc-concurrent-cross-process-"
  try:
    snapshot := "$dir/input.snapshot"
    expect-equals 0 (pipe.run-program [toit-run, "-w", snapshot, input])
    // Few malloc arenas and small stacks, since they count for the limit, too.
    command := "ulimit -d $DATA-LIMIT-KB; ulimit -s 1024; ulimit -c 0; MALLOC_ARENA_MAX=2 exec \"\$0\" \"\$1\""
    process := pipe.fork
        --use-path
        --create-stdout
        "sh"
        ["sh", "-c", command, toit-run, snapshot]
    stdout := process.stdout.in.read-all.to-string
    exit-value := process.wait
    expect-null (pipe.exit-signal exit-value)
    expect-equals 0 (pipe.exit-code exit-value)
    // Two processes in each of the five rounds.
    expect-equals 10 ((stdout.split "ALLOCATED").size - 1)
  finally:
    directory.rmdir --recursive dir
