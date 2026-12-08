// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import host.directory
import host.file
import host.pipe
import io

import .fixture-host
import ....tools.firmware.host-serial show HostSerial
import ....tools.firmware.nrf-openocd show OpenOcd

main args/List:
  command := cli.Command "check-stdio"
      --help="Reset a flashed stdio-nrf5340 image and check its USB-TTL input."
      --options=[
        cli.OptionString "serial" --required,
        cli.OptionString "esp-serial" --required,
        cli.OptionString "log-dir" --required,
      ] + openocd-options
      --run=:: run it
  command.run args

run arguments/cli.Invocation -> none:
  console-path/string := arguments["serial"]
  fixture-path/string := arguments["esp-serial"]
  log-dir/string := arguments["log-dir"]
  require-distinct-ports fixture-path console-path
  directory.mkdir --recursive log-dir
  fixture := Fixture fixture-path
  try:
    serial := HostSerial console-path
    try:
      serial.discard-input
      openocd := OpenOcd
          --executable=arguments["openocd"]
          --config=arguments["openocd-config"]
          --scripts=arguments["openocd-scripts"]
      openocd.run-batch ["reset run", "shutdown"] "$log-dir/reset.log" --timeout-ms=30_000
      console := file.Stream.for-write "$log-dir/console.log"
      try:
        check := StdioRun serial fixture
        check.run console.out
      finally:
        console.close
    finally:
      serial.close
  finally: |is-exception _|
    if is-exception:
      catch: fixture.close
    else:
      fixture.close

class StdioRun:
  serial_/HostSerial
  fixture_/Fixture
  requests_/Set := {}
  passes_/Set := {}
  shared-ready_/Set := {}
  shared-values_/Map := {:}
  overflow_ := false
  passed_ := false
  teardown_ := false
  uart-passed_ := false

  constructor .serial_ .fixture_:

  run log/io.Writer -> none:
    with-timeout --ms=60_000:
      while line := serial_.read-line:
        line = line.trim
        if line.is-empty: continue
        pipe.print-to-stdout line
        log.write "$line\n"
        on-line_ line
        if teardown_: break

    expected := {
      "after-cancel", "after-shared", "after-overflow", "binary-dual",
    }
    16.repeat: expected.add "child-$it"
    [1, 255, 1_023, 1_024, 1_025, 4_095, 4_096, 4_097, 16_385].do:
      expected.add "binary-$it"
    if requests_ != expected or passes_ != expected or shared-values_.values.sort != [17, 29] or
        not (overflow_ and passed_ and teardown_ and uart-passed_):
      throw "STDIN verification failed: requests=$requests_.size, passes=$passes_.size, shared=$shared-values_, overflow=$overflow_, uart=$uart-passed_, pass=$passed_, teardown=$teardown_"
    pipe.print-to-stdout "STDIN HOST PASS: $passes_.size binary transfers, shared input, overflow and teardown"

  on-line_ line/string -> none:
    parts := line.split " "
    if line.starts-with "STDIN REQUEST " and parts.size == 5:
      label := parts[2]
      if requests_.contains label: throw "Repeated STDIN request: $label"
      requests_.add label
      count := int.parse parts[3]
      seed := int.parse parts[4]
      if count < 0 or count > 16_385: throw "Unexpected STDIN request size: $count"
      serial_.write (ByteArray count: (it * 73 + seed) & 255)
    else if line.starts-with "STDIN DATA PASS " and parts.size == 4:
      passes_.add parts[3]
    else if line.starts-with "STDIN SHARED READY " and parts.size == 4:
      reader := reader-number_ parts[3]
      if shared-ready_.contains reader: throw "Repeated STDIN shared readiness: $reader"
      shared-ready_.add reader
      if shared-ready_.size == 2: serial_.write #[17]
    else if line.starts-with "STDIN SHARED PASS " and parts.size == 5:
      reader := reader-number_ parts[3]
      if shared-values_.contains reader: throw "Repeated STDIN shared result: $reader"
      shared-values_[reader] = int.parse parts[4]
      // Send the second byte only after the first has been consumed.
      if shared-values_.size == 1: serial_.write #[29]
    else if line == "STDIN OVERFLOW READY":
      serial_.write (ByteArray 8_192 --initial=0x55)
    else if line == "STDIN UART OPEN":
      fixture_.command "UART_OPEN 32 33 115200 1"
      serial_.write #[0xac]
    else if line == "STDIN UART CLOSE":
      fixture_.command "UART_CLOSE"
      serial_.write #[0xad]
    else if line == "STDIN concurrent UART PASS":
      uart-passed_ = true
    else if line == "STDIN OVERFLOW PASS Value too large for defined data type":
      overflow_ = true
    else if line == "NRF5340 STDIN PASS":
      passed_ = true
    if line.contains "VM teardown complete": teardown_ = true

  reader-number_ text/string -> int:
    if text == "0": return 0
    if text == "1": return 1
    throw "Malformed shared reader number: $text"
