// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file
import host.pipe
import system

/**
Tests that a deep sleep isn't lost when another process collects garbage at
  the same time.

On the host the program starts again after the deep sleep.
*/

STARTS ::= 60

// Marked as compiler test so we get the toit.run path.
main args:
  if args.size == 2 and args[0] == "SLEEP":
    sleep-deeply args[1]
    return

  toit-run := args[0]
  tmp-dir := directory.mkdtemp "/tmp/toit-deep-sleep-test-"
  try:
    starts-path := "$tmp-dir/starts"
    file.write-contents #[] --path=starts-path
    // If the VM frees the program too early, then the next start only crashes
    // reliably with a snapshot.
    snapshot := "$tmp-dir/test.snapshot"
    expect-equals 0 (pipe.run-program [toit-run, "-w", snapshot, system.program-path])
    exit-code := pipe.run-program [toit-run, snapshot, "SLEEP", starts-path]
    expect-equals 0 exit-code
    expect-equals STARTS (file.read-contents starts-path).size
  finally:
    directory.rmdir --recursive tmp-dir

sleep-deeply starts-path/string:
  // One byte for each start. Avoid file.APPEND | file.CREAT since Windows
  // maps CREAT without TRUNC to CREATE_NEW and ignores APPEND.
  starts := (file.read-contents starts-path).size + 1
  file.write-contents (ByteArray starts) --path=starts-path
  if starts == STARTS: return

  // The timers still fire when the VM shuts down.
  10.repeat: spawn:: while true: sleep (Duration --us=500)
  spawn:: while true: system.process-stats --gc
  sleep (Duration --us=(5_000 + (random 5_000)))
  __deep-sleep__ 1
  // The deep sleep was lost.
  exit 3
