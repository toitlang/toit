// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import expect show *
import system
import system show platform

main args:
  run-client-test args: test it

DRIVE ::= platform == system.PLATFORM-WINDOWS ? "c:" : ""
FILE-PATH ::= "$DRIVE/tmp/inlay-hint.toit"

CONTENT ::= """
  class Point:
    x/int
    y/int
    constructor .x .y:
    constructor.polar radius/float angle/float:
      x = 0
      y = 0
    move delta-x/int delta-y/int -> Point:
      return Point x + delta-x y + delta-y
    scale factor/int --origin/Point?=null -> Point:
      return this
    set-width width/int: return width
    do-twice [block]: block.call 0

  distance from/Point to/Point -> int:
    return 0

  compute first/int second/int=0 [block] -> string:
    return "\$(block.call first)"

  maybe -> Point?:
    return null

  untyped: return 42

  single x: return x

  repeat count/int: return count

  private from_/Point to_/Point: return 0

  main:
    p := Point 1 2
    q := Point.polar 1.0 2.0
    moved := p.move 3 4
    d := distance p moved
    from := p
    to := q
    d2 := distance from to
    s := compute 1: it
    s2 := compute 1 2: it
    scaled := p.scale 2 --origin=q
    scaled2 := p.scale d
    negative := -5
    negated := -d
    m := maybe
    u := untyped
    lit := 499
    str := "str"
    typed/int := d
    p.set-width 3
    single 5
    repeat 3
    repeat -3
    repeat d
    repeat (d + 1)
    private from to
    private to p
    unknown := u.foo 1 2
    p.do-twice: | i |
      inner := p.move i i
    as-point := u as Point
    list := [1, 2]
    size := list.size
    n := compute "é𝄞".size 3: it
  """

/**
The same as the $CONTENT, but with the hints inserted.

A hint is surrounded by '«' and '»'. A padding is shown as '·'.
*/
EXPECTED ::= """
  class Point:
    x/int
    y/int
    constructor .x .y:
    constructor.polar radius/float angle/float:
      x = 0
      y = 0
    move delta-x/int delta-y/int -> Point:
      return Point x + delta-x y + delta-y
    scale factor/int --origin/Point?=null -> Point:
      return this
    set-width width/int: return width
    do-twice [block]: block.call 0

  distance from/Point to/Point -> int:
    return 0

  compute first/int second/int=0 [block] -> string:
    return "\$(block.call first)"

  maybe -> Point?:
    return null

  untyped: return 42

  single x: return x

  repeat count/int: return count

  private from_/Point to_/Point: return 0

  main:
    p := Point 1 2
    q := Point.polar «radius:»·1.0 «angle:»·2.0
    moved«/Point» := p.move «delta-x:»·3 «delta-y:»·4
    d«/int» := distance «from:»·p «to:»·moved
    from«/Point» := p
    to«/Point» := q
    d2«/int» := distance from to
    s«/string» := compute «first:»·1: it
    s2«/string» := compute «first:»·1 «second:»·2: it
    scaled«/Point» := p.scale «factor:»·2 --origin=q
    scaled2«/Point» := p.scale d
    negative := -5
    negated«/int» := -d
    m«/Point?» := maybe
    u := untyped
    lit := 499
    str := "str"
    typed/int := d
    p.set-width 3
    single 5
    repeat «count:»·3
    repeat «count:»·-3
    repeat d
    repeat (d + 1)
    private from to
    private «from_:»·to «to_:»·p
    unknown := u.foo 1 2
    p.do-twice: | i |
      inner«/Point» := p.move «delta-x:»·i «delta-y:»·i
    as-point := u as Point
    list := [1, 2]
    size«/int» := list.size
    n«/string» := compute «first:»·"é𝄞".size «second:»·3: it
  """

LIB-PATH ::= "$DRIVE/tmp/inlay-hint-lib.toit"

/**
A library that is imported by the $MORE-CONTENT.

The calls are on lines that exist in the importing file too, so that
  leaking hints would be noticed.
*/
LIB-CONTENT ::= """
  combine first/int second/int -> int:
    return first

  helper:
    result := combine 1 2
    combine 3 4
    combine 5 6
    return result
  """

MORE-PATH ::= "$DRIVE/tmp/inlay-hint-more.toit"

