// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests the resolution of names in statemachines, and the changes of states.

See `statemachine-run-test.toit` for the interaction with tasks.
*/

log/List := []

main:
  test-door
  test-nested
  test-parameters
  test-fields
  test-overloads
  test-super
  test-this
  test-setters-and-fields
  test-constructors
  test-lambdas
  test-blocks
  test-interface
  test-abstract
  test-change-order
  test-become-self
  test-become-from-machine
  test-exceptions
  test-initial-failure
  test-partial-hooks
  test-partial-hooks-fail
  test-generic-calls
  test-static
  test-two-machines
  test-fields-as-setters
  test-same-line
  test-layout

check-log expected/List -> none:
  expect-list-equals expected log
  log = []

statemachine Door:
  opened-count := 0

  open -> none: throw "NOT_ALLOWED"
  close -> none:
  abstract is-open -> bool

  initial state closed:
    is-open: return false
    open: become opened "hand"

  state opened by/string:
    is-open: return true
    enter:
      opened-count++
      log.add "opened by $by"
    leave: log.add "leave"
    close: become closed

test-door:
  door := Door
  expect-not door.is-open
  door.close
  door.open
  expect door.is-open
  expect-throw "NOT_ALLOWED": door.open
  expect door.is-open
  door.close
  expect-not door.is-open
  expect-equals 1 door.opened-count
  check-log ["opened by hand", "leave"]

statemachine Nested:
  name -> string: return "none"
  next -> none: throw "UNHANDLED"
  up -> none:
  count -> int: return -1

  initial state a:
    name: return "a"
    enter: log.add "+a"
    leave: log.add "-a"
    next: become outer 10

  state outer count/int:
    // The parameter implements the method of the machine.
    enter: log.add "+outer"
    leave: log.add "-outer"
    up: become a
    describe -> string: return "outer"
    call-describe -> string: return describe

    initial state b:
      name: return "b $call-describe"
      enter: log.add "+b"
      leave: log.add "-b"
      next:
        count++
        become c

    state c:
      enter: log.add "+c"
      leave: log.add "-c"
      name: return "c $call-describe"
      describe -> string: return "c-in-$super"
      next: become d

      initial state c1:
        enter: log.add "+c1"
        leave: log.add "-c1"

      state d:
        enter: log.add "+d"
        leave: log.add "-d"
        describe -> string: return "d-in-$super"
        next: become outer (count + 1)
        name: return "d $call-describe $super"

test-nested:
  machine := Nested
  check-log ["+a"]
  expect-equals "a" machine.name
  expect-equals -1 machine.count
  machine.next
  check-log ["-a", "+outer", "+b"]
  expect-equals "b outer" machine.name
  expect-equals 10 machine.count
  machine.next
  // The outer state is neither left nor initialized again.
  check-log ["-b", "+c", "+c1"]
  expect-equals 11 machine.count
  expect-equals "c c-in-outer" machine.name
  machine.next
  check-log ["-c1", "+d"]
  expect-equals "d d-in-c-in-outer c d-in-c-in-outer" machine.name
  // Leaves the outer state and enters it again.
  machine.next
  check-log ["-d", "-c", "-outer", "+outer", "+b"]
  expect-equals 12 machine.count
  machine.up
  check-log ["-b", "-outer", "+a"]

statemachine Parameters:
  result := null

  initial state start-state:
    run-test which/int:
      if which == 0: become target 1
      if which == 1: become target 1 2
      if which == 2: become target 1 --named=3
      if which == 3: become target --named=4 1 2 --flag
      if which == 4: become target --no-flag 1 5
      if which == 5: become target --named=count-up count-up

  state target a b=(default a) --named=b --flag/bool=false:
    enter: result = [a, b, named, flag]

  default x: return x + 10
  counter := 0
  count-up -> int: return ++counter
  run-test which/int -> none:

test-parameters:
  check := : | which expected |
    machine := Parameters
    machine.run-test which
    expect-list-equals expected machine.result
  check.call 0 [1, 11, 11, false]
  check.call 1 [1, 2, 2, false]
  check.call 2 [1, 11, 3, false]
  check.call 3 [1, 2, 4, true]
  check.call 4 [1, 5, 5, false]
  // Evaluated from left to right.
  check.call 5 [2, 12, 1, false]

statemachine Fields:
  base := 1
  next-base -> int:
    base++
    return base
  go -> none:
  sum -> int: return 0

  initial state first:
    go: become second 5

  state second x/int:
    a := x + 1
    b ::= next-base
    c/int? := null
    list := [x, a, b]
    lambda ::= :: base * 100
    sum: return list.reduce: | p q | p + q
    go: become inner

    state inner:
      d ::= x + a
      e := list.size + d
      sum: return d + e + lambda.call + (c or 0)
      go:
        c = 3
        a += 10
        x--
        become other d

    state other old/int:
      sum: return old * 1000 + a + x + c

    initial state empty:

