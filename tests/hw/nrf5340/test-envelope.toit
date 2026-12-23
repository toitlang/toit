// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import ar show *
import crypto.sha show sha256
import encoding.hex
import encoding.json
import expect show *
import fs
import host.directory
import host.file
import io
import tar

import .fixture-process_ show *

main arguments/List:
  if arguments.is-empty or arguments[0] == "--help":
    print "Usage: test-envelope.toit BUILD-DIRECTORY [default|dual-core|ble|secure ...]"
    if arguments.is-empty: throw "Missing build directory"
    return
  build := directory.realpath arguments[0]
  profiles := arguments[1..]
  if profiles.is-empty: profiles = ["default", "ble", "secure"]
  expect (profiles.contains "default")
  profiles.do: expect (["default", "dual-core", "ble", "secure"].contains it)

  work := directory.mkdtemp "$build/envelope-"
  try:
    test := EnvelopeIntegration build work
    test.cli "$build/default/toit.envelope" ["extract", "--format=binary", "-o", "$work/default.bin"]
    profiles.do: |profile/string| test.check-profile profile
    print "Envelope profiles passed: $(profiles.join ", ")"
  finally:
    directory.rmdir --recursive work

class EnvelopeIntegration:
  build/string
  work/string
  host/string

  constructor .build .work:
    host = fs.join build "host" "sdk" "bin" "toit"

  cli envelope/string arguments/List --error/string?=null -> none:
    command := [host, "tool", "firmware", "--envelope=$envelope"] + arguments
    check-command command (run-captured command) --error=error

  check-profile profile/string -> none:
    source := "$build/$profile/toit.envelope"
    data := file.read-contents source
    version := profile == "default" ? 1003 : 1004
    info := (ArReader.from-bytes data).find --offsets "\$envelope"
    expect-not-null info
    expect-equals version (io.LITTLE-ENDIAN.uint32 data (info.from + 4))
    malformed := data.copy
    io.LITTLE-ENDIAN.put-uint32 malformed (info.from + 4) (version == 1003 ? 1004 : 1003)
    bad := "$work/mismatch.envelope"
    file.write-contents --path=bad malformed
    cli bad ["show"] --error="version and controller contents disagree"
    if profile == "default": return

    envelope := "$work/$(profile).envelope"
    file.copy --source=source --target=envelope
    controller-directory := profile == "dual-core" ? "controller" : "$profile/network"
    controller := file.read-contents "$build/$controller-directory/zephyr/zephyr.bin"
    bundle := "$work/$(profile).tar"
    forbidden := "$work/forbidden.bin"
    cli envelope ["extract", "--format=binary", "-o", forbidden] --error="--format=tar"
    expect (not (file.stat forbidden))
    cli envelope ["extract", "--format=tar", "-o", bundle]
    original := unpack bundle controller

    app := (ArReader.from-bytes data).find "app0"
    expect-not-null app
    snapshot := "$work/app.snapshot"
    file.write-contents --path=snapshot app.contents
    cli envelope ["container", "uninstall", "app0"]
    cli envelope ["extract", "--format=tar", "-o", bundle]
    removed := unpack bundle controller
    expect (removed["application.bin"].size < original["application.bin"].size)
    cli envelope ["container", "install", "app0", snapshot]
    cli envelope ["extract", "--format=tar", "-o", bundle]
    expect-structural-equals original (unpack bundle controller)

    contents := io.Buffer
    writer := ArWriter contents
    (ArReader.from-bytes data).do: |entry/ArFile|
      if entry.name != "\$zephyr-net.bin":
        writer.add entry.name entry.contents
    file.write-contents --path=bad contents.bytes
    cli bad ["show"] --error="version and controller contents disagree"
    print "$profile: bundle hashes, container edits, and rejection checks passed"

  unpack path/string controller/ByteArray -> Map:
    archive := tar.Reader (io.Reader (file.read-contents path))
    entries := {:}
    archive.do: |header/tar.Header bytes/ByteArray|
      expect (not (entries.contains header.name))
      entries[header.name] = bytes
    expect-list-equals ["application.bin", "manifest.json", "network.bin"] entries.keys.sort
    manifest := json.decode entries["manifest.json"]
    entries.remove "manifest.json"
    expect-equals 1 manifest["format"]
    expect-equals "nrf5340" manifest["target"]
    {"application": 0, "network": 0x0100_0000}.do: |name/string address/int|
      file-name := "$(name).bin"
      bytes := entries[file-name]
      expect-structural-equals {
        "file": file-name,
        "address": address,
        "size": bytes.size,
        "sha256": hex.encode (sha256 bytes),
      } manifest[name]
    expect-bytes-equal controller entries["network.bin"]
    expect (8 < entries["application.bin"].size <= 0xdc000)
    return entries