MORE-CONTENT ::= """
  import .inlay-hint-lib as lib

  interface Shape:
    resize width/int height/int -> int

  abstract class Base implements Shape:
    constructor:
    constructor.named left/int right/int:
    abstract stretch amount/int times/int -> int
    flags first/int second/int -> int: return first

  class Square extends Base:
    constructor:
      super
    constructor.sized size/int:
      super.named size 2
    resize width/int height/int -> int: return 0
    stretch amount/int times/int -> int: return 0
    flags first/int second/int -> int:
      return super 7 8

  class Holder:
    items/List := [1, 2]
    count/int := 0

  two alpha beta -> int: return 0

  scale factor/int amount/int --origin/int=0 --flag/bool=false -> int:
    return factor

  short a/int b/int -> int: return a

  main:
    shape/Shape := Square
    shape.resize 1 2
    base/Base := Square
    base.stretch 3 4
    base.flags 5 6
    imported := lib.combine 7 8
    list := [1, 2]
    holder := Holder
    str := "str"
    two list[0] list[1]
    two holder.items[0].abs 3
    two list[0][1] 3
    two str.size str[0]
    two list[0..1] list[1..].size
    two holder.count + 1 holder.items
    two -list[0] (list[1])
    two (holder.items)[0] "\$(list[0])"
    two holder.count++ 3
    scale 1 --origin=5 2
    scale --flag 1 2 --origin=5
    short 1 2
    fun := :: | a b | a
    fun.call 1 2
    while next := lib.combine 1 2:
      break
    if found := lib.combine 3 4:
      two found 5
    for i := lib.combine 0 1; i < 3; i++:
      two i 6
  """

MORE-EXPECTED ::= """
  import .inlay-hint-lib as lib

  interface Shape:
    resize width/int height/int -> int

  abstract class Base implements Shape:
    constructor:
    constructor.named left/int right/int:
    abstract stretch amount/int times/int -> int
    flags first/int second/int -> int: return first

  class Square extends Base:
    constructor:
      super
    constructor.sized size/int:
      super.named «left:»·size «right:»·2
    resize width/int height/int -> int: return 0
    stretch amount/int times/int -> int: return 0
    flags first/int second/int -> int:
      return super «first:»·7 «second:»·8

  class Holder:
    items/List := [1, 2]
    count/int := 0

  two alpha beta -> int: return 0

  scale factor/int amount/int --origin/int=0 --flag/bool=false -> int:
    return factor

  short a/int b/int -> int: return a

  main:
    shape/Shape := Square
    shape.resize «width:»·1 «height:»·2
    base/Base := Square
    base.stretch «amount:»·3 «times:»·4
    base.flags «first:»·5 «second:»·6
    imported«/int» := lib.combine «first:»·7 «second:»·8
    list := [1, 2]
    holder := Holder
    str := "str"
    two «alpha:»·list[0] «beta:»·list[1]
    two «alpha:»·holder.items[0].abs «beta:»·3
    two «alpha:»·list[0][1] «beta:»·3
    two «alpha:»·str.size «beta:»·str[0]
    two «alpha:»·list[0..1] «beta:»·list[1..].size
    two «alpha:»·holder.count + 1 «beta:»·holder.items
    two «alpha:»·-list[0] «beta:»·(list[1])
    two «alpha:»·(holder.items)[0] «beta:»·"\$(list[0])"
    two «alpha:»·holder.count++ «beta:»·3
    scale «factor:»·1 --origin=5 «amount:»·2
    scale --flag «factor:»·1 «amount:»·2 --origin=5
    short 1 2
    fun«/Lambda» := :: | a b | a
    fun.call 1 2
    while next := lib.combine «first:»·1 «second:»·2:
      break
    if found«/int» := lib.combine «first:»·3 «second:»·4:
      two «alpha:»·found «beta:»·5
    for i«/int» := lib.combine «first:»·0 «second:»·1; i < 3; i++:
      two «alpha:»·i «beta:»·6
  """

ERROR-PATH ::= "$DRIVE/tmp/inlay-hint-error.toit"

/**
A document with resolution and syntax errors.

Valid calls still get their hints. Calls that can't be resolved, or
  where the arguments can't be mapped to parameters, don't get any.
*/
ERROR-CONTENT ::= """
  two alpha/int beta/int -> int: return alpha

  pair left/int right/int [block] -> int: return left

  main:
    before := two 1 2
    unknown-function 1 2
    two 1 2 3
    two 1
    pair 1 (: 5) 2
    pair 1 2: 5
    typed := two "str" 4
    missing := before.unknown 1 2
    after := two 5 6

  broken:
    value := two 1 2
    other := two (3 4
    return ]
  """

ERROR-EXPECTED ::= """
  two alpha/int beta/int -> int: return alpha

  pair left/int right/int [block] -> int: return left

  main:
    before«/int» := two «alpha:»·1 «beta:»·2
    unknown-function 1 2
    two 1 2 3
    two 1
    pair 1 (: 5) 2
    pair «left:»·1 «right:»·2: 5
    typed«/int» := two «alpha:»·"str" «beta:»·4
    missing := before.unknown 1 2
    after«/int» := two «alpha:»·5 «beta:»·6

  broken:
    value«/int» := two «alpha:»·1 «beta:»·2
    other := two (3 4
    return ]
  """

