// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import uuid show Uuid

import ....system.containers
import ....system.flash.registry
import ....system.services

// A system program that is combined with a program. It installs and uninstalls
// the program like firmware does. That is stored in the flash registry, so the
// test runs this for each step to check that it survives restarts.

ID ::= Uuid.uuid5 "test" "worker"
DEFAULT-FLAGS ::= 2

class TestManager extends ContainerManager:
  constructor registry/FlashRegistry service-manager/SystemServiceManager:
    super registry service-manager

  find-firmware-images_ -> List:
    return [ContainerImageCombined this 0 --default-flags=DEFAULT-FLAGS --assets=null --id=ID]

  reinstall --flags/int --data/int -> none:
    reinstall-firmware-image (lookup-firmware-image ID) --flags=flags --data=data

  check --flags/int --data/int -> none:
    image/ContainerImage := lookup-image ID
    expect-equals flags image.flags
    expect-equals data image.data
    // Only installing the image with other flags or data takes up space.
    marks := 0
    image-registry.do: marks++
    is-default := flags == DEFAULT-FLAGS and data == 0
    expect-equals (is-default ? 0 : 1) marks

  wait-for-containers -> none:
    while not containers-by-id_.is-empty: sleep --ms=1

main arguments:
  exit (run-step arguments[0])

run-step step/string -> int:
  manager := TestManager FlashRegistry.scan SystemServiceManager
  if step == "run":
    manager.check --flags=DEFAULT-FLAGS --data=0
    // The same program can run in more than one container.
    2.repeat: (manager.lookup-image ID).load.start ["print", "$it"]
    manager.wait-for-containers
  else if step == "stop":
    image/ContainerImage := manager.lookup-image ID
    2.repeat: image.load.start ["sleep"]
    image.stop-all
    manager.wait-for-containers
  else if step == "crash":
    (manager.lookup-image ID).load.start ["crash"]
    manager.wait-for-containers
  else if step == "assets":
    // Only the assets of the firmware can be used, because they aren't copied.
    expect-throw "INVALID_ARGUMENT": spawn-combined 0 1 [] --id=ID --assets=#[1, 2, 3]
  else if step == "uninstall":
    (manager.lookup-image ID).delete
    expect-null (manager.lookup-image ID)
  else if step == "reinstall":
    // It is still uninstalled after the restart.
    expect-null (manager.lookup-image ID)
    manager.reinstall --flags=DEFAULT-FLAGS --data=0
    manager.check --flags=DEFAULT-FLAGS --data=0
  else:
    unreachable
  return 0
