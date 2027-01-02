// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import host.file
import host.pipe

import .gold-tester

/**
Tests that 'pkg install' notices a changed hash in the lock file.
*/

main args:
  with-gold-tester args --with-git-pkg-registry: test it

git-hash url/string tag/string -> string:
  line := pipe.backticks ["git", "ls-remote", url, "refs/tags/$tag"]
  return line[..40]

replace-in path/string from/string to/string -> none:
  contents := (file.read-contents path).to-string
  expect (contents.contains from)
  file.write-contents --path=path (contents.replace from to)

test tester/GoldTester:
  url := "http://localhost:$tester.port/pkg/pkg2"
  lock-path := "$tester.working-dir/package.lock"

  tester.gold "10-install" [
    ["pkg", "init"],
    ["pkg", "install", "pkg2@2"],
    ["package.yaml"],
    ["package.lock"],
  ]

  // Another hash for a version that is already downloaded.
  source-path := "$(tester.package-cache-path "pkg/pkg2" --version="2.4.2")/src/pkg2.toit"
  old-source := file.read-contents source-path
  replace-in lock-path
      "deadbeef1234567890abcdef1234567890abcdef"
      git-hash url "v1.0.0"
  tester.gold "20-changed-hash" [
    ["pkg", "install"],
    ["package.lock"],
  ]
  new-source := file.read-contents source-path
  expect-not-equals old-source new-source

  // If there is no package with this hash, then the old files stay.
  replace-in lock-path (git-hash url "v1.0.0") "abcdef1234567890abcdef1234567890abcdef12"
  outputs := tester.run [["pkg", "install"]]
  expect (outputs[0].contains "Aborted")
  expect-equals new-source (file.read-contents source-path)
