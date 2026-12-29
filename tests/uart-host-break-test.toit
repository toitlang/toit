// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system
import uart

// Opening it creates a new pseudo terminal, which has a line speed.
PTMX ::= "/dev/ptmx"

main:
  if system.platform != system.PLATFORM-LINUX: return

  port := uart.HostPort PTMX --baud-rate=9600
  try:
    port.out.write "hello" --break-length=1
    // 1000 times the length doesn't fit into 32 bits.
    port.out.write "hello" --break-length=3_000_000

    // A line speed of 0 means "hang up". The duration of a bit is undefined.
    port.baud-rate = 0
    expect-equals 0 port.baud-rate
    expect-throw "INVALID_STATE": port.out.write "hello" --break-length=1
    port.out.write "hello"
  finally:
    port.close
