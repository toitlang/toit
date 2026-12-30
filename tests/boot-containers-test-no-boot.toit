// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests which containers the system starts when it boots, and what
// happens if one of them can't be started.

import expect show *
import system.api.containers show ContainerService
import system.base.firmware show FirmwareServiceProviderBase FirmwareWriter
import uuid

import ..system.boot
import ..system.containers
import ..system.flash.registry
import ..system.services

BOOT     ::= ContainerService.FLAG-RUN-BOOT
CRITICAL ::= ContainerService.FLAG-RUN-CRITICAL

/** The names of the images in the order in which they were started. */
started/List := []

class TestImage extends ContainerImage:
  static next-pid_/int := 100_000

  name/string
  id/uuid.Uuid
  flags/int
  spawn-fails/bool
  // Called before a container is created for the image.
  on-load/Lambda? := null

  constructor manager/ContainerManager .name --.flags=0 --fails/bool=false:
    id = uuid.Uuid.uuid5 "boot-containers-test" name
    spawn-fails = fails
    super manager
    manager.register-image this

  spawn container/Container arguments/any -> int:
    if spawn-fails: throw "OUT_OF_MEMORY"
    started.add name
    return next-pid_++

  load -> Container:
    if on-load: on-load.call
    return super

  stop-all -> none: unreachable
  delete -> none: unreachable

class TestFirmware extends FirmwareServiceProviderBase:
  is-validation-pending/bool

  constructor --.is-validation-pending:
    super "test/firmware" --major=0 --minor=1

  is-rollback-possible -> bool: unreachable
  validate -> bool: unreachable
  rollback -> none: unreachable
  upgrade -> none: unreachable
  config-ubjson -> ByteArray: unreachable
  config-entry key/string -> any: unreachable
  content -> ByteArray?: unreachable
  uri -> string?: unreachable
  firmware-writer-open client/int from/int to/int -> FirmwareWriter: unreachable

service-manager/SystemServiceManager ::= SystemServiceManager

/** Calls the $block with a new container manager, as after a restart. */
with-manager [block] -> none:
  started = []
  manager := ContainerManager FlashRegistry.scan service-manager
  manager.register-system-image (TestImage manager "system")
  try:
    block.call manager
  finally:
    manager.uninstall

/** Boots, and ends the containers that were started. */
run-boot manager/ContainerManager --is-validation-pending/bool=false -> int:
  firmware := TestFirmware --is-validation-pending=is-validation-pending
  task::
    // Other tasks can run while the containers are started.
    while manager.is-booting: yield
    manager.containers-by-id_.values.do: | container/Container |
      if container.pids_ and container.image != manager.system-image:
        container.pids_.to-list.do: | pid/int |
          manager.on-message SYSTEM-TERMINATED_ container.id pid 0
  return with-timeout --ms=10_000: boot manager --firmware=firmware

main:
  test-order
  test-end-during-boot
  test-failed-start
  test-failed-start-while-validation-is-pending
  test-failed-critical-start
  test-nothing-started
  exit 0  // The installed service providers keep the process alive.

test-order:
  with-manager: | manager/ContainerManager |
    TestImage manager "a" --flags=BOOT
    TestImage manager "b"
    TestImage manager "c" --flags=(BOOT | CRITICAL)
    TestImage manager "d" --flags=CRITICAL
    TestImage manager "e" --flags=BOOT
    TestImage manager "f" --flags=(BOOT | CRITICAL)
    expect-equals 0 (run-boot manager)
    expect-equals ["system", "c", "f", "a", "e"] started

/** The system isn't done if a container ends before the others are started. */
test-end-during-boot:
  with-manager: | manager/ContainerManager |
    first := TestImage manager "a" --flags=(BOOT | CRITICAL)
    second := TestImage manager "b" --flags=BOOT
    second.on-load = ::
      manager.containers-by-image_[first.id].values.do: | other/Container |
        manager.on-message SYSTEM-TERMINATED_ other.id other.pids_.first 0
      expect-not manager.done_.has-value
    expect-equals 0 (run-boot manager)
    expect-equals ["system", "a", "b"] started

/** The others are started, and the system still notices when they are done. */
test-failed-start:
  with-manager: | manager/ContainerManager |
    failing := TestImage manager "a" --flags=BOOT --fails
    TestImage manager "b" --flags=BOOT
    expect-equals 0 (run-boot manager)
    expect-equals ["system", "b"] started
    expect-not (manager.containers-by-image_.contains failing.id)
    expect-equals 1 manager.containers-by-id_.size

/** The firmware must be rolled back. */
test-failed-start-while-validation-is-pending:
  with-manager: | manager/ContainerManager |
    TestImage manager "a" --flags=BOOT --fails
    TestImage manager "b" --flags=BOOT
    expect-throw "OUT_OF_MEMORY": run-boot manager --is-validation-pending

test-failed-critical-start:
  with-manager: | manager/ContainerManager |
    TestImage manager "a" --flags=BOOT
    TestImage manager "b" --flags=(BOOT | CRITICAL) --fails
    expect-throw "OUT_OF_MEMORY": run-boot manager
    expect-equals ["system"] started

/** The system must not wait forever. */
test-nothing-started:
  with-manager: | manager/ContainerManager |
    TestImage manager "a" --flags=BOOT --fails
    expect-equals 0 (run-boot manager)
    expect-equals 1 manager.containers-by-id_.size
