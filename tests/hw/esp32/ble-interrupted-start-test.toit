// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that a BLE adapter can be closed while it is still starting.

This happens when a container is stopped, or when a constructor is interrupted by a
  timeout and the garbage collector then closes the resource.
*/

import ble show *
import expect show *

import .test

main:
  run-test: test

test:
  delays := [null]
  30.repeat: delays.add it
  delays.do: | delay-ms/int? |
    resource := ble-create-adapter_ resource-group_
    if delay-ms: sleep --ms=delay-ms
    ble-release-resource_ resource

    // The adapter works afterwards.
    if not delay-ms or delay-ms % 5 == 0:
      adapter := Adapter
      expect-not-null adapter.central
      adapter.close
