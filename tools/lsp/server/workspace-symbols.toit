// Copyright (C) 2026 Toit contributors.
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

import .protocol.document as lsp
import .protocol.document-symbol as lsp
import .summary
import .utils show is-inside-dot-packages

/**
A symbol that matches a workspace-symbol query.
*/
class SymbolMatch_:
  name / string
  kind / int
  container / string?
  uri / string
  range / Range
  is-deprecated / bool

  constructor --.name --.kind --.container --.uri --.range --.is-deprecated:

/**
Finds symbols by name in the summaries of analyzed documents.

The finder only knows the documents that have been analyzed. These are the
  documents that were opened in the editor, and all the libraries they
  (transitively) import.
*/
class WorkspaceSymbolFinder:
  /** The maximum number of symbols that are returned for a query. */
  static MAX-RESULTS ::= 256

  static SCORE-EXACT ::= 0
  static SCORE-PREFIX ::= 1
  static SCORE-WORD-START ::= 2
  static SCORE-SUBSTRING ::= 3
  static SCORE-SUBSEQUENCE ::= 4
  static SCORE-NO-MATCH ::= -1

  /**
  Scores how well the $name matches the $query.

  Returns one of $SCORE-EXACT, $SCORE-PREFIX, $SCORE-WORD-START,
    $SCORE-SUBSTRING, $SCORE-SUBSEQUENCE, or $SCORE-NO-MATCH. Lower scores
    are better matches.

  The comparison ignores the case, and treats '_' and '-' as equal. The
    $query must already be normalized with $normalize.

  A name is a $SCORE-WORD-START match if the query consists of the first
    characters of consecutive words of the name. A word starts after a '-'
    or '_', and at an uppercase character that follows a lowercase one. For
    example, 'ba' is such a match for 'ByteArray' and for 'byte-array'.
  */
  static score name/string query/string -> int:
    // All matches contain the characters of the query in the same order.
    // Most names don't, and this check discards them without allocating.
    query-index := 0
    name.size.repeat:
      if query-index < query.size and (normalize-char_ (name.at --raw it)) == (query.at --raw query-index):
        query-index++
    if query-index != query.size: return SCORE-NO-MATCH

    normalized := normalize name
    if normalized == query: return SCORE-EXACT
    if normalized.starts-with query: return SCORE-PREFIX
    // Editors use the word starts to find 'ByteArray' with 'ba'. Such a match
    // is more likely to be what the user wants than a 'ba' inside a word,
    // like in 'rollback'.
    if (word-starts_ name).contains query: return SCORE-WORD-START
    if normalized.contains query: return SCORE-SUBSTRING
    return SCORE-SUBSEQUENCE

  /** Normalizes the given $name or query, so it can be compared. */
  static normalize name/string -> string:
    return name.to-ascii-lower.replace --all "_" "-"

  static normalize-char_ c/int -> int:
    if 'A' <= c <= 'Z': return c - 'A' + 'a'
    if c == '_': return '-'
    return c

  /**
  Returns the (lowercase) first characters of the words of the given $name.

  Only the case of ASCII characters is taken into account.
  */
  static word-starts_ name/string -> string:
    starts := ByteArray name.size
    count := 0
    previous := '-'
    name.size.repeat:
      c := name.at --raw it
      is-separator := c == '-' or c == '_'
      is-start := previous == '-' or previous == '_' or
          ('A' <= c <= 'Z' and 'a' <= previous <= 'z')
      // Non-ASCII characters are skipped. A single byte of them wouldn't
      // be a valid string.
      if is-start and not is-separator and c < 0x80:
        starts[count++] = normalize-char_ c
      previous = c
    return starts.to-string 0 count

  /**
  Whether the given $uri is inside the directory with the given
    $directory-uri.
  */
  static is-inside-directory --uri/string --directory-uri/string -> bool:
    if not uri.starts-with directory-uri: return false
    // Without checking for the separator, '/opt/sdk-old/lib' would be
    // inside '/opt/sdk'. On Windows, the separator is a percent-encoded
    // backslash.
    ["/", "%5c", "%5C"].do: | separator/string |
      if directory-uri.ends-with separator: return true
      if uri.matches separator --at=directory-uri.size: return true
    return false

  /**
  Finds the symbols that match the given $query.

  The $query is matched against the names of the symbols (see $score). If
    it contains a '.' or a space, like 'Foo.bar' or 'foo bar', then only the
    part after the last separator is matched against the name. The part
    before it must match the name of the container of the symbol. An empty
    query matches all symbols.

  The $summaries map goes from URI to the $Module of that URI.

  The $content-for block is called with a URI and must return the content
    of that document, or null if it isn't available. Symbols of documents
    without content are dropped, as their position can't be computed. The
    same is true for symbols that are outside of the content. That happens
    when the document changed after it was summarized.

  Returns a list of $lsp.SymbolInformation, with the best matches first. At
    most $MAX-RESULTS symbols are returned.

  Among equally good matches, the symbols of the workspace come before the
    ones of packages and of the SDK (documents below the $sdk-uri), and
    public symbols before private ones. Without this, the many symbols of the
    SDK could push the user's own symbols out of the limited result.

  Yields between documents, so that other tasks can run. As such, requests
    of the editor (like the cancelation of this search) aren't delayed for
    the duration of the search.
  */
  static find query/string --summaries/Map --sdk-uri/string?=null [content-for] -> List:
    query = query.trim
    container-query/string? := null
    // The slice operator '[..]' is the only name that contains a '.'.
    dot := (query.contains "..") ? -1 : (query.index-of --last ".")
    separator := max dot (query.index-of --last " ")
    if separator >= 0:
      // Only the last segment of the qualification can be checked, as the
      // container of a symbol is just a name.
      qualifiers := (query[..separator].replace --all "." " ").split " "
      qualifiers.filter --in-place: it != ""
      if not qualifiers.is-empty: container-query = normalize qualifiers.last
      query = query[separator + 1..]
    query = normalize query

    // Sorting all matches is too expensive: a short query matches thousands
    // of symbols, but only a few of them are returned. Instead, the matches
    // are grouped by the criteria that can be computed cheaply. Only the
    // groups that make it into the result are sorted.
    groups := {:}
    summaries.do: | uri/string module/Module? |
      if module:
        is-external := (sdk-uri and is-inside-directory --uri=uri --directory-uri=sdk-uri)
            or is-inside-dot-packages --uri=uri
        add-matches_ module
            --uri=uri
            --query=query
            --container-query=container-query
            --origin=(is-external ? 2 : 0)
            --to=groups
        yield

    sizes := {:}
    lines-cache := {:}
    result := []
    (groups.keys.sort).do: | key/int |
      group/List := groups[key]
      group.sort --in-place: | a/SymbolMatch_ b/SymbolMatch_ |
        comparison := a.name.size.compare-to b.name.size
        if comparison == 0: comparison = a.name.compare-to b.name
        if comparison == 0: comparison = a.uri.compare-to b.uri
        if comparison == 0: comparison = a.range.start.compare-to b.range.start
        comparison
      group.do: | match/SymbolMatch_ |
        if result.size >= MAX-RESULTS: return result
        lines/Lines? := lines-cache.get match.uri --init=:
          content/string? := content-for.call match.uri
          if content: sizes[match.uri] = content.size
          content ? Lines content : null
        // The content might have changed since the summary was computed.
        // Don't send positions that are outside of the document.
        range := match.range
        if lines and 0 <= range.start <= range.end <= sizes[match.uri]:
          result.add
              lsp.SymbolInformation
                  --name=match.name
                  --kind=match.kind
                  --deprecated=match.is-deprecated
                  --location=(lsp.Location --uri=match.uri --range=(range.to-lsp-range lines))
                  --container-name=match.container
    return result

  /**
  Adds the symbols of the $module that match to the groups of $to.

  The keys of the groups are integers. A lower key is a better match.
  */
  static add-matches_ module/Module -> none
      --uri/string
      --query/string
      --container-query/string?
      --origin/int
      --to/Map:
    add := : | name/string kind/int range/Range is-deprecated/bool container/string? |
      match-score := name == "" ? SCORE-NO-MATCH : score name query
      if match-score != SCORE-NO-MATCH and container-query:
        if not container or (score container container-query) == SCORE-NO-MATCH:
          match-score = SCORE-NO-MATCH
      if match-score != SCORE-NO-MATCH:
        distance := origin + (name.ends-with "_" ? 1 : 0)
        // Shorter names are closer to the query.
        key := ((match-score * 4) + distance) * 256 + (min name.size 255)
        group/List := to.get key --init=: []
        group.add
            SymbolMatch_
                --name=name
                --kind=kind
                --container=container
                --uri=uri
                --range=range
                --is-deprecated=is-deprecated

    add-method := : | method/Method container/string? |
      // Unnamed constructors don't have a name that could be searched for.
      is-unnamed-constructor := method.name == "constructor"
          and (method.kind == Method.CONSTRUCTOR-KIND or method.kind == Method.FACTORY-KIND)
      if not method.is-synthetic and not is-unnamed-constructor:
        add.call method.name method.lsp-symbol-kind method.range method.is-deprecated container

    module.classes.do: | klass/Class |
      add.call klass.name klass.lsp-symbol-kind klass.range klass.is-deprecated null
      // A class without name is the result of a syntax error. It can't be
      // shown as container, and an empty string isn't a valid name for one.
      container/string? := klass.name == "" ? null : klass.name
      klass.statics.do: add-method.call it container
      klass.constructors.do: add-method.call it container
      klass.factories.do: add-method.call it container
      klass.methods.do: add-method.call it container
      klass.fields.do: | field/Field |
        add.call field.name lsp.SymbolKind.FIELD field.range field.is-deprecated container
    module.functions.do: add-method.call it null
    module.globals.do: add-method.call it null
