// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.directory
import host.file

import .utils

/**
Missing, damaged, or wrong input files must give an error message, and not an
  exception with an internal stack trace. They also must not be ignored.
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
    // Incomplete, for example after an aborted copy.
    cut := "$tmp-dir/cut.snapshot"
    content := file.read-contents snapshot
    file.write-contents --path=cut content[..content.size / 2]
    garbage := "$tmp-dir/garbage"
    file.write-contents --path=garbage "This is not a valid file."
    missing := "$tmp-dir/missing_file"
    out := "$tmp-dir/out"

    expect-output := : | exit-code/int text/string arguments/List |
      result/ForkResult := toit-exe.fork arguments
      output := result.stdout + result.stderr
      if result.exit-code != exit-code or not output.contains text or output.contains "EXCEPTION":
        throw "Expected '$text' for $arguments, but got exit code $result.exit-code and:\n$output"

    expect-error := : | text/string arguments/List | expect-output.call 1 text arguments

    // Inspecting snapshots.
    ["uuid", "classes", "bytecodes"].do: | command/string |
      expect-error.call "Snapshot not found" ["tool", "snapshot", command, missing]
      expect-error.call "Not a snapshot" ["tool", "snapshot", command, garbage]
      expect-error.call "is damaged" ["tool", "snapshot", command, cut]
    expect-error.call "compiled with '--strip'" ["tool", "snapshot", "classes", stripped]
    toit-exe.backticks ["tool", "snapshot", "uuid", stripped]
    expect-error.call "Invalid absolute bci" ["tool", "snapshot", "bytecodes", snapshot, "0"]
    expect-error.call "Invalid absolute bci" ["tool", "snapshot", "bytecodes", snapshot, "99999999"]
    expect-error.call "Invalid index" ["tool", "snapshot", "literals", snapshot, "9" * 30]

    // The filter is a pattern.
    bytecodes := toit-exe.backticks ["tool", "snapshot", "bytecodes", snapshot, "*ai*"]
    expect (bytecodes.contains ": main ")

    // Without the check the executable would be created, but would never run.
    expect-error.call "is damaged" ["run", cut]
    expect-error.call "is damaged" ["compile", "-o", out, cut]
    expect-not (file.is-file out)

    // Documentation.
    expect-error.call "Source not found" ["doc", "build", "-o", out, missing]
    expect-error.call "No Toit files found" ["doc", "build", "-o", out, garbage]
    expect-error.call "Failed to write" ["doc", "build", "--exclude-sdk", "-o", "$missing/out", source]

    // Migration.
    expect-error.call "File not found" ["tool", "kebabify", "code", missing]
    expect-error.call "File not found" ["tool", "kebabify", "files", missing]
    // Nothing is renamed if one of the paths is wrong. Directories can be renamed, too.
    old-dir := "$tmp-dir/old_dir"
    new-dir := "$tmp-dir/old-dir"
    directory.mkdir old-dir
    expect-error.call "File not found" ["tool", "kebabify", "files", old-dir, missing]
    expect (file.is-directory old-dir)
    toit-exe.backticks ["tool", "kebabify", "files", old-dir]
    expect (file.is-directory new-dir)

    // Stack traces of the ESP32.
    expect-error.call "File not found" ["tool", "esp", "stacktrace", missing]
    expect-error.call "Failed to run" ["tool", "esp", "stacktrace", "--objdump", missing, garbage]

    // All JSON values can be assets.
    assets := "$tmp-dir/assets"
    toit-exe.backticks ["tool", "assets", "-e", assets, "create"]
    ["null", "false", "0"].do: | value/string |
      json-path := "$tmp-dir/value.json"
      file.write-contents --path=json-path value
      ["tison", "ubjson"].do: | format/string |
        toit-exe.backticks
            ["tool", "assets", "-e", assets, "add", "--format", format, "x", json-path]
        toit-exe.backticks
            ["tool", "assets", "-e", assets, "get", "--format", format, "-o", out, "x"]
        expect-equals value (file.read-contents out).to-string.trim
    expect-error.call "Unable to decode"
        ["tool", "assets", "-e", assets, "add", "--format", "tison", "x", garbage]

    // Properties.
    envelope := "$tmp-dir/host.envelope"
    // The content of the executable doesn't matter for this test.
    toit-exe.backticks [
      "tool", "firmware", "create", "host",
      "--envelope", envelope,
      "--run-image", garbage,
      "--word-size", "8",
    ]
    ["get", "remove"].do: | command/string |
      expect-output.call 0 "No such property: nope"
          ["tool", "firmware", "-e", envelope, "property", command, "nope"]
