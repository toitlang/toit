// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import expect show *
import system
import system show platform

main args:
  2.repeat:
    supports-null := it == 1
    pre-initialize := : | _ initialize-params/Map |
      if supports-null:
        capabilities := initialize-params.get "capabilities" --init=: {:}
        text-document := capabilities.get "textDocument" --init=: {:}
        signature-help := text-document.get "signatureHelp" --init=: {:}
        signature-information := signature-help.get "signatureInformation" --init=: {:}
        signature-information["noActiveParameterSupport"] = true
    run-client-test args --pre-initialize=pre-initialize:
      if supports-null:
        test-null-active-parameter it
      else:
        test it
        test-edited it

DRIVE ::= platform == system.PLATFORM-WINDOWS ? "c:" : ""
FILE-PATH ::= "$DRIVE/tmp/signature-help.toit"
EDITED-PATH ::= "$DRIVE/tmp/signature-help-edited.toit"

/**
The '|' characters mark the positions at which the signature help is
  requested. They are removed before the content is sent to the server.
*/
CONTENT ::= """
  import encoding.json show encode |

  /** Doc of single. */
  single first/int second/string --named/bool=false [block] -> int:
    return first

  overloaded a/int: return a
  /** Doc of overloaded with 2. */
  overloaded a/int b/int: return a + b

  two a/int b/int: return a + b

  named --left a: return a
  named --right a b: return a
  named --center a b c: return a

  blk x y [b]: return x

  uni first/string --second/string="ä😀" third/int: return third

  /** Doc of A. */
  class A:
    constructor x/int:
    constructor.named y/string --flag/bool:
    method p1 p2: return p1
    static fun s1 [--named-block]: return s1

  class B:

  class Base:
    method p1: return p1
    method p1 p2: return p1

  class Sub extends Base:
    method p1: return p1
    method p1 p2 p3: return p1
    in-sub: return this.method |
    implicit: return method |

  main:
    single 1| "str" --named: it
    single 1 "s|tr" --named: it
    single 1 "str" --na|med: it
    single 1 "str" --named: i|t
    single 1 |
    single |
    overloaded 1 |
    overloaded 1 2|
    a := A |
    a2 := A.named "str" --fl|ag
    typed/A := A 1
    typed.method 1 |
    A.fun 1 --named-block=|(: it)
    single (overloaded 1|) "str"
    single (overloaded 1) |
    [1].do: single it |
    x := 5|
    b := B |
    print|
    single (two 1 |) "str"
    single (two |) "str"
    single [two 1 |] "str"
    single 1 "a \$(two 1 |) b"
    single (1 + 2 |) "str"
    single typed | "str"
    named --right |
    named --center="x" 1 |
    two 1 2 |
    sub := Sub
    sub.method 1 |
    two 1 2 3 |
    single 1 "str" --named |
    typed.method 1 2 |
    single 1
        |
    single
        1
        |
    [1].do:
      single it
      |
    blk 1 (: it) |
    single 1 "str" --na|
    uni "ä😀" |
    two "😀".size |
    l/A |
    c := b as A |
    e := b is A |

  decl x/A |
  decl2 x/A -> A |
  class C extends A |
  """

class Request:
  line / int
  column / int
  constructor .line .column:

/** Returns the number of UTF-16 code units of the given $str. */
utf-16-size str/string -> int:
  result := 0
  str.do --runes: result += it >= 0x10000 ? 2 : 1
  return result

/**
Returns the part of the $str that is between the UTF-16 offsets $from
  and $to.
*/
utf-16-slice str/string from/int to/int -> string:
  result := ""
  offset := 0
  str.do --runes:
    if from <= offset < to: result += string.from-rune it
    offset += it >= 0x10000 ? 2 : 1
  return result

/**
Returns a string of the form "label <active-parameter>" for the active
  signature of the given $response.
*/
active response/Map -> string:
  return active response response["activeSignature"]

