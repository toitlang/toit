// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .static-member-class-rename-test-dep
import .static-member-class-rename-test-dep as dep

main:
  a := Statics.named
/*
       @ named-call
       ^
  [def, toitdoc, named-call, static-call, constant, assignment, prefixed]
*/
  b := Statics.fun 1
/*     @ static-call */
  c := Statics.CONSTANT
/*     @ constant */
  Statics.counter = 3
/*
  @ assignment
*/
  d := dep.Statics.named
/*         @ prefixed */
  print [a, b, c, d]
