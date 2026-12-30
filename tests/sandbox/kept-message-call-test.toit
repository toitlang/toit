// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a process that can't take its messages for lack of memory sends
  no RPC requests until it can again.

A message whose handler runs out of memory is kept and handled again first
  by the next message processing; the messages behind it stay in the mailbox
  (process-messages_ in lib/core/message_.toit). A call made meanwhile
  can't take its reply: its task processes the messages while it waits and
  gets OUT_OF_MEMORY. Before, the call sent its request anyway, so a
  process that caught the error and called again (as programs that handle
  out-of-memory errors do) piled up a reply per call in its mailbox, in the
  system's memory. On a device (two-worker-stability round, two sandboxed
  workers of a trusted controller on a classic ESP32) a worker piled up
  12 to 20 KB of replies during a WiFi connect, which took the system heap
  from the growth mark to the sandbox heap floor (so neither worker could
  grow to handle its messages, and both workers' sends were refused); then
  the controller's replies were refused and the worker was ended with exit
  code 244 (reply lost). Its restart started into the same shortage: 11 to
  25 such deaths in 45 minutes in 5 of 18 soaks.
  Now the call processes the pending messages first, and fails with
  OUT_OF_MEMORY before it sends its request while that still runs out of
  memory.

Here a sandboxed client stands in for the worker: its reply handler throws
  OUT_OF_MEMORY while it is "starved" (the kept message), and it calls a
  trusted provider CALLS times, catching the errors. Then it is fed again
  and asks the provider how many echo requests it handled. Before, every
  call sent its request: the provider handled 16 to 93 of the 100 (the
  others met its broker's limit of 8 unprocessed requests per sandboxed
  client, which in some runs also refused the client's final call); now
  it handles 1, the request of the call whose reply was kept.
*/

import expect show *
import .sandbox-util show *

PROGRAM ::= """
import rpc
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler ServiceClient

interface TestService:
  static SELECTOR ::= ServiceSelector
      --uuid="8b4f2c61-0e7d-4a35-9c18-d2f6a0b3e947"
      --major=1
      --minor=0
  echo data/any -> any
  static ECHO-INDEX ::= 0
  received -> int
  static RECEIVED-INDEX ::= 1

class TestClient extends ServiceClient implements TestService:
  static SELECTOR ::= TestService.SELECTOR
  constructor selector/ServiceSelector=SELECTOR:
    super selector
  echo data/any -> any:
    return invoke_ TestService.ECHO-INDEX data
  received -> int:
    return invoke_ TestService.RECEIVED-INDEX null

class TestProvider extends ServiceProvider implements ServiceHandler:
  echoes := 0
  constructor:
    super "test/kept-message-call" --major=1 --minor=0
    provides TestService.SELECTOR --handler=this
  accepts-untrusted-clients -> bool:
    return true
  handle index/int arguments/any --gid/int --client/int -> any:
    if index == TestService.ECHO-INDEX:
      echoes++
      return arguments
    return echoes

// The RPC reply handler of the client: out of memory while starved.
class StarvingReplies implements SystemMessageHandler_:
  starved := false
  on-message type gid pid message -> none:
    if starved: throw "OUT_OF_MEMORY"
    rpc.Rpc.instance.on-message type gid pid message

main args:
  if args is Map:
    client args["calls"] args["size"]
    return
  provider := TestProvider
  provider.install
  calls := int.parse args[0]
  size := int.parse args[1]
  container := containers.start containers.current {"calls": calls, "size": size}
      --untrusted
      --services=[TestService.SELECTOR.uuid]
  print "exit: \$container.wait"
  provider.uninstall

client calls/int size/int -> none:
  service := TestClient
  service.open
  // On the heap: a send copies it (an external byte array would be moved
  // into the request).
  payload := List size / 1_000: ByteArray 1_000
  service.echo payload
  before := service.received
  replies := StarvingReplies
  set-system-message-handler_ SYSTEM-RPC-REPLY_ replies
  replies.starved = true
  failed := 0
  calls.repeat:
    exception := catch: service.echo payload
    if exception != "OUT_OF_MEMORY": throw "unexpected: \$exception"
    failed++
  // Fed again: the next call handles the kept reply and the ones behind it.
  replies.starved = false
  print "client: \$failed failed, \$(service.received - before) requests handled"
"""

CALLS ::= 100
SIZE ::= 10_000

main args:
  toit-run := args[0]
  with-tmp-directory: | dir |
    source := "$dir/kept-message-call-main.toit"
    write-file source PROGRAM

    result := run-process [toit-run, source, "$CALLS", "$SIZE"] --timeout-ms=60_000
    print result.output
    expect-equals 0 result.exit-code
    expect-equals ["client: $CALLS failed, 1 requests handled", "exit: 0"] (lines-of result.output)
  print "kept-message-call-test OK"

lines-of output/string -> List:
  return ((output.split "\n").map: without-sandbox-prefix it).filter: it.starts-with "client: " or it.starts-with "exit: "
