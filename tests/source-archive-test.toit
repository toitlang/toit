// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import encoding.json
import encoding.yaml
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
  test-files-in-home ""
  test-files-in-home "/C:"
  test-local-packages ""
  test-local-packages "/C:"
  test-unused-package "/home/me"
  test-unused-package "/C:/Users/me"

/** Tests a program that isn't in a project. */
test-program drive/string:
  archive := create-archive "$drive/tmp/hello.toit" {
    "$drive/tmp/hello.toit": "main:",
  }
  expect-paths ["/program/hello.toit"] --entry="/program/hello.toit"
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

/** Tests that the name of the user isn't in the paths. */
test-files-in-home drive/string:
  home := "$drive/home/alice"
  archive := create-archive "$home/hello.toit" { "$home/hello.toit": "main:" }
  expect-paths ["/program/hello.toit"] --entry="/program/hello.toit"
      relocate-source-archive_ archive --project-root="$drive/" --home=home

  archive = create-archive "$home/app/main.toit" {
    "$home/app/main.toit": "main:",
    "$drive/opt/lib/src/lib.toit": "",
  }
  expect-paths --entry="/program/home/home/app/main.toit"
      ["/program/home/home/app/main.toit", "/program/opt/lib/src/lib.toit"]
      relocate-source-archive_ archive --project-root="$home/app" --home=home

/** Tests the paths of local packages in lock files, which can be absolute. */
test-local-packages drive/string:
  home := "$drive/home/alice"
  archive := create-archive "$home/app/main.toit" {
    "$home/app/main.toit": "main:",
    "$home/app/package.lock": """
      prefixes:
        absolute: absolute
        relative: relative
      packages:
        absolute:
          path: $home/absolute
        relative:
          path: ../../alice/relative
      """,
    "$home/absolute/src/absolute.toit": "",
    "$home/relative/src/relative.toit": "",
    "$drive/opt/other.toit": "",
  }
  archive = relocate-source-archive_ (prune-lock-files_ archive) --project-root="$home/app" --home=home
  lock := null
  (read-source-archive_ archive).do: | entry/List |
    expect-not (entry[0].contains "alice")
    if entry[0] == "/program/home/home/app/package.lock": lock = yaml.decode entry[1]
  expect-equals "../absolute" lock["packages"]["absolute"]["path"]
  expect-equals "../relative" lock["packages"]["relative"]["path"]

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
    else if name.starts-with "/<":
      // The names of other files that the compiler looked for are left out.
      expect-equals "/<package-cache-paths>" name
    else:
      paths.add name
  expect-equals expected paths
