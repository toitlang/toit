// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system
import system.external

EXTERNAL-ID ::= "toit.io/external-gc-hand-off"

gc-count -> int:
  return (system.process-stats)[system.STATS-INDEX-GC-COUNT]

// The external service answers a request on threads of its own, which call
// `toit_gc` and `toit_malloc` many times at the same time; it replies when
// all of them are done (and fails the test if a call was not served).
main:
  client := external.Client.open EXTERNAL-ID

  // Idle: this process waits for the reply. The collections that the
  // foreign threads request run on a scheduler thread and collect it.
  5.repeat:
    garbage := List 200: ByteArray 100
    expect-equals 200 garbage.size
    before := gc-count
    expect-equals #[1] (client.request 0 #[20])
    expect (gc-count > before)

  // Busy: another task allocates while the requests come in; the requests
  // preempt this process to get a scheduler thread.
  done := false
  task::
    while not done:
      garbage := List 50: ByteArray 64
      yield
  5.repeat:
    expect-equals #[1] (client.request 0 #[20])
  done = true

  client.close
