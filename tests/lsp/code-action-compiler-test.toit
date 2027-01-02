// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import expect show *
import host.directory
import host.file
import system
import system show platform
import ...tools.lsp.server.utils show apply-text-change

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
    if x is! int: print 2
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
  start := edit["range"]["start"]
  end := edit["range"]["end"]
  expect-equals start["line"] end["line"]
  // The characters of the positions are UTF-16 code units.
  return apply-text-change content
      --start-line=start["line"]
      --start-character=start["character"]
      --end-line=end["line"]
      --end-character=end["character"]
      --new-text=edit["newText"]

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
  // Deprecated libraries are suggested last.
  expect-equals "Import 'Reader' from 'reader'" titles.last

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
Tests the import of libraries that are used with their prefix.
*/
test-prefixes client/LspClient:
  path := "$DIR/app/prefixes.toit"
  uri := client.to-uri path

  // The helper imports 'encoding.base64', so the server knows that library.
  content := "main:\n  base64.encode #[1]\n"
  client.send-did-open --path=path --text=content
  diagnostics := client.diagnostics-for --path=path
  actions/List := client.send-code-action-request --path=path diagnostics
  expect-equals ["Import 'encoding.base64'"] (actions.map: it["title"])
  expect-equals true actions[0]["isPreferred"]
  expect-equals "import encoding.base64\n\nmain:\n  base64.encode #[1]\n" (apply actions[0] content --uri=uri)

  // Local libraries have a prefix too.
  expect-equals ["Import '.lib.helper'"] (titles-of client --path=path "main:\n  helper.helper-function\n")
  // The prefix can be written with '_'.
  expect-equals ["Import '..shared.shared-lib'"] (titles-of client --path=path "main:\n  shared_lib.shared-function\n")

  // Only identifiers that are followed by a '.' can be prefixes.
  expect-equals [] (titles-of client --path=path "main:\n  base64\n")
  expect-equals [] (titles-of client --path=path "main:\n  print \"str\"[base64..]\n")
  // Libraries that are already imported aren't suggested.
  expect-equals [] (titles-of client --path=path "import encoding.base64 as b\nmain:\n  base64.encode #[1]\n")

/**
Tests where imports are inserted.
*/
test-insertion client/LspClient:
  // A new import isn't inserted into a comment.
  expect-equals
      "import .lib.helper show helper-function\n\n/**\nFoo.\n\nBar.\n*/\nmain:\n  helper-function\n"
      apply-import client "/**\nFoo.\n\nBar.\n*/\nmain:\n  helper-function\n" ".lib.helper"
  expect-equals
      "/*\nLicense.\n\n*/\n\nimport .lib.helper show helper-function\n\n/*\n\nDoc.\n*/\n// More.\nmain:\n  helper-function\n"
      apply-import client "/*\nLicense.\n\n*/\n\n/*\n\nDoc.\n*/\n// More.\nmain:\n  helper-function\n" ".lib.helper"

  // A shebang stays on the first line.
  expect-equals
      "#!/usr/bin/env toit\nimport .lib.helper show helper-function\n\nmain:\n  helper-function\n"
      apply-import client "#!/usr/bin/env toit\nmain:\n  helper-function\n" ".lib.helper"
  expect-equals
      "#!/usr/bin/env toit\n\n// Copyright.\n\nimport .lib.helper show helper-function\n\nmain:\n  helper-function\n"
      apply-import client "#!/usr/bin/env toit\n\n// Copyright.\n\nmain:\n  helper-function\n" ".lib.helper"

  // The content of a multi-line string is neither an import nor code.
  expect-equals
      "import .lib.helper show helper-function\n\nX ::= \"\"\"\nimport foo\n\"\"\"\nmain:\n  helper-function\n"
      apply-import client "X ::= \"\"\"\nimport foo\n\"\"\"\nmain:\n  helper-function\n" ".lib.helper"

  // The inserted lines end like the other lines of the document.
  expect-equals
      "import .lib.helper show helper-function\r\n\r\nmain:\r\n  helper-function\r\n"
      apply-import client "main:\r\n  helper-function\r\n" ".lib.helper"
  expect-equals
      "import expect\r\nimport .lib.helper show helper-function\r\nmain:\r\n  helper-function\r\n"
      apply-import client "import expect\r\nmain:\r\n  helper-function\r\n" ".lib.helper"
  expect-equals
      "main:\r\n  helper-function\r\nimport expect\r\nimport .lib.helper show helper-function\r\n"
      apply-import client "main:\r\n  helper-function\r\nimport expect" ".lib.helper"

  // An identifier is added in front of the comment of a 'show' clause.
  expect-equals
      "import .lib.helper show HelperClass helper-function // Comment.\nmain:\n  helper-function\n"
      apply-import client "import .lib.helper show HelperClass // Comment.\nmain:\n  helper-function\n" ".lib.helper"
  // A 'show' clause that can't be extended is left alone.
  expect-equals
      "import .lib.helper show /* Comment. */ HelperClass\nimport .lib.helper show helper-function\nmain:\n  helper-function\n"
      apply-import client "import .lib.helper show /* Comment. */ HelperClass\nmain:\n  helper-function\n" ".lib.helper"
  expect-equals
      "import .lib.helper\n  show HelperClass\nimport .lib.helper show helper-function\nmain:\n  helper-function\n"
      apply-import client "import .lib.helper\n  show HelperClass\nmain:\n  helper-function\n" ".lib.helper"

  // The segments of an import can be written with '_' or '-'.
  expect-equals
      "import ..shared.shared_lib show helper-function shared-function\nmain:\n  shared-function\n"
      apply-import client "import ..shared.shared_lib show helper-function\nmain:\n  shared-function\n" "..shared.shared-lib"

