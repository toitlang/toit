// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Which images' ids the system takes as checked (`id-checked`): the
// providers serve a sandbox by its image id only then.
//
// `toit run --untrusted` runs an ApplicationContainerImage whose id is the
// snapshot's uuid, which the snapshot's author chose. Its `id-checked` was
// the default of ContainerImage, true: a sandbox from it would have been
// served by an id nobody checked. The default is now false; a program that
// `toit run` runs trusted counts as checked (the user vouches for it, and
// the host's sandbox tests start their own program sandboxed).
//
// End to end, the `toit run --untrusted` case can't be observed on a host:
// beside its sandboxed program no provider runs, and the system refuses
// `container-identity` to sandboxes. So this tests the decision itself;
// sandbox-identity-claim-test covers what a sandbox of an unchecked image
// gets (nothing by its id). The decision for `toit run` is
// ContainerImage.run-program-id-checked (system/extensions/host/toit.run.toit
// can't be imported by name).

import expect show *
import system.api.containers show ContainerService
import ...system.containers show ContainerImage

main:
  run-boot := ContainerService.FLAG-RUN-BOOT | ContainerService.FLAG-RUN-CRITICAL
  // `toit run --untrusted`.
  expect-not (ContainerImage.run-program-id-checked --flags=run-boot | ContainerService.FLAG-UNTRUSTED)
  // `toit run`.
  expect (ContainerImage.run-program-id-checked --flags=run-boot)
  print "application-image-id-test OK"
