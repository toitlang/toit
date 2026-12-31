// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a cross-process garbage collection waits for the running processes.

The collecting thread asks the other threads to stop. It used to count threads
  that it hadn't asked, like one that wanted to start a process. It then
  continued before the threads that run a process had stopped, and didn't
  collect their processes.

Needs three scheduler threads: one that collects, one that runs a process, and
  one that starts processes. With fewer threads the test always succeeds.
*/

import crypto.sha256
import expect show *
import system

COLLECTIONS ::= 40
TICKERS ::= 8

// Any type a process may send.
TYPE-STOP ::= 4712

class StopHandler implements SystemMessageHandler_:
  is-stopped/bool := false

  on-message type/int gid/int pid/int message/any -> none:
    is-stopped = true

main:
  // Processes that are started all the time.
  tickers := List TICKERS: spawn:: until-stopped: sleep --ms=1
  busy := spawn:: be-busy
  // Let the busy process start.
  sleep --ms=200

  before := full-gc-count busy
  COLLECTIONS.repeat:
    system.process-stats --gc
    // Give the other process the time to continue.
    sleep --ms=25
  collections := (full-gc-count busy) - before

  (tickers + [busy]).do: process-send_ it.id TYPE-STOP null

  print "The busy process was collected $collections times"
  // A thread that isn't scheduled by the operating system for a long time can
  // be missed.
  expect collections >= COLLECTIONS * 3 / 4

/** Calls the $block again and again, until another process sends a message. */
until-stopped [block] -> none:
  handler := StopHandler
  set-system-message-handler_ TYPE-STOP handler
  while not handler.is-stopped:
    block.call
    yield

/**
Is inside of a primitive that takes some milliseconds almost all the time, and
  thus doesn't stop at once. Doesn't allocate enough to trigger collections.
*/
be-busy -> none:
  data := ByteArray 2_000_000
  until-stopped: sha256.sha256 data

/**
Returns the number of full collections of the $process.

A running process only publishes its statistics after somebody has asked for
  them, and when it stops the next time. A collection stops it.
*/
full-gc-count process/Process -> int:
  // The process was started by this one, so it is in the same group.
  group := (system.process-stats)[system.STATS-INDEX-GROUP-ID]
  system.process-stats group process.id
  // Stopping can fail, since a collection doesn't wait forever.
  3.repeat:
    system.process-stats --gc
    sleep --ms=25
  return (system.process-stats group process.id)[system.STATS-INDEX-FULL-GC-COUNT]
