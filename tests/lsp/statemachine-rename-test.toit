// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

interface Openable:
  open by -> none
/*
  @ open-interface
  ^
  [open-interface, open-def, open-override1, open-override2, open-override3, open-call1, open-call2]
*/

/// Starts in $closed.
/*             @ closed-doc */
statemachine Door implements Openable:
/*
             @ door-def
             ^
  [door-def, door-use1, door-use2]
*/
  counter := 0
/*
  @ counter-def
  ^
  [counter-def, counter-use1, counter-use2]
*/
  open by -> none:
/*
  @ open-def
  ^
  [open-interface, open-def, open-override1, open-override2, open-override3, open-call1, open-call2]
*/
/*
       @ by-def
       ^
  [by-def, by-use]
*/
    print by
/*        @ by-use */

  initial state closed:
/*
                @ closed-def
                ^
  [closed-def, closed-use1, closed-use2, closed-doc]
*/
    count := 0
/*
    @ count-def
    ^
  [count-def, count-use1, count-use2]
*/
    open by:
/*
    @ open-override1
    ^
  [open-interface, open-def, open-override1, open-override2, open-override3, open-call1, open-call2]
*/
      count++
/*    @ count-use1 */
      print count
/*          @ count-use2 */
      counter++
/*    @ counter-use1 */
      become opened by --name=3
/*
             @ opened-use
             ^
  [opened-def, opened-use]
*/
/*
                         @ name-arg
                         ^
  [name-def, name-arg, name-use]
*/

  state opened since --name=2:
/*
        @ opened-def
        ^
  [opened-def, opened-use]
*/
/*
               @ since-def
               ^
  [since-def, since-use]
*/
/*
                       @ name-def
                       ^
  [name-def, name-arg, name-use]
*/
    count := 0
/*
    @ other-count-def
    ^
  [other-count-def, other-count-use]
*/
    open by:
/*  @ open-override2 */
      if by == 1: open 2
/*                @ open-call1 */
      counter = since + name
/*    @ counter-use2 */
/*              @ since-use */
/*                      @ name-use */
      count = 3
/*    @ other-count-use */
      become closed
/*           @ closed-use1 */

    initial state wide:
      open by:
/*    @ open-override3 */
        super by
        helper
/*      @ helper-use */
        if by == 2: become closed
/*                         @ closed-use2 */
      helper -> none:
/*
      @ helper-def
      ^
  [helper-def, helper-use]
*/

class Other:
  // Not related.
  open by -> none:
/*@ other-open */

test door/Door:
/*        @ door-use1 */

main:
  door := Door
/*        @ door-use2 */
  door.open 3
/*
       @ open-call2
       ^
  [open-interface, open-def, open-override1, open-override2, open-override3, open-call1, open-call2]
*/
