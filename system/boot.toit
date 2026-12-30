// Copyright (C) 2022 Toitware ApS.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

import system.base.firmware show FirmwareServiceProviderBase

import .containers

/**
Boot the system and run the necessary containers. Returns when the
  containers have run to completion or an error has occurred.

Starts the critical boot containers first. If one of the others can't be started,
  then it is skipped. Otherwise the device would restart over and over again, and
  the other containers could never do their work.

Throws if a critical boot container can't be started. While the $firmware is
  pending validation, this is also the case for the others. The restart then
  leads back to the previous firmware.

Returns an error code which is 0 when no errors occurred.
*/
boot container-manager/ContainerManager --firmware/FirmwareServiceProviderBase?=null -> int:
  // Always start the system image which is technically already
  // running. This allows the container manager to correctly keep
  // track of the number of running processes.
  container-manager.system-image.load.start

  // Other tasks can run while this one starts the containers. If one of them ends
  // meanwhile, then the system must not think that all are done.
  container-manager.is-booting = true
  images := container-manager.images.filter: | image/ContainerImage | image.run-boot
  images.do: | image/ContainerImage |
    if image.run-critical: image.load.start
  images.do: | image/ContainerImage |
    if image.run-critical: continue.do
    container/Container? := null
    exception := catch --unwind=(: firmware and firmware.is-validation-pending):
      container = image.load
      container.start
    if exception:
      if container: container-manager.unload-container container
      print_ "[system] ERROR: can't start container $image.id: $exception"
  container-manager.is-booting = false

  // If nothing runs anymore, then nobody would ever tell us that we are done.
  if not images.is-empty and container-manager.is-idle: return 0
  return container-manager.wait-until-done
