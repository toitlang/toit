// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import encoding.json
import expect show *
import system
import system show platform

main args:
  run-client-test args: test it

DRIVE ::= platform == system.PLATFORM-WINDOWS ? "c:" : ""
FILE-PATH ::= "$DRIVE/tmp/completion-resolve.toit"

/**
The '|' characters mark the positions at which the completions are
  requested. They are removed before the content is sent to the server.
*/
CONTENT ::= """
  /** Doc of resolve-fun. */
  resolve-fun first/int --named/bool=false -> string:
    return ""

  resolve-undocumented x: return x

  /** Doc of RESOLVE-CONSTANT. */
  RESOLVE-CONSTANT ::= 499

  /** Doc of ResolveClass. */
  class ResolveClass implements ResolveInterface:
    /** Doc of resolve-field. */
    resolve-field/int := 0
    constructor:
    /** Doc of resolve-method. */
    resolve-method param/string? -> ResolveClass:
      return this
    /** Doc of resolve-static. */
    static resolve-static [block] -> none:

  interface ResolveInterface:
    resolve-method param/string? -> ResolveClass

  class ResolveProps:
    // The setter is declared before the getter.
    rp-prop= value/int:
    /** Doc of rp-prop. */
    rp-prop -> int: return 0
    rp-cross -> string: return ""
    /** Doc of rp-over. */
    rp-over a/int -> int: return a
    rp-over a/string b/int -> string: return a
    rp-over --named/bool -> bool: return named
    /** Doc of rp-inherited. */
    rp-inherited -> none:
    constructor:
    /** Doc of rp-named. */
    constructor.rp-named x/int:
    constructor.rp-named x/int y/int:

  class ResolveSub extends ResolveProps:
    // The getter is inherited.
    rp-cross= value/string:

  rp-top= value/int:
  /** Doc of rp-top. */
  rp-top -> int: return 0

  main:
    resolve-local := 42
    resolve-|
    object := ResolveClass
    object.resolve-|
    ResolveClass.resolve-|
    Resolve|
    RESOLVE|
    prin|
    props := ResolveSub
    props.rp-|
    ResolveProps.rp-|
    rp-|

  rp-typed-param param/Li|: return param
  rp-typed-return -> in|: return 0
  """

/** The number of lines of $INSERTED. */
INSERTED-LINE-COUNT ::= 6

/**
Declarations that are inserted at the beginning of the document, to move
  all other declarations.
*/
INSERTED ::= """
  /** Doc of inserted-first. */
  inserted-first x/int -> int: return x

  /** Doc of inserted-second. */
  inserted-second x/string -> string: return x

  """

/** The time a request may take on a slow and busy machine. */
REQUEST-TIMEOUT-MS ::= 120_000

class Request:
  line / int
  column / int
  constructor .line .column:

/**
Returns a string of the form "detail | documentation" for the given
  resolved completion $item.
*/
describe item/Map -> string:
  detail := item.get "detail"
  documentation := item.get "documentation"
  if documentation:
    expect-equals "markdown" documentation["kind"]
    return "$detail | $documentation["value"].trim"
  return "$detail"