/**
Tests the fixes of the deprecated operators.
*/
test-operators client/LspClient:
  uri := client.to-uri MAIN-PATH

  // The characters next to an operator can be multi-byte characters.
  non-ascii := "main:\n  x := true\n  é&&x\n  y := \"é\"||x\n  z := x&&\"é\"\n"
  client.send-did-change --path=MAIN-PATH non-ascii
  diagnostics/List := client.diagnostics-for --path=MAIN-PATH
  actions/List := client.send-code-action-request --path=MAIN-PATH diagnostics
  expect-equals
      ["Replace '&&' with 'and'", "Replace '||' with 'or'", "Replace '&&' with 'and'"]
      (actions.map: it["title"])
  content := non-ascii
  actions.do --reversed: content = apply it content --uri=uri
  expect-equals "main:\n  x := true\n  é and x\n  y := \"é\" or x\n  z := x and \"é\"\n" content

  // The document can change after the diagnostics were reported. A fix is
  // only offered if its range still covers the operator.
  stale := "main:\n  x := 1\n  y := x != 2\n  z := xs!x\n  è!x\n  i s!x\n"
  client.send-did-change --path=MAIN-PATH stale
  diagnostic := : | message/string line/int from/int to/int |
    {
      "message": message,
      "range": { "start": { "line": line, "character": from }, "end": { "line": line, "character": to } },
    }
  NOT ::= "'!' has been deprecated for 'not'"
  IS-NOT ::= "'is!' has been deprecated for 'is not'"
  [
    diagnostic.call NOT 2 9 10,     // The '!' of '!='.
    diagnostic.call IS-NOT 3 8 10,  // The 's!' of 'xs!'.
    diagnostic.call IS-NOT 5 4 6,   // The 's!' of 'i s!'.
    diagnostic.call IS-NOT 0 0 2,   // 'ma'.
    diagnostic.call NOT 2 7 9,      // 'x '.
  ].do: | stale-diagnostic/Map |
    expect-equals [] (client.send-code-action-request --path=MAIN-PATH [stale-diagnostic])
  // The same diagnostics on the operators.
  expect-equals 1 (client.send-code-action-request --path=MAIN-PATH [diagnostic.call NOT 4 3 4]).size

