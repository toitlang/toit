// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import ..system.services show SystemServiceManager

/**
The system process' service manager registers nothing for a process that
  is gone, and doesn't take a process that is gone for a trusted one.

A request that a process sends just before it ends is handled after the
  process is gone, before or after the system process ran its termination
  cleanup ($SystemServiceManager.on-process-stop). The service manager
  decided whether the sender is sandboxed by asking the VM for its policy;
  a process that is gone has none, and it counted as trusted. A `listen`
  of a sandbox without the grant to provide services then registered a
  trusted provider (no grant check, no untrusted tag, the priority it
  asked for), and when the cleanup had run before, the registration
  stayed. The same holds for the provider of any process that is gone,
  and for a pending discovery (`discover --wait`).

On the host the order of the request and the end of the sender can't be
  forced from a test, so this test hands the requests of a process id
  without a process to a service manager of its own directly: once before
  the cleanup, once after.
*/

GONE-PID ::= 1919
UUID ::= "3c9e2f1a-7b4d-4e8a-9c6f-0d5b1a2e7f44"

listen-arguments id/int -> List:
  // id, uuid, name, major, minor, priority, tags, accepts-untrusted.
  return [id, UUID, "test/gone-provider", 1, 0, 200, null, false]

/**
Stands in for the container of a group (a `Container` of
  system/containers.toit) whose launch policy grants it to provide
  services.
*/
class GrantingContainer:
  may-provide-services -> bool: return true
  may-use-service uuid/string -> bool: return true

expect-nothing-registered manager/SystemServiceManager -> none:
  expect-not (manager.services-by-pid_.contains GONE-PID)
  expect-not (manager.services-by-uuid_.contains UUID)
  expect-not (manager.service-managers_.contains GONE-PID)
  expect-not (manager.waiting_.contains UUID)
  expect-not (manager.waiting-by-pid_.contains GONE-PID)

main:
  manager := SystemServiceManager
  // Every group's container grants it to provide services: what keeps
  // the gone process from registering is only that it is gone.
  manager.container-of = :: GrantingContainer

  expect (SystemServiceManager.is-untrusted_ GONE-PID)
  expect-not (SystemServiceManager.is-untrusted_ Process.current.id)

  // The cleanup runs before the request is handled.
  manager.on-process-stop GONE-PID
  expect-throw "NO_SUCH_PROCESS": manager.listen GONE-PID (listen-arguments 1) --gid=-1
  expect-throw "NO_SUCH_PROCESS":
    manager.discover UUID --wait 1 --pid=GONE-PID --gid=-1 --untrusted-providers=false
  expect-nothing-registered manager

  // The request is handled before the cleanup runs.
  expect-throw "NO_SUCH_PROCESS": manager.listen GONE-PID (listen-arguments 2) --gid=-1
  manager.on-process-stop GONE-PID
  expect-nothing-registered manager

  // A process that runs still registers.
  myself := Process.current.id
  manager.listen myself (listen-arguments 3) --gid=-1
  expect (manager.services-by-uuid_.contains UUID)
  manager.unlisten myself 3
  expect-not (manager.services-by-uuid_.contains UUID)
  print "OK"
  // The providers the service manager installed keep this process alive.
  exit 0
