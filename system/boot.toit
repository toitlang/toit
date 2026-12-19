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

import .containers

/**
Boot the system and run the necessary containers. Returns when the
  containers have run to completion or an error has occurred.

Returns an error code which is 0 when no errors occurred.
*/
boot container-manager/ContainerManager -> int:
  // Always start the system image which is technically already
  // running. This allows the container manager to correctly keep
  // track of the number of running processes.
  container-manager.start-boot
  container-manager.system-image.load.start
  container-manager.images.do: | image/ContainerImage |
    if image.run-boot:
      // A container the VM refuses to run (for example an untrusted
      // program the verifier rejects) must not keep the others from
      // booting. The container manager decides whether the refusal is
      // fatal (see ContainerManager.on-container-refused_).
      exception := catch: image.load.start
      if exception and is-out-of-memory-error_ exception:
        // The system process ran out of memory starting a boot container:
        // the system ends with an error, which restarts a device, as when
        // the system process runs out of memory elsewhere. A firmware that
        // isn't validated yet is rolled back then (the previous one may
        // boot); refusing the container instead could keep it.
        print-on-stderr_ "[out of memory in system process: starting boot container $image.id failed; ending the system]"
        return 1
      if exception:
        print-on-stderr_ "Failed to start container $image.id: $exception"
        if exception == "FORMAT_2_REQUIRED" or exception == "VERIFICATION_FAILED":
          // Only untrusted programs are verified (and must be in format 2).
          print-on-stderr_ "Compile untrusted programs with 'toit compile --untrusted', which checks them with this verifier"
  // Only now, with every boot container started (or refused), may the
  // system end because none is running: a refused first container (for
  // example a format-1 image in flash after an update to a format-2
  // firmware) used to end the boot before the others were started.
  container-manager.end-boot
  return container-manager.wait-until-done