test-fields:
  machine := Fields
  machine.go
  expect-equals (5 + 6 + 2) machine.sum
  machine.go
  // d = 11, e = 14, lambda = 200.
  expect-equals 225 machine.sum
  machine.go
  expect-equals (11000 + 16 + 4 + 3) machine.sum
  // Every time the state is entered, its fields are new.
  machine2 := Fields
  machine2.go
  expect-equals 2 machine2.base

statemachine Overloads:
  foo -> string: return "foo"
  foo x -> string: return "foo $x"
  foo --named x=1 -> string: return "foo $named $x"
  foo x [block] -> string: return "foo $x $(block.call x)"
  bar [--optional] --other=2 -> string: return "$optional.call $other"
  change-it -> none:

  initial state plain:
    change-it: become overridden
  state overridden:
    foo: return "FOO"
    foo x: return "FOO $x $foo"
    foo x --named: return "FOO $named $x"
    foo x [block]: return "FOO $x $(block.call x + 1)"
    bar --other [--optional]: return "$other $optional.call"

test-overloads:
  machine := Overloads
  expect-equals "foo" machine.foo
  expect-equals "foo 3" (machine.foo 3)
  expect-equals "foo 4 1" (machine.foo --named=4)
  expect-equals "foo 4 5" (machine.foo --named=4 5)
  expect-equals "foo 4 8" (machine.foo 4: it * 2)
  expect-equals "x 2" (machine.bar --optional=: "x")
  machine.change-it
  expect-equals "FOO" machine.foo
  expect-equals "FOO 3 FOO" (machine.foo 3)
  // The default value of the declaration.
  expect-equals "FOO 4 1" (machine.foo --named=4)
  expect-equals "FOO 4 5" (machine.foo --named=4 5)
  expect-equals "FOO 4 10" (machine.foo 4: it * 2)
  expect-equals "2 x" (machine.bar --optional=: "x")

statemachine Super:
  value x/int -> int: return x
  next -> none:

  initial state outer:
    value x: return 10 * (super x)
    local x -> int: return x + 1

    initial state inner:
      value x: return 1 + (super x + 1) + (local 0)
      local x -> int: return 100 + (super x)
      next: become direct
  state direct:
    value x: return -(super x)

  stringify: return "Super($super)"

test-super:
  machine := Super
  // local = 100 + 1.
  expect-equals (1 + 10 * 4 + 101) (machine.value 3)
  machine.next
  expect-equals -3 (machine.value 3)
  expect ("$machine".starts-with "Super(an instance")

statemachine This:
  me -> any: return null
  other -> string: return "machine"
  ask -> string: return ""
  initial state only:
    me: return this
    other: return "state"
    ask: return "$this.other $other $(ask-other this)"

ask-other machine/This -> string: return machine.other

test-this:
  machine := This
  expect-identical machine machine.me
  // Calls from inside of an event are handled immediately.
  expect-equals "state state state" machine.ask

statemachine Setters:
  stored := 0
  static calls := 0
  value -> int: return stored
  value= x/int -> none: stored = x
  change -> none:
  mode -> string: return "machine"

  initial state normal:
    change:
      value = 5
      value += 2
      value++
      stored *= 10
      become doubled
  state doubled:
    counter := 0
    twice -> int: return counter * 2
    twice= x -> none: counter = x / 2
    value= x: stored = x * 2
    value: return stored + counter
    change:
      stored = 1
      counter = 3
      twice = twice + 10
      value = value

test-setters-and-fields:
  machine := Setters
  machine.value = 3
  expect-equals 3 machine.value
  machine.change
  expect-equals 80 machine.stored
  machine.value = 4
  expect-equals 8 machine.stored
  machine.change
  // counter = (6 + 10) / 2 = 8, value = 1 + 8.
  expect-equals 18 machine.stored
  expect-equals 26 machine.value

statemachine Constructors:
  name/string
  final ::= 42
  constructor .name:
    log.add "constructor"
  constructor.named --upper/bool:
    name = upper ? "NAMED" : "named"
    log.add "named"
  constructor.factory:
    return Constructors "factory"
  initial state only:
    copy ::= name
    enter: log.add "enter $copy $final"

test-constructors:
  Constructors "x"
  check-log ["constructor", "enter x 42"]
  Constructors.named --upper
  check-log ["named", "enter NAMED 42"]
  expect-equals "factory" Constructors.factory.name
  check-log ["constructor", "enter factory 42"]

