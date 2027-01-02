// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import .lsp-client show LspClient run-client-test
import ...tools.lsp.server.summary
import ...tools.lsp.server.workspace-symbols show WorkspaceSymbolFinder
import expect show *
import fs
import system
import system show platform

main args:
  test-score
  test-directories
  test-finder
  run-client-test args: test it

DRIVE ::= platform == system.PLATFORM-WINDOWS ? "c:" : ""
MAIN-PATH ::= "$DRIVE/tmp/workspace-symbol/main.toit"
DEP-PATH ::= "$DRIVE/tmp/workspace-symbol/dep.toit"

DEP-CONTENT ::= """
  wsym-helper x/int -> int:
    return x + 1

  class WsymDep:
    wsym-field := 0
    constructor:
    constructor.wsym-named:
    wsym_method: return wsym-field
    static wsym-static: return 0

  interface WsymInterface:

  /// Deprecated: don't use.
  WSYM-CONSTANT ::= 499

  wsym-private_: return 0
  """

MAIN-CONTENT ::= """
  import .dep

  wsym-main-function:

  main:
    wsym-main-function
  """

// The 'SymbolKind' values of the LSP protocol.
KIND-CLASS ::= 5
KIND-METHOD ::= 6
KIND-FIELD ::= 8
KIND-CONSTRUCTOR ::= 9
KIND-INTERFACE ::= 11
KIND-FUNCTION ::= 12
KIND-VARIABLE ::= 13

/**
Returns the path of the given $symbol.

The path uses '/' as separator on all platforms.
*/
path-of client/LspClient symbol/Map -> string:
  return fs.to-slash (client.to-path symbol["location"]["uri"])

/**
Converts the given $symbols to a list of strings of the form
  "name kind container path:line:start-end".
*/
simplify client/LspClient symbols/List -> List:
  return symbols.map: | symbol/Map |
    range := symbol["location"]["range"]
    start := range["start"]
    end := range["end"]
    expect-equals start["line"] end["line"]
    path := path-of client symbol
    container := symbol.get "containerName"
    "$symbol["name"] $symbol["kind"] $container $path:$start["line"]:$start["character"]-$end["character"]"

test-score:
  score := : | name/string query/string |
    WorkspaceSymbolFinder.score name (WorkspaceSymbolFinder.normalize query)

  expect-equals WorkspaceSymbolFinder.SCORE-EXACT (score.call "byte_array" "Byte-Array")
  expect-equals WorkspaceSymbolFinder.SCORE-PREFIX (score.call "ByteArray" "byte")
  expect-equals WorkspaceSymbolFinder.SCORE-PREFIX (score.call "ByteArray" "")
  // The query consists of the first characters of the words.
  expect-equals WorkspaceSymbolFinder.SCORE-WORD-START (score.call "ByteArray" "ba")
  expect-equals WorkspaceSymbolFinder.SCORE-WORD-START (score.call "byte-array" "BA")
  expect-equals WorkspaceSymbolFinder.SCORE-WORD-START (score.call "to_byte_array_" "ba")
  expect-equals WorkspaceSymbolFinder.SCORE-WORD-START (score.call "LspByteArray" "ba")
  expect-equals WorkspaceSymbolFinder.SCORE-WORD-START (score.call "MAX-BYTE-ARRAY" "ba")
  // Consecutive uppercase characters are one word.
  expect-equals WorkspaceSymbolFinder.SCORE-SUBSEQUENCE (score.call "HTTP" "hp")
  expect-equals WorkspaceSymbolFinder.SCORE-SUBSTRING (score.call "rollback" "ba")
  expect-equals WorkspaceSymbolFinder.SCORE-SUBSTRING (score.call "set-callback" "ba")
  expect-equals WorkspaceSymbolFinder.SCORE-SUBSEQUENCE (score.call "big-data" "ba")
  expect-equals WorkspaceSymbolFinder.SCORE-NO-MATCH (score.call "ab" "ba")
  // Non-ASCII characters don't start words, but can still be matched.
  expect-equals WorkspaceSymbolFinder.SCORE-SUBSTRING (score.call "x-äb" "äb")
  expect-equals WorkspaceSymbolFinder.SCORE-WORD-START (score.call "x-ä-bc-d" "bd")

