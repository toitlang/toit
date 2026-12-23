// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The VM hands sockets that are opened or closed to a thread that waits for
// their events. When the programs were faster than this thread, the pipe
// between them filled up, and the VM aborted.

import expect show *
import host.pipe
import system

// The pipe has space for 8192 sockets.
DESCRIPTORS ::= 20_000
NO-DESCRIPTORS ::= 99

// Marked as compiler test so we get the toit.run path.
main args:
  if system.platform != system.PLATFORM-LINUX: return

  toit-run := args[0]
  input := "tests/socket-churn-input.toit"
  // The usual limit for open files is too low to fill the pipe.
  command := "ulimit -n $DESCRIPTORS || exit $NO-DESCRIPTORS; ulimit -c 0; exec \"\$0\" \"\$1\""
  exit-value := pipe.run-program ["sh", "-c", command, toit-run, input]
  if (pipe.exit-code exit-value) == NO-DESCRIPTORS: return
  expect-null (pipe.exit-signal exit-value)
  expect-equals 0 (pipe.exit-code exit-value)
