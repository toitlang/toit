// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .sandbox
import system.containers

// The compiled loop step of `Array.do` (LOOP_ARRAY, format note 19) is
// accepted for untrusted programs and stays preemptible (see
// quota-run-time-repeat-test): 10^8 iterations of nested `do`s, without a
// backward branch, are killed at the run-time limit.
main args:
  sandbox-test args --exit=containers.EXIT-CPU-BUDGET --quotas={"run-time-ms": 20}: | arguments/Map |
    a := Array_ 10_000 0
    a.do: a.do: null
