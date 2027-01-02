// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import .mock-compiler show MockCompiler
import expect show *
import host.directory
import host.file

/**
Tests renames and references that need more than one run of the compiler:
  files that don't import each other, files that are used in several projects,
  and runs that fail.
*/

main args:
  // With a delay, changes are not analyzed yet when the next request arrives.
  run-client-test args --pre-initialize=(: it.configuration["analysisDebounceMs"] = 300):
    test-siblings it
    test-import-cycle it
    test-projects it
    test-stale it
    test-deleted it

  run-client-test args --use-mock --pre-initialize=(: null):
    | client/LspClient mock-compiler/MockCompiler |
    test-incomplete client mock-compiler

/**
Writes the given $files (a map from path to content) into a temporary
  directory, opens the ones that end with ".toit", and calls the $block with
  the directory.
*/
with-files client/LspClient files/Map [block] -> none:
  dir := directory.mkdtemp "/tmp/lsp-rename-projects-"
  try:
    dir = directory.realpath dir
    files.do: | name/string content/string |
      path := "$dir/$name"
      directory.mkdir --recursive (path[..path.index-of --last "/"])
      file.write-contents content --path=path
    files.do: | name/string _ |
      if name.ends-with ".toit": client.send-did-open --path="$dir/$name"
    block.call dir
    files.do: | name/string _ |
      if name.ends-with ".toit": client.send-did-close --path="$dir/$name"
  finally:
    directory.rmdir --recursive dir

/**
Renames the identifier at the given position, and returns the edits as a
  sorted list of "name:line:column".
*/
rename client/LspClient dir/string name/string line/int column/int -> List:
  response := client.send-rename-request --path="$dir/$name" line column "renamed"
  expect (response.contains "changes")
  result := []
  response["changes"].do: | uri/string edits/List |
    file-name := (client.to-path uri)[dir.size + 1..].replace --all "\\" "/"
    edits.do: | edit/Map |
      start := edit["range"]["start"]
      result.add "$file-name:$start["line"]:$start["character"]"
  return result.sort

references client/LspClient dir/string name/string line/int column/int -> List:
  locations := client.send-references-request --path="$dir/$name" line column --include-declaration
  result := locations.map: | location/Map |
    start := location["range"]["start"]
    file-name := (client.to-path location["uri"])[dir.size + 1..].replace --all "\\" "/"
    "$file-name:$start["line"]:$start["character"]"
  return result.sort

test-siblings client/LspClient:
  files := {
    "i.toit": "interface I:\n  foo\n",
    "c.toit": "import .i\nclass C implements I:\n  foo: return 1\n",
    "d.toit": "import .i\nclass D implements I:\n  foo: return 1\n",
  }
  with-files client files: | dir/string |
    all := ["c.toit:2:2", "d.toit:2:2", "i.toit:1:2"]
    // The other implementation is found, no matter where the rename starts.
    expect-equals all (rename client dir "c.toit" 2 3)
    expect-equals all (rename client dir "d.toit" 2 3)
    expect-equals all (rename client dir "i.toit" 1 3)
    expect-equals all (references client dir "c.toit" 2 3)

test-import-cycle client/LspClient:
  files := {
    "lib.toit": "foo: return 1\n",
    "a.toit": "import .b\nimport .lib\na: return foo\n",
    "b.toit": "import .a\nimport .lib\nb: return foo\n",
    "root.toit": "import .lib\nmain: foo\n",
  }
  with-files client files: | dir/string |
    all := ["a.toit:2:10", "b.toit:2:10", "lib.toit:0:0", "root.toit:1:6"]
    expect-equals all (rename client dir "lib.toit" 0 1)

PACKAGE-LOCK ::= """
  prefixes:
    b: b
  packages:
    b:
      path: ../b
  """

