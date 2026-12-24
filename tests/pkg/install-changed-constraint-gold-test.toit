// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.file

import .gold-tester

/**
Tests that 'pkg install' notices changed constraints in the package.yaml file.
*/

main args:
  with-gold-tester args --with-git-pkg-registry: test it

test tester/GoldTester:
  tester.gold "10-install" [
    ["pkg", "init"],
    ["pkg", "install", "pkg1"],
    ["pkg", "install", "--prefix=other", "pkg2@1"],
    ["package.yaml"],
    ["package.lock"],
  ]

  yaml-path := "$tester.working-dir/package.yaml"
  old := (file.read-contents yaml-path).to-string
  file.write-contents --path=yaml-path (old.replace "pkg2\n    version: ^1.0.0" "pkg2\n    version: ^2.0.0")
  tester.gold "20-changed-constraint" [
    ["pkg", "install"],
    ["package.yaml"],
    ["package.lock"],
  ]
