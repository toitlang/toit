// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The tokens of this file are checked in semantic-tokens-full-compiler-test.toit.

import .semantic-tokens2 as pre
import core show List
import core as kernel
import math show PI sqrt
import math as m

export PI

GLOBAL ::= 42
global-var/int := 0

toplevel-fun x/int [block] --named/pre.SomeClass?=null -> int:
  local := x + GLOBAL
  final ::= local
  global-var = final
  global-var += 1
  block.call local
  list/List := []
  list.add final
  size := list.size
  other := pre.SomeClass
  if other is pre.SomeClass: return 0
  casted := other as any
  return toplevel-fun 1 --named=null: it + 1

class Base:
  field/int := 0
  final-field/string ::= ""
  static STATIC-CONST ::= 7

  constructor:

  constructor.named .field:

  constructor.factory value/int:
    return Base.named value

  method arg/int -> int:
    field = arg
    field++
    this.field = 3
    helper
    helper-with-arg final-field
    return field + STATIC-CONST + (static-fun arg)

  helper: return null
  helper-with-arg x: return x
  setter= value/int: field = value

  static static-fun x/int -> int: return x

abstract class Sub extends Base implements Inter:
  abstract abstract-method
  inter-method: return helper

interface Inter:
  inter-method

main:
  base := Base
  base2 := Base.named 3
  base.method 1
  base.setter = 5
  base.field
  Base.static-fun 2
  Base.STATIC-CONST
  lambda := :: | param | param + 1
  [1, 2].do: | element/int |
    print element
  print "interpolated $base.field and $(base.method 2)"
  // Unresolved identifiers do not have tokens.
  unresolved-function base
  Base.unresolved-static
  // The target of a virtual call isn't known. Calls with arguments are
  // assumed to be method calls.
  base.unresolved-member 1
  // Locals shadow globals.
  GLOBAL := 3
  print GLOBAL

mixin Mix:
  mix-field := 0
  mix-method: return 1

interface Inter2:
  inter2-method

abstract class WithMixin extends Base with Mix implements Inter2:
  own-final ::= ?

  constructor .own-final:

  operator + other: return this

  // Members of mixins and interfaces are found for calls on 'this'. The
  // interface method is found, even though its implementation is missing.
  use-members:
    mix-method
    this.mix-method
    mix-field = 1
    this.inter2-method
    return own-final + this.final-field.size

  // The parameter shadows the toplevel function.
  shadowing print: return print

  // The instance method is not accessible from the static method.
  print x: return x
  static in-static: print 3

more with-mixin/WithMixin:
  with-mixin + with-mixin
  // Imported globals and functions, with and without prefix.
  PI + (sqrt 4.0) + m.PI + (m.sqrt 4.0)
  kernel.int.parse "1"
  kernel.int.MAX
  // Columns are in UTF-16 code units.
  non-ascii := "😀é".size + global-var + "é".size
  // Labels are not references.
  [1].do: continue.do 1
  try:
    print non-ascii
  finally: | is-exception exception |
    print is-exception
    print exception
