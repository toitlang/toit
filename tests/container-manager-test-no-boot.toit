// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests the bookkeeping of the system's container manager.

import expect show *
import system
import system.api.containers show ContainerService
import uuid

import ..system.containers
import ..system.flash.registry
import ..system.services

class TestImage extends ContainerImage:
  static next-pid_/int := 100_000

  id/uuid.Uuid
  spawn-fails/bool := false
  flags/int := 0

  constructor manager/ContainerManager name/string:
    id = uuid.Uuid.uuid5 "container-manager-test" name
    super manager
    manager.register-image this

  spawn container/Container arguments/any -> int:
    if spawn-fails: throw "OUT_OF_MEMORY"
    return next-pid_++

  stop-all -> none:
    manager.on-image-stop-all_ this

  delete -> none:
    stop-all
    manager.unregister-image id

terminate manager/ContainerManager container/Container -> none:
  container.pids_.to-list.do: | pid/int |
    manager.on-message SYSTEM-TERMINATED_ container.id pid 0

/** Adds a process that doesn't exist, as if the container had spawned it. */
add-process container/Container -> int:
  pid := TestImage.next-pid_++
  container.pids_.add pid
  return pid

/** Somebody who waits for a container. */
class Waiter:
  codes/List ::= []
  hash-code/int ::= 0

  on-container-stop code/int -> none:
    codes.add code

/** Processes that can't all be killed the first time, as if there wasn't enough memory. */
class FailingSet extends Set:
  is-failing/bool := true

  do [block] -> none:
    super: | pid/int |
      if is-failing:
        is-failing = false
        throw "OUT_OF_MEMORY"
      block.call pid

main:
  manager := ContainerManager FlashRegistry.scan SystemServiceManager
  system-image := TestImage manager "system"
  manager.register-system-image system-image
  system-image.load.start

  test-critical-error manager
  test-normal-exit manager
  test-failed-start manager
  test-uninstall manager
  test-stop manager
  test-stop-fails manager
  test-error manager
  test-late-spawn manager
  exit 0  // The installed service providers keep the process alive.

test-normal-exit manager/ContainerManager:
  image := TestImage manager "normal-exit"
  first := image.load
  first.start
  second := image.load
  second.start
  terminate manager first
  expect-equals 1 (manager.containers-by-image_.get image.id).size
  terminate manager second
  // A container that ended isn't kept alive.
  expect-not (manager.containers-by-image_.contains image.id)
  expect-equals 1 manager.containers-by-id_.size

test-failed-start manager/ContainerManager:
  image := TestImage manager "failed-start"
  running := image.load
  running.start
  image.spawn-fails = true
  container := image.load
  expect-throw "OUT_OF_MEMORY": container.start
  // Only the system and the running container are left.
  expect-equals 2 manager.containers-by-id_.size
  // The start can be tried again.
  image.spawn-fails = false
  container.start
  expect-equals 3 manager.containers-by-id_.size
  terminate manager container
  terminate manager running
  expect-equals 1 manager.containers-by-id_.size
  // The system may shut down.
  expect manager.done_.has-value

test-uninstall manager/ContainerManager:
  image := TestImage manager "uninstall"
  not-started := image.load
  failed := image.load
  image.spawn-fails = true
  expect-throw "OUT_OF_MEMORY": failed.start
  image.spawn-fails = false
  image.load.start
  image.load.start
  image.delete
  expect-null (manager.lookup-image image.id)
  expect-not (manager.containers-by-image_.contains image.id)
  expect-equals 1 manager.containers-by-id_.size

/**
The system releases the resources of a process before it tells the manager that the
  process has terminated. Nobody may learn earlier that a container has stopped.
*/
test-stop manager/ContainerManager:
  image := TestImage manager "stop"
  container := image.load
  waiter := Waiter
  container.resources.add waiter
  container.start
  first/int := container.pids_.first
  second := add-process container
  container.stop
  container.stop
  expect-equals [] waiter.codes
  manager.on-message SYSTEM-TERMINATED_ container.id first 0
  expect-equals [] waiter.codes
  expect-identical container (manager.lookup-container container.id)
  // The exit code of a killed process doesn't matter.
  manager.on-message SYSTEM-TERMINATED_ container.id second 1
  expect-equals [0] waiter.codes
  expect-null (manager.lookup-container container.id)
  // Stopping it again does nothing.
  container.stop
  expect-equals [0] waiter.codes

/** If stopping a container fails, then it can be stopped again. */
test-stop-fails manager/ContainerManager:
  image := TestImage manager "stop-fails"
  container := image.load
  waiter := Waiter
  container.resources.add waiter
  container.start
  // A real process, in the group of this test.
  child := spawn:: sleep --ms=60_000
  container.pids_ = FailingSet
  container.pids_.add child.id
  expect-throw "OUT_OF_MEMORY": container.stop
  expect (is-running child.id)
  container.stop
  with-timeout --ms=10_000:
    while is-running child.id: sleep --ms=10
  manager.on-message SYSTEM-TERMINATED_ container.id child.id 0
  expect-equals [0] waiter.codes

/** An error in one process stops the others. */
test-error manager/ContainerManager:
  image := TestImage manager "error"
  container := image.load
  waiter := Waiter
  container.resources.add waiter
  container.start
  first/int := container.pids_.first
  second := add-process container
  manager.on-message SYSTEM-TERMINATED_ container.id second 42
  expect-equals [] waiter.codes
  manager.on-message SYSTEM-TERMINATED_ container.id first 0
  expect-equals [42] waiter.codes
  expect-null (manager.lookup-container container.id)

/** The system doesn't wait for the other processes after an error of a critical container. */
test-critical-error manager/ContainerManager:
  image := TestImage manager "critical"
  image.flags = ContainerService.FLAG-RUN-CRITICAL
  container := image.load
  container.start
  first/int := container.pids_.first
  second := add-process container
  expect-not manager.done_.has-value
  manager.on-message SYSTEM-TERMINATED_ container.id second 42
  expect-equals 42 manager.done_.get
  manager.on-message SYSTEM-TERMINATED_ container.id first 0
  expect-equals 42 manager.done_.get

/**
A process that is spawned while its container is being stopped must not
  survive.
*/
test-late-spawn manager/ContainerManager:
  image := TestImage manager "late-spawn"
  container := image.load
  waiter := Waiter
  container.resources.add waiter
  container.start
  first/int := container.pids_.first
  container.stop

  // The process of this test is in group 0, and so are its children.
  child := spawn:: sleep --ms=60_000
  // The manager learns about the child after the container was stopped.
  manager.on-message SYSTEM-SPAWNED_ container.id child.id null
  with-timeout --ms=10_000:
    while is-running child.id: sleep --ms=10
  manager.on-message SYSTEM-TERMINATED_ container.id first 0
  expect-equals [] waiter.codes
  manager.on-message SYSTEM-TERMINATED_ container.id child.id 0
  expect-equals [0] waiter.codes

  // The same if the container is already gone.
  child = spawn:: sleep --ms=60_000
  manager.on-message SYSTEM-SPAWNED_ container.id child.id null
  with-timeout --ms=10_000:
    while is-running child.id: sleep --ms=10

  // Processes of the system itself aren't in any container.
  system-child := spawn:: sleep --ms=60_000
  manager.on-message SYSTEM-SPAWNED_ 0 system-child.id null
  sleep --ms=100
  expect (is-running system-child.id)

is-running pid/int -> bool:
  return (system.process-stats 0 pid) != null
