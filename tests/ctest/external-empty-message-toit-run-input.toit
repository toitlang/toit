// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import system
import system.external

EXTERNAL-ID ::= "toit.io/external-empty"
BIG ::= 1_000_000
// include/toit/toit.h: toit_err_t.
TOIT-OK ::= 0
TOIT-ERR-ERROR ::= 4

notifications := monitor.Channel 4

main:
  client := external.Client.open EXTERNAL-ID
  client.set-on-notify:: notifications.send it

  // Replies.
  expect-empty (client.request 1 #[0])  // (NULL, 0).
  expect-empty (client.request 2 #[0])  // (block, 0).
  reserved := reserved-memory
  expect-equals #[TOIT-ERR-ERROR] (client.request 3 #[0])  // (NULL, BIG).

  // Notifications.
  expect-equals #[TOIT-OK] (client.request 4 #[0])  // (NULL, 0).
  expect-empty notifications.receive
  expect-equals #[TOIT-OK] (client.request 5 #[0])  // (block, 0).
  expect-empty notifications.receive
  expect-equals #[TOIT-ERR-ERROR] (client.request 6 #[0])  // (NULL, BIG).
  // Nothing was sent: no notification arrives, and no external memory was
  // counted for the refused data.
  sleep --ms=200
  expect-null (notifications.receive --blocking=false)
  expect reserved-memory - reserved < BIG / 2

  client.close
  print "done"

expect-empty bytes/ByteArray -> none:
  expect-equals 0 bytes.size
  expect-equals #[] bytes
  expect-equals "" bytes.to-string  // A primitive that takes bytes.
  expect-equals #[1] (#[1] + bytes)

reserved-memory -> int:
  return (system.process-stats --gc)[system.STATS-INDEX-RESERVED-MEMORY]