test client/LspClient:
  requests := []
  lines := []
  (CONTENT.split "\n").do: | line/string |
    marker := line.index-of "|"
    // Don't treat the '|' of comments or blocks as markers.
    if marker >= 0 and not line.contains "block" and not line.contains "detail":
      requests.add (Request lines.size marker)
      line = line[..marker] + line[marker + 1..]
    lines.add line
  expect-equals 11 requests.size
  content := lines.join "\n"

  client.send-did-open --path=FILE-PATH --text=content

  // Returns a map from label to the resolved item.
  resolve-all := : | items/List |
    result := {:}
    items.do: | item/Map |
      // The details are only provided when the item is resolved.
      expect-not (item.contains "detail")
      expect-not (item.contains "documentation")
      // The data is sent with every item and must stay small.
      data := item.get "data"
      if data:
        expect-equals 4 data.size
        data.do: expect it is int
      resolved := client.send-completion-resolve-request item
      expect-equals item["label"] resolved["label"]
      expect-equals (item.get "kind") (resolved.get "kind")
      result[item["label"]] = resolved
    result

  complete := : | request/Request |
    resolve-all.call
        client.send-completion-request --path=FILE-PATH request.line request.column

  // Static completions.
  items/Map := complete.call requests[0]
  expect-equals
      "resolve-fun first/int --named/bool=false -> string | Doc of resolve-fun."
      describe items["resolve-fun"]
  expect-equals
      "resolve-undocumented x"
      describe items["resolve-undocumented"]
  // Locals don't have any details.
  expect-equals "null" (describe items["resolve-local"])

  // Virtual completions.
  items = complete.call requests[1]
  expect-equals
      "resolve-method param/string? -> ResolveClass | Doc of resolve-method."
      describe items["resolve-method"]
  expect-equals
      "resolve-field/int := ... | Doc of resolve-field."
      describe items["resolve-field"]

  // Static members.
  items = complete.call requests[2]
  expect-equals
      "static resolve-static [block] -> none | Doc of resolve-static."
      describe items["resolve-static"]

  // Classes and interfaces.
  items = complete.call requests[3]
  expect-equals
      "class ResolveClass implements ResolveInterface | Doc of ResolveClass."
      describe items["ResolveClass"]
  expect-equals
      "interface ResolveInterface"
      describe items["ResolveInterface"]

  // Globals.
  items = complete.call requests[4]
  expect-equals
      "RESOLVE-CONSTANT | Doc of RESOLVE-CONSTANT."
      describe items["RESOLVE-CONSTANT"]

  // Declarations of other files, like the core library.
  items = complete.call requests[5]
  print-description := describe items["print"]
  expect (print-description.starts-with "print message")
  expect (print-description.contains "Prints")

  // Built-in types in type positions.
  items = complete.call requests[9]
  expect-equals 7 items["List"]["kind"]
  list-description := describe items["List"]
  expect (list-description.contains "class List")
  expect (list-description.contains " | ")
  items = complete.call requests[10]
  expect-equals 7 items["int"]["kind"]
  int-description := describe items["int"]
  expect (int-description.contains "class int")
  expect (int-description.contains " | ")

  // Getters are preferred over setters, and overloads are counted.
  // Inherited members are resolved in the class that declares them.
  items = complete.call requests[6]
  expect-equals
      "rp-prop -> int | Doc of rp-prop."
      describe items["rp-prop"]
  expect-equals
      "rp-cross -> string"
      describe items["rp-cross"]
  expect-equals
      "rp-over a/int -> int (+2 overloads) | Doc of rp-over."
      describe items["rp-over"]
  expect-equals
      "rp-inherited -> none | Doc of rp-inherited."
      describe items["rp-inherited"]

  // Named constructors.
  items = complete.call requests[7]
  expect-equals
      "constructor.rp-named x/int (+1 overload) | Doc of rp-named."
      describe items["rp-named"]

  // Toplevel getters and setters.
  items = complete.call requests[8]
  expect-equals
      "rp-top -> int | Doc of rp-top."
      describe items["rp-top"]

  test-stale client content requests[0] resolve-all
  test-malformed client

/**
Tests that items are resolved correctly when the document was changed and
  hasn't been analyzed yet.
*/
test-stale client/LspClient content/string request/Request [resolve-all] -> none:
  expected-fun := "resolve-fun first/int --named/bool=false -> string | Doc of resolve-fun."
  expected-inserted := "inserted-second x/string -> string | Doc of inserted-second."

  stale-items := client.send-completion-request --path=FILE-PATH request.line request.column

  // Editors send requests right after a change. Don't give the server the
  // time to analyze the new content.
  client.always-wait-for-idle = false
  try:
    // All declarations move.
    client.send-did-change --path=FILE-PATH (INSERTED + content)
    // The items of the old content are resolved with the new content.
    items/Map := resolve-all.call stale-items
    expect-equals expected-fun (describe items["resolve-fun"])
    expect-equals "resolve-undocumented x" (describe items["resolve-undocumented"])
    expect-equals "null" (describe items["resolve-local"])

    // Move the declarations again.
    client.send-did-change --path=FILE-PATH (INSERTED + INSERTED + content)
    fresh-items := client.send-completion-request --path=FILE-PATH
        request.line + 2 * INSERTED-LINE-COUNT
        request.column
    items = resolve-all.call fresh-items
    expect-equals expected-fun (describe items["resolve-fun"])

    // Declarations that don't exist anymore don't have details.
    client.send-did-change --path=FILE-PATH (INSERTED + "main:\n  inserted-\n")
    items = resolve-all.call stale-items
    expect-equals "null" (describe items["resolve-fun"])
    // Completions of the new content still work.
    fresh-items = client.send-completion-request --path=FILE-PATH (INSERTED-LINE-COUNT + 1) 11
    items = resolve-all.call fresh-items
    expect-equals expected-inserted (describe items["inserted-second"])
  finally:
    client.always-wait-for-idle = true
  client.wait-for-idle

