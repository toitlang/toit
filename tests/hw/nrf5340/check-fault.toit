// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import expect show *
import fs
import host.directory
import host.file
import ....tools.firmware.nrf-openocd show OpenOcd

import .fixture-preparation_ show repository-root test-directory
import .fixture-process_ show *

BOOT ::= "NRF5340 NATIVE FAULT BOOT"
PASS ::= "NRF5340 NATIVE FAULT PASS"

main arguments/List:
  command := cli.Command "check-fault"
      --help="Verify native fault recovery or the debugger halt policy on the nRF5340 fixture."
      --options=[
        cli.OptionPath "esp-serial" --required --help="Serial port for the ESP32 fixture.",
        cli.OptionPath "nrf-serial" --required --help="Serial port for the nRF5340 console.",
        cli.OptionPath "image" --required --help="Native nRF5340 firmware binary.",
        cli.OptionPath "log-dir" --required --help="Directory for the fixture logs.",
        cli.Flag "halt" --default=false --help="Verify that the core halts on the first fault.",
        cli.OptionPath "elf" --help="Matching native ELF. Required with --halt.",
        cli.OptionPath "toit" --help="Path to the host Toit executable.",
        cli.OptionPath "openocd" --help="Path to the OpenOCD executable.",
      ]
      --run=:: check-fault it
  command.run arguments

check-fault invocation/cli.Invocation -> none:
  halt/bool := invocation["halt"]
  elf/string? := invocation["elf"]
  if halt and not elf: invocation.cli.ui.abort "--halt requires the matching --elf"
  log-dir/string := invocation["log-dir"]
  directory.mkdir --recursive log-dir

  sdk := fs.join repository-root "build" "host"
  toit/string := invocation["toit"] or (fs.join sdk "sdk" "bin" "toit")
  seconds := halt ? "4" : "30"
  result := run-captured [
    toit, "run", (fs.join test-directory "check-gpio.toit"), "--",
    "--esp-serial", invocation["esp-serial"],
    "--nrf-serial", invocation["nrf-serial"],
    "--image", invocation["image"],
    "--log-dir", log-dir,
    "--native", "--allow-reboots", "--boot-marker", BOOT,
    "--release-pin", "18", "--expect", PASS, "--seconds", seconds,
  ] --timeout-ms=150_000 --output-path="$log-dir/paired.log"
  console := (file.read-contents "$log-dir/console.log").to-string
  phases := numbers-after console "NATIVE FAULT phase=" --suffix=" cause=0x2"
  injections := numbers-after console "NATIVE FAULT injecting phase="
  reasons := numbers-after console "native fatal error=" --suffix="; resetting chip"
  boots := (console.split BOOT).size - 1

  if not halt:
    expect (result.code == 0) --message=result.output
    expect-list-equals [0, 1, 2, 3, 4, 5, 6] phases
    expect-list-equals [0, 1, 2, 3, 4, 5] injections
    // Zephyr reports ARM undefined-instruction reason 36.
    expect-list-equals [4, 4, 36, 4, 4, 36] reasons
    expect-equals 7 boots
    expect ((console.index-of "NATIVE FAULT interrupt-context phase=4") >= 0)
    expect ((console.index-of "NATIVE FAULT interrupt-context phase=5") >= 0)
    expect ((result.output.index-of "Paired test PASS (38 fixture requests, output released, 7 boots observed)") >= 0)
    print "NRF5340 NATIVE FAULT RECOVERY PASS: 6 faults, 7 boots, 38 fixture requests"
    return

  expect (result.code != 0) --message="Halt configuration unexpectedly reached the final PASS"
  expect ((result.output.index-of "Missing expected console marker: $PASS") >= 0)
  expect-list-equals [0] phases
  expect-list-equals [0] injections
  expect reasons.is-empty
  expect-equals 1 boots
  verify-halt elf log-dir invocation["openocd"]

numbers-after text/string marker/string --suffix/string="" -> List:
  values := []
  (text.split marker)[1..].do: |tail/string|
    end := 0
    while end < tail.size and '0' <= tail[end] <= '9': end++
    if end > 0 and tail[end..].starts-with suffix:
      values.add (int.parse tail[..end])
  return values

verify-halt elf/string log-dir/string executable/string? -> none:
  // Verify the PC is in Zephyr's halt loop as well as checking the console.
  symbols-command := ["arm-none-eabi-nm", "-S", elf]
  symbols := run-captured symbols-command
  check-command symbols-command symbols
  range := halt-range symbols.output
  start := range[0]
  end := range[1]

  openocd := OpenOcd --executable=executable
  command := openocd.batch-command [
    "halt",
    "get_reg pc",
    "shutdown",
  ]
  result := run-captured command --output-path="$log-dir/halt-openocd.log"
  check-command command result
  pc := program-counter result.output
  if not start <= pc < end:
    throw "PC 0x$(%x pc) is outside the halt loop"
  message := "NRF5340 NATIVE FAULT HALT PASS: PC=0x$(%x pc), halt range=0x$(%x start)..0x$(%x end)"
  file.write-contents --path="$log-dir/halt-check.log" "$message\n"
  print message

halt-range symbols/string -> List:
  symbols.split "\n": |line/string|
    if not line.ends-with " arch_system_halt": continue.split
    fields := line.split " " --drop-empty
    if fields.size != 4: continue.split
    start := int.parse --radix=16 fields[0]
    size := int.parse --radix=16 fields[1]
    return [start, start + size]
  throw "ELF has no arch_system_halt symbol"

program-counter output/string -> int:
  marker := "pc 0x"
  output.split "\n": |line/string|
    line = line.trim
    if line.starts-with marker: return int.parse --radix=16 line[marker.size..]
  throw "OpenOCD did not report the halted program counter"
