// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class Base:
  constructor:
  constructor.named:

  run x:
/*
  @ base-run
  ^
  [base-run, sub-run, call]
*/
    return x

class Sub extends Base:
  constructor:
    super

  constructor.other:
    super.named

  run x:
/*
  @ sub-run
  ^
  [base-run, sub-run, call]
*/
    return super x + 1

class Closer:
  close --force/bool:
/*
  @ base-close
  ^
  [base-close, sub-close, super-close, call-close]
*/

class SubCloser extends Closer:
  // Not an override, but the 'super' call uses the name of this method.
  close:
/*
  @ sub-close
*/
    super --force

  test:
    // Only calls the method of the super class.
    close --force
/*
    @ super-close
*/

main:
  (SubCloser).close
/*
              @ call-close
*/
  Sub.other.run 1
/*
            @ call
*/
