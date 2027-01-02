// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class Point:
  x/int
/*
  @ x-def
  ^
  [x-def, x-storing, x-named-storing, x-assign, x-static-read, x-this-assign, x-this-static-read, x-named-argument, x-read]
*/
  y/int := 0
/*
  @ y-def
  ^
  [y-def, y-assign, y-this-assign, y-read]
*/

  constructor .x:
/*
               @ x-storing
*/

  constructor.named --.x:
/*
                       @ x-named-storing
                       ^
  [x-def, x-storing, x-named-storing, x-assign, x-static-read, x-this-assign, x-this-static-read, x-named-argument, x-read]
*/

  constructor.computed a/int:
    x = a
/*
    @ x-assign
    ^
  [x-def, x-storing, x-named-storing, x-assign, x-static-read, x-this-assign, x-this-static-read, x-named-argument, x-read]
*/
    y = x
/*
    @ y-assign
*/
/*
        @ x-static-read
        ^
  [x-def, x-storing, x-named-storing, x-assign, x-static-read, x-this-assign, x-this-static-read, x-named-argument, x-read]
*/

  constructor.this-computed a/int:
    this.x = a
/*
         @ x-this-assign
         ^
  [x-def, x-storing, x-named-storing, x-assign, x-static-read, x-this-assign, x-this-static-read, x-named-argument, x-read]
*/
    this.y = this.x
/*
         @ y-this-assign
*/
/*
                  @ x-this-static-read
                  ^
  [x-def, x-storing, x-named-storing, x-assign, x-static-read, x-this-assign, x-this-static-read, x-named-argument, x-read]
*/

main:
  p := Point.named --x=3
/*
                     @ x-named-argument
*/
  print p.x
/*
          @ x-read
*/
  print p.y
/*
          @ y-read
*/

// The initializer is resolved for each constructor.
class Lazy:
  compute := ::
    count := 0
/*
    @ count-def
    ^
  [count-def, count-increment, count-read]
*/
    2.repeat: count++
/*
              @ count-increment
              ^
  [count-def, count-increment, count-read]
*/
    count
/*
    @ count-read
*/

  constructor:

  constructor.other:
