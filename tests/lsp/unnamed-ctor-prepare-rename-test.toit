// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Test: the keyword of an unnamed constructor can't be renamed.

class Foo:
  constructor:
/*
      ^
  null
*/

  constructor x:
/*
      ^
  null
*/
    return Foo

main:
  Foo
  Foo 1
