// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

statemachine Door:
  counter := 0
  open by -> none:
  helper -> none:

  initial state closed:
    tries := 0
    open by:
      become opened by
/*           ^~~~~~
  + closed, opened, broken
  - open, Door, counter
*/
      tries++
/*    ^~~~~
  + tries, by, counter, open, helper, local-method, Door, await
  - since, opened
*/
    local-method -> none:

  state opened since:
    open by:
      since = by
/*    ^~~~~
  + since, by, counter, helper, Door
  - tries, local-method, closed
*/
      this.open 3
/*         ^~~~
  + open, helper, counter
  - since, tries
*/

  state broken:

  fail: become broken

main:
  door := Door
/*        ^~~~
  + Door
  - closed, opened
*/
  door.open 3
/*     ^~~~
  + open, helper, counter
  - since, tries
*/
