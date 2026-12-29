// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.pipe
import system

/**
Tests that a program that fails is never reported as successful.

The exit codes of Windows have 32 bits, but the exit value only has space for 8.
*/
main:
  if system.platform != system.PLATFORM-WINDOWS: return

  [0, 1, 255].do: | code/int |
    expect-equals code (run code)
  // The lower 8 bits of these codes are 0.
  [256, 512, 0x10000, -256].do: | code/int |
    expect-equals 255 (run code)

run code/int -> int?:
  process := pipe.fork "cmd" ["cmd", "/c", "exit $code"]
  process.wait
  return process.exit-code
