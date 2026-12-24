// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.file

import .utils

/**
Mistakes of the user must give an error message, and not an exception with an
  internal stack trace.
*/
main args:
  toit-exe := ToitExecutable args

  with-tmp-dir: | tmp-dir/string |
    source := "$tmp-dir/hello.toit"
    file.write-contents --path=source "main: print 499"
    snapshot := "$tmp-dir/hello.snapshot"
    toit-exe.backticks ["compile", "--snapshot", "-o", snapshot, source]
    stripped := "$tmp-dir/stripped.snapshot"
    toit-exe.backticks ["compile", "--snapshot", "--strip", "-o", stripped, source]
    garbage := "$tmp-dir/garbage"
    file.write-contents --path=garbage "This is not a snapshot, envelope, or config."
    missing := "$tmp-dir/missing"
    out := "$tmp-dir/out"

    // The content of the executable doesn't matter for this test.
    envelope := "$tmp-dir/host.envelope"
    toit-exe.backticks [
      "tool", "firmware", "create", "host",
      "--envelope", envelope,
      "--run-image", garbage,
      "--word-size", "8",
    ]

    expect-error := : | text/string arguments/List |
      result/ForkResult := toit-exe.fork (["tool"] + arguments)
      output := result.stdout + result.stderr
      if result.exit-code != 1 or not output.contains text or output.contains "EXCEPTION":
        throw "Expected '$text' for $arguments, but got exit code $result.exit-code and:\n$output"

    firmware := ["firmware", "-e", envelope]
    expect-error.call "compiled with '--strip'"
        firmware + ["container", "install", "app", stripped]
    expect-error.call "Not a valid envelope" ["firmware", "-e", garbage, "show"]
    expect-error.call "Not a valid UUID"
        firmware + ["property", "set", "uuid", "foo"]
    expect-error.call "cannot start with \$"
        firmware + ["property", "set", "\$foo", "bar"]
    expect-error.call "cannot be changed"
        firmware + ["property", "set", "sdk-version", "v1.0.0"]
    expect-error.call "neither valid JSON nor valid UBJSON"
        firmware + ["extract", "-o", out, "--format=tar", "--config", garbage]
    expect-error.call "not supported for host envelopes"
        firmware + ["extract", "-o", out, "--format=image"]

    to-image := ["snapshot-to-image", "-m32", "--format=binary", "-o", out]
    expect-error.call "compiled with '--strip'" (to-image + [stripped])
    expect-error.call "Not a snapshot" (to-image + [garbage])
    expect-error.call "Failed to open" (to-image + [missing])
    expect-error.call "Failed to open" (to-image + ["--assets", missing, snapshot])

    // Incomplete snapshots, for example after an aborted copy.
    content := file.read-contents snapshot
    cut := "$tmp-dir/cut.snapshot"
    [100, content.size / 2, content.size - 1].do: | size/int |
      file.write-contents --path=cut content[..size]
      expect-error.call "is damaged" (firmware + ["container", "install", "app", cut])
      expect-error.call "is damaged" (to-image + [cut])

    ["list", "get", "remove"].do: | command/string |
      arguments := command == "list" ? [] : (command == "get" ? ["-o", out, "x"] : ["x"])
      expect-error.call "Not a valid assets file" (["assets", "-e", garbage, command] + arguments)

    expect-warning := : | text/string arguments/List |
      result/ForkResult := toit-exe.fork (["tool"] + arguments)
      output := result.stdout + result.stderr
      if result.exit-code != 0 or not output.contains text:
        throw "Expected '$text' for $arguments, but got exit code $result.exit-code and:\n$output"

    expect-warning.call "doesn't have a container 'nope'"
        firmware + ["container", "uninstall", "nope"]
    assets := "$tmp-dir/assets"
    toit-exe.backticks ["tool", "assets", "-e", assets, "create"]
    expect-warning.call "No such asset" ["assets", "-e", assets, "remove", "nope"]

    // The envelope is still usable.
    toit-exe.backticks (["tool"] + firmware + ["container", "install", "app", snapshot])
    expect ((toit-exe.backticks (["tool"] + firmware + ["show"])).contains "app")
