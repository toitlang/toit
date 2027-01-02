// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Test: calls on receivers with a type are only renamed if the type is in the
// hierarchy of the renamed method, even if the program has other methods with
// the same name.

class A:
  foo:
/*
  @ A.foo
  ^
  [A.foo, I.foo, call-a, call-b, call-i, call-any, call-main]
*/
    return 1

// The interface is only connected to 'A.foo' through the class 'B'.
interface I:
  foo
/*
  @ I.foo
  ^
  [A.foo, I.foo, call-a, call-b, call-i, call-any, call-main]
*/

class B extends A implements I:

class Other:
  foo:
/*
  @ Other.foo
  ^
  [Other.foo, call-other, call-this, call-any]
*/
    return 2

  test a/A b/B i/I other/Other any-value:
    a.foo
/*
      @ call-a
*/
    b.foo
/*
      @ call-b
*/
    i.foo
/*
      @ call-i
      ^
  [A.foo, I.foo, call-a, call-b, call-i, call-any, call-main]
*/
    other.foo
/*
          @ call-other
          ^
  [Other.foo, call-other, call-this, call-any]
*/
    foo
/*
    @ call-this
*/
    any-value.foo
/*
              @ call-any
*/

main:
  b := B
  (b as I).foo
/*
           @ call-main
*/
  (Other).test b b b Other b
