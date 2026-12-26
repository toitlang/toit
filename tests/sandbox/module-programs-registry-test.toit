// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import system.assets
import .sandbox

// Safe copied system.assets is allowed; starting containers from flash is denied.
main args:
  sandbox-test args --error="PERMISSION_DENIED": | arguments/Map |
    expect assets.decode.is-empty
    registry-spawn_ 0 0 [] 1

registry-spawn_ offset gid arguments policy:
  #primitive.programs-registry.spawn
