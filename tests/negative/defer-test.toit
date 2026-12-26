// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

foo -> bool: return true
run [block]: return block.call

return-in-cleanup:
  defer: return
  foo

return-in-block:
  defer:
    run: return 499
  foo

return-in-nested:
  defer:
    defer: foo
    return
  foo

return-in-lambda-in-cleanup:
  defer:
    (:: return 499).call
  foo

break-in-cleanup:
  while true:
    defer: break
    foo

continue-in-cleanup:
  while true:
    defer:
      run: continue
    foo

continue-in-lambda-in-cleanup:
  while true:
    defer: (:: continue).call
    foo

labeled-continue:
  run:
    defer: continue.run 42
    foo

labeled-continue-in-block:
  run:
    defer:
      [1].do: continue.run 42
    foo

labeled-break:
  run:
    defer: break.run 42
    foo

trailing-block-in-value-block:
  run:
    defer: foo
    b := : 42

allowed-control-flow:
  defer:
    while true: break
    [1].do: continue.do
  foo

nothing-after:
  foo
  defer: foo

nothing-after-in-if:
  if foo: defer: foo
  foo

bad-parameters:
  defer: | a | foo
  defer: | a b c | foo
  defer: | a a | foo
  foo

missing-body:
  defer:
  foo

not-a-statement:
  x := defer: foo
  run defer: foo
  defer
  defer --other: foo
  defer:: foo
  foo

not-visible:
  defer: later
  later := 499
  foo

not-initialized:
  x := ?
  defer: print x
  x = 499

final:
  x ::= ?
  if foo:
    defer: x = 1
    x = 2

primitive x:
  defer: foo
  #primitive.core.string-length

primitive-in-cleanup x:
  defer: #primitive.core.string-length
  foo

missing-return -> int:
  defer: foo

main:
  return-in-cleanup
  return-in-block
  return-in-nested
  return-in-lambda-in-cleanup
  break-in-cleanup
  continue-in-cleanup
  continue-in-lambda-in-cleanup
  labeled-continue
  labeled-continue-in-block
  labeled-break
  trailing-block-in-value-block
  allowed-control-flow
  nothing-after
  nothing-after-in-if
  bad-parameters
  missing-body
  not-a-statement
  not-visible
  not-initialized
  final
  primitive "x"
  primitive-in-cleanup "x"
  missing-return
