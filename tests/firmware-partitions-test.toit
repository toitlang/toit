// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import cli
import cli.test show TestAbort TestUi
import encoding.json
import expect show *
import host.directory
import host.file

import .firmware-drom-layout-test show SegmentSpec build-image make-drom-bits
import ..tools.firmware as firmware

/**
Tests the handling of partition tables and of the '--partition' option when
  extracting an ESP32 image.
*/

TABLE-OFFSET ::= 0x8000
OTADATA-OFFSET ::= 0xd000
APP-OFFSET ::= 0x10000

VALID-TABLE ::= """
  otadata, data, ota,   0xd000,  0x2000,
  ota_0,   app,  ota_0, 0x10000, 0x10000,
  ota_1,   app,  ota_1, 0x20000, 0x10000,
  """

main:
  dir := directory.mkdtemp "/tmp/test-firmware-partitions-"
  try:
    test dir
  finally:
    directory.rmdir --recursive dir

test dir/string:
  envelope := "$dir/test.envelope"
  create-envelope envelope

  image := extract dir envelope --table=VALID-TABLE
  expect-equals 0xe9 image[APP-OFFSET]
  expect-equals 0x55 image[OTADATA-OFFSET]
  // The deprecated alias supports the same options.
  expect-equals image (extract dir envelope --table=VALID-TABLE --format="qemu")

  // The content of the otadata partition can be replaced.
  file.write-contents --path="$dir/data" #[0x77]
  image = extract dir envelope --table=VALID-TABLE --partition="file:otadata=$dir/data"
  expect-equals 0x77 image[OTADATA-OFFSET]
  image = extract dir envelope --table=VALID-TABLE --partition="file:ota_1=$dir/data"
  expect-equals 0x77 image[0x20000]

  // Empty partitions and the parts without partition are like erased flash.
  image = extract dir envelope --table=VALID-TABLE --partition="empty:ota_1=0x2000"
  expect-equals (ByteArray 0x10000 --initial=0xff) image[0x20000..0x30000]
  image = extract dir envelope --table=VALID-TABLE --partition="empty:data=5000"
  expect-equals (ByteArray 0x2000 --initial=0xff) image[0x30000..0x32000]
  expect-equals (ByteArray 0x1000 --initial=0xff) image[0..0x1000]

  // The firmware can't be replaced.
  expect-abort "'ota_0' contains the firmware":
    extract dir envelope --table=VALID-TABLE --partition="file:ota_0=$dir/data"

  expect-abort "'ota_1' at 0x18000 overlaps with 'ota_0'":
    extract dir envelope --table="""
        otadata, data, ota,   0xd000,  0x2000,
        ota_0,   app,  ota_0, 0x10000, 0x10000,
        ota_1,   data, fat,   0x18000, 0x10000,
        """
  expect-abort "overlaps with 'partition table'":
    extract dir envelope --table="""
        otadata, data, ota,   0x8000,  0x2000,
        ota_0,   app,  ota_0, 0x10000, 0x10000,
        """
  expect-abort "is not a multiple of 0x10000":
    extract dir envelope --table="""
        otadata, data, ota,   0xd000,  0x2000,
        ota_0,   app,  ota_0, 0x11000, 0x10000,
        """
  expect-abort "no 'data' partition with subtype 'ota'":
    extract dir envelope --table="factory, app, factory, 0x10000, 0x10000,"
  expect-abort "no 'app' partition":
    extract dir envelope --table="otadata, data, ota, 0xd000, 0x2000,"
  expect-abort "Invalid partition table '$dir/table.csv'":
    extract dir envelope --table="not a table"

create-envelope path/string:
  drom-address := (firmware.Esp32AddressMap).drom-map-start + 0x20
  binary := build-image --segments=[SegmentSpec drom-address (make-drom-bits 128)]
  flashing := {
    "flash_settings": { "flash_size": "4MB" },
    "bootloader": { "offset": "0x1000" },
    "partition-table": { "offset": "0x$(%x TABLE-OFFSET)" },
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

extract dir/string envelope/string --table/string --partition/string?=null --format/string="image" -> ByteArray:
  file.write-contents --path="$dir/table.csv" table
  arguments := [
    "--envelope", envelope,
    "extract",
    "--format", format,
    "--partitions", "$dir/table.csv",
    "--output", "$dir/image",
  ]
  if partition: arguments += ["--partition", partition]
  ui = TestUi
  (firmware.build-command).run arguments --cli=(cli.Cli "firmware" --ui=ui)
  return file.read-contents "$dir/image"

ui/TestUi := TestUi

expect-abort message/string [block]:
  exception := catch --unwind=(: it is not TestAbort): block.call
  if exception is not TestAbort: throw "Expected an error: $message"
  output := ui.stdout + ui.stderr
  if not output.contains message: throw "Expected '$message', but was '$output'"
