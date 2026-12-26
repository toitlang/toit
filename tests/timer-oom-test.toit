// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A task that can't sleep because of a lack of memory must not leak its timer.

If the memory was exhausted after the timer had been created, then nobody released it.
*/

import expect show *
import host.file
import system

HEAP ::= 200_000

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

/** The resident set size of this program in bytes. */
resident-bytes -> int:
  stream := file.Stream.for-read "/proc/self/statm"
  fields := stream.in.read-all.to-string.trim.split " "
  stream.close
  return (int.parse fields[1]) * 4096

/** Sleeps with different amounts of memory. Returns how often it failed. */
sleep-with-little-memory -> int:
  failures := 0
  for free := 0; free < 1_000; free += 16:
    fill-memory --free=free
    exception := catch: sleep --ms=1
    ballast = null
    if exception: failures++
    sleep --ms=1
  return failures

main:
  if system.platform != system.PLATFORM-LINUX: return
  set-max-heap-size_ HEAP
  // The runtime and malloc keep some memory.
  10.repeat: expect sleep-with-little-memory > 0
  before := resident-bytes
  60.repeat: sleep-with-little-memory
  growth := resident-bytes - before
  print "growth: $(growth / 1024) KB"
  expect growth < 150_000
