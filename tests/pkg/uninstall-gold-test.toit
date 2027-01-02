// Copyright (C) 2025 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import host.file

import .gold-tester

main args:
  with-gold-tester --with-git-pkg-registry args: test it

test tester/GoldTester:
  tester.gold "10-init" [
    ["pkg", "init"],
  ]

  tester.gold "20-test" [
    ["pkg", "install", "pkg1"],
    ["pkg", "install", "pkg2"],
    ["package.yaml"],
    ["package.lock"],
    ["pkg", "uninstall", "pkg1"],
    ["// Can't uninstall pkg1 again."],
    ["pkg", "uninstall", "pkg1"],
    ["pkg", "uninstall", "pkg2"],
    ["package.yaml"],
    ["package.lock"],
    ["pkg", "install", "--prefix", "foo", "pkg1"],
    ["// Can't uninstall with package name."],
    ["pkg", "uninstall", "pkg1"],
    ["// But uninstalling with prefix works."],
    ["pkg", "uninstall", "foo"],
    ["package.yaml"],
    ["package.lock"],
  ]

  // A project without lock file, for example because it isn't checked in.
  tester.run [["pkg", "install", "pkg1"]]
  file.delete "$tester.working-dir/package.lock"
  tester.gold "30-no-lock" [
    ["pkg", "clean"],
    ["pkg", "uninstall", "pkg1"],
    ["package.yaml"],
  ]
