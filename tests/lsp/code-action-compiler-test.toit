// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import expect show *
import host.directory
import system
import system show platform

main args:
  run-client-test args: test it

DRIVE ::= platform == system.PLATFORM-WINDOWS ? "c:" : ""
DIR ::= "$DRIVE/tmp/code-action-test"
MAIN-PATH ::= "$DIR/app/main.toit"
HELPER-PATH ::= "$DIR/app/lib/helper.toit"
SHARED-PATH ::= "$DIR/shared/shared-lib.toit"

HELPER-CONTENT ::= """
  import encoding.base64

  helper-function: return 42
  private-function_: return 42

  class HelperClass:
  """

SHARED-CONTENT ::= """
  shared_function: return 499
  helper-function: return 42
  """

MAIN-CONTENT ::= """
  // Copyright comment.

  import expect

  main:
    x := true
    if !x && x || x: print 1
    helper-function
    y/HelperClass? := null
    encode "str"
    shared-function
    private-function_
    completely-unknown
  """

/**
Applies the edit of the given $action to the $content.
*/
apply action/Map content/string --uri/string -> string:
  changes := action["edit"]["changes"]
  expect-equals 1 changes.size
  edits := changes[uri]
  expect-equals 1 edits.size
  edit := edits[0]
  lines := content.split "\n"
  start := edit["range"]["start"]
  end := edit["range"]["end"]
  expect-equals start["line"] end["line"]
  line/string := lines[start["line"]]
  lines[start["line"]] = line[..start["character"]] + edit["newText"] + line[end["character"]..]
  return lines.join "\n"

/**
Opens (or changes) the document at the given $path and returns the titles
  of the quick fixes for its diagnostics.
*/
titles-of client/LspClient --path/string content/string -> List:
  client.send-did-open --path=path --text=content
  diagnostics := client.diagnostics-for --path=path
  actions/List := client.send-code-action-request --path=path diagnostics
  return actions.map: it["title"]

/**
Tests which libraries are suggested for unresolved identifiers.
*/
test-suggestions client/LspClient:
  path := "$DIR/app/suggestions.toit"

  // The summary of a library with an 'export *' and an import that can't be
  // resolved doesn't have a location for its exported library. Such a
  // library is ignored.
  client.send-did-open --path="$DIR/app/broken.toit" --text="import .non-existing\nexport *\n"

  // Libraries that re-export an identifier with 'export *' are suggested.
  titles := titles-of client --path=path "main:\n  r/Reader? := null\n"
  expect-equals "Import 'Reader' from 'io'" titles.first
  expect (titles.contains "Import 'Reader' from 'io.reader'")

  // Importing a library doesn't help for a qualified identifier.
  expect-equals
      ["Import 'shared-function' from '..shared.shared-lib'"]
      titles-of client --path=path "main:\n  shared-function\n"
  expect-equals
      []
      titles-of client --path=path "import io as prefix\nmain:\n  prefix.shared-function\n"
  // The dots of a slice don't qualify an identifier.
  expect-equals
      ["Import 'shared-function' from '..shared.shared-lib'"]
      titles-of client --path=path "main:\n  print \"str\"[..shared-function]\n"

/**
Tests that requests with malformed parameters are answered.
*/
test-malformed client/LspClient:
  diagnostics := client.diagnostics-for --path=MAIN-PATH
  all/List := client.send-code-action-request --path=MAIN-PATH diagnostics
  expect-not all.is-empty

  // Entries that aren't diagnostics are skipped.
  malformed := diagnostics[..1] + [42, "str", null, [], {:}, {"message": 42, "range": 42}] + diagnostics[1..]
  actions/List := client.send-code-action-request --path=MAIN-PATH malformed
  expect-equals all.size actions.size

  [
    {:},
    {"context": {"diagnostics": diagnostics}},
    {"textDocument": 42, "context": {"diagnostics": diagnostics}},
    {"textDocument": {"uri": 42}, "context": {"diagnostics": diagnostics}},
    {"textDocument": {"uri": client.to-uri MAIN-PATH}, "context": {"diagnostics": 42}},
  ].do: | params/Map |
    expect-equals [] (client.send-request "textDocument/codeAction" params)

