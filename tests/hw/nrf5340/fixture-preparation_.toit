// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import fs
import host.directory
import host.file
import system

import .fixture-process_ show *

test-directory -> string:
  return fs.dirname system.program-path

repository-root -> string:
  return directory.realpath (fs.join test-directory ".." ".." "..")

preparation-options -> List:
  return [
    cli.OptionPath "toit" --help="Path to the host Toit executable.",
    cli.OptionPath "out" --help="Directory for the prepared artifacts.",
  ]

firmware-options -> List:
  return [
    cli.OptionPath "firmware" --required --help="Native Zephyr firmware binary.",
    cli.OptionPath "system-snapshot" --required --help="Matching Toit system snapshot.",
  ]

class FixturePreparation:
  toit/string
  out/string
  log_/file.Stream?

  constructor invocation/cli.Invocation default-directory/string --log/bool=false:
    root := repository-root
    toit = invocation["toit"] or (fs.join (fs.join root "build" "host") "sdk" "bin" "toit")
    output := invocation["out"] or (fs.join root "build" default-directory)
    directory.mkdir --recursive output
    out = directory.realpath output
    log_ = log ? file.Stream.for-write "$out/host.log" : null

  close -> none:
    if log_: log_.close

  write-payload -> none:
    file.write-contents --path="$out/payload.bin" (ByteArray 5003: (it * 13 + 9) & 255)

  compile source/string name/string -> none:
    run ["compile", "-s", "-o", "$out/$(name).snapshot", (fs.join test-directory source)]

  create-assets path/string assets/Map -> none:
    run ["tool", "assets", "-e", path, "create"]
    assets.do: |name asset-path|
      run ["tool", "assets", "-e", path, "add", name, asset-path]

  snapshot-to-image name/string assets/string -> none:
    run [
      "tool", "snapshot-to-image", "--format=binary", "-m32", "--assets", assets,
      "-o", "$out/$(name).image", "$out/$(name).snapshot",
    ]

  create-envelope path/string invocation/cli.Invocation -> none:
    firmware path [
      "create", "zephyr", "--firmware.bin", invocation["firmware"],
      "--system.snapshot", invocation["system-snapshot"],
    ]

  firmware envelope/string arguments/List --error/string?=null -> none:
    run (["tool", "firmware", "--envelope", envelope] + arguments) --error=error

  run arguments/List --error/string?=null -> none:
    command := [toit] + arguments
    result := run-captured command
    if log_:
      log_.out.write "$arguments\n$result.output\n"
    else if not result.output.is-empty:
      print result.output.trim
    check-command command result --error=error
