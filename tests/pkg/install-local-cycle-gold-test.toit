// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .gold-tester

/**
Tests a local package that depends on the package it is used in.
*/

main args:
  with-gold-tester args: test it

test tester/GoldTester:
  tester.gold "10-install" [
    ["pkg", "install", "--local", "other"],
    ["package.lock"],
    ["exec", "main.toit"],
  ]
