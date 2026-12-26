// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.file
import host.pipe

import .utils

/**
Container names that can't be stored in an envelope must be rejected.
*/
main args:
  toit-exe := ToitExecutable args

  with-tmp-dir: | tmp-dir/string |
    source := "$tmp-dir/hello.toit"
    file.write-contents --path=source "main: print 499"
    snapshot := "$tmp-dir/hello.snapshot"
    toit-exe.backticks ["compile", "--snapshot", "-o", snapshot, source]
    // The content of the run-image doesn't matter for this test.
    run-image := "$tmp-dir/run-image"
    file.write-contents --path=run-image "run-image"

    envelope := "$tmp-dir/host.envelope"
    toit-exe.backticks [
      "tool", "firmware", "create", "host",
      "--envelope", envelope,
      "--run-image", run-image,
      "--word-size", "8",
    ]

    firmware := ["tool", "firmware", "-e", envelope]
    ["app/", "app ", "/", " "].do: | name/string |
      result/ForkResult := toit-exe.fork (firmware + ["container", "install", name, snapshot])
      expect-equals 1 result.exit-code
      expect ((result.stdout + result.stderr).contains "ends with '/' or a space")

    // Inside of the name these characters are fine.
    ["app", "a/b", "a b"].do: | name/string |
      toit-exe.backticks (firmware + ["container", "install", name, snapshot])
      extracted := "$tmp-dir/extracted"
      toit-exe.backticks (firmware + ["container", "extract", name, "--part=image", "-o", extracted])
      expect-equals (file.read-contents snapshot).size (file.read-contents extracted).size
