// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import uuid show Uuid

import ....system.containers
import ....system.flash.registry
import ....system.services

// A system program with an image that is part of the firmware. That it is
// uninstalled is stored in the flash registry, so the test runs this for each
// step to check that it survives restarts.

ID ::= Uuid.uuid5 "test" "firmware"
UNKNOWN-ID ::= Uuid.uuid5 "test" "unknown"
DEFAULT-FLAGS ::= 2

class TestImage extends ContainerImage:
  id/Uuid

  constructor manager/ContainerManager .id=ID:
    super manager

  default-flags -> int: return DEFAULT-FLAGS

  spawn container/Container arguments/any -> int: unreachable

  stop-all -> none:

  delete -> none: manager.uninstall-firmware-image this

class TestManager extends ContainerManager:
  constructor registry/FlashRegistry service-manager/SystemServiceManager:
    super registry service-manager

  find-firmware-images_ -> List:
    return [TestImage this]

  reinstall --flags/int --data/int -> none:
    reinstall-firmware-image (lookup-firmware-image ID) --flags=flags --data=data

  marks -> int:
    result := 0
    image-registry.do: result++
    return result

  check --flags/int --data/int -> none:
    image/ContainerImage := lookup-image ID
    expect-equals flags image.flags
    expect-equals data image.data
    // Only installing the image with other flags or data takes up space.
    is-default := flags == DEFAULT-FLAGS and data == 0
    expect-equals (is-default ? 0 : 1) marks

main arguments:
  run-step arguments[0]
  exit 0

run-step step/string -> none:
  manager := TestManager FlashRegistry.scan SystemServiceManager
  if step == "uninstall":
    manager.check --flags=DEFAULT-FLAGS --data=0
    (manager.lookup-image ID).delete
    expect-null (manager.lookup-image ID)
  else if step == "reinstall":
    // It is still uninstalled after the restart.
    expect-null (manager.lookup-image ID)
    manager.reinstall --flags=DEFAULT-FLAGS --data=0
    manager.check --flags=DEFAULT-FLAGS --data=0
  else if step == "reinstall-changed":
    manager.check --flags=DEFAULT-FLAGS --data=0
    manager.reinstall --flags=1 --data=0xcafebabe
    manager.check --flags=1 --data=0xcafebabe
  else if step == "check-changed":
    manager.check --flags=1 --data=0xcafebabe
    manager.reinstall --flags=1 --data=42
    manager.check --flags=1 --data=42
    (manager.lookup-image ID).delete
    manager.reinstall --flags=DEFAULT-FLAGS --data=0
    manager.check --flags=DEFAULT-FLAGS --data=0
  else if step == "check-default":
    // The marks of images that aren't in the firmware are freed.
    manager.check --flags=DEFAULT-FLAGS --data=0
  else if step == "unknown":
    manager.uninstall-firmware-image (TestImage manager UNKNOWN-ID)
    expect-equals 1 manager.marks
  else:
    unreachable
