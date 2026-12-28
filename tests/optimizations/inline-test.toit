// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .utils
import ...tools.snapshot show *
import expect show *

SOURCE ::= """
  class A:
    next/A?
    value/any := ?
    constructor .next .value:

    is-last -> bool: return next == null
    value-as-a -> A: return value as A
    chain -> bool: return value-as-a.is-last
    twice -> bool: return next == next
    overridden -> int: return 1

  class B extends A:
    constructor: super null 0
    overridden -> int: return 2

  inlined-null-check a/A: return a.is-last
  inlined-as a/A: return a.value-as-a
  too-long-chain a/A: return a.chain
  not-inlined-twice a/A: return a.twice
  not-inlined-overridden a/A: return a.overridden

  // The callees are inlined, too, but not without a limit. That must not depend on
  //   the order of the methods.
  class C:
    x/any := null
    small1 -> C: return x as C
    medium1 -> C: return small1.small1.small1
    large1 -> C: return medium1.medium1.medium1
    large2 -> C: return medium2.medium2.medium2
    medium2 -> C: return small2.small2.small2
    small2 -> C: return x as C

  limited-size-1 c/C: return c.large1
  limited-size-2 c/C: return c.large2

  monitor M:
    value_ := 0
    value: return value_

  not-inlined-monitor m/M: return m.value

  nullable a/A?: return a.value
  after-call a/A?:
    a.value = 0
    return a.value
  after-compound a/A?:
    a.value += 1
    return a.value
  after-null-method a/A?:
    a.stringify
    return a.value
  after-if a/A?:
    if a: return a.value
    return 0
  after-return a/A?:
    if not a: return 0
    return a.value
  after-throw a/A?:
    if a == null: throw "NULL"
    return a.value
  after-assignment a/A?:
    if a: a = a.next
    return a.value
  in-loop a/A?:
    while a:
      print a.value
      a = a.next

  main:
    a := A (A null 1) B
    inlined-null-check a
    inlined-as a
    too-long-chain a
    not-inlined-twice a
    not-inlined-overridden a
    c := C
    c.x = c
    limited-size-1 c
    limited-size-2 c
    not-inlined-monitor M
    nullable a
    after-call a
    after-compound a
    after-null-method a
    after-if a
    after-return a
    after-throw a
    after-assignment a
    in-loop a
  """

main args:
  [1, 2].do: test args --optimization-level=it

test args/List --optimization-level/int:
  program := (compile args --optimization-level=optimization-level SOURCE).decode
  // Whether the method still has calls of methods of A.
  expectations := {
    "inlined-null-check": false,
    // The cast can throw. We want to see the method in the stack trace, unless the
    //   program should be as fast as possible.
    "inlined-as": optimization-level < 2,
    "too-long-chain": true,
    "not-inlined-twice": true,
    "not-inlined-overridden": true,
    "not-inlined-monitor": true,
    "nullable": true,
    "after-null-method": true,
    "after-if": false,
    "after-return": false,
    "after-throw": false,
    "after-assignment": true,
    "in-loop": false,
  }
  methods := extract-methods program expectations.keys
  expectations.do: | name/string has-call/bool |
    method/ToitMethod := methods[name]
    found := false
    method.do-bytecodes: | bytecode bci |
      if bytecode.name == "INVOKE_STATIC":
        target := target-of-invoke-static program method bci
        if target.holder-name == "A" or target.holder-name == "M": found = true
      else if bytecode.name.starts-with "INVOKE_VIRTUAL":
        found = true
    if has-call != found: print "Unexpected result for $name with -O$optimization-level"
    expect-equals has-call found

  // The first access is a virtual call, as the object might be null. The others aren't.
  { "after-call": 1, "after-compound": 1 }.do: | name/string expected/int |
    method/ToitMethod := (extract-methods program [name])[name]
    count := 0
    method.do-bytecodes: | bytecode _ |
      if bytecode.name == "INVOKE_VIRTUAL_GET" or bytecode.name == "INVOKE_VIRTUAL_SET": count++
    expect-equals expected count

  ["limited-size-1", "limited-size-2"].do: | name/string |
    method/ToitMethod := (extract-methods program [name])[name]
    // At most three operations with up to three bytes, and what every method needs.
    expect method.bytecodes.size <= 16
