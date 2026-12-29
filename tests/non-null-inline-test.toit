// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that the compiler doesn't draw wrong conclusions from null checks, and
  that inlined methods do the same as calls.
*/

import expect show *

class A:
  next/A?
  value/any
  count := 0
  constructor .next=null --.value=0:

  is-last -> bool: return next == null
  has-next -> bool: return next != null
  next-as-b -> B: return next as B
  next-next -> A?: return next-checked.next
  next-checked -> A:
    if not next: throw "NO_NEXT"
    return next
  loop -> A: return loop2
  loop2 -> A: return loop
  constant -> int: return 42
  self -> A: return this
  name -> string: return "A"
  overridden -> string: return name
  typed-value -> int: return value

class B extends A:
  constructor next/A?=null --value=0: super next --value=value
  name -> string: return "B"

/** Is never instantiated. */
class Abstract:
  super-value: return "Abstract"
  forwarding: return super-value

class Concrete extends Abstract:
  super-value: return super
  forwarding: return super

class Concrete2 extends Abstract:
  super-value: return "Concrete2"

class Eq:
  operator == other: throw "CALLED"

class HasEq:
  eq/Eq ::= Eq
  is-null -> bool: return eq == null

mixin NullCheckMixin1:
  is-null -> bool: return this == null

mixin NullCheckMixin2 extends NullCheckMixin1:
  is-null -> bool: return super

class MixinEq extends Object with NullCheckMixin2:
  operator == other: throw "CALLED"

confuse x/any -> any: return x

maybe x/A? -> A?: return x

expect-null-error [block]:
  exception := catch block
  expect (exception == "LOOKUP_FAILED" or exception == "AS_CHECK_FAILED")

main:
  test-conditions
  test-assignments
  test-loops
  test-blocks
  test-lambdas
  test-try
  test-null-is-object
  expect-null-error: next-of-object null
  expect-null (next-of-object A)
  test-inline

test-conditions:
  a/A? := maybe A
  n/A? := maybe null
  if a: expect a.is-last
  if n: unreachable
  else: expect-null-error: n.is-last
  if not n: expect-null-error: n.is-last
  if n != null: unreachable
  if n == null: expect-null-error: n.is-last
  if a and a.is-last: expect-equals 0 a.value
  if a or n: expect-null-error: n.is-last
  if n or a: expect-null-error: n.is-last
  if not (n and a): expect-null-error: n.is-last
  if n is A: unreachable
  expect-null-error: n.is-last
  if n is not A: expect-null-error: n.is-last
  x := n ? n.is-last : "null"
  expect-equals "null" x
  test-return a
  expect-null-error: test-return-inverted n
  test-throw a

test-return a/A?:
  if not a: return
  expect a.is-last

test-return-inverted n/A?:
  if n: return
  n.is-last

test-throw a/A?:
  if not a: throw "NULL"
  expect a.is-last

test-assignments:
  a/A? := maybe A
  if a:
    a = null
    expect-null-error: a.is-last
  a = A
  expect a.is-last
  a = maybe null
  expect-null-error: a.is-last
  a = maybe A
  a = A
  if (confuse true): a = null
  expect-null-error: a.is-last
  b/A? := null
  if (confuse true): b = A
  else: b = B
  expect-equals "A" b.name
  b = B
  expect-equals "B" b.name
  b = maybe null
  expect-null-error: b.is-last

test-loops:
  current/A? := A (A A)
  count := 0
  while current:
    expect-equals (current.next == null) current.is-last
    current = current.next
    count++
  expect-equals 3 count
  expect-null-error: current.is-last

  // In the second iteration it is null.
  current = A
  count = 0
  exception := catch:
    while true:
      expect current.is-last
      count++
      current = null
  expect (exception == "LOOKUP_FAILED" or exception == "AS_CHECK_FAILED")
  expect-equals 1 count

  current = A
  while current:
    if (confuse true):
      current = null
      break
  expect-null-error: current.is-last

  current = A
  is-first := true
  while is-first or current == null:
    if not is-first:
      expect-null-error: current.is-last
      break
    is-first = false
    current = null
    if (confuse true): continue
    current = A

  for i/A? := A A; i; i = i.next:
    expect-equals (i.next == null) i.is-last

  list := [A (A A), A]
  while entry := (list.is-empty ? null : list.remove-last):
    expect (entry as A).name == "A"

