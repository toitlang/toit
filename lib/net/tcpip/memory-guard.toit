// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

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
  there fails. The stack therefore asks before it takes memory that it can do
  without: it drops packets that a peer sends again or that may be lost, and
  refuses new connections.

Without a $probe the memory is unlimited.
*/
class MemoryGuard:
  /** Free memory that must remain when the stack keeps data that it could drop. */
  static OPTIONAL-RESERVE ::= 8 * 1024
  /** Free memory that must remain when the stack does what an application waits for. */
  static REQUIRED-RESERVE ::= 4 * 1024

  static SAMPLE-INTERVAL-US_ ::= 50_000
  static LOW-SAMPLE-INTERVAL-US_ ::= 5_000
  static COLLECT-INTERVAL-US_ ::= 250_000

  /**
  Returns the free memory in bytes, or 0 if no block is large enough for a frame.

  Called with a boolean that says whether to collect garbage first.
  */
  probe/Lambda? := null

  static FRAME-SIZE_ ::= 1600

  free_/int := 0
  sampled-us_/int? := null
  collected-us_/int? := null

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
        free = min free (remaining + OPTIONAL-RESERVE)
      // The driver can't receive anything if there is no block for a frame.
      statistics[system.STATS-INDEX-SYSTEM-LARGEST-FREE] < FRAME-SIZE_ ? 0 : free

  /**
  Whether $size bytes can be taken, so that $reserve bytes remain free.

  Subtracts the bytes from the estimate if they can. The memory is only
    measured from time to time.
  */
  take size/int now-us/int --reserve/int=OPTIONAL-RESERVE -> bool:
    if not probe: return true
    if not has_ (size + reserve) now-us: return false
    free_ -= size
    return true

  /**
  Whether $size bytes are free. If not, collects garbage, at most four times per second.

  Calls $release before that. It can give up memory that isn't needed urgently.
  */
  has size/int now-us/int [release] -> bool:
    if not probe or has_ size now-us: return true
    if collected-us_ and now-us - collected-us_ < COLLECT-INTERVAL-US_: return false
    collected-us_ = now-us
    release.call
    sample_ now-us --collect
    return free_ >= size

  has_ size/int now-us/int -> bool:
    age := sampled-us_ ? now-us - sampled-us_ : SAMPLE-INTERVAL-US_
    if age >= SAMPLE-INTERVAL-US_ or (free_ < size and age >= LOW-SAMPLE-INTERVAL-US_):
      sample_ now-us --no-collect
    return free_ >= size

  sample_ now-us/int --collect/bool -> none:
    free_ = probe.call collect
    sampled-us_ = now-us
