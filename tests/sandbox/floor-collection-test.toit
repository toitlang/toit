// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a sandbox whose messages are refused at the sandbox heap floor
  gets them through once the memory that keeps the system heap below the
  floor can be collected: a refused send collects the processes that have
  been idle for a second (Scheduler::collect_idle_for_floor, at most once a
  second).

A sandboxed client holds a large payload (on its heap) and calls a trusted
  provider with it. Another sandbox, the holder, took 200 KB of the
  simulated system heap, dropped it and waits forever, idle: it never
  collects its heap again. The client's sends are refused at the floor (the
  free memory above the floor is less than the payload, but more than the
  growth headroom, so the client's heap could still grow). Before, the
  client's own collections collected only its heap (none was for a failed
  allocation: its heap needed no new pages), so its sends stayed refused for
  as long as the holder was idle: the client gave up after 10 s and 3,500
  to 9,000 refusals. In a device soak (floor-stall round, two sandboxed
  workers) both workers made no progress for two minutes with the free
  system heap 1 KB under the floor: the idle trusted controller held about
  9 KB of garbage, and the stall ended only when the controller woke and
  collected its heap.
  Now the client's call succeeds once the holder has been idle for a second
  (about 900 refusals).

On the host the system heap is simulated (-Xsandbox_system_heap) and holds
  only the sandboxed heaps and their messages, so the idle holder of
  garbage is a sandbox here; on a device it can be any process.
*/

import expect show *
import .sandbox-util show *

PROGRAM ::= """
import monitor
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler ServiceClient

interface TestService:
  static SELECTOR ::= ServiceSelector
      --uuid="5d0c8e7a-2b14-4f39-9a6e-31c7f0b84d52"
      --major=1
      --minor=0
  echo-size data/List -> int
  static ECHO-SIZE-INDEX ::= 0
  step name/string -> int
  static STEP-INDEX ::= 1

class TestClient extends ServiceClient implements TestService:
  static SELECTOR ::= TestService.SELECTOR
  constructor selector/ServiceSelector=SELECTOR:
    super selector
  echo-size data/List -> int:
    return invoke_ TestService.ECHO-SIZE-INDEX data
  step name/string -> int:
    return invoke_ TestService.STEP-INDEX name

class TestProvider extends ServiceProvider implements ServiceHandler:
  // 0: the client prepares; 1: the holder has filled the heap.
  phase := 0
  ready := monitor.Latch
  filled := monitor.Latch

  constructor:
    super "test/floor-collection" --major=1 --minor=0
    provides TestService.SELECTOR --handler=this
  accepts-untrusted-clients -> bool:
    return true
  handle index/int arguments/any --gid/int --client/int -> any:
    if index == TestService.ECHO-SIZE-INDEX: return arguments.size
    if arguments == "ready" and not ready.has-value: ready.set true
    if arguments == "filled" and not filled.has-value: filled.set true
    return phase

main args:
  if args is Map:
    if args["role"] == "holder": holder args["kb"]
    else: client args["size"] args["give-up-ms"]
    return
  provider := TestProvider
  provider.install
  size := int.parse args[0]
  give-up-ms := int.parse args[1]
  services := [TestService.SELECTOR.uuid]
  client-arguments := {"role": "client", "size": size, "give-up-ms": give-up-ms}
  client-container := containers.start containers.current client-arguments --untrusted --services=services
  provider.ready.get
  holder-container := containers.start containers.current {"role": "holder", "kb": int.parse args[2]} --untrusted --services=services
  provider.filled.get
  provider.phase = 1
  client-container.wait
  holder-container.stop
  provider.uninstall

// Takes the given amount of heap, then drops it and waits forever without
// allocating: the garbage stays until another process collects this heap.
holder kb/int -> none:
  service := TestClient
  service.open
  list/List? := List kb: ByteArray 1_000
  print "holder: \$list.size KB"
  service.step "filled"
  list = null
  (monitor.Latch).get

client size/int give-up-ms/int -> none:
  service := TestClient
  service.open
  // On the heap: a send copies it (an external byte array would be moved
  // into the message, and lost with a refused one).
  payload := List size / 1_000: ByteArray 1_000
  while (service.step "ready") == 0: sleep --ms=5
  start := Time.monotonic-us
  refused := 0
  while true:
    exception := catch:
      service.echo-size payload
      print "client: sent after \$refused refusals"
      return
    if exception != "QUOTA_EXCEEDED": throw exception
    refused++
    if Time.monotonic-us - start > give-up-ms * 1000:
      print "client: gave up after \$refused refusals"
      return
    sleep --ms=1
"""

SYSTEM-HEAP ::= 1_000_000
FLOOR ::= 300_000
HEADROOM ::= 50_000
// Below the message quota of a sandbox (256 KB on the host); more than the
// room above the floor while the holder holds its garbage, less than
// without it.
PAYLOAD ::= 250_000
HOLDER-KB ::= 200
// The holder never wakes: without a collection of every process the client
// gives up.
GIVE-UP-MS ::= 10_000

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    source := "$dir/floor-collection-main.toit"
    write-file source PROGRAM
    result := run-process [toit-run,
        "-Xsandbox_heap_floor=$FLOOR", "-Xsandbox_system_heap=$SYSTEM-HEAP",
        "-Xsandbox_growth_headroom=$HEADROOM",
        source, "$PAYLOAD", "$GIVE-UP-MS", "$HOLDER-KB"]
        --timeout-ms=60_000
    print result.output
    expect-equals 0 result.exit-code
    lines := (result.output.split "\n").filter: it.starts-with "holder: " or it.starts-with "client: "
    expect-equals 2 lines.size
    expect-equals "holder: $HOLDER-KB KB" lines[0]
    expect (lines[1].starts-with "client: sent after ")
    // The client was refused at the floor before it got through.
    refused := int.parse (lines[1].split " ")[3]
    expect refused > 0
  print "floor-collection-test OK"
