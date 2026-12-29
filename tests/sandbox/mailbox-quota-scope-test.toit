// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The scope of the mailbox quotas of a sandbox (see "Quotas" and "Threats
  tested" in docs/sandbox-policy.md): a messaging-restricted sender has a
  share of each mailbox it may send to, counted per sender group and
  receiver.

1. A receiver that doesn't process its messages holds only the share of
  the senders in its own mailbox: sandbox A fills two providers that
  don't process their messages, each up to the quota, and can then still
  print and use service discovery (both go to the system process). With
  one budget per sender over all receivers (8d4f22061) the first stuck
  provider held all of A's budget: A got nothing into the second provider,
  and its print and its discovery threw QUOTA_EXCEEDED.
2. One sender can't lock others out of a receiver: after A filled the
  providers, sandbox B still gets its own quota into each of them. With
  one count per receiver over all sandboxed senders (before 8d4f22061) B
  got nothing in.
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
    else if role == "a" or role == "b":
      run-sandbox role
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

run-sandbox role/string:
  // Each stuck provider takes our quota: the share of one receiver.
  counts := provider-pids.map: fill it
  expect-equals [QUOTA, QUOTA] counts
  // The stuck providers hold nothing of our share of the system process:
  // printing and service discovery still work.
  print "$role: printing after filling both providers"
  discovery := ServiceDiscoveryServiceClient
  discovery.open
  discovery.close
