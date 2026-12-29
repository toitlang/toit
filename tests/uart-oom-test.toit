// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A UART is closed if there isn't enough memory for the objects that manage it.

Otherwise the device can't be used again until the process ends. The other wrappers of
  peripherals work the same way, but need a board.
*/

import expect show *
import system
import uart

HEAP ::= 200_000

// Opening it creates a new pseudo terminal.
DEVICE ::= "/dev/ptmx"

ballast/Cell? := null

class Cell:
  next/any
  data/any
  constructor .next .data=null:

/** Fills the heap, except for about $free bytes. */
fill-memory --free/int -> none:
  reserve/ByteArray? := ByteArray free
  [10_000, 1_000, 100].do: | size/int |
    catch: while true: ballast = Cell ballast (ByteArray size)
  catch: while true: ballast = Cell ballast
  reserve = null

main:
  // Only Linux has a device that is always there. Opening it locks it.
  if system.platform != system.PLATFORM-LINUX: return

  set-max-heap-size_ HEAP
  open-and-close
  failures := 0
  for free := 0; free < 3_000; free += 8:
    fill-memory --free=free
    exception := catch: open-and-close
    ballast = null
    if exception:
      failures++
      expect-can-open
  expect failures > 0

open-and-close -> none:
  port := uart.Port DEVICE --baud-rate=115200
  port.close

expect-can-open -> none:
  // If closing the port failed, too, then its finalizer does it after a garbage
  // collection.
  with-timeout --ms=10_000:
    while (catch: open-and-close):
      ByteArray 20_000
      sleep --ms=1
