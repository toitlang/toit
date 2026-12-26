// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Verifies sender-attributed outbound mailbox quotas (`MailboxBudget`):

1. A sandbox's mailbox quota (`max_mailbox_messages`, `max_mailbox_bytes`) is
   a single outbound budget across ALL receivers (providers and the system
   process): once sandbox A fills provider 0 with QUOTA messages, its total
   outbound budget is exhausted and it can send 0 messages to provider 1.
2. Each sandbox has its own `MailboxBudget`: sandbox A filling its outbound
   quota at provider 0 does NOT starve sandbox B from sending its own QUOTA
   messages to provider 0.
*/

import expect show *
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler
import system.api.service-discovery show ServiceDiscoveryServiceClient

ROLE-KEY ::= "role"
USER-MESSAGE-TYPE ::= 100
QUOTA ::= 16
QUOTAS ::= {"mailbox-messages": QUOTA}

interface StuckService:
  static SELECTOR ::= ServiceSelector
      --uuid="b0c6a3f2-5e1d-4c8b-9a7f-3d2e1c0b9a21"
      --major=1
      --minor=0

class StuckProvider extends ServiceProvider implements StuckService ServiceHandler:
  constructor:
    super "test/stuck" --major=1 --minor=0
    provides StuckService.SELECTOR --handler=this

  // Only providers that serve sandboxed clients are discovered by them.
  accepts-untrusted-clients -> bool:
    return true

  handle index/int arguments/any --gid/int --client/int -> any:
    unreachable

main arguments:
  if arguments is Map:
    role := arguments[ROLE-KEY]
    if role == "provider":
      (StuckProvider).install
      // Never process another message.
      while true: null
    else if role == "a":
      run-a
    else if role == "b":
      run-b
    else:
      throw "Unknown role: $role"
    return
  run-driver

provider-pids -> List:
  discovery := ServiceDiscoveryServiceClient
  discovery.open
  try:
    while true:
      result := discovery.discover StuckService.SELECTOR.uuid --wait=false
      if result[0] and result[0].size == 14: return [result[0][0], result[0][7]]
      sleep --ms=10
  finally:
    discovery.close

run-driver:
  providers := [
    containers.start containers.current {ROLE-KEY: "provider"},
    containers.start containers.current {ROLE-KEY: "provider"},
  ]
  provider-pids
  a := containers.start containers.current {ROLE-KEY: "a"} --untrusted --quotas=QUOTAS
      --services=[StuckService.SELECTOR.uuid]
  expect-equals 0 a.wait
  b := containers.start containers.current {ROLE-KEY: "b"} --untrusted --quotas=QUOTAS
      --services=[StuckService.SELECTOR.uuid]
  expect-equals 0 b.wait
  providers.do: it.stop
  print "OK"

fill pid/int -> int:
  sent := 0
  exception := catch:
    1000.repeat:
      process-send_ pid USER-MESSAGE-TYPE sent
      sent++
  expect-equals "QUOTA_EXCEEDED" exception
  return sent

run-a:
  // Outbound budget is shared across all receivers: filling the first
  // provider exhausts our QUOTA, leaving 0 for the second provider.
  counts := provider-pids.map: fill it
  expect-equals [QUOTA, 0] counts

run-b:
  // Sandbox A's queued messages are charged to A's budget, not ours: we still
  // get our full QUOTA across the providers.
  counts := provider-pids.map: fill it
  expect-equals [QUOTA, 0] counts
