// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

interface I1:
  i1-method -> int

interface I2 extends I1:

mixin M1:
  mixin-method x: return x

class Base:

abstract class A extends Base with M1 implements I2:
  field/int := 0
  final-field/string? ::= null
  untyped-field := null

  constructor:

  constructor.named x/int --flag/bool=false:

  constructor.factory y/string:
    return B

  i1-method -> int: return 499

  abstract abstract-method x/int -> string?

  /** Documented. */
  method x/int y/string?=null [block] --named/bool --optional/int=42 [--named-block] -> none:

  untyped x y=x:
    return y

  long-default --value/string="This is a very long default value that is not shown":

  operator + other/A -> A: return this

  setter= value/int:

  static static-method a/int -> int: return a

  static STATIC-CONSTANT/int ::= 42

class B extends A:
  abstract-method x/int -> string?: return null

global-function x/int [block] -> int:
  return x

global-variable/int := 499

CONSTANT ::= "str"

main:
  a/A := B
  /* ^
  ```toit
  abstract class A extends Base with M1 implements I2
  ```
  */

  b := B
  /*   ^
  ```toit
  class B extends A
  ```
  */

  i2/I2 := a
  /*  ^
  ```toit
  interface I2 extends I1
  ```
  */

  m1/M1 := a
  /*  ^
  ```toit
  mixin M1
  ```
  */

  a.field
  /*  ^
  ```toit
  abstract class A:
    field/int := ...
  ```
  */

  a.final-field
  /*  ^
  ```toit
  abstract class A:
    final-field/string? ::= ...
  ```
  */

  a.untyped-field
  /*  ^
  ```toit
  abstract class A:
    untyped-field := ...
  ```
  */

  A.named 1
  /*  ^
  ```toit
  abstract class A:
    constructor.named x/int --flag/bool=false
  ```
  */

  A.factory "str"
  /*  ^
  ```toit
  abstract class A:
    constructor.factory y/string
  ```
  */

  a.i1-method
  /*  ^
  ```toit
  abstract class A:
    i1-method -> int
  ```
  */

  a.abstract-method 1
  /*  ^
  ```toit
  abstract class A:
    abstract abstract-method x/int -> string?
  ```
  */

  a.method 1 --named --named-block=(: null): null
  /*  ^
  ```toit
  abstract class A:
    method x/int y/string?=null [block] --named/bool --optional/int=42 [--named-block] -> none
  ```

  Documented.
  */

  a.untyped 1
  /*  ^
  ```toit
  abstract class A:
    untyped x y=x
  ```
  */

  a.long-default
  /*  ^
  ```toit
  abstract class A:
    long-default --value/string=... -> none
  ```
  */

  a.setter = 3
  /*  ^
  ```toit
  abstract class A:
    setter= value/int
  ```
  */

  A.static-method 1
  /*  ^
  ```toit
  abstract class A:
    static static-method a/int -> int
  ```
  */

  A.STATIC-CONSTANT
  /*  ^
  ```toit
  abstract class A:
    static STATIC-CONSTANT/int
  ```
  */

  b.abstract-method 1
  /*  ^
  ```toit
  class B:
    abstract-method x/int -> string?
  ```
  */

  b.mixin-method 1
  /*  ^
  ```toit
  mixin M1:
    mixin-method x
  ```
  */

  global-function 1: null
  /*  ^
  ```toit
  global-function x/int [block] -> int
  ```
  */

  global-variable
  /*  ^
  ```toit
  global-variable/int
  ```
  */

  CONSTANT
  /* ^
  ```toit
  CONSTANT
  ```
  */
