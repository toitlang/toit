// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a message's byte count includes the memory around its contents
  (SYSTEM_MESSAGE_OVERHEAD in src/messaging.h: 64 bytes on 32-bit targets,
  120 on 64-bit hosts; see "Mailbox shares" in docs/sandbox-policy.md).
  Before, a sandbox with a byte quota of 4 KB could queue 256 messages of a
  few bytes each at a receiver that doesn't process them: the byte quota
  saw a few hundred bytes, the receiver held about 16 KB on 32-bit.

A trusted provider U never processes its messages and has no quotas. A
  sandbox with a mailbox byte quota of 4096 sends small integers to it
  until QUOTA_EXCEEDED: at most 4096 / 64 = 64 are admitted, at least
  4096 / (120 + 16) = 30 (an integer encodes in less than 16 bytes).
*/

import expect show *
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler
import system.api.service-discovery show ServiceDiscoveryServiceClient

ROLE-KEY ::= "role"
USER-MESSAGE-TYPE ::= 100
MAILBOX-BYTES ::= 4096

U-SELECTOR ::= ServiceSelector --uuid="9b4e1c27-6d3a-4f85-b0e2-7c1d5a9f3e01" --major=1 --minor=0

class StuckProvider extends ServiceProvider implements ServiceHandler:
  constructor:
    super "test/u" --major=1 --minor=0
    provides U-SELECTOR --handler=this

  accepts-untrusted-clients -> bool:
    return true

  handle index/int arguments/any --gid/int --client/int -> any:
    unreachable

main arguments:
  if arguments is Map:
    role := arguments[ROLE-KEY]
    if role == "u":
      (StuckProvider).install
      while true: null
    else if role == "sandbox":
      run-sandbox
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

run-sandbox:
  u := pid-of U-SELECTOR
  sent := 0
  exception := catch:
    1000.repeat:
      process-send_ u USER-MESSAGE-TYPE sent
      sent++
  expect-equals "QUOTA_EXCEEDED" exception
  print "admitted: $sent"
  expect sent <= MAILBOX-BYTES / 64 --message="$sent messages admitted"
  expect sent >= MAILBOX-BYTES / (120 + 16) --message="$sent messages admitted"

run-driver:
  u-container := containers.start containers.current {ROLE-KEY: "u"}
  pid-of U-SELECTOR
  sandbox := containers.start containers.current {ROLE-KEY: "sandbox"}
      --untrusted
      --quotas={"mailbox-bytes": MAILBOX-BYTES}
      --services=[U-SELECTOR.uuid]
  expect-equals 0 sandbox.wait
  u-container.stop
  print "OK"
