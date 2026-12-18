// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import system.external

EXTERNAL-ID ::= "toit.io/external-foreign-thread"

// The external service answers every request on a thread of its own,
// which calls `toit_gc`, the allocation wrappers, and sends a notification
// and the reply (or the failure).
main:
  notifications := monitor.Channel 1
  client := external.Client.open EXTERNAL-ID
  client.set-on-notify:: notifications.send it

  garbage := []
  20.repeat: | i |
    // Give the collections something to do.
    100.repeat: garbage.add (ByteArray 100)
    garbage = []

    data := ByteArray 10 + i: it + i
    response := client.request 0 data
    expect-equals data response
    expect-equals data notifications.receive

    expect-throw "FOREIGN_FAIL": client.request 1 data

  client.close
