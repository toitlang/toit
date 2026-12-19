// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license in tests/LICENSE.

import cli
import crypto.sha256 show sha256
import encoding.hex
import fs
import host.directory
import host.file
import host.pipe
import system

import ....tools.firmware.host-serial show HostSerial

FIXTURE-DIR ::= fixture-directory_
REPOSITORY-DIR ::= fs.to-absolute "$FIXTURE-DIR/../../.."

fixture-directory_ -> string:
  source := system.program-path
  return source and source.ends-with ".toit" ? (fs.dirname source) : "tests/hw/nrf5340"

sdk-executable -> string:
  host := "$REPOSITORY-DIR/build/host/sdk/bin/toit"
  return (file.is-file host) ? host : "toit"

create-output-directory path/string -> none:
  directory.mkdir --recursive (fs.dirname (fs.to-absolute path))
  directory.mkdir path

digest bytes/ByteArray -> string:
  return hex.encode (sha256 bytes)

require-distinct-ports esp/string nrf/string -> none:
  esp-info := file.stat esp
  nrf-info := file.stat nrf
  if not esp-info or not nrf-info: throw "Missing serial device"
  if esp-info[file.ST-DEV] == nrf-info[file.ST-DEV] and esp-info[file.ST-INO] == nrf-info[file.ST-INO]:
    throw "The fixture and target serial paths resolve to the same device"

class Fixture:
  serial_/HostSerial

  constructor port/string:
    serial_ = HostSerial port
    try:
      sleep --ms=2_000
      command "PING" --expect="READY"
      command "IDLE"
    finally: |is-exception _|
      if is-exception: serial_.close

  command text/string --expect/string="OK" -> string:
    serial_.discard-input
    serial_.write "$text\n"
    result/string? := null
    exception := catch:
      with-timeout --ms=5_000:
        while line := serial_.read-line:
          line = line.trim
          if line.starts-with "RIG ERROR": throw line
          if line.starts-with "RIG $expect":
            result = line
            break
          if line.starts-with "RIG PWM_":
            pipe.print-to-stdout line
          else if not line.is-empty and not line.starts-with "RIG ":
            pipe.print-to-stdout "ESP32: $line"
        if not result: throw "ESP32 fixture disconnected"
    if exception == DEADLINE-EXCEEDED-ERROR: throw "ESP32 timed out: $text"
    if exception: throw exception
    return result

  read-pins -> Map:
    fields := (command "READ" --expect="READ").split " "
    result := {:}
    fields[2..].do: |item/string|
      pieces := item.split "="
      if pieces.size != 2: throw "Malformed ESP32 pin readback: $item"
      result[int.parse pieces[0]] = int.parse pieces[1]
    return result

  check-released pins/List message/string -> none:
    pins.do: command "CONFIG $it DOWN 0"
    if pins.is-empty: return
    values := read-pins
    pins.do: |pin/int|
      if not values.contains pin or values[pin] != 0: throw "$message (GPIO$pin)"

  close -> none:
    try:
      command "IDLE"
    finally:
      serial_.close

openocd-options -> List:
  return ["openocd", "openocd-config", "openocd-scripts"].map: cli.OptionString it

openocd-arguments invocation/cli.Invocation -> List:
  result := []
  ["openocd", "openocd-config", "openocd-scripts"].do: |option/string|
    if path := invocation[option]: result.add "--$option=$path"
  return result

// Lets a timed-out test finish its normal target teardown before stopping it.
finish-child process/pipe.Process --grace-ms/int=0 -> none:
  critical-do --no-respect-deadline:
    if process.exit-code != null or process.exit-signal != null: return
    if grace-ms > 0:
      error := catch:
        with-timeout --ms=grace-ms: process.wait
      if not error: return
    process.kill --wait --hard-after-ms=1_000

run-logged command/List stdout-path/string --stderr-path/string?=null --timeout-ms/int=120_000 -> int:
  out := file.Stream.for-write stdout-path
  try:
    err := stderr-path ? file.Stream.for-write stderr-path : out
    try:
      child := pipe.fork command[0] command --create-stdout --create-stderr
      try:
        with-timeout --ms=timeout-ms:
          Task.group [
            :: while bytes := child.stdout.in.read: out.out.write bytes,
            :: while bytes := child.stderr.in.read: err.out.write bytes,
            :: child.wait,
          ]
        code := child.exit-code
        if code == null: throw "$command[0] exited from signal $child.exit-signal"
        return code
      finally:
        try:
          finish-child child
        finally:
          child.stdout.close
          child.stderr.close
    finally:
      if err != out: err.close
  finally:
    out.close
