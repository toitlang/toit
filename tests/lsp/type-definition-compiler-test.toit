// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import expect show *
import fs
import host.file
import system
import system show platform

main args:
  // Changes must not be analyzed right away, so that the test can send
  // requests while the summaries are out of date.
  run-client-test args
      --pre-initialize=(: | client/LspClient _ |
        client.configuration["analysisDebounceMs"] = DEBOUNCE-MS):
    test it

DEBOUNCE-MS ::= 5_000

DRIVE ::= platform == system.PLATFORM-WINDOWS ? "c:" : ""
FILE-NAME ::= "type-definition.toit"
FILE-PATH ::= "$DRIVE/tmp/$FILE-NAME"
OTHER-NAME ::= "type-definition-other.toit"
OTHER-PATH ::= "$DRIVE/tmp/$OTHER-NAME"

OTHER-CONTENT ::= """
  interface Remote:
    remote-name -> string

  class RemoteImpl implements Remote:
    remote-name -> string: return "remote"
  """

/**
Each '^' marks a position (on the line above it) for which the type
  definition and the implementations are requested. The rest of the comment
  lists the expected results: 'T:' for the type definition and 'I:' for the
  implementations.

Declarations of the test files are listed with their name (prefixed with
  the name of their class for members). Declarations of other files, like
  the ones of the core library, are prefixed with the name of their file.
*/
CONTENT ::= """
  import .type-definition-other show Remote

  interface Shape:
  /*        ^ T: Shape  I: Solid Circle Square RoundedSquare Cube */
    area -> int
  /* ^ T: numbers.int  I: Circle.area Square.area RoundedSquare.area Cube.area */
    name -> string
  /* ^ T: string.string  I: Named.name Square.name Cube.name */

  interface Solid extends Shape:
  /*        ^ T: Solid  I: Cube */
    volume -> int

  mixin Named:
  /*    ^ T: Named  I: Circle */
    name -> string: return "named"
  /* ^ T: string.string  I: Named.name */

  class Circle extends Object with Named implements Shape:
    radius/int := 0
    area -> int: return radius
  /* ^ T: numbers.int  I: Circle.area */
    twin -> Circle?: return null

  class Square implements Shape:
  /*    ^ T: Square  I: Square RoundedSquare */
    side/int := 0
  /* ^ T: numbers.int  I: Square.side RoundedSquare.side RoundedSquare.side= */
    other/Circle? := null
    area -> int: return side
  /* ^ T: numbers.int  I: Square.area RoundedSquare.area */
    name -> string: return "square"
    static create -> Square: return Square

  class RoundedSquare extends Square:
  /*    ^ T: RoundedSquare  I: RoundedSquare */
    area -> int: return side - 1
    side -> int: return 3
    side= value/int:

  class Cube implements Solid:
    edge/int
    constructor .edge:
  /*             ^ T: numbers.int  I: Cube.edge */
    constructor.unit: edge = 1
    area -> int: return 6 * edge * edge
    name -> string: return "cube"
    volume -> int: return edge * edge * edge
    self -> Cube: return this
  /*                     ^ T: Cube  I: Cube */

  abstract class Animal:
  /*             ^ T: Animal  I: Dog */
    abstract sound -> string
  /*         ^ T: string.string  I: Dog.sound */
    legs -> int: return 4
  /* ^ T: numbers.int  I: Animal.legs */

  class Dog extends Animal:
    sound -> string: return "woof"

  interface Walker:
    walk -> int
  /* ^ T: numbers.int  I: Base.walk */

  class Base:
    walk -> int: return 1

  class Impl extends Base implements Walker:

  class LocalRemote implements Remote:
  /*                           ^ T: Remote  I: RemoteImpl LocalRemote */
    remote-name -> string: return "local"

  make-shape -> Shape: return Circle

  untyped: return 42

  global/Square := Square

  remote/Remote? := null

  each-shape [block]:
  /*          ^ T:  I: */
    block.call Circle

  main:
    shape := make-shape
  /* ^ T: Shape  I: */
    make-shape
  /*   ^ T: Shape  I: make-shape */
    circle := Circle
  /*           ^ T: Circle  I: Circle */
    circle.twin
  /*        ^ T: Circle  I: Circle.twin */
    circle.radius
  /*        ^ T: numbers.int  I: Circle.radius */
    global.other
  /*        ^ T: Circle  I: Square.other */
    global
  /* ^ T: Square  I: global */
    unknown := untyped
  /* ^ T:  I: */
    shape.area
  /*      ^ T: numbers.int  I: Circle.area Square.area RoundedSquare.area Cube.area */
    Square.create
  /*        ^ T: Square  I: Square.create */
    takes-param circle
  /*    ^ T:  I: takes-param */
    cube := Cube 2
  /*        ^ T: Cube  I: Cube.constructor */
    Cube.unit
  /*      ^ T: Cube  I: Cube.unit */
    remote.remote-name
  /*       ^ T: string.string  I: RemoteImpl.remote-name LocalRemote.remote-name */
    each-shape: | each/Shape |
      each.area
  /*  ^ T: Shape  I: */

  takes-param param/Shape?:
  /*          ^ T: Shape  I: */
    return param
  /*        ^ T: Shape  I: */
  """

