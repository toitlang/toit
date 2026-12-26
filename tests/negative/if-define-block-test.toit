// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

main:
  foo: 3

foo [block]:
  // The compiler must not crash.
  if x := block: print x.call
  if y := (: 499): print y.call
  else: print y.call
  // The result of the block is fine.
  if z := block.call: print z
  unresolved