/**
Tests that the server responds to items it can't resolve by returning them
  unchanged.
*/
test-malformed client/LspClient -> none:
  // Without a response the request would never return.
  resolve := : | item/Map |
    with-timeout --ms=REQUEST-TIMEOUT-MS: client.send-completion-resolve-request item

  valid-item/Map? := null
  // Request more completions than the server remembers.
  first-items/List? := null
  6.repeat:
    current := client.send-completion-request --path=FILE-PATH (INSERTED-LINE-COUNT + 1) 11
    current.do: if it["label"] == "inserted-second": valid-item = it
    if not first-items: first-items = current
  valid-data/List := valid-item["data"]
  resolved := resolve.call valid-item
  expect (resolved.contains "detail")

  // The details of old completion responses are dropped.
  first-items.do: | item/Map |
    expect (item.contains "data")
    resolved = resolve.call item
    expect-not (resolved.contains "detail")
    expect-not (resolved.contains "documentation")

  // Items without data, or with data that can't be resolved are returned as is.
  plain := { "label": "foo", "kind": 3 }
  resolved = resolve.call plain
  expect-equals 2 resolved.size
  expect-equals "foo" resolved["label"]
  expect-equals 3 resolved["kind"]
  project-uri := client.to-uri "$DRIVE/tmp"
  bad-datas := [
    "str",
    [1, 2],
    [],
    499,
    true,
    { "projectUri": "file:///non-existing", "path": "/non-existing.toit", "start": 1, "end": 2 },
    { "projectUri": project-uri, "path": "relative\\..\\x", "start": 1, "end": 2 },
    // An unknown response.
    [1_000_000, valid-data[1], valid-data[2], valid-data[3]],
    // An unknown file.
    [valid-data[0], 1_000_000, valid-data[2], valid-data[3]],
    [valid-data[0], valid-data[1], -1, valid-data[3]],
    [valid-data[0], valid-data[1], valid-data[2], "end"],
    [valid-data[0], valid-data[1], 1.5, valid-data[3]],
    [valid-data[0], valid-data[1], valid-data[2], valid-data[3], 0],
    [null, null, null, null],
  ]
  bad-datas.do: | data |
    resolved = resolve.call { "label": "inserted-second", "data": data }
    expect-equals 2 resolved.size
    expect-equals "inserted-second" resolved["label"]
    // Maps aren't compared structurally.
    expect-equals (json.stringify data) (json.stringify resolved["data"])

  // The label must be the name of the declaration.
  resolved = resolve.call { "label": "foo", "data": valid-data }
  expect-equals 2 resolved.size
  // A position that isn't the one of a declaration.
  resolved = resolve.call { "label": "foo", "data": [valid-data[0], valid-data[1], 1_000_000, 1_000_001] }
  expect-equals 2 resolved.size
  // If there is a declaration with the name, its details are used.
  resolved = resolve.call
      { "label": "inserted-second", "data": [valid-data[0], valid-data[1], 1_000_000, 1_000_001] }
  expect (resolved["detail"].starts-with "inserted-second")

  // Items that aren't completion items.
  resolved = resolve.call { "label": 499, "data": valid-data }
  expect-equals 2 resolved.size
  expect-equals 499 resolved["label"]
  resolved = resolve.call { "data": valid-data }
  expect-equals 1 resolved.size
