// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import cli
import cli.test show TestUi
import encoding.json
import expect show *
import host.directory
import host.file

import .firmware-drom-layout-test show SegmentSpec build-image make-drom-bits
import ..tools.firmware as firmware

/**
Tests that the firmware tool warns about OTA partitions that are too small for
  the firmware.
*/

main:
  dir := directory.mkdtemp "/tmp/test-firmware-ota-size-"
  try:
    envelope := "$dir/test.envelope"
    create-envelope envelope
    expect-equals "" (extract dir envelope --ota-1-size="0x20000")
    output := extract dir envelope --ota-1-size="0x10000"
    expect (output.contains "Partition 'ota_1' is too small for this firmware")
  finally:
    directory.rmdir --recursive dir

create-envelope path/string:
  drom-address := (firmware.Esp32AddressMap).drom-map-start + 0x20
  // The firmware needs more than 64 KB.
  binary := build-image --segments=[SegmentSpec drom-address (make-drom-bits 0x10000)]
  flashing := {
    "flash_settings": { "flash_size": "4MB" },
    "bootloader": { "offset": "0x1000" },
    "partition-table": { "offset": "0x8000" },
  }
  envelope := firmware.Envelope.create
      {
        firmware.AR-ENTRY-ESP32-FIRMWARE-BIN: binary,
        firmware.AR-ENTRY-ESP32-BOOTLOADER-BIN: #[0xe9],
        firmware.AR-ENTRY-ESP32-OTADATA-BIN: #[0x55],
        firmware.AR-ENTRY-ESP32-FLASHING-JSON: json.encode flashing,
      }
      --sdk-version="v2.0.0"
      --kind=firmware.Envelope.KIND-ESP32
      --word-size=4
  envelope.store path --ui=TestUi

/**
Extracts an image with an ota_1 partition of the given size.
Returns the output of the tool.
*/
extract dir/string envelope/string --ota-1-size/string -> string:
  file.write-contents --path="$dir/table.csv" """
      otadata, data, ota,   0xd000,  0x2000,
      ota_0,   app,  ota_0, 0x10000, 0x20000,
      ota_1,   app,  ota_1, 0x30000, $ota-1-size,
      """
  ui := TestUi
  (firmware.build-command).run --cli=(cli.Cli "firmware" --ui=ui) [
    "--envelope", envelope,
    "extract",
    "--format", "image",
    "--partitions", "$dir/table.csv",
    "--output", "$dir/image",
  ]
  return ui.stdout + ui.stderr
