// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .sandbox

// A container whose arguments are more than its heap quota can ever hold
// (out of line: the quota less the page a heap always holds) can't start:
// main_arguments fails with QUOTA_EXCEEDED before its main runs, and the
// uncaught error ends it (docs/sandbox-policy.md, "Quotas"). The attack
// below never runs (before, the container started with its arguments
// charged to nobody, and exited with EXIT-ATTACK-SUCCEEDED).
QUOTA ::= 150_000
EXIT-UNCAUGHT ::= 1

main args:
  sandbox-test args --quotas={"heap": QUOTA}
      --prepare=(:: {"blob": ByteArray 200_000})
      --exit=EXIT-UNCAUGHT: | arguments/Map |
    exit EXIT-ATTACK-SUCCEEDED
