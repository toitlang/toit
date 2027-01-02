// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a provider closes all clients of a process that has ended, also if several tasks
  of that process opened and closed clients at the same time.
*/

import expect show *
import monitor
import system.services

SELECTOR ::= services.ServiceSelector
    --uuid="1c0cf4a5-0b7c-4c39-a4ab-2f7a1d0a3f55"
    --major=0
    --minor=1

ROUNDS ::= 60
PROCESSES ::= 6
TASKS ::= 4

class Client extends services.ServiceClient:
  constructor: super SELECTOR

class Provider extends services.ServiceProvider implements services.ServiceHandler:
  open/int := 0
  opened/int := 0
  changed/monitor.Signal ::= monitor.Signal

  constructor:
    super "test/client-death-many" --major=0 --minor=1
    provides SELECTOR --handler=this

  on-opened client/int -> none:
    open++
    opened++

  on-closed client/int -> none:
    open--
    critical-do: changed.raise

  handle index/int arguments/any --gid/int --client/int -> any:
    unreachable

client-main -> none:
  done := monitor.Semaphore
  TASKS.repeat: | i |
    task::
      client := Client
      client.open
      // The other clients stay open until the process ends.
      if i == 0: client.close
      done.up
  TASKS.repeat: done.down
  exit 0

main:
  provider := Provider
  provider.install
  ROUNDS.repeat: | round |
    PROCESSES.repeat: spawn:: client-main
    with-timeout --ms=10_000:
      provider.changed.wait: provider.opened == TASKS * PROCESSES * (round + 1) and provider.open == 0
  provider.uninstall
