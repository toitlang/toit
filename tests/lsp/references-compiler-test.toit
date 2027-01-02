// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import expect show *
import fs
import system
import system show platform

main args:
  run-client-test args: test it

DRIVE ::= platform == system.PLATFORM-WINDOWS ? "c:" : ""
MAIN-PATH ::= "$DRIVE/tmp/references/main.toit"
DEP-PATH ::= "$DRIVE/tmp/references/dep.toit"
OTHER-PATH ::= "$DRIVE/tmp/references/other.toit"
VIRTUAL-PATH ::= "$DRIVE/tmp/references/virtual.toit"

// The class 'Bag' has an 'add' method, which makes the selector ambiguous:
// the SDK has lots of them.
VIRTUAL-CONTENT ::= """
  class Bag:
    add x:

  class Point:
    x := 0
    constructor.origin:

  class Base:
    foo: return 1
  class Sub extends Base:
    foo: return 2

  main:
    list := []
    list.add 1
    bag := Bag
    bag.add 2
    untyped/any := bag
    untyped.add 3
    p := Point.origin
    b/Base := Sub
    b.foo
  """

DEP-CONTENT ::= """
  helper x/int -> int:
    return x + 1

  class Dep:
    field := 0
    method: return field

  named --arg/int:
    return arg

  class Statics:
    static CONST ::= 3
    static fun: return 1
    constructor:
    constructor.named:
    /** See \$Statics.fun and \$Dep.field. */
    instance: return 0

  class Accessors:
    value: return 1
    value= x:
    hello: return 2
  class SubAccessors extends Accessors:
    hello: return super
  """

MAIN-CONTENT ::= """
  import .dep

  main:
    helper 1
    helper 2
    d := Dep
    d.method
    print d
    named --arg=3
    a := Statics.named
    b := Statics.CONST
    c := Statics.fun
    accessors := SubAccessors
    accessors.value = 3
    accessors.hello
  """

// A program that isn't related to the main program, but uses the same
// library.
OTHER-CONTENT ::= """
  import .dep
  import .dep as pre

  other:
    helper 3
    named --arg=4
    pre.helper 5
  """

/**
Converts the given $locations (a list of LSP 'Location' or
  'DocumentHighlight' objects) to a sorted list of strings of the form
  "path:line:start-end".

If $only-path is given, drops the locations that are not in that file.
*/
simplify client/LspClient locations/List? --path/string?=null --only-path/string?=null -> List:
  if not locations: return []
  result := []
  locations.do: | location/Map |
    // On Windows the paths of the client have backslashes.
    location-path := path or (fs.to-slash (client.to-path location["uri"]))
    if only-path and location-path != only-path: continue.do
    range := location["range"]
    start := range["start"]
    end := range["end"]
    expect-equals start["line"] end["line"]
    result.add "$location-path:$start["line"]:$start["character"]-$end["character"]"
  return result.sort

test-virtual client/LspClient:
  client.send-did-open --path=VIRTUAL-PATH --text=VIRTUAL-CONTENT

  // A call to a method of the SDK, whose selector also exists in the program.
  // The type of the receiver decides which calls are references.
  response := client.send-references-request --path=VIRTUAL-PATH 14 8 --no-include-declaration
  references := simplify client response --only-path=VIRTUAL-PATH
  expect-equals ["$VIRTUAL-PATH:14:7-10"] references

  // The method of the program. The call on the untyped receiver could be
  // a call to it.
  response = client.send-references-request --path=VIRTUAL-PATH 16 7 --include-declaration
  expect-equals [
    "$VIRTUAL-PATH:16:6-9",
    "$VIRTUAL-PATH:18:10-13",
    "$VIRTUAL-PATH:1:2-5",
  ] (simplify client response)

  // The declarations of named constructors are recognized as such.
  response = client.send-references-request --path=VIRTUAL-PATH 19 14 --include-declaration
  expect-equals ["$VIRTUAL-PATH:19:13-19", "$VIRTUAL-PATH:5:14-20"] (simplify client response)
  response = client.send-references-request --path=VIRTUAL-PATH 19 14 --no-include-declaration
  expect-equals ["$VIRTUAL-PATH:19:13-19"] (simplify client response)

  // Overriding methods are declarations as well.
  response = client.send-references-request --path=VIRTUAL-PATH 21 5 --include-declaration
  expect-equals [
    "$VIRTUAL-PATH:10:2-5",
    "$VIRTUAL-PATH:21:4-7",
    "$VIRTUAL-PATH:8:2-5",
  ] (simplify client response)
  response = client.send-references-request --path=VIRTUAL-PATH 21 5 --no-include-declaration
  expect-equals ["$VIRTUAL-PATH:21:4-7"] (simplify client response)