test-directories:
  inside := : | uri/string directory-uri/string |
    WorkspaceSymbolFinder.is-inside-directory --uri=uri --directory-uri=directory-uri

  expect (inside.call "file:///opt/sdk/lib/core.toit" "file:///opt/sdk")
  expect (inside.call "file:///opt/sdk/lib/core.toit" "file:///opt/sdk/")
  // A directory that just starts with the same characters.
  expect-not (inside.call "file:///opt/sdk-old/lib/core.toit" "file:///opt/sdk")
  expect-not (inside.call "file:///opt/sdk" "file:///opt/sdk")
  // On Windows the separator is percent-encoded.
  expect (inside.call "file:///c%3a%5csdk%5clib%5ccore.toit" "file:///c%3a%5csdk")
  expect (inside.call "file:///c%3a%5csdk%5clib%5ccore.toit" "file:///c%3a%5csdk%5c")
  expect-not (inside.call "file:///c%3a%5csdk2%5clib%5ccore.toit" "file:///c%3a%5csdk")

/** Creates a toplevel function with the given $name at the given position. */
function name/string from/int to/int --kind/int=Method.GLOBAL-FUN-KIND -> Method:
  return Method
      --name=name
      --range=Range from to
      --outline-range=Range from to
      --toplevel-id=0
      --kind=kind
      --parameters=[]
      --return-type=null
      --is-abstract=false
      --is-synthetic=false
      --is-deprecated=false
      --toitdoc=null

module uri/string --classes/List=[] --functions/List=[] -> Module:
  return Module
      --uri=uri
      --external-hash=#[]
      --dependencies=[]
      --exports=[]
      --exported-modules=[]
      --classes=classes
      --functions=functions
      --globals=[]
      --toitdoc=null

/** Tests the finder with summaries that can't be created with the compiler. */
test-finder:
  content := "fun-a:\nfun-b:\n"
  find := : | query/string summaries/Map |
    symbols := WorkspaceSymbolFinder.find query --summaries=summaries --sdk-uri="file:///opt/sdk": content
    symbols.map: | symbol |
      range := symbol.location.range
      container := symbol.container-name
      "$symbol.name $container $symbol.location.uri $range.start.line:$range.start.character-$range.end.line:$range.end.character"

  // Symbols of the workspace are before the ones of the SDK and of packages.
  // A directory next to the SDK is not part of the SDK.
  uris := [
    "file:///opt/sdk/lib/a.toit",
    "file:///work/.packages/pkg/b.toit",
    "file:///c%3a%5cwork%5c.packages%5cpkg%5cc.toit",
    "file:///opt/sdk-old/d.toit",
    "file:///work/e.toit",
  ]
  summaries := {:}
  uris.do: summaries[it] = module it --functions=[function "fun-a" 0 5]
  expect-equals [
    "fun-a null file:///opt/sdk-old/d.toit 0:0-0:5",
    "fun-a null file:///work/e.toit 0:0-0:5",
    "fun-a null file:///c%3a%5cwork%5c.packages%5cpkg%5cc.toit 0:0-0:5",
    "fun-a null file:///opt/sdk/lib/a.toit 0:0-0:5",
    "fun-a null file:///work/.packages/pkg/b.toit 0:0-0:5",
  ] (find.call "fun" summaries)

  // The positions of a summary that is older than the content can be outside
  // of the content. These symbols are dropped.
  summaries = {
    "file:///work/e.toit": module "file:///work/e.toit" --functions=[
      function "fun-a" 0 5,
      function "fun-b" 7 12,
      function "fun-c" 14 19,
      function "fun-d" -1 -1,
      function "fun-e" 12 (content.size - 1),
    ],
  }
  expect-equals [
    "fun-a null file:///work/e.toit 0:0-0:5",
    "fun-b null file:///work/e.toit 1:0-1:5",
    "fun-e null file:///work/e.toit 1:5-1:6",
  ] (find.call "fun" summaries)

  // A class with a syntax error in its name has an empty name. It isn't
  // reported, and can't be used as container name.
  member := function "fun-a" 0 5 --kind=Method.INSTANCE-KIND
  broken-class := Class
      --name=""
      --range=Range 0 0
      --outline-range=Range 0 5
      --toplevel-id=0
      --kind=Class.KIND-CLASS
      --is-abstract=false
      --is-deprecated=false
      --superclass=null
      --interfaces=[]
      --mixins=[]
      --statics=[]
      --constructors=[]
      --factories=[]
      --fields=[]
      --methods=[member]
      --toitdoc=null
  summaries = { "file:///work/e.toit": module "file:///work/e.toit" --classes=[broken-class] }
  symbols := WorkspaceSymbolFinder.find "" --summaries=summaries: content
  expect-equals 1 symbols.size
  expect-equals "fun-a" symbols[0].name
  expect-null symbols[0].container-name

