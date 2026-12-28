// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import monitor

/**
Tests the `defer` statement.

See defer-cancel-timeout-test.toit for the interaction with timeouts and
  cancelations, and defer-constructor-test.toit for constructors.
*/

main:
  test-order
  test-exits
  test-registration
  test-scope
  test-loops
  test-values
  test-parameters
  test-exceptions
  test-variables
  test-nested
  test-lambdas
  test-monitor
  test-inside-cleanup
  test-trailing-block-in-effect-sequence
  test-single-line

test-order:
  log := []
  order log
  expect-list-equals ["body", "third", "second", "first"] log

order log/List -> none:
  defer: log.add "first"
  defer: log.add "second"
  defer:
    log.add "third"
  log.add "body"

test-exits:
  log := []
  expect-equals 42 (exit-return log)
  expect-list-equals ["body", "cleanup"] log

  log = []
  expect-equals "error"
      catch: exit-throw log
  expect-list-equals ["body", "cleanup"] log

  // A non-local return from the block.
  log = []
  expect-equals 499 (exit-non-local-return log)
  expect-list-equals ["block", "cleanup in block", "cleanup"] log

  log = []
  expect-equals 1
      run-block:
        defer: log.add "cleanup"
        if log.is-empty: continue.run-block 1
        2
  expect-list-equals ["cleanup"] log

exit-return log/List -> int:
  defer: log.add "cleanup"
  log.add "body"
  return 42

exit-throw log/List -> none:
  defer: log.add "cleanup"
  log.add "body"
  throw "error"

exit-non-local-return log/List -> int:
  defer: log.add "cleanup"
  run-block:
    defer: log.add "cleanup in block"
    log.add "block"
    return 499
  unreachable

run-block [block]:
  return block.call

// A defer only runs if execution reached it.
test-registration:
  log := []
  registration true log
  expect-list-equals ["first"] log
  log.clear
  registration false log
  expect-list-equals ["second", "first"] log

registration stop-early/bool log/List -> none:
  defer: log.add "first"
  if stop-early: return
  defer: log.add "second"
  log.size

// The cleanup runs at the end of the enclosing sequence.
test-scope:
  log := []
  if true:
    defer: log.add "cleanup"
    log.add "in if"
  log.add "after if"
  expect-list-equals ["in if", "cleanup", "after if"] log

  log.clear
  try:
    defer: log.add "cleanup"
    log.add "in try"
  finally:
    log.add "finally"
  expect-list-equals ["in try", "cleanup", "finally"] log

test-loops:
  log := []
  for i := 0; i < 5; i++:
    defer: log.add "cleanup $i"
    if i == 1: continue
    if i == 3: break
    log.add "body $i"
  expect-list-equals
      ["body 0", "cleanup 0", "cleanup 1", "body 2", "cleanup 2", "cleanup 3"]
      log

  count := 0
  while count < 10_000:
    defer: count++
    log.size
  expect-equals 10_000 count

// A defer doesn't change the value of a block or a lambda.
test-values:
  log := []
  expect-equals 42
      run-block:
        defer: log.add "cleanup"
        42
  expect-equals "ab"
      run-block:
        defer: 1
        x := "a"
        defer: 2
        y := "b"
        x + y
  lambda := ::
    defer: log.add "cleanup"
    log.size + 100
  expect-equals 101 lambda.call
  expect-list-equals ["cleanup", "cleanup"] log

  // Also when there are other values on the stack.
  sum := 1_000 + (if log.is-empty: 1 else:
    defer: log.add "cleanup"
    local := 200
    defer: log.add "cleanup"
    local + 34)
  expect-equals 1_234 sum
  2.repeat: log.remove-last

  value := if log.is-empty:
    1
  else:
    defer: log.clear
    log.size
  expect-equals 2 value
  expect log.is-empty

  // Without a value.
  expect-null
      run-block:
        defer: 499
        nothing

nothing -> none:

test-parameters:
  log := []
  parameters log: null
  expect-list-equals [false, null] log

  log.clear
  parameters log: 499
  expect-list-equals [false, null] log

  log.clear
  e := catch: parameters log: throw "error"
  expect-equals "error" e
  expect-list-equals [true, "error"] log

parameters log/List [block]:
  defer: | is-exception/bool exception |
    log.add is-exception
    log.add (exception and exception.value)
  return block.call