/**
Returns a string of the form "label <active-parameter>" for the signature
  with the given $index in the $response.
*/
active response/Map index/int -> string:
  signature := response["signatures"][index]
  label/string := signature["label"]
  // The active parameter of the response is used for signatures that don't
  // have their own.
  parameter-index := signature.get "activeParameter" --if-absent=: response["activeParameter"]
  if index == response["activeSignature"] and signature.contains "activeParameter":
    expect-equals response["activeParameter"] parameter-index
  parameters := signature["parameters"]
  if parameter-index == null or parameter-index >= parameters.size: return "$label <>"
  range := parameters[parameter-index]["label"]
  return "$label <$(utf-16-slice label range[0] range[1])>"

/**
Removes the markers from the $marked content.

Returns the content and the list of $Request objects for the markers.
*/
extract-requests marked/string -> List:
  requests := []
  lines := marked.split "\n"
  lines.size.repeat:
    line/string := lines[it]
    column := line.index-of "|"
    if column >= 0:
      lines[it] = line[..column] + line[column + 1..]
      requests.add (Request it (utf-16-size line[..column]))
  return [lines.join "\n", requests]

test client/LspClient:
  capabilities := client.initialize-result["capabilities"]
  expect-equals [" "] capabilities["signatureHelpProvider"]["triggerCharacters"]
  expect-equals ["=", "(", ")", ":", "\n"] capabilities["signatureHelpProvider"]["retriggerCharacters"]

  extracted := extract-requests CONTENT
  content/string := extracted[0]
  requests/List := extracted[1]

  // The content has errors, as many of the calls are incomplete.
  client.send-did-open --path=FILE-PATH --text=content

  SINGLE ::= "single first/int second/string --named/bool=false [block] -> int"
  TWO ::= "two a/int b/int"
  UNI ::= "uni first/string --second/string=\"ä😀\" third/int"
  expected := [
    // The identifiers of an import aren't called.
    null,
    // Inherited methods. All overloads are tested below.
    "method p1 <p1>",
    "method p1 <p1>",
    // On an argument.
    "$SINGLE <first/int>",
    "$SINGLE <second/string>",
    "$SINGLE <--named/bool=false>",
    // In a block. The call isn't active anymore.
    null,
    // After the arguments.
    "$SINGLE <second/string>",
    "$SINGLE <first/int>",
    // Overloads. The active one can take the arguments that are written
    // and the one that is about to be written.
    "overloaded a/int b/int <b/int>",
    "overloaded a/int b/int <b/int>",
    // Constructors.
    "constructor x/int <x/int>",
    "constructor.named y/string --flag/bool <--flag/bool>",
    // Methods.
    "method p1 p2 <p2>",
    "static fun s1 [--named-block] <[--named-block]>",
    // Nested calls.
    "overloaded a/int <a/int>",
    "$SINGLE <second/string>",
    "$SINGLE <second/string>",
    // Not in a call.
    null,
    // A class without constructor.
    "constructor <>",
    // On the function, and not after it.
    null,
    // Nested calls, with the cursor after the inner call, but still inside
    // the delimiters.
    "$TWO <b/int>",
    "$TWO <a/int>",
    "$TWO <b/int>",
    "$TWO <b/int>",
    // Inside delimiters without a call. The outer call is used.
    "$SINGLE <first/int>",
    // Between two arguments.
    "$SINGLE <second/string>",
    // The overload must have the named arguments that are written.
    "named --right a b <a>",
    "named --center a b c <b>",
    // After the last argument: no parameter is active.
    "$TWO <>",
    // Inherited overloads. The overridden 'method p1' is only shown once.
    "method p1 p2 p3 <p2>",
    // More arguments than parameters.
    "$TWO <>",
    "$SINGLE <>",
    "method p1 p2 <>",
    // Calls that span multiple lines.
    "$SINGLE <second/string>",
    "$SINGLE <second/string>",
    // A line with the indentation of the call isn't a continuation.
    null,
    // A block in parentheses isn't a positional argument.
    "blk x y [b] <y>",
    // A named argument that is still being typed.
    "$SINGLE <--named/bool=false>",
    // Non-ASCII characters in the label, and before the cursor.
    "$UNI <third/int>",
    "$TWO <b/int>",
    // Types aren't called.
    null,
    null,
    null,
    null,
    null,
    null,
  ]
  expect-equals expected.size requests.size
  expected.size.repeat:
    request/Request := requests[it]
    response := client.send-signature-help-request --path=FILE-PATH request.line request.column
    print "$request.line:$request.column: $(response ? (active response) : null)"
    if expected[it] == null:
      expect-null response
    else:
      expect-equals expected[it] (active response)

  // Returns the request for the given line of the content (with its marker).
  request-for := : | marked-line/string |
    line-number := (CONTENT.split "\n").index-of marked-line
    expect line-number >= 0
    (requests.filter: | request/Request | request.line == line-number).first
  help := : | marked-line/string |
    request/Request := request-for.call marked-line
    client.send-signature-help-request --path=FILE-PATH request.line request.column

  // All overloads are returned, with their documentation.
  response := help.call "  overloaded 1 2|"
  signatures := response["signatures"]
  expect-equals 2 signatures.size
  expect-equals "overloaded a/int" signatures[0]["label"]
  expect-not (signatures[0].contains "documentation")
  expect-equals "overloaded a/int b/int" signatures[1]["label"]
  expect-equals "Doc of overloaded with 2." signatures[1]["documentation"]["value"]
  expect-equals 1 response["activeSignature"]

  // Undocumented constructors show the documentation of their class.
  response = help.call "  a2 := A.named \"str\" --fl|ag"
  expect-equals "Doc of A." response["signatures"][0]["documentation"]["value"]

  // The overloads of the superclass are included, unless they are overridden.
  ["  in-sub: return this.method |", "  implicit: return method |", "  sub.method 1 |"].do:
    response = help.call it
    expect-equals ["method p1", "method p1 p2 p3", "method p1 p2"]
        response["signatures"].map: it["label"]

  // Without an active parameter, the signature doesn't have the field and
  // the one of the response is out of range for all signatures.
  response = help.call "  two 1 2 3 |"
  expect-not (response["signatures"][0].contains "activeParameter")
  expect-equals 2 response["activeParameter"]
  response = help.call "  sub.method 1 |"
  expect-equals "method p1 <>" (active response 0)
  expect-not (response["signatures"][0].contains "activeParameter")

  // The offsets of the parameters count UTF-16 code units.
  response = help.call "  uni \"ä😀\" |"
  expect-equals [[4, 16], [17, 38], [39, 48]]
      response["signatures"][0]["parameters"].map: it["label"]

  // A hover doesn't guess the method of a call that doesn't resolve.
  request/Request := request-for.call "  typed.method 1 |"
  expect-null (client.send-hover-request --path=FILE-PATH request.line 12)
  request = request-for.call "  typed.method 1 2 |"
  hover := client.send-hover-request --path=FILE-PATH request.line 12
  expect (hover["contents"]["value"].contains "method p1 p2")