/**
Returns the names of the declarations at the given $locations.

The $contents map the names of the test files to their lines.

Members are prefixed with the name of their class.
*/
describe locations/List --contents/Map --client/LspClient -> string:
  names := locations.map: | location/Map |
    // URIs encode the separators of Windows paths.
    path := fs.to-slash (client.to-path location["uri"])
    file-name := fs.basename path
    lines/List := contents.get file-name --if-absent=:
      // A file of the SDK, like the core library.
      (file.read-contents path).to-string.split "\n"
    start := location["range"]["start"]
    end := location["range"]["end"]
    expect-equals start["line"] end["line"]
    line/string := lines[start["line"]]
    name := line[start["character"]..end["character"]]
    if not contents.contains file-name:
      // The name of the file makes sure that the class is the expected one,
      // and not just one with the same name.
      name = "$(file-name.trim --right ".toit").$name"
    else if line.starts-with "  ":
      // A member. Find the class that contains it.
      holder-line := start["line"]
      while lines[holder-line].starts-with " " or lines[holder-line].starts-with "/*": holder-line--
      holder := holder-name_ lines[holder-line]
      rest := line[end["character"]..]
      // Setters are declared as 'name= value'.
      if rest.starts-with "=": name = "$name="
      // Named constructors are declared as 'constructor.name'.
      if name == "constructor" and rest.starts-with ".": name = rest[1..rest.index-of ":"]
      name = "$holder.$name"
    name
  return names.join " "

/** Returns the name of the class that is declared on the given $line. */
holder-name_ line/string -> string:
  words := line.split " "
  if words.first == "abstract": words = words[1..]
  return words[1].trim --right ":"

/**
Requests the type definition and the implementations for the markers of the
  given $lines.

Only checks the markers for which the $filter returns true. Requests the
  implementations before the type definition if $implementations-first is
  true.

Returns the number of checked markers. Reports a failure by calling
  $on-failure.
*/
check-markers client/LspClient lines/List -> int
    --contents/Map
    --implementations-first/bool=false
    [--filter]
    [on-failure]:
  count := 0
  lines.size.repeat: | index/int |
    line/string := lines[index]
    marker := line.index-of "^ T:"
    if marker >= 0 and (filter.call line):
      count++
      expected-types := line[marker + 4..line.index-of "I:"].trim
      expected-implementations := (line[(line.index-of "I:") + 2..].trim --right "*/").trim
      types := null
      implementations := null
      if implementations-first:
        implementations = client.send-implementation-request --path=FILE-PATH (index - 1) marker
      types = client.send-type-definition-request --path=FILE-PATH (index - 1) marker
      if not implementations-first:
        implementations = client.send-implementation-request --path=FILE-PATH (index - 1) marker
      actual-types := describe types --contents=contents --client=client
      actual-implementations := describe implementations --contents=contents --client=client
      if expected-types != actual-types or expected-implementations != actual-implementations:
        print "$(index): $lines[index - 1]"
        print "  types: '$actual-types' implementations: '$actual-implementations'"
        on-failure.call
  return count

test client/LspClient:
  lines := CONTENT.split "\n"
  contents := {
    FILE-NAME: lines,
    OTHER-NAME: OTHER-CONTENT.split "\n",
  }
  client.send-did-open --path=OTHER-PATH --text=OTHER-CONTENT
  client.send-did-open --path=FILE-PATH --text=CONTENT

  failed := false
  count := check-markers client lines --contents=contents --filter=(: true): failed = true
  expect-not failed
  expect-equals 36 count

  test-stale client

/**
The markers that are checked by $test-stale. Each entry is a part of the
  line of the marker.

The results of these markers are in both test files.
*/
STALE-MARKERS ::= [
  "T: Remote  I: RemoteImpl LocalRemote",
  "T: string.string  I: RemoteImpl.remote-name LocalRemote.remote-name",
  "T: Shape  I: Solid Circle",
  "T: Circle  I: Square.other",
]

/**
Tests requests that arrive right after a change.

Editors don't wait for the analysis before they send a request. The server
  must not combine the positions of an old analysis with the new content.
*/
test-stale client/LspClient:
  client.always-wait-for-idle = false

  // The first change of a burst is analyzed without delay. The following
  // ones are only analyzed once the changes have stopped for a while.
  client.send-did-change --path=OTHER-PATH OTHER-CONTENT

  // The file doesn't compile anymore.
  broken := "\nbroken:\n  return (\n"
  STALE-MARKERS.size.repeat: | round/int |
    start := Time.monotonic-us
    // The declarations move down with every round.
    inserted := "// Inserted.\n" * (round + 1)
    other-content := inserted + OTHER-CONTENT + broken
    content := inserted + CONTENT + broken
    lines := content.split "\n"
    contents := {
      FILE-NAME: lines,
      OTHER-NAME: other-content.split "\n",
    }
    client.send-did-change --path=OTHER-PATH other-content
    client.send-did-change --path=FILE-PATH content

    failed := false
    count := check-markers client lines
        --contents=contents
        --implementations-first=(round % 2 == 1)
        --filter=(: it.contains STALE-MARKERS[round]):
      failed = true
    expect-not failed
    expect-equals 1 count
    // On a slow machine the scheduled analysis might have run before the
    // requests. The test still passes then, but tested less.
    elapsed-ms := (Time.monotonic-us - start) / 1000
    if elapsed-ms >= DEBOUNCE-MS: print "Round $round took $(elapsed-ms)ms. The summaries might not have been stale."

  client.wait-for-idle
  client.always-wait-for-idle = true
