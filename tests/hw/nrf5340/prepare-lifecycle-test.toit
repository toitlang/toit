// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import host.file
import .fixture-preparation_ show *

main arguments/List:
  command := cli.Command "prepare-lifecycle-test"
      --help="Build envelope variants for critical-container error recovery."
      --options=preparation-options + firmware-options
      --run=:: prepare it
  command.run arguments

prepare invocation/cli.Invocation -> none:
  fixture := FixturePreparation invocation "nrf5340-lifecycle"
  out := fixture.out
  fixture.compile "lifecycle-nrf5340.toit" "controller"
  fixture.compile "lifecycle-worker.toit" "worker"
  ["exit", "throw"].do: |mode/string|
    envelope := "$out/$(mode).envelope"
    fixture.create-envelope envelope invocation
    ["controller", "critical", "ordinary"].do: |name/string|
      assets := "$out/$(mode)-$(name).assets"
      value := name == "controller" ? mode : name
      file.write-contents --path="$out/value.txt" value
      fixture.create-assets assets {"failure": "$out/value.txt"}
      snapshot := name == "controller" ? "controller" : "worker"
      install := ["container", "install", name, "$out/$(snapshot).snapshot", "--assets", assets]
      if name != "controller": install.add "--trigger=none"
      if name == "critical": install.add "--critical"
      fixture.firmware envelope install
    binary := "$out/$(mode).bin"
    fixture.firmware envelope ["extract", "-o", binary]
    print "$mode: $(file.size binary) bytes"
