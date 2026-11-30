// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .sandbox
import system.containers

// The compiled loop step of `repeat` (LOOP_REPEAT, format note 19) is
// accepted for untrusted programs and stays preemptible: the step's target
// is its block call, where the core checks for preemption (the verifier
// requires that shape), so a process spinning in nested `repeat`s, which
// have no backward branch, is killed when it exceeds its run-time limit,
// as quota-run-time-test's `while` loop is. See also quota-run-time-do-test
// (LOOP_ARRAY) and review/red-team/round6 (loops that do not call are
// rejected).
main args:
  sandbox-test args --exit=containers.EXIT-CPU-BUDGET --quotas={"run-time-ms": 20}: | arguments/Map |
    1_000_000_000.repeat: 1_000_000_000.repeat: null
