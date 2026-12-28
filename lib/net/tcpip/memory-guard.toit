// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

import log
import system

/**
The limit for the heap of this process, if it has one.

Must be set together with $set-max-heap-size_.
*/
heap-limit_/int? := null

/**
Keeps the stack from using the last free memory.

The stack keeps its connections and buffers on the heap of its process. On the
  ESP32 that is the system process, and the device restarts when an allocation
  there fails. The stack therefore asks before it opens a connection, and
  collects garbage before the driver runs out of memory for frames.

Without a $probe the memory is unlimited.
*/
class MemoryGuard:
  /** Free memory that should remain for the driver and for garbage. */
  static RESERVE ::= 8 * 1024

  // Collecting garbage stops all processes. Remote peers can trigger
  // retransmissions by not answering, so those collections are rate-limited.
  static COLLECT-INTERVAL-US_ ::= 1_000_000
  // A program gets an error if there isn't enough memory for its connection.
  static LOCAL-COLLECT-INTERVAL-US_ ::= 250_000

  /**
  Returns the free memory in bytes, or 0 if no block is large enough for a frame.

  Called with a boolean that says whether to collect garbage first.
  */
  probe/Lambda? := null

  static FRAME-SIZE_ ::= 1600

  collected-us_/int? := null
  has-warned-low-memory_/bool := false

  /** Measures the memory that this process can still get. */
  use-process-memory -> none:
    statistics := List system.STATS-LIST-SIZE_
    probe = :: | collect/bool |
      system.process-stats --gc=collect statistics
      free/int := statistics[system.STATS-INDEX-SYSTEM-FREE-MEMORY]
      if heap-limit_:
        // The limit already leaves some memory for the others. The reserve of
        // the guard must not count twice.
        remaining := heap-limit_ - statistics[system.STATS-INDEX-RESERVED-MEMORY]
        free = min free (remaining + RESERVE)
      // The driver can't receive anything if there is no block for a frame.
      statistics[system.STATS-INDEX-SYSTEM-LARGEST-FREE] < FRAME-SIZE_ ? 0 : free

  /**
  Whether $size bytes are free.

  See $(has size now-us --collect --local [release]).
  */
  has size/int now-us/int --collect/bool=true --local/bool=false -> bool:
    return has size now-us --collect=collect --local=local: false

  /**
  Whether $size bytes are free.

  If $collect is true and free memory is below $size, collects garbage, but
    not too often. If memory is still short after collecting, calls $release;
    if $release returns true, collects once more and rechecks.
  If $local is true, a program of this device waits for the memory and
    collections are allowed more frequently.
  */
  has size/int now-us/int --collect/bool=true --local/bool=false [release] -> bool:
    if not probe or (probe.call false) >= size: return true
    if not collect: return false
    interval := local ? LOCAL-COLLECT-INTERVAL-US_ : COLLECT-INTERVAL-US_
    if collected-us_ and now-us - collected-us_ < interval: return false
    collected-us_ = now-us
    if (probe.call true) >= size: return true
    if release.call: return (probe.call true) >= size
    return false

  /** Logs a warning once when a connection is refused or dropped for low memory. */
  warn-low-memory_ -> none:
    if has-warned-low-memory_: return
    has-warned-low-memory_ = true
    (log.default.with-name "tcpip").warn "refusing TCP connection due to low memory; no further warnings will be issued"