/** Inserts the given $hints into the $content. */
render content/string hints/List -> string:
  lines := content.split "\n"
  // Insert the hints from the end, so that earlier positions stay valid.
  hints.do --reversed: | hint/Map |
    position := hint["position"]
    line/string := lines[position["line"]]
    // Convert the UTF-16 column to a byte offset.
    offset := 0
    units := 0
    while units < position["character"]:
      rune := line[offset]
      rune-size := utf-8-bytes rune
      units += rune >= 0x10000 ? 2 : 1
      offset += rune-size
    label := "«$hint["label"]»"
    if hint.get "paddingLeft": label = "·$label"
    if hint.get "paddingRight": label = "$label·"
    lines[position["line"]] = line[..offset] + label + line[offset..]
  return lines.join "\n"

/**
Opens a document with the given $content and checks that its hints,
  rendered into the content, yield the $expected string.

Returns the hints.
*/
check client/LspClient --path/string content/string expected/string -> List:
  client.send-did-open --path=path --text=content
  hints/List := client.send-inlay-hint-request --path=path
  rendered := render content hints
  if rendered != expected:
    print rendered
  expect-equals expected rendered
  check-shape hints
  return hints

/** Checks the kinds, paddings and text edits of the given $hints. */
check-shape hints/List -> none:
  hints.do: | hint/Map |
    label/string := hint["label"]
    if label.starts-with "/":
      expect-equals 1 hint["kind"]
      expect-null (hint.get "paddingRight")
      // Accepting a type hint inserts the type.
      edits := hint["textEdits"]
      expect-equals 1 edits.size
      expect-equals label edits[0]["newText"]
      ["start", "end"].do: | key/string |
        expect-equals hint["position"]["line"] edits[0]["range"][key]["line"]
        expect-equals hint["position"]["character"] edits[0]["range"][key]["character"]
    else:
      expect (label.ends-with ":")
      expect-equals 2 hint["kind"]
      expect-equals true hint["paddingRight"]
      expect-null (hint.get "textEdits")

/** Returns the labels of the hints in the given $range of the $path. */
labels-in client/LspClient --path/string range/Map -> List:
  in-range/List := client.send-inlay-hint-request --path=path --range=range
  return in-range.map: | hint/Map | hint["label"]

test client/LspClient:
  hints := check client --path=FILE-PATH CONTENT EXPECTED

  // Only the hints of the requested range are returned.
  lines := CONTENT.split "\n"
  moved-line := lines.index-of "  moved := p.move 3 4"
  distance-line := moved-line + 1
  expect-equals "  d := distance p moved" lines[distance-line]
  // Whole lines. The end of the range is at the beginning of the line
  // after the 'distance' line.
  labels := labels-in client --path=FILE-PATH {
    "start": { "line": moved-line, "character": 0 },
    "end": { "line": distance-line + 1, "character": 0 },
  }
  expect-equals ["/Point", "delta-x:", "delta-y:", "/int", "from:", "to:"] labels
  // The boundaries are in the middle of the lines: after the name of the
  // first local, and before the last argument of the second call.
  labels = labels-in client --path=FILE-PATH {
    "start": { "line": moved-line, "character": "  moved :".size },
    "end": { "line": distance-line, "character": "  d := distance p".size },
  }
  expect-equals ["delta-x:", "delta-y:", "/int", "from:"] labels
  // A hint that is exactly at a boundary is included.
  labels = labels-in client --path=FILE-PATH {
    "start": { "line": moved-line, "character": "  moved".size },
    "end": { "line": moved-line, "character": "  moved := p.move ".size },
  }
  expect-equals ["/Point", "delta-x:"] labels
  // An empty range without any hint.
  labels = labels-in client --path=FILE-PATH {
    "start": { "line": moved-line, "character": 0 },
    "end": { "line": moved-line, "character": 1 },
  }
  expect-equals [] labels

  // Virtual calls through interfaces and abstract classes, 'super' calls,
  // named arguments between positional ones, and arguments that don't
  // start with their own token.
  // The imported library has hints of its own. They must not show up in
  // the importing document.
  client.send-did-open --path=LIB-PATH --text=LIB-CONTENT
  check client --path=MORE-PATH MORE-CONTENT MORE-EXPECTED
  lib-hints/List := client.send-inlay-hint-request --path=LIB-PATH
  expect-equals 7 lib-hints.size

  // Hints of a document with errors.
  check client --path=ERROR-PATH ERROR-CONTENT ERROR-EXPECTED

  // Hints follow the unsaved content of the document.
  client.send-did-change --path=FILE-PATH "main:\n  x := 1 + 2\n"
  hints = client.send-inlay-hint-request --path=FILE-PATH
  expect-equals 1 hints.size
  expect-equals "/int" hints[0]["label"]
  expect-equals 1 hints[0]["position"]["line"]
  expect-equals 3 hints[0]["position"]["character"]
