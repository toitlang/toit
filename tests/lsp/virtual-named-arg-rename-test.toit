// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class Shape:
  scale --factor/int [--on-done]:
/*
                        @ base-done
*/
/*
          @ base-factor
          ^
  [base-factor, base-factor-use, sub-factor, sub-factor-use, call-factor]
*/
    print factor
/*
          @ base-factor-use
*/
    on-done.call
/*
    @ base-done-use
*/

class Square extends Shape:
  scale --factor/int [--on-done]:
/*
          @ sub-factor
*/
/*
                        @ sub-done
                        ^
  [sub-done, sub-done-use, base-done, base-done-use, call-done]
*/
    print factor
/*
          @ sub-factor-use
*/
    on-done.call
/*
    @ sub-done-use
*/

main:
  shape/Shape := Square
  shape.scale
      --factor=3
/*
        @ call-factor
        ^
  [base-factor, base-factor-use, sub-factor, sub-factor-use, call-factor]
*/
      --on-done=: print "done"
/*
        @ call-done
*/
