// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

foo x --flag=true: return x

main:
  x := 1
  foo x--no-flag
  foo (x)--no-flag
  y := x--no-flag
  foo x--no-
  foo x --no-flag
  unresolved