statemachine Lambdas:
  calls := 0
  make -> Lambda: return :: called
  called -> int: return ++calls
  leave-it -> none:

  initial state one:
    count := 0
    make: return ::
      count++
      own
    own -> int: return count + 1000
    leave-it: become two
  state two:

test-lambdas:
  machine := Lambdas
  lambda := machine.make
  expect-equals 1001 lambda.call
  expect-equals 1002 lambda.call
  machine.leave-it
  // The state doesn't exist anymore.
  expect-throw "STATE_CHANGED": lambda.call
  expect-equals 1 machine.make.call

statemachine Blocks:
  visit list/List -> none:
  run-block [block] -> any: return block.call
  name -> string: return "searching"

  initial state searching:
    visit list:
      list.do:
        if it > 2: become found it
        log.add it
      log.add "none"
  state found value/int:
    name:
      return run-block:
        run-block: value * 2
        return "found $value"

test-blocks:
  machine := Blocks
  machine.visit [1, 2]
  check-log [1, 2, "none"]
  expect-equals "searching" machine.name
  machine.visit [1, 5, 2]
  check-log [1]
  expect-equals "found 5" machine.name
  // The block may leave the event.
  machine.run-block:
    expect-equals "found 5" machine.name
    test-blocks-return machine
  expect-equals 3 (machine.run-block: 3)

test-blocks-return machine/Blocks -> int:
  machine.run-block: return 499
  unreachable

interface Switchable:
  toggle -> none
  is-on -> bool

statemachine Lamp implements Switchable:
  abstract toggle -> none
  abstract is-on -> bool
  initial state off:
    toggle: become on
    is-on: return false
  state on:
    toggle: become off
    is-on: return true

test-interface:
  lamp/Switchable := Lamp
  expect-not lamp.is-on
  lamp.toggle
  expect lamp.is-on
  expect lamp is Switchable
  expect lamp is Lamp

statemachine Abstract:
  abstract value -> int
  next -> none:
  initial state outer:
    abstract factor -> int
    value: return factor * 2
    initial state one:
      factor -> int: return 1
      next: become two
    state two factor/int=2:

    leave: log.add factor-or-exception_
    factor-or-exception_:
      return catch: return factor

test-abstract:
  machine := Abstract
  expect-equals 2 machine.value
  machine.next
  expect-equals 4 machine.value

statemachine Order:
  go -> none:
  back -> none:
  touch -> none: log.add "touch"
  fail -> none:

  initial state start-state:
    leave: log.add "leave start"
    go:
      log.add "go"
      helper
      // Not reached, as `helper` is a method. The `become` only leaves that one.
      log.add "after helper"
    helper: become x (log-and-return "argument")
    log-and-return value:
      log.add value
      return value

  state x text/string:
    field := log.add "field"
    enter:
      log.add "enter $text"
      touch
      if text == "argument": become y
      log.add "not reached"
    leave: log.add "leave x"

  state y:
    enter: log.add "enter y"

test-change-order:
  machine := Order
  machine.go
  check-log [
    "go",
    "argument",
    "field",
    "after helper",
    "leave start",
    "enter argument",
    "touch",
    "leave x",
    "enter y",
  ]

statemachine Again:
  go -> none:
  count -> int: return 0
  initial state only count/int=0:
    enter: log.add "enter"
    leave: log.add "leave"
    go: become only count + 1

test-become-self:
  machine := Again
  machine.go
  machine.go
  expect-equals 2 machine.count
  check-log ["enter", "leave", "enter", "leave", "enter"]

statemachine FromMachine:
  reset -> none: become idle
  inner -> none: become deep
  outer-only -> none: become outer 4
  name -> string: return "?"

  initial state idle:
    name: return "idle"
  state outer x=3:
    enter: log.add "enter outer $x"
    leave: log.add "leave outer"
    // The statement in the machine isn't inside of the state.
    state deep:
      name: return "deep $x"
    initial state other:
      name: return "other $x"

test-become-from-machine:
  machine := FromMachine
  machine.inner
  expect-equals "deep 3" machine.name
  check-log ["enter outer 3"]
  machine.inner
  check-log ["leave outer", "enter outer 3"]
  machine.reset
  expect-equals "idle" machine.name
  check-log ["leave outer"]
  machine.outer-only
  expect-equals "other 4" machine.name
  check-log ["enter outer 4"]

fail message/string -> any:
  throw message

