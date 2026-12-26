// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests the bookkeeping of the system's container manager.

import expect show *
import monitor
import system
import uuid

import ..system.containers
import ..system.flash.allocation
import ..system.flash.registry
import ..system.services

class TestImage extends ContainerImage:
  static next-pid_/int := 100_000

  id/uuid.Uuid
  spawn-fails/bool := false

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

class TestImageFlash extends ContainerImageFlash:
  is-running/bool := true

  constructor manager/ContainerManager allocation/FlashAllocation:
    super manager allocation

  spawn container/Container arguments/any -> int:
    return TestImage.next-pid_++

  stop-processes_ -> none:
    if not is-running: return
    sleep --ms=10
    is-running = false
    (manager.containers-by-id_.values.filter: it.image == this).do: terminate manager it

/** An image whose processes only stop when the test says so. */
class StoppingImage extends ContainerImageFlash:
  stopped ::= monitor.Latch

  constructor manager/ContainerManager allocation/FlashAllocation:
    super manager allocation

  stop-processes_ -> none:
    stopped.get

terminate manager/ContainerManager container/Container --error/int=0 -> none:
  container.pids_.to-list.do: | pid/int |
    manager.on-message SYSTEM-TERMINATED_ container.id pid error

main:
  registry := FlashRegistry.scan
  id := uuid.Uuid.uuid5 "container-manager-test" "restart"
  allocate-image registry id --data=1
  allocate-image registry id --data=2
  manager := ContainerManager registry SystemServiceManager
  system-image := TestImage manager "system"
  manager.register-system-image system-image
  system-image.load.start

  test-normal-exit manager
  test-failed-start manager
  test-uninstall manager
  test-late-spawn manager
  test-reinstall manager
  test-uninstall-several-replaced manager
  test-failure-of-freed-image manager
  test-uninstall-by-canceled-client manager
  test-start-while-uninstalling manager
  test-restart-with-replaced manager id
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
A process that is spawned while its container is being stopped must not
  survive.
*/
test-late-spawn manager/ContainerManager:
  image := TestImage manager "late-spawn"
  container := image.load
  container.start
  container.stop

  // The process of this test is in group 0, and so are its children.
  child := spawn:: sleep --ms=60_000
  // The manager learns about the child after the container was stopped.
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

/** Installing an image again must free the flash of the old one. */
test-reinstall manager/ContainerManager:
  id := uuid.Uuid.uuid5 "container-manager-test" "reinstall"
  registry := manager.image-registry
  install := : manager.add-flash-image (allocate-image registry id --data=it)

  image/ContainerImage := install.call 1
  manager.free-replaced-images_
  expect-equals [1] (allocated-data registry id)
  image = install.call 2
  manager.free-replaced-images_
  expect-equals [2] (allocated-data registry id)
  // The scan looks at the flash.
  expect-equals [2] (allocated-data FlashRegistry.scan id)
  expect-equals 2 (manager.lookup-image id).data

  // An image that is running can't be freed until it stops.
  image.delete
  running := TestImageFlash manager (allocate-image registry id --data=3)
  manager.register-image running
  container := running.load
  container.start
  install.call 4
  manager.free-replaced-images_
  expect-equals [3, 4] (allocated-data registry id)
  expect-equals 4 (manager.lookup-image id).data
  running.is-running = false
  terminate manager container
  expect-equals [4] (allocated-data registry id)
  expect-equals 4 (manager.lookup-image id).data

  image = manager.lookup-image id
  image.delete
  expect-null (manager.lookup-image id)
  expect-equals [] (allocated-data manager.image-registry id)

/** Uninstalling also stops and frees all replaced images that are still running. */
test-uninstall-several-replaced manager/ContainerManager:
  id := uuid.Uuid.uuid5 "container-manager-test" "several-replaced"
  registry := manager.image-registry
  3.repeat:
    image := TestImageFlash manager (allocate-image registry id --data=it)
    replaced := manager.lookup-image id
    if replaced: manager.replaced-images_.add replaced
    manager.register-image image
    image.load.start
  expect-equals [0, 1, 2] (allocated-data registry id)
  (manager.lookup-image id).delete
  expect-null (manager.lookup-image id)
  expect-equals [] (allocated-data registry id)
  expect-equals 1 manager.containers-by-id_.size

/**
The flash of a replaced image is freed as soon as its processes have ended. The
  manager may only learn later that one of them has failed.
*/
test-failure-of-freed-image manager/ContainerManager:
  id := uuid.Uuid.uuid5 "container-manager-test" "failure-of-freed-image"
  registry := manager.image-registry
  image := TestImageFlash manager (allocate-image registry id --data=1)
  manager.register-image image
  container := image.load
  container.start
  manager.add-flash-image (allocate-image registry id --data=2)
  image.is-running = false
  manager.free-replaced-images_
  expect-equals [2] (allocated-data registry id)
  terminate manager container --error=1
  expect-equals 1 manager.containers-by-id_.size
  (manager.lookup-image id).delete

/**
A container can uninstall itself. The system cancels the request when it learns
  that the container has ended.
*/
test-uninstall-by-canceled-client manager/ContainerManager:
  id := uuid.Uuid.uuid5 "container-manager-test" "canceled-client"
  registry := manager.image-registry
  image := TestImageFlash manager (allocate-image registry id --data=1)
  manager.register-image image
  image.load.start
  done := monitor.Latch
  request := task::
    try:
      manager.uninstall-image id
    finally:
      critical-do: done.set null
  // The request waits until the processes have ended.
  yield
  expect image.is-running
  request.cancel
  done.get
  expect-null (manager.lookup-image id)
  expect-equals [] (allocated-data registry id)
  expect-equals 1 manager.containers-by-id_.size

/** A container can't be started anymore when its image is being uninstalled. */
test-start-while-uninstalling manager/ContainerManager:
  id := uuid.Uuid.uuid5 "container-manager-test" "start-while-uninstalling"
  registry := manager.image-registry
  image := StoppingImage manager (allocate-image registry id --data=1)
  manager.register-image image
  first := image.load
  second := image.load
  uninstalled := monitor.Latch
  task::
    manager.uninstall-image id
    uninstalled.set null
  yield
  expect-not uninstalled.has-value
  expect-throw "No such container: $id": first.start
  image.stopped.set null
  uninstalled.get
  expect-throw "No such container: $id": second.start
  expect-equals [] (allocated-data registry id)
  expect-equals 1 manager.containers-by-id_.size

/**
If the device restarts before the old image is freed, then the next start
  frees one of them.
*/
test-restart-with-replaced manager/ContainerManager id/uuid.Uuid:
  data := allocated-data FlashRegistry.scan id
  expect-equals 1 data.size
  image := manager.lookup-image id
  expect-equals data.first image.data
  image.delete
  expect-equals [] (allocated-data FlashRegistry.scan id)

allocate-image registry/FlashRegistry id/uuid.Uuid --data/int -> FlashAllocation:
  return registry.allocate (registry.reserve FLASH-REGISTRY-PAGE-SIZE)
      --type=FLASH-ALLOCATION-TYPE-PROGRAM
      --id=id
      --metadata=#[0, data, 0, 0, 0]

/** The sorted data of all images with the given $id in the $registry. */
allocated-data registry/FlashRegistry id/uuid.Uuid -> List:
  result := []
  registry.do: | allocation/FlashAllocation |
    if allocation.id == id: result.add allocation.metadata[1]
  return result.sort
