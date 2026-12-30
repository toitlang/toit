// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that the messages queued at a sandboxed process are bounded by the
  sandbox heap floor, and that a reply that its mailbox refuses fails the
  sandbox's call instead of leaving it waiting.

A sandboxed client calls a trusted provider and then doesn't process its
  messages until the provider has replied. Meanwhile the provider sends it
  user messages until a send fails, then replies.
- Without the floor, the client's mailbox (quota of 4 messages per sender:
  16 in total) is full after 16 messages; the reply is refused. Before, it
  was dropped: the call waited until its deadline (DEADLINE_EXCEEDED).
  Now the client gets an error reply and the call fails with
  QUOTA_EXCEEDED; its next call works.
- With the floor (simulated system heap of 600 KB, 400 KB floor), the
  messages (10 KB each) stop at the floor: at most (600 KB - 400 KB) / 10 KB
  of them, long before the quotas (here 256 messages, 4 MB on the host).
  Before, the floor didn't apply to messages: the provider could queue 100
  (its limit here, 1 MB) at the client.

Both ends of the client's pause are handshakes, not durations. Sending
  doesn't process messages, so the client tells the provider when it has
  stopped processing them (a "go" message; the provider fills only then),
  and it learns that the provider has replied by sending to a beacon (a
  trusted container whose service it opened): the provider stops the beacon
  once the client's mailbox holds the error reply (or the reply), and a send
  to the stopped beacon fails. Before, the client spun for 1.5 s: on a
  loaded machine the provider could reply after that, and the fill could
  arrive while the client still processed its messages.
*/

import expect show *
import .sandbox-util show *

PROGRAM ::= """
import monitor
import system
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler ServiceClient

interface TestService:
  static SELECTOR ::= ServiceSelector
      --uuid="9b7e2d14-58c3-4f6a-a1d0-7c3e5b2f8e91"
      --major=1
      --minor=0
  call pid/int limit/int size/int -> ByteArray
  static CALL-INDEX ::= 0

class TestClient extends ServiceClient implements TestService:
  static SELECTOR ::= TestService.SELECTOR
  constructor selector/ServiceSelector=SELECTOR:
    super selector
  call pid/int limit/int size/int -> ByteArray:
    return invoke_ TestService.CALL-INDEX [pid, limit, size]

// The beacon's service has no methods: the client opens it to be allowed to
// send to the beacon.
BEACON-SELECTOR ::= ServiceSelector
    --uuid="2f6c9a3e-41d7-4b0e-9c58-a7e3d1f20b64"
    --major=1
    --minor=0

class BeaconClient extends ServiceClient:
  constructor:
    super BEACON-SELECTOR

class BeaconProvider extends ServiceProvider implements ServiceHandler:
  constructor:
    super "test/beacon" --major=1 --minor=0
    provides BEACON-SELECTOR --handler=this
  accepts-untrusted-clients -> bool:
    return true
  handle index/int arguments/any --gid/int --client/int -> any:
    return null

// The messages the client sends to the beacon; the beacon drops them.
PROBE-TYPE ::= 101
// The message the client sends to the provider when it has stopped
// processing its messages.
GO-TYPE ::= 102

class DropHandler implements SystemMessageHandler_:
  on-message type gid pid message -> none:
    return

class GoHandler implements SystemMessageHandler_:
  go/monitor.Latch ::= monitor.Latch
  on-message type gid pid message -> none:
    if not go.has-value: go.set true

beacon_/containers.Container? := null
go-handler_/GoHandler? := null

class TestProvider extends ServiceProvider implements ServiceHandler:
  constructor:
    super "test/reply" --major=1 --minor=0
    provides TestService.SELECTOR --handler=this
  accepts-untrusted-clients -> bool:
    return true
  handle index/int arguments/any --gid/int --client/int -> any:
    pid/int := arguments[0]
    limit/int := arguments[1]
    size/int := arguments[2]
    if limit == 0: return ByteArray size
    // Fills the mailbox only once the client doesn't process it.
    go-handler_.go.get
    sent := 0
    while sent < limit:
      if not process-send_ pid 100 (ByteArray size): break
      sent++
    print "fill: \$sent"
    // The reply is sent when this method has returned. Once the client's
    // mailbox holds it or the error reply in its place (one message more
    // than the fill), the client may process its messages again. The limit
    // only detects a reply that is lost.
    task::
      catch:
        with-timeout --ms=20_000:
          while true:
            stats := system.process-stats gid pid
            if not stats or stats[system.STATS-INDEX-PROCESS-MESSAGE-COUNT] > sent: break
            sleep --ms=1
      beacon_.stop
    // The reply is twice as large as each message: the probes that the
    // beacon takes after the fill can't make room for it above the floor.
    return ByteArray size * 2

main args:
  if args is Map:
    if args["role"] == "beacon":
      set-system-message-handler_ PROBE-TYPE DropHandler
      beacon := BeaconProvider
      beacon.install
      return  // Serves until it is stopped.
    client args["size"]
    return
  go-handler_ = GoHandler
  set-system-message-handler_ GO-TYPE go-handler_
  provider := TestProvider
  provider.install
  size := int.parse args[0]
  messages := int.parse args[1]
  beacon_ = containers.start containers.current {"role": "beacon"}
  container := containers.start containers.current {"role": "client", "size": size}
      --untrusted
      --services=[TestService.SELECTOR.uuid, BEACON-SELECTOR.uuid]
      --quotas={"mailbox-messages": messages}
  container.wait
  provider.uninstall

/**
Sends the message like process-send_, but returns the error instead of
  throwing it (a string the VM has: nothing is allocated).
*/
send-or-error_ pid/int type/int message -> any:
  #primitive.core.process-send:
    return it

/**
Whether the beacon is still there. Doesn't process this process's messages
  and doesn't allocate.
*/
beacon-alive pid/int -> bool:
  result := send-or-error_ pid PROBE-TYPE null
  // A send to a process that is gone returns false, or fails with
  // PERMISSION_DENIED (the grant to send to it is gone too). Any other
  // error (its mailbox is full, the floor) means it is there.
  return result != false and result != "PERMISSION_DENIED"

client size/int -> none:
  service := TestClient
  service.open
  beacon := BeaconClient
  beacon.open
  beacon-pid/int := beacon._pid_
  pid := Process.current.id
  done := monitor.Latch
  task::
    exception := catch:
      // Only detects a call that waits forever.
      with-timeout --ms=40_000:
        done.set (service.call pid 100 size).size
    if exception: done.set exception
  // Lets the task send the request; it processes the messages one last time
  // when it suspends to wait for the reply. From here on, nothing processes
  // them until the beacon is gone.
  yield
  expect-go (process-send_ service._pid_ GO-TYPE null)
  while beacon-alive beacon-pid:
    // Each probe is a message at the beacon until it takes it, charged
    // against the floor like the fill: not too many. Nothing here allocates
    // while the provider fills the mailbox (no Time.monotonic-us: a large
    // integer with 32-bit words): a sandbox heap that grows then is only
    // counted afterwards (Process::count_simulated_heap) and can take the
    // system heap below the floor.
    10_000.repeat: null
  print "call: \$done.get"
  print "next call: \$((service.call pid 0 0).size)"

expect-go sent/bool -> none:
  if not sent: throw "the go message was not delivered"
"""

