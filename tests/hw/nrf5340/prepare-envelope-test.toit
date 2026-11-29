// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import expect show *
import host.file
import io show LITTLE-ENDIAN
import ....tools.firmware.zephyr as zephyr

import .fixture-preparation_ show *

main arguments/List:
  command := cli.Command "prepare-envelope-test"
      --help="Exercise the Zephyr envelope CLI and prepare both fixture firmware variants."
      --options=preparation-options + firmware-options
      --run=:: prepare it
  command.run arguments

prepare invocation/cli.Invocation -> none:
  fixture := FixturePreparation invocation "nrf5340-envelope" --log
  try:
    prepare-variants fixture invocation
  finally:
    fixture.close

prepare-variants fixture/FixturePreparation invocation/cli.Invocation -> none:
  out := fixture.out
  envelope := "$out/test.envelope"
  binary := file.read-contents invocation["firmware"]
  layout := zephyr.Layout binary
  native := binary[..layout.extension-offset]
  fixture.create-envelope envelope invocation
  fixture.firmware envelope ["show", "--all", "--output", "$out/show-base.json"]
  fixture.firmware envelope ["extract", "-o", "$out/base-extracted.bin"]
  base := file.read-contents "$out/base-extracted.bin"
  expect-bytes-equal native base[..layout.extension-offset]

  fixture.write-payload
  fixture.compile "envelope-nrf5340.toit" "probe"
  fixture.compile "vm-smoke.toit" "worker"
  fixture.firmware envelope ["container", "install", "worker", "$out/worker.snapshot", "--trigger=none"]

  variants := ["snapshot", "image"].map: |version/string|
    file.write-contents --path="$out/version.txt" version
    assets := "$out/$(version).assets"
    fixture.create-assets assets {"version": "$out/version.txt", "payload": "$out/payload.bin"}
    if version == "snapshot":
      fixture.firmware envelope ["container", "install", "probe", "$out/probe.snapshot", "--assets", assets]
    else:
      fixture.snapshot-to-image "probe" assets
      fixture.firmware envelope ["container", "install", "probe", "$out/probe.image"]
    fixture.firmware envelope ["extract", "-o", "$out/$(version).bin"]
    fixture.firmware envelope ["show", "--all", "--output", "$out/show-$(version).json"]
    file.write-contents --path="$out/$(version).envelope" (file.read-contents envelope)
    image := file.read-contents "$out/$(version).bin"
    expect-bytes-equal native image[..layout.extension-offset]
    expect (image.size <= layout.limit - layout.load-address)
    expect-equals 3 (LITTLE-ENDIAN.uint32 image (layout.extension-offset + 12))
    print "$version: $image.size bytes; native prefix preserved PASS"
    image
  expect-not-equals variants[0] variants[1]

  check-rejected-extractions fixture envelope layout invocation["system-snapshot"]
  expect-bytes-equal base (file.read-contents "$out/removed.bin")
  print "ZEPHYR ENVELOPE HOST PASS: snapshots, relocatable assets, removals, SDK and bounds rejection"

check-rejected-extractions fixture/FixturePreparation envelope/string layout/zephyr.Layout system-snapshot/string -> none:
  out := fixture.out
  sentinel := "$out/rejected.bin"
  file.write-contents --path=sentinel "keep-existing-output"
  fixture.firmware envelope ["extract", "--format=elf", "-o", sentinel]
      --error="Zephyr supports binary or tar extraction."
  file.write-contents --path="$out/config.json" "{}"
  fixture.firmware envelope ["extract", "--config", "$out/config.json", "-o", sentinel]
      --error="configuration is not supported"

  wrong := file.read-contents "$out/probe.image"
  wrong[36] ^= 1
  file.write-contents --path="$out/wrong-sdk.image" wrong
  before := file.read-contents envelope
  fixture.firmware envelope ["container", "install", "probe", "$out/wrong-sdk.image"]
      --error="cannot be verified"
  expect-bytes-equal before (file.read-contents envelope)

  // A precompiled image with inline assets cannot also take separate assets.
  fixture.firmware envelope ["container", "install", "probe", "$out/probe.image", "--assets", "$out/image.assets"]
  fixture.firmware envelope ["extract", "-o", sentinel] --error="already includes assets"
  fixture.firmware envelope ["container", "install", "probe", "$out/probe.image"]

  file.write-contents --path="$out/large.bin" (ByteArray (layout.limit - layout.load-address))
  fixture.create-assets "$out/large.assets" {"large": "$out/large.bin"}
  fixture.firmware envelope ["container", "install", "large", "$out/probe.snapshot", "--assets", "$out/large.assets"]
  fixture.firmware envelope ["extract", "-o", sentinel] --error="exceed the code partition"
  ["large", "system"].do: fixture.firmware envelope ["container", "uninstall", it]
  fixture.firmware envelope ["extract", "-o", sentinel] --error="requires the system container"
  expect-equals "keep-existing-output" (file.read-contents sentinel).to-string

  // Removing both applications restores the original system-only extraction.
  fixture.firmware envelope ["container", "install", "system", system-snapshot, "--critical"]
  ["probe", "worker"].do: fixture.firmware envelope ["container", "uninstall", it]
  fixture.firmware envelope ["extract", "-o", "$out/removed.bin"]