test-blocks:
  a/A? := maybe A
  if a:
    3.repeat: expect a.is-last
    // The block changes the variable.
    call-twice: | i |
      if i == 0:
        expect a.is-last
      else:
        expect-null-error: a.is-last
      a = null
    expect-null-error: a.is-last

  b/A? := maybe A
  if b:
    // The block runs after the variable has changed.
    block := (: b.is-last)
    expect block.call
    b = null
    expect-null-error: block.call

call-twice [block]:
  block.call 0
  block.call 1

test-lambdas:
  a/A? := maybe A
  if a:
    lambda := :: a.is-last
    expect lambda.call

  b/A? := maybe A
  if b:
    lambda := :: b.is-last
    expect lambda.call
    b = null
    expect-null-error: lambda.call
    expect-null-error: b.is-last

  c/A? := A
  clear := :: c = null
  if c:
    clear.call
    expect-null-error: c.is-last

  d/A := A
  change := :: d = B
  expect-equals "A" d.name
  change.call
  expect-equals "B" d.name

  parameter-in-lambda A

parameter-in-lambda p/A:
  expect-equals "A" p.name
  (:: p = B).call
  expect-equals "B" p.name
  expect-throw "AS_CHECK_FAILED": p = confuse "wrong"

test-try:
  a/A? := maybe A
  if a:
    try:
      a = null
    finally:
      expect-null-error: a.is-last
    expect-null-error: a.is-last

  b/A? := maybe null
  catch:
    if not b: throw "NULL"
  expect-null-error: b.is-last

  c/A? := maybe null
  try:
    if (confuse true): c = A
  finally:
    if not c: throw "UNREACHABLE"
  expect c.is-last

/** Null is an `Object`, and of course a `Null_`. */
test-null-is-object:
  a/A? := maybe null
  if a is Object:
    expect-null-error: a.is-last
    expect-null-error: a.next
    expect-null-error: a.count = 5
  else:
    unreachable
  if a is Null_: expect-null-error: a.next
  expect-null-error: a is Object and a.next
  if a is not Object: unreachable
  expect-null-error: a.next

as-object x/any -> Object: return x

// Not in a block, where the compiler knows less about the variable.
next-of-object x:
  a/A? := A
  a = (as-object x) as any
  return a.next

class Counter:
  count := 0
  get -> A:
    count++
    return A B

test-inline:
  a := A B
  expect-not a.is-last
  expect a.has-next
  expect-equals "B" a.next-as-b.name
  expect-null a.next-next
  expect-throw "NO_NEXT": (A).next-next
  expect-throw "AS_CHECK_FAILED": (A A).next-as-b
  expect-throw "AS_CHECK_FAILED": (A).next-as-b
  expect-equals 42 a.constant
  expect-identical a a.self
  expect-equals "A" a.overridden
  expect-equals "B" (B).overridden
  expect-equals 0 a.typed-value
  expect-throw "AS_CHECK_FAILED": (A --value="str").typed-value
  expect-not (HasEq).is-null
  expect-not (MixinEq).is-null
  expect-not (confuse MixinEq).is-null

  expect-equals "Abstract" (Concrete).super-value
  expect-equals "Abstract" (Concrete).forwarding
  expect-equals "Concrete2" (Concrete2).forwarding

  // The receiver is evaluated exactly once.
  counter := Counter
  expect counter.get.has-next
  expect-equals 1 counter.count
  expect-not counter.get.is-last
  expect-equals 2 counter.count
  expect-equals 42 counter.get.constant
  expect-equals 3 counter.count
  expect-equals "B" counter.get.next-as-b.name
  expect-equals 4 counter.count

  n/A? := maybe null
  expect-null-error: n.has-next
  expect-null-error: n.constant
  // Don't inline forever.
  if (confuse false): a.loop
