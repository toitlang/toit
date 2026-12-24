// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests that the words of the statemachine syntax can still be used as names.
*/

state := 1
initial x: return x + 1
become x: return x * 2
run --enter/int=0 --leave/int=0: return enter - leave

class Machine:
  state/string := "a"
  initial/int
  constructor .initial:

  enter: return "enter"
  leave: return "leave"
  run: return enter + leave
  become state/string: this.state = state
  await x: return x

  change: become state + "b"

class statemachine:
  value: return 499

statemachine Uses:
  state := "field"
  initial -> string: return "initial"
  become x -> string: return "called $x"
  statemachine -> int: return 3
  run-it -> string: return ""

  initial state one:
    run-it:
      become := 5
      enter := become + 1
      state += "!"
      // A `become` that isn't followed by an identifier is a name.
      return "$state $initial $become $enter $statemachine $(this.become 3)"

  state state:
    enter: this.state = "in state"

  go: become state

main:
  expect-equals 1 state
  state = 2
  expect-equals 3 (initial state)
  expect-equals 4 (become state)
  expect-equals 1 (run --enter=3 --leave=2)

  machine := Machine 7
  machine.become "x"
  machine.change
  expect-equals "xb" machine.state
  expect-equals 7 machine.initial
  expect-equals "enterleave" machine.run
  expect-equals 3 (machine.await 3)

  expect-equals 499 (statemachine).value

  uses := Uses
  expect-equals "field! initial 5 6 3 called 3" uses.run-it
  uses.go
  expect-equals "in state" uses.state
