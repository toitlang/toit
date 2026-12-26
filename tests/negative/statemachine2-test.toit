// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

statemachine Types:
  go -> none:
  name x/string="" -> int?: return null
  initial state one:
    go:
      become two "str"
      become two null
      become three --x=1 --y
    name x: become two "str"
    run: become two "str"
  state two x/int:
  state three --x/string --y/string:

statemachine NamedParameter:
  go -> none:
  initial state one:
    go: become outer
  state outer:
    initial state inner --x:

statemachine InitialNamedParameter:
  initial state outer:
    initial state inner --x:

statemachine DefaultValues:
  initial state outer:
    foo x/int=5 -> int: return x
    bar --y/int=5 -> int: return y
    initial state inner:
      foo x: return x
      state innermost:
        foo x: return x
      initial state other:

statemachine Duplicates:
  initial state one x:
    x := 1
    y := 1
    y := 2
    z= value: return
    z ::= 3
    u := 1
    u -> int: return 1

statemachine TooEarly:
  name -> string: return "machine"
  value= x/int -> none:
  not-in-states -> int: return 1
  constructor:
    print name
    value = 1
    print not-in-states
    task:: print name
  initial state outer:
    copy := name
    inner-name -> string: return "outer"
    inner-value= x/int -> none:
    initial state inner:
      copy2 := name
      copy3 := inner-name
      copy4 := (inner-value = 3)
      name: return "inner"
      value= x:
    state other:
      copy2 := name
      copy3 := inner-name
      inner-name: return "other"
      inner-value= x:
      go: become inner
  go: become other

statemachine Stringify:
  initial state one:
    stringify: return "one"

statemachine UnresolvedTypes:
  foo x/Unknown1 -> Unknown2: return null
  initial state outer:
    foo x: return x
    bar y/Unknown3? -> none:
    initial state one:
      foo x: return x
      bar y:
    state two:
      bar y:
      go: become one
  go: become two

/** See $one and $two and $go. */
statemachine Toitdoc:
  /** Enters $two, but not $three. */
  go -> none:
  /** Leads to $two. */
  initial state one:
    go: become two
  state two:

main:
