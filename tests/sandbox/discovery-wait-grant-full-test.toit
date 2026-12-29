// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
A sandbox that waits for a provider (`open --timeout`) while its
  allowed-target set is full learns of it when the provider registers:
  its open fails with QUOTA_EXCEEDED at once, not when its timeout runs
  out (see "Messaging and capability grants" in docs/sandbox-policy.md).

The system process grants a waiting sandbox the new provider when it
  registers (`SystemServiceManager.listen`). With the set full that grant
  fails; the waiting client is notified anyway, discovers again, and the
  discovery's own grant throws QUOTA_EXCEEDED to it. Before, the failure
  was dropped silently (any exception of the grant was caught); the
  client's own discovery still reported it, which this test pins down.
*/

import expect show *
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler ServiceClient
import system.api.service-discovery show ServiceDiscoveryServiceClient

ROLE-KEY ::= "role"

// As many providers as the allowed-target set has room for.
PROVIDER-COUNT ::= 64
TIMEOUT-S ::= 20

interface PidService:
  static CROWD-SELECTOR ::= ServiceSelector
      --uuid="c41f6a2e-7b3d-4e15-9a0c-5d8e2f1b3a01"
      --major=1
      --minor=0
  static LATE-SELECTOR ::= ServiceSelector
      --uuid="c41f6a2e-7b3d-4e15-9a0c-5d8e2f1b3a02"
      --major=1
      --minor=0

  pid -> int
  static PID-INDEX ::= 0

class PidClient extends ServiceClient implements PidService:
  constructor selector/ServiceSelector:
    super selector

  pid -> int:
    return invoke_ PidService.PID-INDEX null

class PidProvider extends ServiceProvider implements PidService ServiceHandler:
  constructor selector/ServiceSelector:
    super "test/pid" --major=1 --minor=0
    provides selector --handler=this

  // Only providers that serve sandboxed clients are discovered by them.
  accepts-untrusted-clients -> bool:
    return true

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == PidService.PID-INDEX: return pid
    unreachable

  pid -> int:
    return Process.current.id

// Starts the providers one after the other, so the system process doesn't
// get too many requests at once.
provide-crowd count/int -> none:
  (PidProvider PidService.CROWD-SELECTOR).install
  if count > 1: spawn:: provide-crowd count - 1
  while true: sleep --ms=100

main arguments:
  if arguments is Map:
    role := arguments[ROLE-KEY]
    if role == "crowd":
      provide-crowd PROVIDER-COUNT
    else if role == "late":
      (PidProvider PidService.LATE-SELECTOR).install
      while true: sleep --ms=100
    else if role == "untrusted":
      run-untrusted
    else:
      throw "Unknown role: $role"
    return
  run-driver

run-driver:
  crowd := containers.start containers.current {ROLE-KEY: "crowd"}
  discovery := ServiceDiscoveryServiceClient
  discovery.open
  deadline := Time.monotonic-us + 20_000_000
  while true:
    result := discovery.discover PidService.CROWD-SELECTOR.uuid --wait=false
    count := (result and result[0]) ? result[0].size / 7 : 0
    if count == PROVIDER-COUNT: break
    expect Time.monotonic-us < deadline
    sleep --ms=20
  discovery.close

  untrusted := containers.start containers.current {ROLE-KEY: "untrusted"}
      --untrusted
      --services=[PidService.CROWD-SELECTOR.uuid, PidService.LATE-SELECTOR.uuid]
  // Let the sandbox fill its set and start waiting.
  sleep --ms=1_000
  late := containers.start containers.current {ROLE-KEY: "late"}
  expect-equals 0 untrusted.wait

  late.stop
  crowd.stop
  print "OK"

run-untrusted:
  discovery := ServiceDiscoveryServiceClient
  discovery.open
  // The 64 providers fill the allowed-target set.
  result := discovery.discover PidService.CROWD-SELECTOR.uuid --wait=false
  expect-equals PROVIDER-COUNT result[0].size / 7
  discovery.close

  start := Time.monotonic-us
  late := PidClient PidService.LATE-SELECTOR
  expect-throw "QUOTA_EXCEEDED":
    late.open --timeout=(Duration --s=TIMEOUT-S)
  elapsed-ms := (Time.monotonic-us - start) / 1000
  print "untrusted: the open failed after $elapsed-ms ms"
  expect elapsed-ms < TIMEOUT-S * 1000 / 2
