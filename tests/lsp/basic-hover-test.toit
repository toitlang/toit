// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
This is a class.
*/
class A:
  /**
  This is a field.
  */
  field := 42

  constructor:

  /**
  This is a method.
  */
  foo:
    return 499

  /**
  This is a named constructor.
  */
  constructor.named:

  constructor.undocumented-named:

main:
  a := A
  /*   ^
  ```toit
  class A:
    constructor
  ```

  This is a class.
  */

  a.foo
  /*^
  ```toit
  class A:
    foo
  ```

  This is a method.
  */

  a.field
  /*  ^
  ```toit
  class A:
    field := ...
  ```

  This is a field.
  */

  b := A.named
  /*     ^
  ```toit
  class A:
    constructor.named
  ```

  This is a named constructor.
  */

  c := A.undocumented-named
  /*       ^
  ```toit
  class A:
    constructor.undocumented-named
  ```

  This is a class.
  */