test client/LspClient:
  capabilities := client.initialize-result["capabilities"]
  expect-equals true capabilities["referencesProvider"]
  expect-equals true capabilities["documentHighlightProvider"]

  client.send-did-open --path=DEP-PATH --text=DEP-CONTENT
  client.send-did-open --path=MAIN-PATH --text=MAIN-CONTENT
  client.send-did-open --path=OTHER-PATH --text=OTHER-CONTENT

  helper-references := [
    "$DEP-PATH:0:0-6",
    "$MAIN-PATH:3:2-8",
    "$MAIN-PATH:4:2-8",
    "$OTHER-PATH:4:2-8",
    "$OTHER-PATH:6:6-12",
  ]

  // From a call site. The other program doesn't import the main program, but
  // its references are found as well.
  response := client.send-references-request --path=MAIN-PATH 3 3 --include-declaration
  expect-equals helper-references (simplify client response)

  response = client.send-references-request --path=MAIN-PATH 3 3 --no-include-declaration
  expect-equals helper-references[1..] (simplify client response)

  // From the declaration. The references are in a file that imports the
  // current one.
  response = client.send-references-request --path=DEP-PATH 0 2 --include-declaration
  expect-equals helper-references (simplify client response)

  response = client.send-references-request --path=DEP-PATH 0 2 --no-include-declaration
  expect-equals helper-references[1..] (simplify client response)

  // A method.
  response = client.send-references-request --path=MAIN-PATH 6 5 --include-declaration
  expect-equals ["$DEP-PATH:5:2-8", "$MAIN-PATH:6:4-10"] (simplify client response)

  // A field.
  field-references := ["$DEP-PATH:15:32-37", "$DEP-PATH:4:2-7", "$DEP-PATH:5:17-22"]
  response = client.send-references-request --path=DEP-PATH 4 3 --include-declaration
  expect-equals field-references (simplify client response)
  // From a reference in a comment. A field has a getter and a setter.
  response = client.send-references-request --path=DEP-PATH 15 33 --include-declaration
  expect-equals field-references (simplify client response)

  // A class. The class part of a reference to a member in a comment is
  // a reference to the class.
  response = client.send-references-request --path=MAIN-PATH 5 8 --no-include-declaration
  expect-equals ["$DEP-PATH:15:28-31", "$MAIN-PATH:5:7-10"] (simplify client response)

  // A class that is only referenced through its static members.
  statics-references := [
    "$DEP-PATH:10:6-13",
    "$DEP-PATH:15:11-18",
    "$MAIN-PATH:10:7-14",
    "$MAIN-PATH:11:7-14",
    "$MAIN-PATH:9:7-14",
  ]
  response = client.send-references-request --path=MAIN-PATH 9 8 --include-declaration
  expect-equals statics-references (simplify client response)
  response = client.send-references-request --path=DEP-PATH 10 7 --include-declaration
  expect-equals statics-references (simplify client response)
  response = client.send-document-highlight-request --path=MAIN-PATH 10 8
  expect-equals statics-references[2..] (simplify client response --path=MAIN-PATH)

  // A named argument of a function of a different file.
  argument-references := [
    "$DEP-PATH:7:8-11",
    "$DEP-PATH:8:9-12",
    "$MAIN-PATH:8:10-13",
    "$OTHER-PATH:5:10-13",
  ]
  response = client.send-references-request --path=MAIN-PATH 8 11 --include-declaration
  expect-equals argument-references (simplify client response)
  response = client.send-references-request --path=MAIN-PATH 8 11 --no-include-declaration
  expect-equals argument-references[1..] (simplify client response)

  // A setter. Its declaration ends with '=', which isn't part of the name.
  setter-references := ["$DEP-PATH:20:2-7", "$MAIN-PATH:13:12-17"]
  response = client.send-references-request --path=DEP-PATH 20 3 --include-declaration
  expect-equals setter-references (simplify client response)
  response = client.send-references-request --path=MAIN-PATH 13 13 --include-declaration
  expect-equals setter-references (simplify client response)
  // The range of a call to a setter is the name, and not the '='.
  response = client.send-prepare-rename-request --path=MAIN-PATH 13 13
  expect-equals 12 response["range"]["start"]["character"]
  expect-equals 17 response["range"]["end"]["character"]

  // A method that is called with 'super'. The keyword isn't a location of
  // the name.
  response = client.send-references-request --path=DEP-PATH 21 3 --include-declaration
  expect-equals [
    "$DEP-PATH:21:2-7",
    "$DEP-PATH:23:2-7",
    "$MAIN-PATH:14:12-17",
  ] (simplify client response)

  // An import prefix isn't a reference to the element it qualifies.
  response = client.send-references-request --path=OTHER-PATH 6 3 --include-declaration
  expect-null response
  response = client.send-rename-request --path=OTHER-PATH 6 3 "foo"
  expect-null response

  // A local.
  local-references := [
    "$MAIN-PATH:5:2-3",
    "$MAIN-PATH:6:2-3",
    "$MAIN-PATH:7:8-9",
  ]
  response = client.send-references-request --path=MAIN-PATH 6 2 --include-declaration
  expect-equals local-references (simplify client response)

  // An element of the SDK. These can't be renamed, but it's still possible to
  // find the references.
  response = client.send-rename-request --path=MAIN-PATH 7 3 "foo"
  expect-null response
  response = client.send-references-request --path=MAIN-PATH 7 3 --no-include-declaration
  expect-equals ["$MAIN-PATH:7:2-7"] (simplify client response --only-path=MAIN-PATH)
  // There are other references in the SDK.
  expect response.size > 1

  // Not on an identifier.
  response = client.send-references-request --path=MAIN-PATH 1 0 --include-declaration
  expect-null response
  response = client.send-rename-request --path=MAIN-PATH 1 0 "foo"
  expect-null response

  // The entry point is called by an intrinsic of the SDK. That call doesn't
  // contain the name, and isn't a location.
  response = client.send-references-request --path=MAIN-PATH 2 2 --include-declaration
  expect-equals ["$MAIN-PATH:2:0-4"] (simplify client response)

  test-virtual client

  // Document highlights only cover the current document.
  response = client.send-document-highlight-request --path=MAIN-PATH 3 3
  expect-equals helper-references[1..3] (simplify client response --path=MAIN-PATH)
  response.do: expect-equals 1 it["kind"]

  response = client.send-document-highlight-request --path=DEP-PATH 0 2
  expect-equals helper-references[..1] (simplify client response --path=DEP-PATH)

  response = client.send-document-highlight-request --path=MAIN-PATH 6 2
  expect-equals local-references (simplify client response --path=MAIN-PATH)

  response = client.send-document-highlight-request --path=MAIN-PATH 7 3
  expect-equals ["$MAIN-PATH:7:2-7"] (simplify client response --path=MAIN-PATH)

  response = client.send-document-highlight-request --path=MAIN-PATH 1 0
  expect-null response
