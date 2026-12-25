// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class A:
  close:
/*@ A_close */

main:
  a := A
/*@ a */
  defer: | is-exception exception |
/*         @ is-exception */
    a.close
/*     ^
  [A_close]
*/
    print is-exception
/*           ^
  [is-exception]
*/
  b := a
/*@ b */
  b.close
/*  ^
  [A_close]
*/
  b.close
/*^
  [b]
*/
  a.close
/*^
  [a]
*/
