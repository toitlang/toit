// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *

/**
Tests `defer` statements in constructors.

The code after a `defer` is still considered to be at the top-level of the
  constructor.
*/

log := []

expect-log expected/List -> none:
  expect-list-equals expected log
  log.clear

class Base:
  base/int
  constructor .base=0:
    log.add "base"
  constructor.named --value/int:
    base = value
    log.add "base named"
  hook: log.add "hook"

// Explicit super calls.
class Explicit extends Base:
  x/int
  y/int
  constructor arg/int:
    defer: log.add "cleanup $arg"
    x = arg
    defer: log.add "second"
    y = x + 1
    super x + y
    defer: log.add "after super $x"
    hook

  constructor.named arg/int:
    x = arg
    defer: log.add "cleanup"
    y = arg
    super.named --value=arg

  constructor.only-super:
    x = 1
    y = 2
    defer: null
    super 3

// The super call is inserted automatically at the first access to 'this'.
class Implicit extends Base:
  x/int
  constructor arg/int:
    defer: log.add "cleanup"
    x = arg
    log.add "static"
    hook

  constructor.in-cleanup arg/int:
    x = arg
    log.add "static"
    // The cleanup uses 'this', so the super call must be before it.
    defer: hook
    log.add "body"

  constructor.at-end arg/int:
    defer: log.add "cleanup"
    x = arg

  constructor.throws arg/int:
    defer: | is-exception _ | log.add "cleanup $is-exception"
    x = arg
    if arg == 0: throw "zero"
    hook

class NoBase:
  x/int
  constructor .x:
    defer: log.add "cleanup"
    log.add x

  constructor.branches arg/bool:
    defer: log.add "cleanup"
    if arg:
      defer: log.add "in if"
      x = 1
    else:
      x = 2

mixin Mixin:
  in-mixin/int := ?
  constructor:
    defer: log.add "mixin cleanup"
    in-mixin = 499
    log.add "mixin static"
    super
    log.add "mixin body"

mixin ImplicitSuperMixin:
  in-implicit-mixin/int := ?
  constructor:
    defer: log.add "implicit mixin cleanup"
    in-implicit-mixin = 77
    log.add "implicit mixin static"

class WithImplicitSuperMixin extends Base with ImplicitSuperMixin:
  x/int
  constructor .x:
    defer: log.add "cleanup"

class ThrowingBase:
  constructor:
    log.add "throwing base"
    throw "base-fail"

class ImplicitSuperThrows extends ThrowingBase:
  x/int
  constructor .x:
    defer: | is-exception exception |
      log.add "cleanup $is-exception $(exception and exception.value)"

class BlockAtEnd extends Base:
  constructor [b]:
    defer: log.add "block-param cleanup"
    b

  constructor.local:
    b := : 42
    defer: log.add "block-local cleanup"
    b

  constructor.after-super [b]:
    defer: log.add "after-super cleanup"
    super 1
    b

class WithMixin extends Base with Mixin:
  x/int
  constructor arg/int:
    defer: log.add "cleanup"
    x = arg
    super arg
    log.add in-mixin

  constructor.complex-super arg/int:
    defer: log.add "cleanup"
    x = arg
    local := arg + 1
    defer: log.add "second"
    super (local + (compute x))
    log.add in-mixin

  constructor.implicit-super arg/int:
    defer: log.add "cleanup"
    x = arg
    defer: log.add "second"
    hook

  constructor.at-end arg/int:
    defer: log.add "cleanup"
    x = arg

  static compute x/int -> int: return x * 100

main:
  explicit := Explicit 1
  expect-equals 1 explicit.x
  expect-equals 2 explicit.y
  expect-equals 3 explicit.base
  expect-log ["base", "hook", "after super 1", "second", "cleanup 1"]

  explicit = Explicit.named 5
  expect-equals 5 explicit.base
  expect-equals 5 explicit.y
  expect-log ["base named", "cleanup"]

  explicit = Explicit.only-super
  expect-equals 3 explicit.base
  expect-log ["base"]

  implicit := Implicit 7
  expect-equals 7 implicit.x
  expect-log ["static", "base", "hook", "cleanup"]

  implicit = Implicit.in-cleanup 8
  expect-equals 8 implicit.x
  expect-log ["static", "base", "body", "hook"]

  implicit = Implicit.at-end 9
  expect-equals 9 implicit.x
  expect-log ["base", "cleanup"]

  expect-throw "zero": Implicit.throws 0
  expect-log ["cleanup true"]
  Implicit.throws 1
  expect-log ["base", "hook", "cleanup false"]

  no-base := NoBase 3
  expect-equals 3 no-base.x
  expect-log [3, "cleanup"]
  expect-equals 1 (NoBase.branches true).x
  expect-log ["in if", "cleanup"]
  expect-equals 2 (NoBase.branches false).x
  expect-log ["cleanup"]

  with-mixin := WithMixin 11
  expect-equals 11 with-mixin.x
  expect-equals 11 with-mixin.base
  expect-equals 499 with-mixin.in-mixin
  expect-log ["mixin static", "base", "mixin body", "mixin cleanup", 499, "cleanup"]

  with-mixin = WithMixin.complex-super 3
  expect-equals 3 with-mixin.x
  expect-equals 304 with-mixin.base
  expect-equals 499 with-mixin.in-mixin
  expect-log ["mixin static", "base", "mixin body", "mixin cleanup", 499, "second", "cleanup"]

  with-mixin = WithMixin.implicit-super 4
  expect-equals 4 with-mixin.x
  expect-equals 0 with-mixin.base
  expect-equals 499 with-mixin.in-mixin
  expect-log ["mixin static", "base", "mixin body", "mixin cleanup", "hook", "second", "cleanup"]

  with-mixin = WithMixin.at-end 5
  expect-equals 5 with-mixin.x
  expect-equals 499 with-mixin.in-mixin
  expect-log ["mixin static", "base", "mixin body", "mixin cleanup", "cleanup"]

  with-implicit-mixin := WithImplicitSuperMixin 6
  expect-equals 6 with-implicit-mixin.x
  expect-equals 77 with-implicit-mixin.in-implicit-mixin
  expect-log ["implicit mixin static", "base", "implicit mixin cleanup", "cleanup"]

  expect-throw "base-fail": ImplicitSuperThrows 12
  expect-log ["throwing base", "cleanup true base-fail"]

  BlockAtEnd: 42
  expect-log ["base", "block-param cleanup"]
  BlockAtEnd.local
  expect-log ["base", "block-local cleanup"]
  BlockAtEnd.after-super: 42
  expect-log ["base", "after-super cleanup"]
