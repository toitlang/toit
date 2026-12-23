// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class Tank:
  level_ := 0

  level -> int:
/*
  @ getter
  ^
  [getter, setter, read, assign, increment-in-class, increment]
*/
    return level_

  level= value/int:
/*
  @ setter
  ^
  [getter, setter, read, assign, increment-in-class, increment]
*/
    level_ = value

  fill:
    level++
/*
    @ increment-in-class
*/

limit -> int:
/*
@ limit-getter
^
  [limit-getter, limit-setter, limit-assign, limit-read]
*/
  return 1

limit= value/int:
/*
@ limit-setter
^
  [limit-getter, limit-setter, limit-assign, limit-read]
*/

main:
  tank := Tank
  print tank.level
/*
             @ read
*/
  tank.level = 3
/*
       @ assign
       ^
  [getter, setter, read, assign, increment-in-class, increment]
*/
  tank.level += 3
/*
       @ increment
*/
  limit = 5
/*
  @ limit-assign
*/
  print limit
/*
        @ limit-read
*/