/** Tests files that are used in more than one project. */
test-projects client/LspClient:
  files := {
    "a/package.lock": PACKAGE-LOCK,
    "a/main.toit": "import b\nmain:\n  b.first 1\n",
    "b/package.lock": "",
    "b/package.yaml": "name: b\n",
    "b/src/b.toit": "/** Doc. */\nfirst x/int: return x\nsecond: first 2\n",
  }
  with-files client files: | dir/string |
    main-path := "$dir/a/main.toit"
    b-path := "$dir/b/src/b.toit"
    all := ["a/main.toit:2:4", "b/src/b.toit:1:0", "b/src/b.toit:2:8"]
    expect-equals all (rename client dir "a/main.toit" 2 5)
    expect-equals all (rename client dir "b/src/b.toit" 1 1)

    // A change that only moves the declarations.
    client.send-did-change --path=b-path "// Comment.\n$files["b/src/b.toit"]"
    hover := client.send-hover-request --path=main-path 2 5
    expect (hover["contents"]["value"].contains "first x/int")
    help := client.send-signature-help-request --path=main-path 2 10
    expect-equals 1 help["signatures"].size
    symbols := client.send-workspace-symbol-request "second"
    symbols = symbols.filter: it["location"]["uri"] == (client.to-uri b-path)
    expect-equals 1 symbols.size
    expect-equals 3 symbols[0]["location"]["range"]["start"]["line"]

    // The analysis for the type definition must not hide the change from the
    // other project.
    expect-equals 0 (client.diagnostics-for --path=main-path).size
    client.always-wait-for-idle = false
    // The first change of a burst is analyzed immediately. The second one has
    // to wait.
    client.send-did-change --path=b-path "first x/int: return x\n"
    client.send-did-change --path=b-path "first x/string: return x\n"
    client.send-type-definition-request --path=b-path 0 1
    client.always-wait-for-idle = true
    client.wait-for-idle
    expect-equals 1 (client.diagnostics-for --path=main-path).size

/** Tests that files that don't exist anymore don't block a rename. */
test-deleted client/LspClient:
  files := {
    "lib.toit": "foo: return 1\n",
    "middle.toit": "import .lib\nmiddle: foo\n",
    "gone.toit": "import .middle\nimport .lib\nmain: foo\n",
    "user.toit": "import .lib\nmain: foo\n",
  }
  with-files client files: | dir/string |
    gone-path := "$dir/gone.toit"
    all := ["gone.toit:2:6", "lib.toit:0:0", "middle.toit:1:8", "user.toit:1:6"]
    expect-equals all (rename client dir "lib.toit" 0 1)
    client.send-did-close --path=gone-path
    file.delete gone-path
    // Files that were only used by the deleted one are still found.
    all = all[1..]
    expect-equals all (rename client dir "lib.toit" 0 1)
    expect-equals all (rename client dir "user.toit" 1 7)
    client.send-did-open --path=gone-path --text=files["gone.toit"]

/** Tests that a rename sees imports that were just added. */
test-stale client/LspClient:
  files := {
    "lib.toit": "foo: return 1\n",
    "user.toit": "main:\n",
  }
  with-files client files: | dir/string |
    client.always-wait-for-idle = false
    client.send-did-change --path="$dir/user.toit" "main: \n"
    client.send-did-change --path="$dir/user.toit" "import .lib\nmain: foo\n"
    edits := rename client dir "lib.toit" 0 1
    client.always-wait-for-idle = true
    client.wait-for-idle
    expect-equals ["lib.toit:0:0", "user.toit:1:6"] edits

/**
Tests that nothing is renamed, if the compiler dies.

The compiler tells the server when it has found all references.
*/
test-incomplete client/LspClient mock-compiler/MockCompiler:
  // The path of an unsaved document is the same in the server and the compiler,
  // also on Windows.
  path := client.to-path "untitled:Untitled-1"
  client.send-did-open --path=path --text="foo:\n"

  reference := "reference\n$path\n0\n0\n0\n3\n1\n"
  mock-compiler.set-references-result "$(reference)done\n"
  response := client.send-rename-request --path=path 0 1 "renamed"
  expect-equals 1 response["changes"].size

  ["", reference, "$(reference)reference\n$path\n0\n"].do: | output/string |
    mock-compiler.set-references-result output
    response = client.send-rename-request --path=path 0 1 "renamed"
    expect-not (response.contains "changes")
    expect (response["message"].contains "Can't rename")

  mock-compiler.set-references-result "refused\n"
  expect-null (client.send-rename-request --path=path 0 1 "renamed")
