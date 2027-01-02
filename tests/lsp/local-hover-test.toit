// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import monitor

class A:
  method -> A?: return null

  member param/string:
    return param
    /*      ^
    ```toit
    param/string
    ```
    */

compute -> int: return 42

untyped: return 42

fun typed/int untyped nullable/A? --named/bool [block]:
/*    ^
```toit
typed/int
```
*/
  typed
  /* ^
  ```toit
  typed/int
  ```
  */

  untyped
  /* ^
  ```toit
  untyped
  ```
  */

  nullable
  /* ^
  ```toit
  nullable/A?
  ```
  */

  named
  /* ^
  ```toit
  named/bool
  ```
  */

  block.call
  /* ^
  ```toit
  [block]
  ```
  */

main:
  explicit/int := 0
  /* ^
  ```toit
  explicit/int := ...
  ```
  */

  inferred := compute
  /* ^
  ```toit
  inferred/int := ...
  ```
  */

  final ::= A
  /* ^
  ```toit
  final/A ::= ...
  ```
  */

  maybe := final.method
  /* ^
  ```toit
  maybe/A? := ...
  ```
  */

  unknown := untyped
  /* ^
  ```toit
  unknown := ...
  ```
  */

  print inferred + explicit
  /*      ^
  ```toit
  inferred/int := ...
  ```
  */

  print maybe
  /*      ^
  ```toit
  maybe/A? := ...
  ```
  */

  [1, 2].do: | element |
    print element
    /*      ^
    ```toit
    element
    ```
    */

  [1, 2].do:
    print it
    /*    ^
    ```toit
    it
    ```
    */

  for i := 0; i < 2; i++:
    print i
    /*    ^
    ```toit
    i/int := ...
    ```
    */

  lambda := :: | x/int | x
  /*                     ^
  ```toit
  x/int
  ```
  */

  block-local := : it
  /* ^
  ```toit
  block-local := ...
  ```
  */

  block-local.call 1
  /* ^
  ```toit
  block-local := ...
  ```
  */

  typed-block := : | y/int | y
  /*                         ^
  ```toit
  y/int
  ```
  */
  typed-block.call 1

  declared-any/any := 3
  /* ^
  ```toit
  declared-any/any := ...
  ```
  */

  nullable/A? := null
  /* ^
  ```toit
  nullable/A? := ...
  ```
  */

  latch/monitor.Latch? := null
  /* ^
  ```toit
  latch/Latch? := ...
  ```
  */

  print "$declared-any $(nullable) $latch"
  /*      ^
  ```toit
  declared-any/any := ...
  ```
  */

  print "$declared-any $(nullable) $latch"
  /*                      ^
  ```toit
  nullable/A? := ...
  ```
  */

  print inferred
  /*            ^
  ```toit
  inferred/int := ...
  ```
  */

  counter := 0
  2.repeat:
    counter += it
    /* ^
    ```toit
    counter/int := ...
    ```
    */
  captured := :: counter
  /*             ^
  ```toit
  counter/int := ...
  ```
  */
  print captured

  try:
    in-try := "str"
    print in-try
    /*      ^
    ```toit
    in-try/string := ...
    ```
    */
  finally: | is-exception exception |
    print is-exception
    /*      ^
    ```toit
    is-exception/bool := ...
    ```
    */
    print exception
    /*      ^
    ```toit
    exception := ...
    ```
    */

  caught := catch: throw "error"
  /* ^
  ```toit
  caught := ...
  ```
  */
  print caught

GLOBAL ::= [1].map: | in-global/int | in-global + 1
/*                                    ^
```toit
in-global/int
```
*/

class B:
  f1/int := 0
  f2/string := ""
  f3/List := [1].map: | in-field/int | in-field + 1
  /*                                   ^
  ```toit
  in-field/int
  ```
  */

  constructor .f1 --.f2:
  /*           ^
  ```toit
  class B:
    f1/int := ...
  ```
  */

  constructor.named .f1/int:
  /*                 ^
  ```toit
  class B:
    f1/int := ...
  ```
  */

  constructor.flag --.f2:
  /*                  ^
  ```toit
  class B:
    f2/string := ...
  ```
  */

  value= new-value/int:
    f1 = new-value
    /*    ^
    ```toit
    new-value/int
    ```
    */

  operator + other/B -> B:
    return other
    /*      ^
    ```toit
    other/B
    ```
    */

  // The parameter shadows the field.
  shadowing f1/string:
    return f1
    /*     ^
    ```toit
    f1/string
    ```
    */

defaults a/int b/int=a --named/any=b [--block]:
/*                   ^
```toit
a/int
```
*/
  print b
  /*    ^
  ```toit
  b/int
  ```
  */

  print named
  /*      ^
  ```toit
  named/any
  ```
  */

  block.call
  /* ^
  ```toit
  [block]
  ```
  */

declared-any-param x/any untyped:
/*                 ^
```toit
x/any
```
*/
  print "$x $untyped"
  /*            ^
  ```toit
  untyped
  ```
  */
