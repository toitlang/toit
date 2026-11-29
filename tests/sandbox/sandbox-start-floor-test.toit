// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the sandbox heap floor at the start of a sandboxed container: the
  order of the floor's levels, the collection before a refusal, and the
  growing delay of a sandboxed program that keeps running out of memory.

The levels of the free system heap (docs/sandbox-policy.md, "Quotas"):
  messages of sandboxes stop at the floor, sandboxed heaps stop growing at
  the floor plus the growth headroom (the growth mark), and a sandboxed
  start needs the growth mark plus the start bytes. Here (host, simulated
  system heap of 600 KB, 200 KB floor, 100 KB headroom, 100 KB start):
  heaps stop growing at 300 KB free, a start needs 400 KB.

- A sandbox that grows as far as it can holds less than 300 KB (before,
  sandboxed heaps grew down to the floor itself). Messages queued at it
  (50 KB, from the trusted driver) still go below the growth mark, down to
  the floor. A sandboxed start is refused with QUOTA_EXCEEDED, after a
  collection that can't free what the holder keeps; a trusted container
  starts. After the holder stopped, the sandbox starts again.
- A sandbox that grew and dropped what it held (its heap pages are free,
  but not given back): the start collects every process's garbage first
  and then starts. Before, it was refused.
- A sandboxed run that ran out of memory makes the next sandboxed start of
  its program wait 1 s after the failure, the next one 2 s.
- Without the floor nothing changes: every start is admitted.

