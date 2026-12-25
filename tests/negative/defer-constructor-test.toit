// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class Base:
  constructor:
  hook:

class ThisBeforeSuper extends Base:
  constructor:
    // The object isn't constructed if there is an exception before the super call.
    defer: hook
    super

class FieldBeforeSuper extends Base:
  x/int
  constructor:
    defer: print x
    x = 1
    super

class ForcesSuper extends Base:
  x/int
  constructor:
    // Forces the super call before the field is initialized.
    defer: hook
    x = 1

class FinalInCleanup extends Base:
  x/int
  constructor:
    defer: x = 1
    super

class SuperInCleanup extends Base:
  constructor:
    defer: super
    print "foo"

class TwoSupers extends Base:
  constructor:
    super
    defer: null
    super

class NotOnAllPaths extends Base:
  x/int
  constructor arg:
    defer: null
    if arg: x = 1
    super

main:
  ThisBeforeSuper
  FieldBeforeSuper
  ForcesSuper
  FinalInCleanup
  SuperInCleanup
  TwoSupers
  NotOnAllPaths true
