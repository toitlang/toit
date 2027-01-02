// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Tests completions in classes that have setters without getters.

class A:
  setter-only= x:

  static static-setter-only= x:

  member:
    setter-only = 1
/*  ^~~~~~~~~~~~~~~
  + setter-only, member
*/

  static static-member:
    static-setter-only = 1
/*  ^~~~~~~~~~~~~~~~~~~~~~
  + static-setter-only, static-member
*/

class B extends A:
  other-setter= x:

  other-member:
    other-setter = 1
/*  ^~~~~~~~~~~~~~~~
  + other-setter, other-member, setter-only
*/

main:
