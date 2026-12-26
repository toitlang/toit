// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A request must not get lost if there isn't enough memory to handle it.

The process that sent it would wait forever for the reply.
*/

import expect show *

class Handler implements SystemMessageHandler_:
  failures/int := ?
  exception/string
  calls/int := 0
  handled/List ::= []

  constructor .failures --.exception:

  on-message type/int gid/int pid/int message/any -> none:
    calls++
    if failures > 0:
      failures--
      throw exception
    handled.add message

send handler/Handler message -> none:
  set-system-message-handler_ SYSTEM-RPC-REQUEST_ handler
  process-send_ Process.current.id SYSTEM-RPC-REQUEST_ message
  // Processing messages can throw the exception in this task.
  10.repeat: catch: sleep --ms=5

main:
  ["OUT_OF_MEMORY", "ALLOCATION_FAILED", "MALLOC_FAILED"].do: | exception/string |
    handler := Handler 3 --exception=exception
    send handler [1, 2]
    expect-structural-equals [[1, 2]] handler.handled
    expect-equals 4 handler.calls

  // Other exceptions would occur again.
  handler := Handler 1 --exception="SOMETHING_ELSE"
  send handler [1, 2]
  expect-equals 1 handler.calls
  send handler [3]
  expect-structural-equals [[3]] handler.handled