statemachine Exceptions:
  go where/string -> none:
  abstract name -> string
  twice -> none:

  initial state first:
    leave: log.add "leave first"
    name: return "first"
    go where:
      if where == "handler": throw "handler"
      if where == "argument": become second (fail where)
      if where == "after": fail-late
      become second where
    fail-late:
      helper
      throw "after"
    helper: become second "x"
    twice:
      helper
      become second "y"

  state second where/string:
    field := where == "field" ? (fail where) : null
    name: return "second"
    enter:
      if where == "enter": throw "enter"
      if where == "chain": become third
      if where == "both":
        helper
        throw "both"
    helper: become third
    leave: throw "leave"
    go _: become third

  state third:
    name: return "third"
    enter: log.add "enter third"

test-exceptions:
  // An event that fails doesn't change the state, even if it already asked for it.
  ["handler", "argument", "after", "field"].do: | where |
    machine := Exceptions
    expect-throw where: machine.go where
    expect-equals "first" machine.name
    check-log []
  // If `enter` fails, then the machine is in the new state.
  machine := Exceptions
  expect-throw "enter": machine.go "enter"
  expect-equals "second" machine.name
  // If `leave` fails, the state changes anyway.
  expect-throw "leave": machine.go ""
  expect-equals "third" machine.name
  check-log ["leave first", "enter third"]
  // The first exception wins.
  machine = Exceptions
  expect-throw "leave": machine.go "chain"
  expect-equals "third" machine.name
  // An `enter` that fails doesn't change the state again.
  machine = Exceptions
  expect-throw "both": machine.go "both"
  expect-equals "second" machine.name
  // Only one change for each event.
  machine = Exceptions
  expect-throw "ALREADY_CHANGING_STATE": machine.twice
  expect-equals "first" machine.name
  log = []

statemachine InitialFailure:
  initial state outer:
    enter: log.add "enter outer"
    leave: log.add "leave outer"
    initial state inner:
      enter: throw "INNER"
      leave: log.add "leave inner"

test-initial-failure:
  expect-throw "INNER": InitialFailure
  check-log ["enter outer", "leave inner", "leave outer"]

/**
A machine in which every state only has some of `enter` and `leave`.

A change of the state only runs what the states have. The names of the states
  say what they have: `e` for `enter` and `l` for `leave`.
*/
statemachine PartialHooks:
  go target/string -> none:
    if target == "plain": become plain
    if target == "e": become e
    if target == "l": become l
    if target == "deep": become inner
    if target == "deep-l": become inner-l
    if target == "chain": become chain
    if target == "outer-l": become outer-l
  sibling -> none:
  where -> string: return "?"
  touch -> string: return where

  initial state plain:
    where: return "plain"

  state e:
    where: return "e"
    enter: log.add "+e"

  state l:
    where: return "l"
    leave: log.add "-l"

  // Neither `enter` nor `leave`, but inner states that have them.
  state outer:
    where: return "outer"
    state middle-e:
      enter: log.add "+middle-e in $touch"
      state inner:
        where: return "inner"
        sibling: become inner-l
      state inner-l:
        where: return "inner-l"
        leave: log.add "-inner-l"
        sibling: become inner

  // The `become` of an `enter` is followed, although the next state has no `enter`.
  state chain:
    enter:
      log.add "+chain"
      become inner-e

  state outer-l:
    where: return "outer-l"
    leave: log.add "-outer-l"
    initial state inner-plain:
    state inner-e:
      where: return "inner-e"
      enter: log.add "+inner-e"

test-partial-hooks:
  machine := PartialHooks
  check-log []
  machine.go "e"
  check-log ["+e"]
  machine.go "plain"
  check-log []
  machine.go "l"
  check-log []
  machine.go "plain"
  check-log ["-l"]
  // Only the state in the middle has an `enter`. The machine is already in the
  // innermost state when it runs.
  machine.go "deep"
  check-log ["+middle-e in inner"]
  expect-equals "inner" machine.where
  // The states in the middle and outside stay active.
  machine.sibling
  check-log []
  expect-equals "inner-l" machine.where
  machine.sibling
  check-log ["-inner-l"]
  expect-equals "inner" machine.where
  machine.go "l"
  check-log []
  machine.go "deep-l"
  check-log ["-l", "+middle-e in inner-l"]
  machine.go "chain"
  check-log ["-inner-l", "+chain", "+inner-e"]
  expect-equals "inner-e" machine.where
  machine.go "outer-l"
  // Leaves the outer state and enters it again.
  check-log ["-outer-l"]
  expect-equals "outer-l" machine.where
  machine.go "plain"
  check-log ["-outer-l"]
  expect-equals "plain" machine.where

