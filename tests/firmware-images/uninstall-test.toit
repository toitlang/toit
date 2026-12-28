// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.pipe

// Tests that the container images that are part of the firmware can be
// uninstalled and installed again. Each step runs the system program in
// 'input/uninstall.toit' again, like a device that restarts.

main args:
  input := args[0]
  compiler := args[1]
  runner := args[2]

  tmp-dir := directory.mkdtemp "/tmp/toit-uninstall-test-"
  try:
    system := "$tmp-dir/system.snapshot"
    expect-equals 0 (pipe.run-program [compiler, "-w", system, "$input/uninstall.toit"])
    [
      "uninstall", "reinstall", "reinstall-changed", "check-changed", "check-default", "unknown", "check-default",
    ].do: | step/string |
      // The system program doesn't use the application, so it can be any snapshot.
      exit-code := pipe.run-program [runner, "-b", system, system, step] --environment={
        "TOIT_FLASH_REGISTRY_FILE": "$tmp-dir/registry",
        "TOIT_FLASH_UUID_FILE": "$tmp-dir/uuid",
      }
      expect-equals 0 exit-code
  finally:
    directory.rmdir --recursive tmp-dir
