// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class Accessors:
  value_ := 0

  value -> int: return value_

  value= new-value/int:
/*
  @ setter-def
  ^
  [setter-def, setter-override, setter-call]
*/
    value_ = new-value

  hello -> int: return 2
/*
  @ hello-def
  ^
  [hello-def, hello-override, hello-call]
*/

class SubAccessors extends Accessors:
  // The 'super' keyword is a call to the overridden method, but must not be
  // renamed.
  hello -> int: return super
/*@ hello-override */

  value= new-value/int:
/*@ setter-override */
    super = new-value

main:
  accessors := SubAccessors
  accessors.value = 3
/*
            @ setter-call
            ^
  [setter-def, setter-override, setter-call]
*/
  accessors.hello
/*
            @ hello-call
            ^
  [hello-def, hello-override, hello-call]
*/
