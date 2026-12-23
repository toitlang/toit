// Copyright (C) 2026 Toitware ApS.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

import expect show *
import fs

import ...tools.toitdoc.lsp-exports as lsp
import ...tools.toitdoc.src.builder show DocsBuilder
import ...tools.toitdoc.src.util show kebabify

main:
  test-kebabify
  test-segments

test-kebabify:
  expect-equals "foo" (kebabify "foo")
  expect-equals "foo-bar" (kebabify "foo_bar")
  expect-equals "_foo-bar_" (kebabify "_foo_bar_")
  expect-equals "foo__bar" (kebabify "foo__bar")
  expect-equals "größe-a" (kebabify "größe_a")
  expect-equals "é-é" (kebabify "é_é")
  expect-equals "_é" (kebabify "_é")

test-segments:
  root := fs.to-absolute "foo"
  builder := DocsBuilder {:}
      --project-uri=null
      --root-path=root
      --sdk-uri="file:///sdk/"
      --pkg-name=null
      --version=null
      --is-sdk-doc=false
      --exclude-sdk=false
      --exclude-pkgs=false
      --include-private=false

  segments := : | path/string | builder.module-path-segments (lsp.to-uri path)

  expect-equals ["src", "größe-a.toit"] (segments.call (fs.join root "src" "größe_a.toit"))

  // A directory next to the root whose name starts with the name of the root.
  outside := segments.call (fs.join "$(root)-utils" "src" "utils.toit")
  expect-equals "@" outside.first
  expect-equals ["foo-utils", "src", "utils.toit"] outside[outside.size - 3..]
