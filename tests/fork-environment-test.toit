// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.pipe
import system
import system show platform

main:
  if platform == system.PLATFORM-WINDOWS or platform == system.PLATFORM-FREERTOS: return

  test-environment
  if platform == system.PLATFORM-LINUX: test-failed-fork

/** Runs the shell $command and returns its output. */
run command/string --environment/Map?=null -> string:
  process := pipe.fork --create-stdout --environment=environment "sh" ["sh", "-c", command]
  output := process.stdout.in.read-all
  process.stdout.close
  process.wait
  return output.to-string.trim

test-environment:
  command := "echo \"\${VARIABLE-unset}\""
  expect-equals "unset" (run command)
  expect-equals "value" (run command --environment={"VARIABLE": "value"})
  expect-equals "unset" (run command --environment={"VARIABLE": null})
  // An empty variable is different from one that isn't set.
  expect-equals "" (run command --environment={"VARIABLE": ""})

  // A variable without a name is an error.
  expect-not-null (catch: run command --environment={"": "value"})

test-failed-fork:
  10.repeat:
    expect-not-null (catch: pipe.fork "/no-such-program" ["/no-such-program"])
  // The failed subprocesses must not stay around as zombies.
  expect-equals "0" (run "ps -o stat= --ppid \$PPID | grep -c Z")
