// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.pipe
import uuid show Uuid

// Tests the containers that run programs that are combined with the system
// program: starting, stopping, uninstalling and installing them again.

main args:
  input := args[0]
  compiler := args[1]
  runner := args[2]
  system-root := args[4]
  is-native := args.size > 5 and args[5] == "--native"

  tmp-dir := directory.mkdtemp "/tmp/toit-lifecycle-test-"
  try:
    program := is-native ? "$tmp-dir/system" : "$tmp-dir/system.snapshot"
    output-arguments := is-native ? ["--native", "-o", program] : ["-w", program]
    arguments := [compiler, "--system-root", system-root, "--combine", "$input/worker/worker.toit"]
    expect-equals 0 (pipe.run-program arguments + output-arguments + ["$input/lifecycle.toit"])

    run := : | step/string |
      command := is-native ? [program, step] : [runner, program, step]
      pipe.backticks command --environment={
        "TOIT_FLASH_REGISTRY_FILE": "$tmp-dir/registry",
        "TOIT_FLASH_UUID_FILE": "$tmp-dir/uuid",
      }

    lines := ((run.call "run").trim.split "\n").map: it.trim
    lines.sort --in-place
    id := Uuid.uuid5 "test" "worker"
    expect-equals ["worker 0: 1 $id", "worker 1: 1 $id"] lines

    ["stop", "crash", "assets", "uninstall", "reinstall"].do: run.call it
  finally:
    directory.rmdir --recursive tmp-dir