/**
Tests that the signatures are the ones of the current content, even if the
  document hasn't been analyzed since its last change.
*/
test-edited client/LspClient:
  client.send-did-open --path=EDITED-PATH --text="""
    main:
      print 1
    """
  client.always-wait-for-idle = false
  client.send-did-change --path=EDITED-PATH """
    fresh p/int q/int: return p

    main:
      fresh 1 """
  response := client.send-signature-help-request --path=EDITED-PATH 3 10
  client.always-wait-for-idle = true
  expect-equals "fresh p/int q/int <q/int>" (active response)

/**
Tests that clients that support it are told that there is no active
  parameter with a null.
*/
test-null-active-parameter client/LspClient:
  // The calls end with a space, where the next argument would go.
  content := [
    "two a/int b/int: return a + b",
    "two a/int b/int c/int d/int: return a + b",
    "",
    "main:",
    "  two 1 2 ",
    "  two 1 2 3 4 5 ",
    "",
  ].join "\n"
  client.send-did-open --path=FILE-PATH --text=content

  response := client.send-signature-help-request --path=FILE-PATH 4 10
  expect-equals 1 response["activeSignature"]
  expect-equals 2 response["activeParameter"]
  signatures := response["signatures"]
  expect (signatures[0].contains "activeParameter")
  expect-null signatures[0]["activeParameter"]
  expect-equals 2 signatures[1]["activeParameter"]

  response = client.send-signature-help-request --path=FILE-PATH 5 16
  expect (response.contains "activeParameter")
  expect-null response["activeParameter"]
  response["signatures"].do:
    expect (it.contains "activeParameter")
    expect-null it["activeParameter"]
