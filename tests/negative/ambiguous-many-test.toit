// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .ambiguous-a
import .ambiguous-a as prefix
import .ambiguous-b
import .ambiguous-b as prefix
import .ambiguous-c
import .ambiguous-c as prefix
import .ambiguous-d
import .ambiguous-e as exported

main:
  // Three modules without prefix.
  foo
  bar = 1
  c := AmbiguousC
  c = null as AmbiguousC
  // Three modules with the same prefix.
  prefix.foo
  // Through the exports of another module.
  exported.foo
  // The core library and two modules.
  d/Duration? := null
