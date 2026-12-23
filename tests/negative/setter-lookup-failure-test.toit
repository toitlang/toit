// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

class A:
  x: return 499

class B:

class WithSetter:
  x := 499

confuse x -> any: return x

main:
  (confuse WithSetter).x = 1
  catch --trace: (confuse A).x = 1
  catch --trace: (confuse A).x += 1
  catch --trace: (confuse B).x = 1
  (confuse B).x += 1
