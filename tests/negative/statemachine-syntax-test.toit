// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

abstract statemachine AbstractMachine:
  initial state one:

statemachine Syntax:
  go -> none:
  initial state one:
    go:
      become 3
      become two.three
      become (two)
      x := become two
      foo (become two)
      become two:
        3
  abstract state two:
  state no-colon
  state three x/int y/string --flag=true: foo
  state return-type -> int:
  foo x -> none:

statemachine Operators:
  initial state one:
  initial state one two three
    go: become

// Outside of a statemachine these aren't keywords.
class NoStatemachine:
  initial state one:
  state x:
    become x

state foo:

main:
  become foo
