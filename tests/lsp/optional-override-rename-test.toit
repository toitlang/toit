// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Test: overriding methods may have more optional parameters than the
// overridden ones.

class Base:
  write data:
/*
  @ base-write
  ^
  [base-write, sub-write, call-base, call-sub, call-sub-optional]
*/
    return data

class Sub extends Base:
  write data from=0 --flush=false:
/*
  @ sub-write
  ^
  [base-write, sub-write, call-base, call-sub, call-sub-optional]
*/
    return from

  // Can't be reached by the same calls.
  write:
/*
  @ other-write
  ^
  [other-write, call-other]
*/
    return null

class Open:
  close --force:
/*
  @ open-close
  ^
  [open-close, optional-close, call-without, call-with]
*/
    return force

class OpenOptional extends Open:
  close --force=false:
/*
  @ optional-close
  ^
  [open-close, optional-close, call-without, call-with]
*/
    return force

main:
  base/Base := Sub
  base.write 1
/*
       @ call-base
*/
  sub := Sub
  sub.write 1
/*
      @ call-sub
*/
  sub.write 1 2 --flush
/*
      @ call-sub-optional
*/
  sub.write
/*
      @ call-other
*/
  optional := OpenOptional
  optional.close
/*
           @ call-without
*/
  optional.close --force
/*
           @ call-with
*/