test client/LspClient:
  capabilities := client.initialize-result["capabilities"]
  expect-equals true capabilities["workspaceSymbolProvider"]

  // Nothing is analyzed yet.
  expect-equals [] (client.send-workspace-symbol-request "wsym")

  client.send-did-open --path=DEP-PATH --text=DEP-CONTENT
  client.send-did-open --path=MAIN-PATH --text=MAIN-CONTENT

  expect-equals [] (client.send-workspace-symbol-request "wsym-does-not-exist")

  // Shorter names are first. Private symbols are after the public ones.
  response := client.send-workspace-symbol-request "wsym"
  all-wsym := [
    "WsymDep $KIND-CLASS null $DEP-PATH:3:6-13",
    "wsym-field $KIND-FIELD WsymDep $DEP-PATH:4:2-12",
    // The range of a named constructor is its 'constructor' keyword.
    "wsym-named $KIND-CONSTRUCTOR WsymDep $DEP-PATH:6:2-13",
    "wsym-helper $KIND-FUNCTION null $DEP-PATH:0:0-11",
    // The compiler canonicalizes the name to use '-'.
    "wsym-method $KIND-METHOD WsymDep $DEP-PATH:7:2-13",
    "wsym-static $KIND-FUNCTION WsymDep $DEP-PATH:8:9-20",
    "WSYM-CONSTANT $KIND-VARIABLE null $DEP-PATH:13:0-13",
    "WsymInterface $KIND-INTERFACE null $DEP-PATH:10:10-23",
    "wsym-main-function $KIND-FUNCTION null $MAIN-PATH:2:0-18",
    "wsym-private_ $KIND-FUNCTION null $DEP-PATH:15:0-13",
  ]
  expect-equals all-wsym (simplify client response)

  // Whitespace around the query is ignored.
  response = client.send-workspace-symbol-request "  wsym\t"
  expect-equals all-wsym (simplify client response)

  // Deprecated symbols are tagged.
  response.do: | symbol/Map |
    if symbol["name"] == "WSYM-CONSTANT":
      expect-equals [1] symbol["tags"]
      expect-equals true symbol["deprecated"]
    else:
      expect-not (symbol.contains "tags")
      expect-not (symbol.contains "deprecated")

  // The match is case insensitive, and '_' is the same as '-'.
  response = client.send-workspace-symbol-request "WSYM_METHOD"
  expect-equals ["wsym-method $KIND-METHOD WsymDep $DEP-PATH:7:2-13"] (simplify client response)

  // A qualified query matches the container with the part before the last
  // separator.
  ["WsymDep.wsym", "wsymdep wsym", "dep.wsym", "some.prefix.WsymDep.wsym", " WsymDep . wsym "].do: | query/string |
    response = client.send-workspace-symbol-request query
    expect-equals [
      "wsym-field $KIND-FIELD WsymDep $DEP-PATH:4:2-12",
      "wsym-named $KIND-CONSTRUCTOR WsymDep $DEP-PATH:6:2-13",
      "wsym-method $KIND-METHOD WsymDep $DEP-PATH:7:2-13",
      "wsym-static $KIND-FUNCTION WsymDep $DEP-PATH:8:9-20",
    ] (simplify client response)
  response = client.send-workspace-symbol-request "wsym static"
  expect-equals ["wsym-static $KIND-FUNCTION WsymDep $DEP-PATH:8:9-20"] (simplify client response)
  // Without name, all members of the container are returned.
  response = client.send-workspace-symbol-request "WsymDep."
  expect-equals 4 response.size
  expect-equals [] (client.send-workspace-symbol-request "WsymInterface.wsym")
  expect-equals [] (client.send-workspace-symbol-request "wsym-does-not-exist.wsym")

  // An empty query requests all symbols. The symbols of the workspace are
  // first, and private symbols are after public ones.
  check-all := : | symbols/List |
    expect-equals 256 symbols.size
    workspace-names := []
    symbols.size.repeat:
      symbol/Map := symbols[it]
      if (path-of client symbol).contains "/workspace-symbol/":
        // No symbol of the SDK is before a symbol of the workspace.
        expect-equals it workspace-names.size
        workspace-names.add symbol["name"]
    expect-equals 11 workspace-names.size
    expect-equals "main" workspace-names.first
    expect-equals "wsym-main-function" workspace-names[9]
    expect-equals "wsym-private_" workspace-names.last
  check-all.call (client.send-workspace-symbol-request "")
  check-all.call (client.send-workspace-symbol-request "  ")

  // A query that isn't a string is treated like an empty query.
  check-all.call (client.send-request "workspace/symbol" {"query": 5})
  check-all.call (client.send-request "workspace/symbol" {:})

  // Exact matches are before prefix matches, which are before word-start
  // matches, substring matches, and then subsequence matches.
  client.send-did-change --path=MAIN-PATH """
    wsorder: return 0
    wsorder-prefix: return 0
    in-wsorder: return 0
    w-s-o-r-d-e-r: return 0
    ws-x-order: return 0
    class WarmSunnyOrchard:
    main:
    """
  response = client.send-workspace-symbol-request "wsorder"
  names := response.map: it["name"]
  expect-equals ["wsorder", "wsorder-prefix", "w-s-o-r-d-e-r", "in-wsorder", "ws-x-order"] names

  // The symbols of the SDK can be in between, as a better match is more
  // important than the location of a symbol.
  response = client.send-workspace-symbol-request "wso"
  response = response.filter: (path-of client it).contains "/workspace-symbol/"
  names = response.map: it["name"]
  expect-equals [
    "wsorder",
    "wsorder-prefix",
    "w-s-o-r-d-e-r",
    "WarmSunnyOrchard",
    "in-wsorder",
    "ws-x-order",
    // Subsequence matches of the imported file.
    "wsym-method",
    "WSYM-CONSTANT",
  ] names

  // The symbols of the SDK are found too.
  response = client.send-workspace-symbol-request "ByteArray"
  expect-equals "ByteArray" response[0]["name"]
  expect-equals KIND-INTERFACE response[0]["kind"]
  expect ((path-of client response[0]).ends-with "/core/collections.toit")

  // 'ByteArray' is a word-start match for 'ba'. Only prefix matches are
  // better.
  response = client.send-workspace-symbol-request "ba"
  names = response.map: it["name"]
  byte-array-index := names.index-of "ByteArray"
  expect byte-array-index >= 0
  byte-array-index.repeat:
    expect ((WorkspaceSymbolFinder.score names[it] "ba") <= WorkspaceSymbolFinder.SCORE-WORD-START)
  expect (names.contains "rollback")
  expect (names.index-of "rollback") > byte-array-index

  // The number of results is limited.
  response = client.send-workspace-symbol-request "a"
  expect-equals 256 response.size

  test-pending-analysis client

/**
Tests that a request that arrives right after a change uses the positions
  of the new content.
*/
test-pending-analysis client/LspClient:
  // With a debounce delay, only the first change of a burst is analyzed
  // right away. The following ones are analyzed once the burst is over.
  client.configuration["analysisDebounceMs"] = 3_000
  client.send-did-change-configuration null

  client.always-wait-for-idle = false
  client.send-did-change --path=MAIN-PATH """
    wspending: return 0
    main:
    """
  client.send-did-change --path=MAIN-PATH """
    // A comment that moves the function.

    wspending: return 0
    wspending-new: return 0
    main:
    """
  response := client.send-request "workspace/symbol" {"query": "wspending"}
  expect-equals [
    "wspending $KIND-FUNCTION null $MAIN-PATH:2:0-9",
    "wspending-new $KIND-FUNCTION null $MAIN-PATH:3:0-13",
  ] (simplify client response)

  client.always-wait-for-idle = true
  client.configuration["analysisDebounceMs"] = 0
  client.send-did-change-configuration null