test client/LspClient:
  client.send-did-open --path=HELPER-PATH --text=HELPER-CONTENT
  client.send-did-open --path=SHARED-PATH --text=SHARED-CONTENT
  client.send-did-open --path=MAIN-PATH --text=MAIN-CONTENT

  test-suggestions client
  test-malformed client

  uri := client.to-uri MAIN-PATH
  diagnostics := client.diagnostics-for --path=MAIN-PATH
  expect diagnostics.size >= 8

  actions/List := client.send-code-action-request --path=MAIN-PATH diagnostics
  titles := actions.map: | action/Map |
    expect-equals "quickfix" action["kind"]
    expect-equals 1 action["diagnostics"].size
    action["title"]
  expected-titles := [
    "Replace '!' with 'not'",
    "Replace '&&' with 'and'",
    "Replace '||' with 'or'",
    "Import 'helper-function' from '.lib.helper'",
    "Import 'helper-function' from '..shared.shared-lib'",
    "Import 'HelperClass' from '.lib.helper'",
    "Import 'encode' from 'encoding.base64'",
    "Import 'encode' from 'encoding.tison'",
    "Import 'shared-function' from '..shared.shared-lib'",
    "Import 'private-function_' from '.lib.helper'",
  ]
  if titles != expected-titles: titles.do: print it
  expect-equals expected-titles titles

  by-title := {:}
  actions.do: by-title[it["title"]] = it

  // Only unambiguous fixes are preferred.
  expect-equals true by-title["Replace '!' with 'not'"]["isPreferred"]
  expect-equals true by-title["Import 'HelperClass' from '.lib.helper'"]["isPreferred"]
  expect-not (by-title["Import 'helper-function' from '.lib.helper'"].contains "isPreferred")

  // Apply the fixes. The operators are on the same line. Apply them from
  // the back, so that the positions stay valid.
  content := MAIN-CONTENT
  content = apply by-title["Replace '||' with 'or'"] content --uri=uri
  content = apply by-title["Replace '&&' with 'and'"] content --uri=uri
  content = apply by-title["Replace '!' with 'not'"] content --uri=uri
  expect (content.contains "  if not x and x or x: print 1\n")

  // The import is added after the existing imports.
  content = apply by-title["Import 'encode' from 'encoding.base64'"] content --uri=uri
  expect (content.contains "import expect\nimport encoding.base64 show encode\n\nmain:")

  // Without any import, the new one is added after the leading comments.
  without-import := "// Copyright.\n// More.\n\n/** Doc. */\nmain:\n  helper-function\n"
  client.send-did-change --path=MAIN-PATH without-import
  diagnostics = client.diagnostics-for --path=MAIN-PATH
  actions = client.send-code-action-request --path=MAIN-PATH diagnostics
  expect-equals 2 actions.size
  content = apply actions[0] without-import --uri=uri
  expect-equals
      "// Copyright.\n// More.\n\nimport .lib.helper show helper-function\n\n/** Doc. */\nmain:\n  helper-function\n"
      content

  // Libraries that are already imported aren't suggested again.
  already-imported := "import .lib.helper as helper\nmain:\n  helper-function\n"
  client.send-did-change --path=MAIN-PATH already-imported
  diagnostics = client.diagnostics-for --path=MAIN-PATH
  actions = client.send-code-action-request --path=MAIN-PATH diagnostics
  expect-equals 1 actions.size
  expect-equals "Import 'helper-function' from '..shared.shared-lib'" actions[0]["title"]

  // No diagnostics, no actions.
  expect-equals 0 (client.send-code-action-request --path=MAIN-PATH []).size

  test-packages client

/**
Returns the titles of the quick fixes for the document at the given $path.
*/
titles-for client/LspClient --path/string -> List:
  diagnostics := client.diagnostics-for --path=path
  actions/List := client.send-code-action-request --path=path diagnostics
  return actions.map: it["title"]

/**
Tests the imports of libraries that are in packages.

Uses the 'pkg' directory, which has a package.lock file that maps the
  prefix 'target' to the package in 'pkg/target'.
*/
test-packages client/LspClient:
  pkg-dir := "$directory.cwd/pkg"
  package-src := "$pkg-dir/target/src"
  // Make the server aware of the libraries of the package.
  client.send-did-open --path="$package-src/target.toit"
  client.send-did-open --path="$package-src/sub/helper.toit" --text="sub-fun: return 1\n"
  client.send-did-open --path="$package-src/nested/nested.toit" --text="nested-fun: return 2\n"

  // Libraries of a package are imported through the prefix of the package.
  app-path := "$pkg-dir/zz-code-action-app.toit"
  client.send-did-open --path=app-path --text="""
    main:
      target-global
      sub-fun
      nested-fun
      target-global_
    """
  expect-equals
      [
        "Import 'target-global' from 'target'",
        "Import 'sub-fun' from 'target.sub.helper'",
        "Import 'nested-fun' from 'target.nested'",
        // Private identifiers of other packages aren't visible.
      ]
      titles-for client --path=app-path

  // Inside a package the libraries are imported with relative paths.
  user-path := "$package-src/sub/user.toit"
  client.send-did-open --path=user-path --text="""
    main:
      target-global_
      nested-fun
      sub-fun
    """
  expect-equals
      [
        "Import 'target-global_' from '..target'",
        "Import 'nested-fun' from '..nested.nested'",
        "Import 'sub-fun' from '.helper'",
      ]
      titles-for client --path=user-path
