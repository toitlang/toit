// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The base of red-team round 6 (the loop steps LOOP_REPEAT and LOOP_ARRAY,
// format note 19: a loop step's target must be its block call).
// battery-L.sh replaces the body of `victim` with assembled code; `main`
// calls it with a block that prints its argument, then prints "done".

sink x:
  print x

// The method battery-L.sh replaces. Its locals give the frame room for the
// patched bodies; the compiled body calls the block (the base case: the
// library's own `repeat`).
victim [block]:
  a := 1
  b := 2
  c := 3
  d := 4
  e := 5
  f := 6
  (a + b + c + d + e + f - 18).repeat: block.call it

main:
  victim: | x | sink "it $x"
  sink "done"
