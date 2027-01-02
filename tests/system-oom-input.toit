// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The program of system-oom-test-compiler.toit: it runs with a limit on the
// native memory, uses nearly all of it, and then asks the system for partitions
// that don't fit anymore.

import system.storage

main:
  hoard := []
  [10_000_000, 30_000].do: | size/int |
    while true:
      exception := catch: hoard.add (ByteArray size)
      if exception: break
  print "MEMORY USED UP"

  failures := 0
  20.repeat: | n/int |
    exception := catch:
      storage.Region.open --partition "oom-$n" --capacity=(64 * 1024)
    if exception: failures++
  if failures == 0: throw "No request failed"

  // The system still works when there is memory again.
  hoard = []
  region := storage.Region.open --partition "oom-last" --capacity=(64 * 1024)
  region.close
  print "SYSTEM SURVIVED"
