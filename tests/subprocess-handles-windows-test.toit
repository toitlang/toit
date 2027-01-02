// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.pipe
import system

SUBPROCESSES ::= 150

/** Tests that finished subprocesses don't use any handles or threads. */
main:
  if system.platform != system.PLATFORM-WINDOWS: return

  start-subprocess
  before := count-handles-and-threads
  SUBPROCESSES.repeat: start-subprocess
  after := count-handles-and-threads
  print "Handles and threads: $before -> $after"
  expect after[0] - before[0] < SUBPROCESSES / 3
  // Each thread can wait for about 60 subprocesses.
  expect after[1] - before[1] < 2

start-subprocess:
  expect-equals 0 (pipe.run-program "cmd" "/c" "exit" "0")

/** Asks PowerShell for the numbers of its parent, which is this process. */
count-handles-and-threads -> List:
  output := pipe.backticks "powershell" "-NoProfile" "-Command" """
      \$filter = 'ProcessId=' + \$PID;
      \$parent = (Get-CimInstance Win32_Process -Filter \$filter).ParentProcessId;
      \$process = Get-Process -Id \$parent;
      Write-Output ('{0} {1}' -f \$process.HandleCount, \$process.Threads.Count)"""
  return (output.trim.split " ").map: int.parse it