/**
Applies quick fixes to a program on disk and checks that they fix the
  diagnostics.

The compiler doesn't find the imports of the other tests, as their libraries
  only exist in the client. The fixes of these tests thus can't be checked
  by analyzing the fixed document.
*/
test-apply client/LspClient:
  tmp-dir := directory.mkdtemp "/tmp/code-action-test-"
  try:
    directory.mkdir --recursive "$tmp-dir/app/lib"
    directory.mkdir --recursive "$tmp-dir/app/src"
    files := {
      // The server only knows the libraries that are imported in its project.
      // On Windows the temporary directory isn't in the project of the other
      // tests.
      "app/lib/helper.toit": "import encoding.base64\n\ndisk-function: return 42\n\nclass DiskClass:\n",
      // The public entry point of the 'widget-impl' library.
      "app/widgets.toit": "import .src.widget-impl\nexport *\n",
      "app/src/widget-impl.toit": "class Widget:\n",
      "app/a-old.toit": "/**\nDeprecated. Use 'widgets' instead.\n*/\n\nclass Widget:\n",
      "app/user.toit": "import .a-old\n",
    }
    // The compiler must find all libraries when it analyzes the first one.
    files.do: | path/string content/string |
      file.write-contents --path="$tmp-dir/$path" content
    files.do: | path/string content/string |
      client.send-did-open --path="$tmp-dir/$path" --text=content

    path := "$tmp-dir/app/main.toit"
    uri := client.to-uri path
    content := """
      import .lib.helper show DiskClass // Comment.

      main:
        helper := DiskClass
        disk-function
        widget/Widget? := null
        encoded := base64.encode #[1]
      """
    client.send-did-open --path=path --text=content
    diagnostics/List := client.diagnostics-for --path=path
    expect-equals 3 diagnostics.size
    actions/List := client.send-code-action-request --path=path diagnostics
    expect-equals
        [
          "Import 'disk-function' from '.lib.helper'",
          // The library that re-exports the class comes before the one that
          // declares it. The deprecated one is last.
          "Import 'Widget' from '.widgets'",
          "Import 'Widget' from '.src.widget-impl'",
          "Import 'Widget' from '.a-old'",
          "Import 'encoding.base64'",
        ]
        actions.map: it["title"]

    // Each fix removes its diagnostic.
    [
      "Import 'disk-function' from '.lib.helper'",
      "Import 'Widget' from '.widgets'",
      "Import 'encoding.base64'",
    ].do: | title/string |
      diagnostics = client.diagnostics-for --path=path
      actions = client.send-code-action-request --path=path diagnostics
      action/Map := (actions.filter: it["title"] == title).first
      content = apply action content --uri=uri
      client.send-did-change --path=path content
      remaining/List := client.diagnostics-for --path=path
      expect-equals diagnostics.size - 1 remaining.size
      expect-not (remaining.contains action["diagnostics"][0])
    expect-equals
        """
        import .lib.helper show DiskClass disk-function // Comment.
        import .widgets show Widget
        import encoding.base64

        main:
          helper := DiskClass
          disk-function
          widget/Widget? := null
          encoded := base64.encode #[1]
        """
        content
  finally:
    directory.rmdir --recursive tmp-dir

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
  test-prefixes client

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
    "Replace 'is!' with 'is not'",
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

  content = apply by-title["Replace 'is!' with 'is not'"] content --uri=uri
  expect (content.contains "  if x is not int: print 2\n")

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

  // An existing 'show' clause is extended.
  with-show := "import .lib.helper show HelperClass // Comment.\nimport .lib.helper show HelperClass\r\nmain:\n  helper-function\n"
  expect-equals
      "import .lib.helper show HelperClass // Comment.\nimport .lib.helper show HelperClass helper-function\r\nmain:\n  helper-function\n"
      apply-import client with-show ".lib.helper"

  // Imports can span multiple lines.
  multi-line := "import expect\n  show *\nmain:\n  helper-function\n"
  expect-equals
      "import expect\n  show *\nimport .lib.helper show helper-function\nmain:\n  helper-function\n"
      apply-import client multi-line ".lib.helper"

  // Imports in comments aren't imports.
  in-comment := "/*\nimport foo\n*/\n\nmain:\n  helper-function\n"
  expect-equals
      "/*\nimport foo\n*/\n\nimport .lib.helper show helper-function\n\nmain:\n  helper-function\n"
      apply-import client in-comment ".lib.helper"

  // The last line doesn't need to end with a newline.
  no-newline := "main:\n  helper-function\nimport expect"
  expect-equals
      "main:\n  helper-function\nimport expect\nimport .lib.helper show helper-function\n"
      apply-import client no-newline ".lib.helper"

  // The identifier is imported the way it was written.
  expect-equals
      "import ..shared.shared-lib show shared-function\n\nmain:\n  shared-function\n"
      apply-import client "main:\n  shared-function\n" "..shared.shared-lib"

  // Operators without spaces.
  compact := "main:\n  x := true\n  y := (x)&&!x\n  z := x||(x)\n"
  client.send-did-change --path=MAIN-PATH compact
  diagnostics = client.diagnostics-for --path=MAIN-PATH
  actions = client.send-code-action-request --path=MAIN-PATH diagnostics
  expect-equals 3 actions.size
  content = compact
  actions.do --reversed: content = apply it content --uri=uri
  expect-equals "main:\n  x := true\n  y := (x)and not x\n  z := x or (x)\n" content

  // Clients can restrict the kind of the actions.
  expect-equals 3 (client.send-code-action-request --path=MAIN-PATH diagnostics --only=["quickfix"]).size
  expect-equals 0 (client.send-code-action-request --path=MAIN-PATH diagnostics --only=["quick"]).size
  expect-equals 0 (client.send-code-action-request --path=MAIN-PATH diagnostics --only=["refactor"]).size
  // An empty list doesn't restrict the kinds.
  expect-equals 3 (client.send-code-action-request --path=MAIN-PATH diagnostics --only=[]).size

  // Malformed diagnostics are ignored.
  expect-equals 0 (client.send-code-action-request --path=MAIN-PATH [{"message": "Unresolved identifier: 'x'", "range": {"start": 1}}]).size

  // No diagnostics, no actions.
  expect-equals 0 (client.send-code-action-request --path=MAIN-PATH []).size

  test-insertion client
  test-operators client
  test-apply client
  test-packages client

/**
Changes the main document to the given $content and applies the quick fix
  that imports from the given $import-path.
*/
apply-import client/LspClient content/string import-path/string -> string:
  client.send-did-change --path=MAIN-PATH content
  diagnostics := client.diagnostics-for --path=MAIN-PATH
  actions/List := client.send-code-action-request --path=MAIN-PATH diagnostics
  matching := actions.filter: it["title"].ends-with " from '$import-path'"
  expect-equals 1 matching.size
  return apply matching[0] content --uri=(client.to-uri MAIN-PATH)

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
