// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.os
import host.pipe
import system

main:
  test-empty
  if system.platform == system.PLATFORM-WINDOWS: test-ignore-case

test-empty:
  name := "TOIT_TEST_EMPTY"
  expect-null (os.env.get name)
  os.env[name] = "value"
  expect-equals "value" (os.env.get name)
  // An empty variable is not the same as a missing one.
  os.env[name] = ""
  expect-equals "" (os.env.get name)
  expect (os.env.contains name)
  os.env.remove name
  expect-null (os.env.get name)

/**
Tests that variables are replaced and removed, even if the program uses another
  case than the parent.
*/
test-ignore-case:
  os.env["Toit_Test_Case"] = "old"
  expect-equals "[old]" (child-value null)
  expect-equals "[new]" (child-value {"TOIT_TEST_CASE": "new"})
  expect-equals "[new]" (child-value {"Toit_Test_Case": "new"})
  // The shell doesn't replace variables that don't exist.
  expect-equals "[%toit_test_case%]" (child-value {"TOIT_TEST_CASE": null})
  // Names that are only similar are different variables.
  expect-equals "[old]" (child-value {"TOIT_TEST_CAS": "new", "TOIT_TEST_CASEE": "new"})

child-value environment/Map? -> string:
  output := pipe.backticks --environment=environment ["cmd", "/c", "echo [%toit_test_case%]"]
  return output.trim
