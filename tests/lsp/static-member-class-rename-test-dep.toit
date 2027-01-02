// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class Statics:
/*
      @ def
      ^
  [def, toitdoc, named-call, static-call, constant, assignment, prefixed]
*/
  static CONSTANT ::= 3
  static counter := 0

  constructor.named:

  static fun x/int -> int:
    // Inside the class the members don't need the name of the class.
    return x + CONSTANT + counter

/// Uses $Statics.fun.
/*        @ toitdoc */
helper -> int:
  return 499
