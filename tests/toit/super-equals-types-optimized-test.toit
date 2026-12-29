// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import fs
import system

import .utils

// Runs the test at the highest optimization level, where the compiler uses the
// propagated types to remove code.
main args:
  toit-exe := ToitExecutable args
  tests-dir := fs.dirname (fs.dirname system.program-path)
  exit-code := toit-exe.run ["run", "-O2", "$tests-dir/super-equals-types-test.toit"]
  expect-equals 0 exit-code
