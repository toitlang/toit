// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system.api.service-discovery show ServiceDiscoveryServiceClient
import .sandbox

/**
Verifies that neither the VM message gate nor $ServiceDiscoveryServiceClient.watch
  lets an untrusted sandbox probe existence or lifetimes of ungranted PIDs,
  while watching a discovered service provider remains allowed.
*/

NO-SUCH-PID ::= 1_000_000

class Observer_ implements SystemMessageHandler_:
  terminated := {}
  on-message type/int gid/int pid/int message/any -> none:
    if pid == SYSTEM-PROCESS-ID_: terminated.add message

main args:
  sandbox-test args --error="DONE"
      --services=[SiblingService.SELECTOR.uuid]
      --prepare=(:: {"driver-pid": Process.current.id}): | arguments/Map |
    driver := arguments["driver-pid"]

    // The message gate: no difference between an existing ungranted pid and a non-existent pid.
    expect-throw "PERMISSION_DENIED": process-send_ driver 100 "hello"
    expect-throw "PERMISSION_DENIED": process-send_ NO-SUCH-PID 100 "hello"

    // The watch method: ungranted live and non-existent pids are both refused identically.
    observer := Observer_
    set-system-message-handler_ SYSTEM-RPC-NOTIFY-TERMINATED_ observer
    discovery := ServiceDiscoveryServiceClient
    discovery.open
    expect-throw "PERMISSION_DENIED": discovery.watch driver
    expect-throw "PERMISSION_DENIED": discovery.watch NO-SUCH-PID

    // Watching an actually discovered service provider succeeds.
    sibling := SiblingClient
    sibling.open
    sibling-pid := sibling.pid
    discovery.watch sibling-pid
    sleep --ms=100
    expect observer.terminated.is-empty
    sibling.close
    discovery.close
    throw "DONE"
