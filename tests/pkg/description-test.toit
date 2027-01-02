// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import cli.test show TestUi
import expect show *

import ...tools.pkg.registry.description

/**
Tests that a registry entry without a description can be used.
*/
main:
  description := Description --path="test" --ui=TestUi {
    "name": "foo",
    "url": "example.com/foo",
    "version": "1.0.0",
    "hash": "deadbeef1234567890abcdef1234567890abcdef",
  }
  expect-equals "" description.description
  expect (description.matches-free-text "foo")
  expect-not (description.matches-free-text "bar")
