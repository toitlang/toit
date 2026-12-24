// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/** A door. */
statemachine Door:
  counter := 0
  open by/int -> none: throw "NOT_ALLOWED"
  helper -> none:

  initial state closed:
    enter: counter++
    open by: become opened by

  state opened since/int:
    tries := 0
    leave: tries = 0

    initial state wide:
      run: become slim
      local -> int: return since

    state slim:
      open by: become wide
