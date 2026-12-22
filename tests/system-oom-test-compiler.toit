// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// A program that uses all memory, and then asks the system process for
// something that needs memory, must get an exception
// (system-oom-input.toit). The system process used to abort the VM, which
// restarts a device.

import expect show *
import host.directory
import host.os
import host.pipe
import system

DATA-LIMIT-KB ::= 200_000

// Marked as compiler test so we get the toit.run path.
main args:
  // Other platforms don't enforce the limit.
  if system.platform != system.PLATFORM-LINUX: return

  toit-run := args[0]
  input := "tests/system-oom-input.toit"
  tmp := os.env.get "TMPDIR" or "/tmp"
  dir := directory.mkdtemp "$tmp/system-oom-"
  try:
    snapshot := "$dir/input.snapshot"
    expect-equals 0 (pipe.run-program [toit-run, "-w", snapshot, input])
    // Few malloc arenas, since glibc reserves address space for each of them.
    command := "ulimit -d $DATA-LIMIT-KB; ulimit -c 0; MALLOC_ARENA_MAX=2 exec \"\$0\" \"\$1\""
    process := pipe.fork
        --use-path
        --create-stdout
        "sh"
        ["sh", "-c", command, toit-run, snapshot]
    stdout := process.stdout.in.read-all.to-string
    exit-value := process.wait
    expect (stdout.contains "MEMORY USED UP")
    expect-null (pipe.exit-signal exit-value)
    expect-equals 0 (pipe.exit-code exit-value)
    expect (stdout.contains "SYSTEM SURVIVED")
  finally:
    directory.rmdir --recursive dir