statemachine PartialHooksFail:
  go target/string -> none:
    if target == "plain": become plain
    if target == "bad-enter": become bad-enter
    if target == "bad-leave": become bad-leave
    if target == "nested": become inner
    if target == "both": become bad-enter-inner
  where -> string: return "?"

  initial state plain:
    where: return "plain"

  state bad-enter:
    where: return "bad-enter"
    enter:
      // Doesn't count, as the `enter` fails.
      to-plain
      throw "ENTER"
    // The `become` only leaves this method.
    to-plain: become plain

  state bad-leave:
    where: return "bad-leave"
    leave: throw "LEAVE"

  state outer:
    state bad-middle:
      enter: throw "MIDDLE"
      state inner:
        where: return "inner"
        enter: log.add "+inner"
        leave: log.add "-inner"

  state bad-leave-outer:
    leave: throw "LEAVE OUTER"
    state bad-enter-inner:
      where: return "bad-enter-inner"
      enter: throw "ENTER INNER"

test-partial-hooks-fail:
  machine := PartialHooksFail
  // The change is completed, and then the exception is thrown.
  expect-throw "ENTER": machine.go "bad-enter"
  expect-equals "bad-enter" machine.where
  machine.go "bad-leave"
  expect-throw "LEAVE": machine.go "plain"
  expect-equals "plain" machine.where
  // The inner state is entered, although the `enter` of its outer state failed.
  expect-throw "MIDDLE": machine.go "nested"
  expect-equals "inner" machine.where
  check-log ["+inner"]
  // The first exception wins.
  expect-throw "ENTER INNER": machine.go "both"
  check-log ["-inner"]
  expect-equals "bad-enter-inner" machine.where
  expect-throw "LEAVE OUTER": machine.go "bad-enter"
  expect-equals "bad-enter" machine.where
  // The machine still works.
  machine.go "plain"
  expect-equals "plain" machine.where
  check-log []

test-generic-calls:
  machine/any := Door
  machine.open
  expect-equals true machine.is-open
  machine.close
  log = []

statemachine Static:
  static LIMIT ::= 3
  static double x: return x * 2
  value -> int: return 0
  initial state only:
    twice ::= double LIMIT
    value: return twice + LIMIT + Static.LIMIT

test-static:
  expect-equals 6 (Static.double Static.LIMIT)
  machine := Static
  expect-equals 12 machine.value

statemachine Ping:
  partner/Pong? := null
  hit count/int -> none:
  hits -> int: return 0
  initial state only:
    hits := 0
    hit count:
      hits++
      if count > 0: partner.hit (count - 1)

statemachine Pong:
  partner/Ping
  constructor .partner:
  hit count/int -> none:
  hits -> int: return 0
  initial state only:
    hits := 0
    hit count:
      hits++
      if count > 0: partner.hit (count - 1)

test-two-machines:
  ping := Ping
  pong := Pong ping
  ping.partner = pong
  // The calls come back to a machine that is still handling an event.
  ping.hit 5
  expect-equals 3 ping.hits
  expect-equals 3 pong.hits

statemachine FieldSetters:
  level -> int: return 0
  level= x/int -> none: log.add "default $x"
  limit -> int: return 0
  limit= x/int -> none:
  go -> none:

  initial state none-yet:
    go: become outer 1

  state outer level/int:
    limit= x: log.add "limit $x"
    initial state inner:
      go: become other
    state other:
      limit := 10
      // The setter of the outer state isn't used.
      go: limit++

test-fields-as-setters:
  machine := FieldSetters
  machine.level = 5
  expect-equals 0 machine.level
  machine.go
  // The field of the state implements the setter of the machine.
  machine.level = 6
  expect-equals 6 machine.level
  machine.level++
  expect-equals 7 machine.level
  machine.limit = 3
  expect-equals 0 machine.limit
  machine.go
  machine.limit = 20
  machine.go
  expect-equals 21 machine.limit
  expect-equals 7 machine.level
  expect-equals ["default 5", "limit 3"] log
  log = []

statemachine SameLine:
  values -> List: return []
  go -> none: become two
  initial state one: enter: [1, 2].do: log.add it
  state two: values := [3, 4].map: it + 1

test-same-line:
  machine := SameLine
  check-log [1, 2]
  machine.go
  expect-equals [4, 5] machine.values

statemachine Layout:
  sum -> int: return 0
  start -> none:

  initial state first:
    start:
      become second
          1
          --y=2
  state second
      x/int
      --y/int
  :
    initial state inner
        --z/int=3
    :
      sum: return x + y + z

  state unused: start: become unused

test-layout:
  machine := Layout
  machine.start
  expect-equals 6 machine.sum
