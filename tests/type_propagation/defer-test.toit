// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

main:
  test-block-value
  test-block-value-throws
  test-if-value
  test-update-in-cleanup
  test-return
  test-value-with-early-exit
  test-nested-value-in-defer
  test-parameters
  test-constructor-block-at-end

pick:
  return (random 2) == 0

id x:
  return x

run [block]:
  return block.call

test-block-value:
  // The type of the block is the one of its last expression.
  id
      run:
        defer: id "cleanup"
        42

test-block-value-throws:
  // The type must not include the value of the unwinding path.
  catch:
    id
        run:
          defer: id "cleanup"
          if pick: throw 3.3
          "str"

test-if-value:
  x := if pick:
    defer: id "cleanup"
    42
  else:
    "str"
  id x

test-update-in-cleanup:
  x := null
  if pick:
    defer: x = "str"
    x = 42
  // Either null or a string: the cleanup always overwrites the integer.
  id x

test-return:
  id return-value

return-value:
  defer: id "cleanup"
  if pick: return 42
  return "str"

test-value-with-early-exit:
  id
      run:
        defer: id "cleanup"
        if pick: continue.run "early"
        42

test-nested-value-in-defer:
  defer:
    x := run:
      defer: id "inner"
      for i := 0; i < 2; i++:
        if pick: break
      "ok"
    id x
  id "body"

test-parameters:
  catch:
    defer: | is-exception exception |
      id is-exception
      id exception
    if pick: throw "err"
    id "ok"

class BlockCtor:
  constructor [b]:
    defer: id "ctor"
    b

test-constructor-block-at-end:
  BlockCtor: 42
