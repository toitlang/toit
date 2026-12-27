// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.json
import expect show *
import io
import tar

import ..tools.firmware.sources

/**
Tests the paths in the source archives of containers. The paths can come from
  any platform, so this tests the ones from Windows everywhere.
*/

main:
  test-program ""
  test-program "/C:"
  test-project ""
  test-project "/C:"
  test-project-in-root ""
  test-project-in-root "/C:"
  test-unused-package "/home/me"
  test-unused-package "/C:/Users/me"

/** Tests a program that isn't in a project. */
test-program drive/string:
  archive := create-archive "$drive/tmp/hello.toit" {
    "$drive/tmp/hello.toit": "main:",
  }
  expect-paths ["/tmp/hello.toit"] --entry="/tmp/hello.toit"
      relocate-source-archive_ archive --project-root="$drive/"

test-project drive/string:
  home := "$drive/home/me"
  archive := create-archive "$home/app/src/main.toit" --cache-path="$home/.cache/toit" {
    "$home/app/package.lock": "",
    "$home/app/src/main.toit": "main:",
    "$home/.cache/toit/foo/1.0.0/src/foo.toit": "",
  }
  expect-paths --entry="/app/src/main.toit"
      ["/app/package.lock", "/app/src/main.toit", "/.package-caches/0/foo/1.0.0/src/foo.toit"]
      relocate-source-archive_ archive --project-root="$home/app"

/** Tests a program in the root of the file system. */
test-project-in-root drive/string:
  archive := create-archive "$drive/main.toit" {
    "$drive/main.toit": "main:",
    "$drive/src/util.toit": "",
  }
  expect-paths ["/program/main.toit", "/program/src/util.toit"] --entry="/program/main.toit"
      relocate-source-archive_ archive --project-root="$drive/"

/** Tests that lock files only keep the packages that are used. */
test-unused-package home/string:
  archive := create-archive "$home/app/main.toit" {
    "$home/app/main.toit": "main:",
    "$home/app/package.lock": """
      prefixes:
        used: used
        unused: unused
      packages:
        used:
          path: ../used
        unused:
          path: ../unused
      """,
    "$home/used/src/used.toit": "",
  }
  lock := null
  (read-source-archive_ (prune-lock-files_ archive)).do: | entry/List |
    if entry[0] == "$home/app/package.lock": lock = entry[1].to-string
  expect (lock.contains "../used")
  expect-not (lock.contains "unused")

create-archive entry/string files/Map --cache-path/string="" -> ByteArray:
  buffer := io.Buffer
  writer := tar.Writer buffer
  meta := {:}
  files.do: | path/string content/string |
    writer.add path content
    meta[path] = {:}
  writer.add "/<meta>" (json.encode { "files": meta, "directories": {:} })
  writer.add "/<compiler-input>" (json.encode [entry])
  writer.add "/<package-cache-paths>" cache-path
  writer.close
  return buffer.bytes

expect-paths expected/List archive/ByteArray --entry/string:
  paths := []
  (read-source-archive_ archive).do: | pair/List |
    name/string := pair[0]
    if name == "/<compiler-input>":
      expect-equals [entry] (json.decode pair[1])
    else if name == "/<meta>":
      expect-equals expected (json.decode pair[1])["files"].keys
    else if not name.starts-with "/<":
      paths.add name
  expect-equals expected paths
