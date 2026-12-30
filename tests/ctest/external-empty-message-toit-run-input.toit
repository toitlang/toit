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
  // (NULL, BIG). The old code replied an unusable byte array: comparing it
  // threw. Its result is checked after the memory, below.
  reply3 := client.request 3 #[0]
  error3 := catch: expect-equals #[TOIT-ERR-ERROR] reply3
  reply3 = null

  // Notifications.
  expect-equals #[TOIT-OK] (client.request 4 #[0])  // (NULL, 0).
  expect-empty notifications.receive
  expect-equals #[TOIT-OK] (client.request 5 #[0])  // (block, 0).
  expect-empty notifications.receive
  reply6 := client.request 6 #[0]  // (NULL, BIG).
  sleep --ms=200
  stray := notifications.receive --blocking=false
  stray-arrived := stray != null
  stray = null
  // First the memory: no external memory stays counted for the refused data
  // once nothing refers to it (reserved-memory collects garbage first). The
  // old code counted BIG for each of the two and never released it.
  expect reserved-memory - reserved < BIG / 2
  // Then the results: both were refused, and nothing was sent.
  expect-null error3
  expect-not stray-arrived
  expect-equals #[TOIT-ERR-ERROR] reply6

  client.close
  print "done"

expect-empty bytes/ByteArray -> none:
  expect-equals 0 bytes.size
  expect-equals #[] bytes
  expect-equals "" bytes.to-string  // A primitive that takes bytes.
  expect-equals #[1] (#[1] + bytes)

reserved-memory -> int:
  return (system.process-stats --gc)[system.STATS-INDEX-RESERVED-MEMORY]
