// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

statemachine NoStates:

statemachine NoInitial:
  state one:

statemachine TwoInitial:
  initial state one:
  initial state two:

statemachine InitialParameters:
  initial state one x y=2:

statemachine Duplicate:
  initial state one: go: become two
  state two:
  state two:
  go -> none:

statemachine Unreachable:
  initial state one:
  state two:
    state three:

statemachine Become:
  go x -> none:
  value -> int: return 1
  anything: return 1
  static helper: become two 1
  constructor:
    become two 1

  field := (: become two 1)

  initial state one:
    go x:
      if x == 0: become unknown
      if x == 1: become two
      if x == 2: become two 1 2
      if x == 3: become two 1 --named=2
      if x == 4: become two (: 3)
      if x == 5: become inner
      if x == 6: become no-initial
      lambda := :: become two 1
    value: become two 1
    leave: become two 1

  state two x:
    copy := (: become one)
    state inner:
    initial state other:
  state no-initial:
    state deep:

statemachine Members:
  field := 1
  method x/int y/string="" -> int: return x
  abstract required -> none
  enter -> none:
  run := 1

  initial state one:
    constructor:
    static foo:
    static FOO ::= 1
    operator + other: return other
    field := 2
    uninitialized/int
    no-value := ?
    method x: return x
    method x y=3: return x
    required:
    enter: return 1
    enter:
    leave x:
    abstract run
    with-field .field:

  state two [block] .x:
    twice:
    twice:
    x := 5
    state three:
      x := 1

  go: become two

statemachine Missing:
  abstract value -> int
  initial state outer:
    abstract local -> int
    initial state inner:
    state good:
      value: return 1
      local -> int: return 1
  go: become good

class Super:
mixin Mix:

statemachine Extends extends Super:
  initial state one:

statemachine Mixed extends Object with Mix:
  initial state one:

statemachine Good:
  initial state one:

class ExtendsStatemachine extends Good:

statemachine Reserved:
  __state_ := null
  await x: return x
  try-await:
  initial state one:

statemachine Names:
  foo -> none:
  abstract bar -> none
  initial state one:
    count := 0
    own -> none:
    bar:
      super
      own-of-two
      count-of-two
      Names.one
      run
      this.own
    foo:
      super
      super 1
    own-of-one -> none:
      super
    enter: super
    initialized := own
    lambda := :: count
    waiting := await: true
    leave: await: true
    go: become two
  state two:
    count-of-two := 1
    own-of-two -> none:

interface HasFoo:
  foo -> none

statemachine NotImplemented implements HasFoo:
  initial state one:
    foo -> none:

become x: return x
main:
  become 1
  Good.one
  Good.become