test-exceptions:
  log := []

  // An exception in the cleanup replaces the original one, but the other
  // cleanups are still executed.
  e := catch:
    defer: log.add "first"
    defer: throw "cleanup"
    defer: log.add "third"
    throw "body"
  expect-equals "cleanup" e
  expect-list-equals ["third", "first"] log

  e = catch:
    defer: throw "cleanup"
    log.size
  expect-equals "cleanup" e

  // Exceptions can be caught inside the cleanup.
  e = catch:
    defer: catch: throw "cleanup"
    throw "body"
  expect-equals "body" e

test-variables:
  // The cleanup sees changes to variables.
  x := 1
  seen := null
  if true:
    defer: seen = x
    x = 2
  expect-equals 2 seen

  // The variables after the defer can have the same name in different
  // blocks.
  2.repeat: | i |
    defer: seen = i
    y := i + 10
    expect-equals 10 + i y
  expect-equals 1 seen

  // Variables can be initialized after a defer.
  z/int := ?
  if x == 2:
    defer: seen = null
    z = 499
  else:
    z = 42
  expect-equals 499 z

  // Variables can also be initialized in a defer (just like finally).
  w/int ::= ?
  if true:
    defer: w = 123
    seen = null
  else:
    w = 456
  expect-equals 123 w

  // Many locals.
  a := 1
  defer: expect-equals 21 a
  b := 2
  c := 3
  defer: expect-equals 5 (b + c)
  d := 4
  e := 5
  a = 6 + b + c + d + e + 1
  expect-equals 21 a

test-nested:
  log := []
  if true:
    defer:
      defer: log.add "inner cleanup"
      log.add "cleanup"
    defer:
      [1, 2].do:
        defer: log.add "cleanup $it"
        if it == 1: continue.do
        log.add "last"
    log.add "body"
  expect-list-equals
      ["body", "cleanup 1", "last", "cleanup 2", "cleanup", "inner cleanup"]
      log

test-lambdas:
  // The cleanup and the code after the defer can capture variables, and
  // can be captured.
  log := []
  lambdas := []
  3.repeat: | i |
    counter := i
    defer:
      counter += 10
      lambdas.add (:: log.add counter)
    counter += 100
    lambdas.add (:: counter++)
  lambdas.do: it.call
  expect-list-equals [111, 112, 113] log

monitor Guarded:
  log/List ::= []
  value_ := 0

  update by/int -> int:
    defer: log.add value_
    value_ += by
    if by == 2: return -1
    return value_

  wait-for expected/int -> int:
    defer: log.add "waited"
    await: value_ == expected
    return value_

test-monitor:
  guarded := Guarded
  expect-equals 1 (guarded.update 1)
  expect-equals -1 (guarded.update 2)
  task:: guarded.update 4
  expect-equals 7 (guarded.wait-for 7)
  expect-list-equals [1, 3, 7, "waited"] guarded.log

test-inside-cleanup:
  // Control flow that stays inside the cleanup is allowed.
  log := []
  if true:
    defer:
      for i := 0; i < 10; i++:
        if i == 1: continue
        if i == 3: break
        log.add i
      [1, 2].do:
        if it == 1: continue.do
        log.add "do $it"
      lambda := ::
        [3, 4].do:
          if it == 3: continue.do
          log.add "lambda $it"
      lambda.call
    log.add "body"
  expect-list-equals ["body", 0, 2, "do 2", "lambda 4"] log

test-trailing-block-in-effect-sequence:
  log := []
  trailing-block-method log
  expect-list-equals ["method cleanup"] log

  log.clear
  for i := 0; i < 2; i++:
    defer: log.add "loop $i"
    b := : i
  expect-list-equals ["loop 0", "loop 1"] log

  log.clear
  try:
    log.add "try"
  finally:
    defer: log.add "finally defer"
    b := : 42
  expect-list-equals ["try", "finally defer"] log

  log.clear
  trailing-block-nested-defer log
  expect-list-equals ["inner", "outer"] log

trailing-block-method log/List -> none:
  defer: log.add "method cleanup"
  b := : 42

trailing-block-nested-defer log/List -> none:
  defer: log.add "outer"
  defer: log.add "inner"
  b := : 42

test-single-line:
  log := []
  if true:
    defer: log.add "a"; log.add "b"
    log.add "body"
  expect-list-equals ["body", "a", "b"] log

  log.clear
  if true:
    x := 1; defer: log.add x
    log.add "body"
  expect-list-equals ["body", 1] log
