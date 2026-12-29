// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests that the compiler correctly uses that a variable can't be null after
  one of its methods was called.
*/

class A:
  x/int := ?
  constructor .x:
  foo -> int: return x
  add y -> int: return x + y

maybe x -> A?: return x == 0 ? null : A x

twice x -> int:
  a := maybe x
  return a.foo + a.x

compound x -> int:
  a := maybe x
  a.x++
  a.x += 10
  return a.x

// 'null' also has 'stringify' and '=='.
stringified x -> any:
  a := maybe x
  a.stringify
  if a == 5: return "five"
  return a.foo

// The argument changes the variable after the receiver was evaluated.
changed-by-argument x -> int:
  a := maybe x
  a.add (run: a = null)
  return a.foo

class Node:
  next/any := null
  value -> int: return 42
  // Returns null for the last step.
  operator + steps/int -> Node?: return steps == 1 ? null : this
  add other -> int: return 1

maybe-node x -> Node?: return x ? Node : null

// The receiver is the old value of the variable.
assigned-before-call -> any:
  node := maybe-node false
  node.next = node = Node
  return node

// After the call the variable has the new value.
assigned-null -> int:
  node := maybe-node true
  node.next = node = maybe-node false
  return node.value

incremented-to-null -> int:
  node := maybe-node true
  node.add (node += 1)
  return node.value

post-incremented-to-null -> int:
  node := maybe-node true
  node.add node++
  return node.value

append -> int:
  first := Node
  last := first
  3.repeat: last.next = last = Node
  count := 0
  for node/any := first; node; node = node.next: count++
  return count

abstract class Config:
  abstract port -> int

// Never instantiated.
class TlsConfig extends Config:
  port -> int: return 443

class Client:
  config_/Config?
  constructor .config_=null:

  port -> int:
    config := config_
    if config: return config.port
    return 80

changed-by-block -> int:
  a := maybe 4
  set-null := : a = null
  a.foo
  set-null.call
  return a.foo

changed-by-lambda -> int:
  a := maybe 4
  set-null := :: a = null
  a.foo
  set-null.call
  return a.foo

changed-in-loop -> int:
  a := maybe 4
  sum := 0
  for i := 0; i < 2; i++:
    sum += a.foo
    a = maybe 1 - i
  return sum + a.foo

only-in-one-branch flag/bool -> int:
  a := maybe 0
  if flag: a.foo
  return a.foo

in-condition x -> int:
  a := maybe x
  if x == 1 or a.foo == 5: return 1
  return a.foo

in-try -> int:
  a := maybe 0
  try:
    a.foo
  finally: | is-exception _ |
    expect is-exception
    // The call in the body failed.
    return (catch: a.foo) ? 1 : 2

caught -> int:
  a := maybe 0
  catch: a.foo
  return a.foo

copy x -> int:
  a := maybe x
  b := a
  b.foo
  return a.foo

copy-of-changed -> int:
  a := maybe 3
  b := a
  a = null
  b.foo
  return a.foo

copy-that-changes -> int:
  a := maybe 0
  b := a
  b = A 3
  b.foo
  return a.foo

run [block] -> int:
  block.call
  return 0

expect-lookup-failed [block]:
  expect-equals "LOOKUP_FAILED" (catch block)

main:
  expect-lookup-failed: assigned-before-call
  expect-lookup-failed: assigned-null
  expect-lookup-failed: incremented-to-null
  expect-lookup-failed: post-incremented-to-null
  expect-equals 4 append
  expect-equals 80 (Client).port

  expect-equals 6 (twice 3)
  expect-lookup-failed: twice 0
  expect-equals 14 (compound 3)
  expect-lookup-failed: compound 0
  expect-equals 3 (stringified 3)
  expect-lookup-failed: stringified 0
  expect-lookup-failed: changed-by-argument 3
  expect-lookup-failed: changed-by-block
  expect-lookup-failed: changed-by-lambda
  expect-lookup-failed: changed-in-loop
  expect-lookup-failed: only-in-one-branch false
  expect-lookup-failed: only-in-one-branch true
  expect-equals 1 (in-condition 1)
  expect-equals 4 (in-condition 4)
  expect-lookup-failed: in-condition 0
  expect-equals 1 in-try
  expect-lookup-failed: caught
  expect-equals 3 (copy 3)
  expect-lookup-failed: copy 0
  expect-lookup-failed: copy-of-changed
  expect-lookup-failed: copy-that-changes
