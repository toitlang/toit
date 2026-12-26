// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

statemachine Door:
/*           @ Door */
  counter := 0
/*@ counter */
  open by -> none:
/*@ open */
  helper -> none:
/*@ helper */

  initial state closed:
/*              @ closed */
    tries := 0
/*  @ tries */
    open by:
/*       @ by */
      become opened by
/*             ^
  [opened]
*/
      become opened by
/*                  ^
  [by]
*/
      become opened 499 --name=1
/*                         ^
  [opened-name]
*/
      tries++
/*    ^
  [tries]
*/
      helper
/*    ^
  [helper]
*/

  state opened since --name=2:
/*      @ opened */
/*             @ since */
/*                     @ opened-name */
    open by:
      since = by
/*    ^
  [since]
*/
      counter++
/*    ^
  [counter]
*/
      local-method
/*    ^
  [local-method]
*/
      this.open 3
/*         ^
  [open]
*/
      this.open 3
/*    ^
  [Door]
*/
    local-method -> none: become closed
/*  @ local-method */
/*                               ^
  [closed]
*/

main:
  door := Door
/*        ^
  [Door]
*/
  door.open 3
/*     ^
  [open]
*/
