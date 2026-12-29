// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

main:
  before := 100
/*
  @ before-def
  ^
  [before-def, before-cleanup, before-body]
*/
  defer:
    print before
/*        @ before-cleanup */
  after := before
/*
  @ after-def
  ^
  [after-def, after-use]
*/
/*         @ before-body */
  print after
/*      @ after-use */
