// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import encoding.json
import fs
import host.file
import host.pipe

import .fixture-host
import .fixture-partitions
import ....tools.firmware.nrf-flash show validate-application
import ....tools.firmware.nrf-openocd show OpenOcd

READY ::= "NRF5340 SETTINGS REFLASH READY"
PASS ::= "NRF5340 SETTINGS PASS"
PHASE-MARKER ::= "NRF5340 settings phase="

main args/List:
  command := cli.Command "check-settings"
      --help="Check Zephyr settings across rollover, resets, and firmware replacement."
      --options=[
        cli.OptionString "image" --required,
        cli.OptionString "serial" --required,
        cli.OptionString "log-dir" --required --help="New evidence directory.",
        cli.OptionString "toit" --default=sdk-executable,
        cli.OptionInt "adapter-speed" --default=PARTITION-SPEED,
      ] + openocd-options
      --run=:: run it
  command.run args

run invocation/cli.Invocation -> none:
  speed/int := invocation["adapter-speed"]
  if speed <= 0: throw "--adapter-speed must be positive"
  output := fs.to-absolute invocation["log-dir"]
  create-output-directory output
  image-path := "$output/qualification.bin"
  image := file.read-contents invocation["image"]
  file.write-contents image --path=image-path
  geometry := validate-application image
  if geometry.settings-size == 0: throw "Fixture firmware has no settings partition"
  openocd := OpenOcd
      --executable=invocation["openocd"]
      --config=invocation["openocd-config"]
      --scripts=invocation["openocd-scripts"]
  before := backup-partitions openocd geometry output "before" --adapter-speed=speed
  pipe.print-to-stdout "Backed up settings and Toit storage"

  first := flash_ invocation output image-path "rollover" "NRF5340 SETTINGS "
  phases := phases_ first
  if phases.is-empty: throw "Missing NVS qualification phase"
  if phases.first != 0:
    // Finish a previous run before collecting a new complete sequence.
    if first.contains READY:
      flash_ invocation output image-path "recovery-replacement" PASS
    first = flash_ invocation output image-path "rollover-retry" READY
  if (phases_ first) != [0, 1, 2] or not first.contains "NRF5340 settings rollover PASS" or
      not first.contains "NRF5340 settings reset persistence PASS":
    throw "Missing NVS rollover and reset evidence"
  ready := backup-partitions openocd geometry output "ready" --adapter-speed=speed
  if ready[1] != before[1]: throw "Toit storage changed during settings test"
  if ready[0] == before[0]: throw "Settings test did not persist any data"
  pipe.print-to-stdout "Rollover, two resets, deletion and Toit storage preservation PASS"

  second := flash_ invocation output image-path "replacement" PASS
  if (phases_ second) != [3]: throw "Missing NVS persistence after firmware replacement"
  after := backup-partitions openocd geometry output "after" --adapter-speed=speed
  if after[1] != before[1]: throw "Toit storage changed during firmware replacement"
  summary := {
    "passed": true,
    "adapter_speed_khz": speed,
    "updates": 256,
    "value_bytes": 512,
    "reset_boots": 3,
    "replacement_boots": 1,
    "settings_partition": {"address": geometry.settings-address, "bytes": after[0].size},
    "toit_storage_preserved": true,
    "settings_test_keys_deleted": true,
    "firmware_sha256": digest image,
    "storage_sha256": digest before[1],
    "limitations": ["No physical power-loss injection", "No Bluetooth bond pairing in this test"],
  }
  file.write-contents "$(json.stringify summary)\n" --path="$output/summary.json"
  pipe.print-to-stdout "NRF5340 SETTINGS HOST PASS: firmware replacement and Toit storage preservation"

flash_ invocation/cli.Invocation output/string image/string label/string marker/string -> string:
  log := "$output/$(label).log"
  command := [
    invocation["toit"], "tool", "firmware", "flash", "--binary=$image",
    "--port=$(invocation["serial"])", "--adapter-speed=$(invocation["adapter-speed"])",
    "--log-dir=$output/$label", "--expect=$marker", "--stop-after=$marker", "--seconds=120",
  ] + (openocd-arguments invocation)
  if (run-logged command log --timeout-ms=250_000) != 0: throw "Flash failed; see $log"
  text := (file.read-contents log).to-string
  lower := text.flat-map: 'A' <= it <= 'Z' ? it - 'A' + 'a' : it
  if lower.contains "failed" or lower.contains "fatal" or lower.contains "exception":
    throw "Unexpected target failure; see $log"
  return text

phases_ text/string -> List:
  result := []
  (text.split "\n").do: |line/string|
    if line.starts-with PHASE-MARKER:
      result.add (int.parse line[PHASE-MARKER.size..].trim)
  return result
