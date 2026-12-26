// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

repeat-twice [block]:
/*
@ def
^
  [def, call, label, nested-call, nested-label, outer-label]
*/
  block.call 1
  block.call 2

class Runner:
  each [block]:
/*
  @ each-def
  ^
  [each-def, each-call, each-label]
*/
    block.call 1

main:
  increment := :
/*
  @ local-def
  ^
  [local-def, local-label, local-call]
*/
    if it < 0: continue.increment 0
/*
                        @ local-label
*/
    it + 1
  increment.call 1
/*
  @ local-call
*/

  repeat-twice: | x |
/*
  @ call
*/
    if x == 1: continue.repeat-twice
/*
                        @ label
*/
    print x

  repeat-twice: | x |
/*
  @ nested-call
*/
    2.repeat:
      if x == it: continue.repeat-twice
/*
                           @ nested-label
*/
      if x == 5: continue.repeat
    [1].do:
      continue.repeat-twice
/*
               @ outer-label
*/

  (Runner).each:
/*
           @ each-call
*/
    if it == 1: continue.each
/*
                         @ each-label
*/
    print it
