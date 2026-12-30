// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that sandboxed senders together can't fill the mailbox of a receiver
  with mailbox quotas: they get at most (RECEIVER_FACTOR - 1) times its
  quotas, the rest stays for trusted senders (see "Mailbox shares" in
  docs/sandbox-policy.md). Without that bound, four sandboxed groups (alive
  or exited: their queued messages stay) filled the whole mailbox and every
  trusted sender's message to it was dropped, RPC replies included
  (review of fix/hardening-dec26, O1).

Two trusted providers never process their messages: Q, launched with a
  mailbox quota of 4 messages (its mailbox holds 16, the sandboxes together
  12), and U without quotas. Five sandboxed containers (quota 16 messages),
  started one after the other, each fill Q and U until QUOTA_EXCEEDED, then
  print and use discovery. Each group's share of Q is at most Q's quota (4),
  so the first three fill the sandboxes' 12 and the last two get nothing at
  Q; at U each gets its whole quota. Then the trusted driver gets exactly
  the remaining 4 messages through to Q.
*/

import expect show *
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler
import system.api.service-discovery show ServiceDiscoveryServiceClient

ROLE-KEY ::= "role"
INDEX-KEY ::= "index"
USER-MESSAGE-TYPE ::= 100
QUOTA ::= 16
QUOTAS ::= {"mailbox-messages": QUOTA}
Q-QUOTA ::= 4
RECEIVER-FACTOR ::= 4
SANDBOXES ::= 5

Q-SELECTOR ::= ServiceSelector --uuid="5c2e8f14-9a3d-4b7e-8f61-2d9a0b4c7e01" --major=1 --minor=0
U-SELECTOR ::= ServiceSelector --uuid="5c2e8f14-9a3d-4b7e-8f61-2d9a0b4c7e02" --major=1 --minor=0

class StuckProvider extends ServiceProvider implements ServiceHandler:
  constructor name/string selector/ServiceSelector:
    super name --major=1 --minor=0
    provides selector --handler=this

  accepts-untrusted-clients -> bool:
    return true

  handle index/int arguments/any --gid/int --client/int -> any:
    unreachable

main arguments:
  if arguments is Map:
    role := arguments[ROLE-KEY]
    if role == "q":
      (StuckProvider "test/q" Q-SELECTOR).install
      while true: null
    else if role == "u":
      (StuckProvider "test/u" U-SELECTOR).install
      while true: null
    else if role == "sandbox":
      run-sandbox arguments[INDEX-KEY]
    else:
      throw "Unknown role: $role"
    return
  run-driver

pid-of selector/ServiceSelector -> int:
  discovery := ServiceDiscoveryServiceClient
  discovery.open
  try:
    while true:
      result := discovery.discover selector.uuid --wait=false
      if result[0] and result[0].size == 7: return result[0][0]
      sleep --ms=10
  finally:
    discovery.close

fill pid/int -> int:
  sent := 0
  exception := catch:
    1000.repeat:
      process-send_ pid USER-MESSAGE-TYPE sent
      sent++
  expect-equals "QUOTA_EXCEEDED" exception
  return sent

run-sandbox index/int:
  q := pid-of Q-SELECTOR
  u := pid-of U-SELECTOR
  at-q := fill q
  at-u := fill u
  // The sandboxes' part of Q's mailbox: (RECEIVER-FACTOR - 1) shares of
  // Q-QUOTA, filled by the first three.
  expected-at-q := index < RECEIVER-FACTOR - 1 ? Q-QUOTA : 0
  expect-equals expected-at-q at-q
  expect-equals QUOTA at-u
  // The system process is still reachable.
  print "sandbox $index: Q=$at-q U=$at-u"
  discovery := ServiceDiscoveryServiceClient
  discovery.open
  discovery.close

run-driver:
  q-container := containers.start containers.current {ROLE-KEY: "q"} --quotas={"mailbox-messages": Q-QUOTA}
  u-container := containers.start containers.current {ROLE-KEY: "u"}
  q := pid-of Q-SELECTOR
  u := pid-of U-SELECTOR
  SANDBOXES.repeat: | i |
    sandbox := containers.start containers.current {ROLE-KEY: "sandbox", INDEX-KEY: i}
        --untrusted
        --quotas=QUOTAS
        --services=[Q-SELECTOR.uuid, U-SELECTOR.uuid]
    expect-equals 0 sandbox.wait
  accepted-q := 0
  accepted-u := 0
  1000.repeat:
    if process-send_ q USER-MESSAGE-TYPE it: accepted-q++
    if process-send_ u USER-MESSAGE-TYPE it: accepted-u++
  // A trusted sender's message to a full mailbox is dropped (false).
  expect-equals Q-QUOTA accepted-q
  expect-equals 1000 accepted-u
  q-container.stop
  u-container.stop
  print "OK"
