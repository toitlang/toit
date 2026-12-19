// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import host.file
import host.pipe

class CommandResult:
  code/int?
  output/string

  constructor .code .output:

run-captured arguments/List --timeout-ms/int=60_000 --output-path/string?=null -> CommandResult:
  process := pipe.fork arguments[0] arguments --create-stdout --create-stderr
  stdout/pipe.Stream := process.stdout
  stderr/pipe.Stream := process.stderr
  output := ""
  finished := false
  try:
    with-timeout --ms=timeout-ms:
      // Drain both pipes while the child is running, including on failure.
      streams := Task.group [
        :: stdout.in.read-all,
        :: stderr.in.read-all,
        :: process.wait,
      ]
      output = "$(streams[0].to-string)$(streams[1].to-string)"
      finished = true
  finally:
    stdout.close
    stderr.close
    if not finished: catch: process.kill --wait --hard-after-ms=0
  if output-path: file.write-contents --path=output-path output
  return CommandResult process.exit-code output

check-command arguments/List result/CommandResult --error/string?=null -> none:
  if error:
    if result.code != 0 and (result.output.index-of error) >= 0: return
    throw "Expected '$error' from $(arguments.join " "), got exit code $result.code:\n$result.output"
  if result.code != 0:
    throw "$(arguments.join " ") exited with code $result.code:\n$result.output"
