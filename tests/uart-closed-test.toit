// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that all operations of a closed UART port throw the same error.
*/

import expect show *
import system
import uart

main:
  // Opening this device creates a pseudo terminal, so there is always one.
  if system.platform != system.PLATFORM-LINUX: return
  port := uart.HostPort "/dev/ptmx" --baud-rate=9600
  expect-equals 9600 port.baud-rate
  port.close

  dtr := uart.HostPort.CONTROL-FLAG-DTR
  expect-closed: port.baud-rate
  expect-closed: port.baud-rate = 115200
  expect-closed: port.errors
  expect-closed: port.out.flush
  expect-closed: port.wait-for-break
  expect-closed: port.read-control-flag dtr
  expect-closed: port.read-control-flags
  expect-closed: port.set-control-flag dtr true
  expect-closed: port.set-control-flags dtr
  expect-null port.in.read
  // Nothing to do anymore.
  port.close

expect-closed [block]:
  expect-throw "CLOSED" block