SYSTEM-HEAP ::= 600_000
FLOOR ::= 400_000
MESSAGE-SIZE ::= 10_000

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    source := "$dir/reply-to-full-sandbox-main.toit"
    write-file source PROGRAM

    // The quota: 16 small messages fill the client's mailbox.
    output := run toit-run source [] "16" "4"
    expect-equals ["fill: 16", "call: QUOTA_EXCEEDED", "next call: 0"] (outcomes output)

    // The floor: 10 KB messages stop at the floor, at most as many as the
    // floor leaves room for (the client's heap is in the simulated system
    // heap too, so fewer may fit). The quotas would take 256, the provider's
    // limit 100.
    output = run toit-run source ["-Xsandbox_heap_floor=$FLOOR", "-Xsandbox_system_heap=$SYSTEM-HEAP"] "$MESSAGE-SIZE" "64"
    results := outcomes output
    expect-equals 3 results.size
    fill := int.parse results[0][6..]
    expect 1 <= fill <= (SYSTEM-HEAP - FLOOR) / MESSAGE-SIZE
    expect-equals ["call: QUOTA_EXCEEDED", "next call: 0"] results[1..]
  print "reply-to-full-sandbox-test OK"

run toit-run/string source/string flags/List size/string messages/string -> string:
  result := run-process [toit-run] + flags + [source, size, messages] --timeout-ms=55_000
  print result.output
  expect-equals 0 result.exit-code
  return result.output

outcomes output/string -> List:
  result := []
  (output.split "\n").do: | raw/string |
    line := without-sandbox-prefix raw
    if line.starts-with "fill: " or line.starts-with "call: " or line.starts-with "next call: ":
      result.add line
  return result
