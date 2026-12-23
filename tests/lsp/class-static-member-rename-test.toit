// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class Counter:
/*
      @ class-def
      ^
  [class-def, assign-ref, increment-ref, read-ref, constant-ref, call-ref, inside-ref]
*/
  static count := 0
/*
         @ count-def
         ^
  [count-def, count-assign, count-increment, count-read]
*/
  static LIMIT ::= 10
  static next: return Counter.LIMIT
/*
                      @ inside-ref
*/

main:
  Counter.count = 3
/*
  @ assign-ref
*/
/*
          @ count-assign
*/
  Counter.count++
/*
  @ increment-ref
*/
/*
          @ count-increment
*/
  print Counter.count
/*
        @ read-ref
*/
/*
                @ count-read
*/
  print Counter.LIMIT
/*
        @ constant-ref
*/
  Counter.next
/*
  @ call-ref
*/
