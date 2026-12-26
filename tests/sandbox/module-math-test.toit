// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import math
import system.containers

math-sin_ x:
  #primitive.math.sin

// The math module is allowed as a whole in untrusted sandboxes.
main args:
  if args is Map:
    expect-equals 0.0 (math.sin 0.0)
    expect-equals 1.0 (math.cos 0.0)
    expect-equals 8.0 (math.pow 2 3)
    expect ((math.atan2 1.0 1.0) - (math.PI / 4.0)).abs < 1e-12
    expect ((math.log math.E) - 1.0).abs < 1e-12
    expect-throw "WRONG_OBJECT_TYPE": math-sin_ "bad"
    return
  c := containers.start containers.current {"child": true} --untrusted
  expect-equals 0 c.wait
