// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .sandbox
import .loop-forms show check-loop-forms

// Every loop form of the language and the core library (loop-forms.toit:
// `repeat` with and without a parameter, with a call, a block variable,
// nested, empty, `continue.repeat`, a non-local return and an exception;
// `do` on arrays, lists, byte arrays, strings, maps, sets and deques; `for`
// and `while` with `break` and `continue`) is accepted by the verifier
// (rule `loop_calls`: a loop step's target is an INVOKE_BLOCK) and computes
// its result in an untrusted container. See quota-run-time-loop-forms-test
// for their preemption.
main args:
  sandbox-test args --error="LOOP-FORMS-OK": | arguments/Map |
    check-loop-forms
    throw "LOOP-FORMS-OK"