Nothing here depends on how fast the machine is. The holders spin (they
  don't take messages) until the driver stops them, and the one that drops
  what it held says so with a message. The delays are checked against the
  times the driver measured around each run: a refusal must come before
  the delay has passed since the end of the failed run, an admission after
  it has passed since its start (the failure was in between); a slow
  machine can only make a check vacuous, not fail it. Before, the holders
  spun for 5 s, the driver gave the holder 200 ms to drop its memory, and
  the delays were checked 1.1 s and 2.2 s after the failure.
*/

import expect show *
import .sandbox-util show *

PROGRAM ::= """
import monitor
import system
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler ServiceClient

interface ReadyService:
  static SELECTOR ::= ServiceSelector
      --uuid="3d0a8c6e-6a51-4c0f-9f1e-1c2b7a4e5d60"
      --major=1
      --minor=0
  ready size/int pid/int -> none
  static READY-INDEX ::= 0

class ReadyClient extends ServiceClient implements ReadyService:
  static SELECTOR ::= ReadyService.SELECTOR
  constructor selector/ServiceSelector=SELECTOR:
    super selector
  ready size/int pid/int -> none:
    invoke_ ReadyService.READY-INDEX [size, pid]

class ReadyProvider extends ServiceProvider implements ServiceHandler:
  channel := monitor.Channel 1
  constructor:
    super "test/ready" --major=1 --minor=0
    provides ReadyService.SELECTOR --handler=this
  accepts-untrusted-clients -> bool:
    return true
  handle index/int arguments/any --gid/int --client/int -> any:
    channel.send arguments
    return null

// The message of a holder that dropped what it held.
DROPPED-TYPE ::= 102

class DroppedHandler implements SystemMessageHandler_:
  dropped/monitor.Latch ::= monitor.Latch
  on-message type gid pid message -> none:
    if not dropped.has-value: dropped.set true

// The bounds of the last run of the "die" role (Time.monotonic-us).
die-start_/int := 0
die-end_/int := 0

main args:
  if args is Map:
    role := args["role"]
    if role == "small": return
    if role == "hold": hold --keep
    if role == "garbage": hold --no-keep
    if role == "die": die
    return
  floor := args.size > 0
  provider := ReadyProvider
  provider.install
  dropped-handler := DroppedHandler
  set-system-message-handler_ DROPPED-TYPE dropped-handler

  if not floor:
    // Without the floor every start is admitted.
    print "die: \$(start "die" --untrusted)"
    print "die: \$(start "die" --untrusted)"
    provider.uninstall
    return

  print "small: \$(start "small" --untrusted)"

  // A sandbox holds as much as it can: less than the growth mark leaves.
  holder := start-holder "hold"
  ready := provider.channel.receive
  print "holder ready: \$(ready[0] > 150 and ready[0] <= 300)"
  // A sandboxed start is refused, a trusted one isn't.
  print "small while held: \$(start "small" --untrusted)"
  print "trusted while held: \$(start "small" --untrusted=false)"
  // Messages queued at the holder go below the growth mark (it spins and
  // doesn't take them).
  print "filled: \$(fill ready[1])"
  stop holder ready[1]
  print "small after: \$(start-when-released)"

  // A sandbox grew and dropped it: the start collects its garbage first.
  garbage := start-holder "garbage"
  ready = provider.channel.receive
  with-timeout --ms=30_000: dropped-handler.dropped.get
  print "garbage ready: \$(ready[0] > 150 and ready[0] <= 300)"
  print "small after collecting: \$(start "small" --untrusted)"
  stop garbage ready[1]
  start-when-released

  // A sandboxed run that runs out of memory: the next start of the program
  // (every role is this program) waits 1 s, after the second failing run in
  // a row 2 s. The probes run the "small" role, which doesn't fail.
  print "die 1: \$(run-die)"
  print "die 1 delay: \$(check-delay 1_000)"
  print "die 2: \$(run-die)"
  print "die 2 delay: \$(check-delay 2_000)"
  provider.uninstall

/** Starts the role and returns its exit code, or the error of the start. */
start role/string --untrusted/bool -> any:
  exception := catch:
    container := containers.start containers.current {"role": role}
        --untrusted=untrusted
        --services=[ReadyService.SELECTOR.uuid]
        --quotas={"heap": 2_000_000}
    return container.wait
  return exception

/** Runs the "die" role, noting when the run started and ended. */
run-die -> any:
  die-start_ = Time.monotonic-us
  result := start "die" --untrusted
  die-end_ = Time.monotonic-us
  return result

/**
Probes with sandboxed starts of the "small" role, from right after the last
  "die" run, until one is admitted. Each outcome must agree with a delay of
  \$delay-ms after the failure of that run, which was between its start and
  its end: a refusal must come before the delay has passed since the end,
  an admission after it has passed since the start. Returns "ok" or what
  disagreed.
*/
check-delay delay-ms/int -> string:
  delay-us := delay-ms * 1_000
  deadline := Time.monotonic-us + 30_000_000
  refusals := 0
  while Time.monotonic-us < deadline:
    probe-start := Time.monotonic-us
    result := start "small" --untrusted
    probe-end := Time.monotonic-us
    if result == 0:
      if probe-end - die-start_ < delay-us:
        return "admitted \$((probe-end - die-start_) / 1_000) ms after the start of the run"
      // In a normal run, the first probe comes right after the run and is
      // refused.
      print "[admitted after \$refusals refusals, \$((probe-end - die-end_) / 1_000) ms after the run]"
      return "ok"
    if result != "QUOTA_EXCEEDED": return "unexpected \$result"
    if probe-start - die-end_ >= delay-us:
      return "refused \$((probe-start - die-end_) / 1_000) ms after the end of the run"
    refusals++
    sleep --ms=100
  return "never admitted"

/**
Stops the [container] and waits until its process [pid] is gone (the
  container's stop doesn't wait for that).
*/
stop container/containers.Container pid/int -> none:
  container.stop
  container.wait
  while system.process-stats container.gid pid: sleep --ms=10

/**
Starts the "small" role until the memory of a stopped sandbox is released,
  and returns the result of the last start.
A stopped container's process is gone from the process table before its
  memory is released (Scheduler::terminate_process), and nothing tells the
  driver when that is done. A start refused for lack of memory is tried
  again for at most 30 s.
*/
start-when-released -> any:
  deadline := Time.monotonic-us + 30_000_000
  while true:
    result := start "small" --untrusted
    if result != "QUOTA_EXCEEDED" or Time.monotonic-us > deadline: return result
    sleep --ms=20

start-holder role/string -> containers.Container:
  // The run time limit only ends a holder that the driver doesn't stop.
  return containers.start containers.current {"role": role}
      --untrusted
      --services=[ReadyService.SELECTOR.uuid]
      --quotas={"heap": 2_000_000, "run-time-ms": 60_000}

/** Queues five 10 KB messages at the process [pid]; returns how many it took. */
fill pid/int -> int:
  sent := 0
  5.repeat:
    if process-send_ pid 100 (ByteArray 10_000): sent++
  return sent

/**
Grows the heap in 1 KB byte arrays until it can't, tells the driver how
  many it kept (it drops 80, so that it can call and take the messages)
  and its pid, and spins without taking messages or allocating until the
  driver stops it (a process that spins is killed when it is preempted).
  Keeps the arrays if \$keep, else drops them after the call and tells the
  driver with a message.
*/
hold --keep/bool -> none:
  client := ReadyClient
  client.open
  list/List? := []
  catch: while true: list.add (ByteArray 1_000)
  // Room for the calls below and for the messages it takes.
  80.repeat: if not list.is-empty: list.remove-last
  size := list.size
  client.ready size Process.current.id
  if not keep:
    // Dropped after the call, so that no collection gives the pages back
    // before the driver starts the next sandbox (nothing below allocates).
    list = null
    process-send_ client._pid_ DROPPED-TYPE null
  while list == null or list.size >= 0: null

/** Allocates until it runs out of memory, and dies of it. */
die -> none:
  list := []
  while true: list.add (ByteArray 1_000)
"""

FLAGS ::= ["-Xsandbox_heap_floor=200000", "-Xsandbox_system_heap=600000", "-Xsandbox_growth_headroom=100000",
         "-Xsandbox_start_bytes=100000"]

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    source := "$dir/sandbox-start-floor-main.toit"
    write-file source PROGRAM

    output := run toit-run source FLAGS ["floor"]
    expect-equals [
      "small: 0",
      "holder ready: true",
      "small while held: QUOTA_EXCEEDED",
      "trusted while held: 0",
      "filled: 5",
      "small after: 0",
      "garbage ready: true",
      "small after collecting: 0",
      "die 1: 1",
      "die 1 delay: ok",
      "die 2: 1",
      "die 2 delay: ok",
    ] (outcomes output)
    expect (output.contains "[sandbox start refused: ")

    output = run toit-run source [] []
    expect-equals ["die: 1", "die: 1"] (outcomes output)
    expect-not (output.contains "[sandbox start refused: ")
  print "sandbox-start-floor-test OK"

run toit-run/string source/string flags/List arguments/List -> string:
  result := run-process [toit-run] + flags + [source] + arguments --timeout-ms=100_000
  print result.output
  expect-equals 0 result.exit-code
  return result.output

/** The driver's outcome lines. */
outcomes output/string -> List:
  result := []
  output.split "\n": | line/string |
    if line.starts-with "small" or line.starts-with "holder" or line.starts-with "trusted"
        or line.starts-with "die" or line.starts-with "filled" or line.starts-with "garbage":
      result.add line
  return result
