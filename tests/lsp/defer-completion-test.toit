// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class A:
  close:

bar:
run [block]: block.call
inner [block]: block.call

main:
  a := A
  defer: | is-exception exception |
    a.close
/*    ^~~~~
  + close
  - bar
*/
    print is-exception
/*        ^~~~~~~~~~~~
  + is-exception, exception, a, bar
  - later
*/
  later := A
  later.close
/*      ^~~~~
  + close
  - bar
*/
  print later
/*      ^~~~~
  + later, a, bar
  - is-exception, exception
*/

  run:
    defer:
      continue.run
/*             ^~~
  +
  - run
*/
      inner:
        continue.inner
/*               ^~~~~
  + inner
  - run
*/
    continue.run
/*           ^~~
  + run
  - inner
*/
