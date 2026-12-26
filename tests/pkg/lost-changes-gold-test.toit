// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import cli.test show TestAbort TestUi
import expect show *
import host.directory
import host.file
import system

import .gold-tester
import ...tools.pkg.project
import ...tools.pkg.registry
import ...tools.pkg.semantic-version
import ...tools.pkg.utils

/**
Tests that changes to the package files are not lost, neither the ones of
  other processes nor the ones of the user.
*/

main args:
  with-gold-tester --with-git-pkg-registry args: test it

test tester/GoldTester:
  tester.run [["pkg", "init"]]
  test-concurrent-changes tester
  test-unchanged tester
  test-same-prefix tester
  test-replace-file tester.working-dir

load-project dir/string -> Project:
  ui := TestUi
  config := ProjectConfiguration
      --project-root=dir
      --cwd=dir
      --sdk-version=(SemanticVersion.parse "2.0.0")
      --ui=ui
  return Project config --ui=ui

/**
Tests commands that run at the same time.

They have all read the package files before the first one writes them.
*/
test-concurrent-changes tester/GoldTester:
  dir := tester.working-dir
  registries := Registries --ui=TestUi --auto-sync
  install := : | project/Project name/string |
    remote := registries.search name --if-absent=(: unreachable) --if-ambiguous=(: unreachable)
    project.install-remote
        --prefixes=[name]
        --remotes=[remote]
        --constraints=[null]
        --registries=registries

  project1 := load-project dir
  project2 := load-project dir
  project3 := load-project dir
  project4 := load-project dir
  install.call project1 "pkg1"
  install.call project2 "pkg3"
  // This must not remove packages that are in use now.
  project3.clean
  tester.gold "10-install" [
    ["package.yaml"],
    ["package.lock"],
    ["contents.json"],
  ]

  // The prefix is already taken.
  exception := catch --unwind=(: it is not TestAbort): install.call project4 "pkg1"
  expect exception is TestAbort

  project5 := load-project dir
  project6 := load-project dir
  project5.uninstall "pkg1"
  install.call project6 "pkg4"
  tester.gold "20-uninstall" [
    ["package.yaml"],
    ["package.lock"],
  ]

test-unchanged tester/GoldTester:
  dir := tester.working-dir
  local := "$dir/local"
  directory.mkdir --recursive "$local/src"
  file.write-contents "name: local" --path="$local/package.yaml"

  // Projects with local dependencies are always solved again.
  contents := """
      # A comment.
      dependencies:
        local: {path: "local"}  # Another comment.
      """
  file.write-contents contents --path="$dir/package.yaml"
  file.delete "$dir/package.lock"
  tester.run [["pkg", "install"], ["pkg", "install"]]
  expect (file.is-file "$dir/package.lock")
  expect-equals contents (file.read-contents "$dir/package.yaml").to-string

  // No dependencies at all.
  contents = "# A comment.\nname: test\n"
  file.write-contents contents --path="$dir/package.yaml"
  file.delete "$dir/package.lock"
  tester.run [["pkg", "install"]]
  expect-equals contents (file.read-contents "$dir/package.yaml").to-string

test-same-prefix tester/GoldTester:
  tester.gold "30-same-prefix" [
    ["pkg", "install", "pkg1", "pkg/pkg1"],
    ["pkg", "install", "--prefix=other", "pkg1"],
    ["// Must not replace the other package."],
    ["pkg", "install", "--local", "--prefix=other", "local"],
    ["package.yaml"],
  ]

test-replace-file dir/string:
  path := "$dir/file"
  read := : (file.read-contents path).to-string
  names := :
    stream := directory.DirectoryStream dir
    result := {}
    while name := stream.next: result.add name
    stream.close
    result
  names-before := names.call

  replace-file path "first".to-byte-array
  expect-equals "first" read.call
  replace-file path "second".to-byte-array
  expect-equals "second" read.call

  if system.platform != system.PLATFORM-WINDOWS:
    // Keeps symbolic links and permissions.
    link := "$dir/link"
    file.link --file --source=link --target="file"
    file.chmod path 0b110_100_000
    replace-file link "third".to-byte-array
    expect-equals "third" read.call
    link-stat := file.stat --no-follow-links link
    expect-equals file.SYMBOLIC-LINK link-stat[file.ST-TYPE]
    expect-equals 0b110_100_000 (file.stat path)[file.ST-MODE]
    file.delete link

  file.delete path
  // There are no temporary files left.
  expect-equals names-before names.call
