// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor
import system.containers
import system.services show ServiceSelector ServiceProvider ServiceHandler ServiceClient
import system.api.service-discovery show ServiceDiscoveryServiceClient
import .sandbox

/**
Regression test for send-grant reclamation: a long-lived sandbox with the
  default max_send_grants table (64) must remain able to discover and call a
  service provider across >64 provider container restarts once earlier
  providers have exited.
*/

ROLE-EPHEMERAL ::= "ephemeral-provider"
ROLE-LONGLIVED ::= "longlived-client"

interface EphemeralService:
  static SELECTOR ::= ServiceSelector
      --uuid="9c4a2e10-7b12-4a8d-8e33-1f02c9d45b77"
      --major=1
      --minor=0
  round -> int
  static ROUND-INDEX ::= 0

class EphemeralClient extends ServiceClient implements EphemeralService:
  constructor:
    super EphemeralService.SELECTOR
  round -> int:
    return invoke_ EphemeralService.ROUND-INDEX null

class EphemeralProvider extends ServiceProvider implements EphemeralService ServiceHandler:
  value_/int
  constructor .value_:
    super "test/sandbox/ephemeral" --major=1 --minor=0
    provides EphemeralService.SELECTOR --handler=this
  accepts-untrusted-clients -> bool:
    return true
  handle index/int arguments/any --gid/int --client/int -> any:
    if index == EphemeralService.ROUND-INDEX: return value_
    unreachable
  round -> int:
    return value_

interface CoordinatorService:
  static SELECTOR ::= ServiceSelector
      --uuid="9c4a2e10-7b12-4a8d-8e33-1f02c9d45b78"
      --major=1
      --minor=0
  switch-to round/int -> none
  static SWITCH-INDEX ::= 0

class CoordinatorClient extends ServiceClient implements CoordinatorService:
  constructor:
    super CoordinatorService.SELECTOR
  switch-to round/int -> none:
    invoke_ CoordinatorService.SWITCH-INDEX round

class CoordinatorProvider extends ServiceProvider implements CoordinatorService ServiceHandler:
  current_/containers.Container? := null

  constructor:
    super "test/sandbox/coordinator" --major=1 --minor=0
    provides CoordinatorService.SELECTOR --handler=this

  accepts-untrusted-clients -> bool:
    return true

  handle index/int arguments/any --gid/int --client/int -> any:
    if index == CoordinatorService.SWITCH-INDEX:
      switch-to arguments
      return null
    unreachable

  switch-to round/int -> none:
    if current_:
      current_.stop
      expect-equals 0 current_.wait
      current_ = null
      // The stop is reported (and $Container.wait returns) before the VM
      // has ended the container's processes; the system process unregisters
      // the provider's service when it handles the end of its process. Wait
      // for that, so that the next round's provider is the only one.
      wait-until-unregistered EphemeralService.SELECTOR.uuid
    if round < 0: return
    current_ = containers.start containers.current {ROLE-KEY: ROLE-EPHEMERAL, "round": round}

wait-until-unregistered uuid/string -> none:
  discovery := ServiceDiscoveryServiceClient
  discovery.open
  try:
    deadline := Time.monotonic-us + 5_000_000
    while true:
      result := discovery.discover uuid --wait=false
      if not (result and result[0]): return
      if Time.monotonic-us > deadline: throw "Provider still registered: $uuid"
      sleep --ms=10
  finally:
    discovery.close

run-ephemeral n/int -> none:
  provider := EphemeralProvider n
  provider.install
  while true: sleep --ms=50

run-longlived rounds/int -> none:
  coord := CoordinatorClient
  coord.open
  for i := 0; i < rounds; i++:
    coord.switch-to i
    client := EphemeralClient
    client.open
    expect-equals i client.round
    client.close
  coord.switch-to -1
  coord.close

main args:
  if args is Map:
    role := args.get ROLE-KEY
    if role == ROLE-EPHEMERAL:
      run-ephemeral args["round"]
      return
    if role == ROLE-LONGLIVED:
      run-longlived args["rounds"]
      return

  // Default max_send_grants is 64; 1 coordinator + 70 distinct ephemeral
  // provider PIDs = 71 distinct granted PIDs, verifying dead PID reclamation.
  coordinator := CoordinatorProvider
  coordinator.install

  rounds ::= 70
  sandbox := containers.start containers.current
      {ROLE-KEY: ROLE-LONGLIVED, "rounds": rounds}
      --untrusted
      --services=[CoordinatorService.SELECTOR.uuid, EphemeralService.SELECTOR.uuid]
  expect-equals 0 sandbox.wait
  coordinator.switch-to -1
  coordinator.uninstall
