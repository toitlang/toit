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

import .protocol.code-action show CodeActionKind
import .summary
import .uri-path-translator as translator
import .utils

/**
Computes quick fixes for diagnostics.

Supported fixes:
- Importing a library that declares an unresolved identifier or type.
- Importing a library with the name of an unresolved prefix.
- Replacing deprecated operators (like '&&') with their replacement.
*/
class CodeActionProvider:
  static UNRESOLVED-PREFIXES_ ::= ["Unresolved identifier: '", "Unresolved type: '"]

  /**
  The deprecated operators.

  A map from the text in the range of the diagnostic to a list with the
    operator, its replacement, and the new text for the range.
  */
  static DEPRECATED-OPERATORS_ ::= {
    "!": ["!", "not", "not"],
    "&&": ["&&", "and", "and"],
    "||": ["||", "or", "or"],
    // The diagnostic of 'is!' only covers its last two characters.
    "s!": ["is!", "is not", "s not"],
  }

  /** The maximum number of libraries that are suggested for an identifier. */
  static MAX-IMPORT-SUGGESTIONS ::= 8

  /** The URI of the document for which fixes are computed. */
  uri_ / string
  content_ / string
  /** A map from URI to $Module (or null). */
  summaries_ / Map
  /**
  A lambda that computes how libraries can be imported from the document.

  It takes a list of URIs and returns a list with the import path for
    each of them. An entry is null if the library can't be imported.
  */
  import-paths-for_ / Lambda

  /** A cache from the URI of a library to its import path (or null). */
  import-paths_ / Map ::= {:}

  /**
  Creates a provider for the document with the given $uri and $content.

  The $summaries is a map from URI to $Module. It is used to find the
    libraries that declare an unresolved identifier.

  The $import-paths-for lambda is called with a list of URIs and must return
    a list with the import path for each of them (like `encoding.json`
    or `..foo`), or null if a library can't be imported.
  */
  constructor --uri/string --content/string --summaries/Map --import-paths-for/Lambda:
    uri_ = uri
    content_ = content
    summaries_ = summaries
    import-paths-for_ = import-paths-for

  /**
  Computes the fixes for the given $diagnostics.

  The $diagnostics are the JSON maps of the LSP diagnostics. Returns a list
    of JSON maps of LSP code actions.
  */
  compute diagnostics/List -> List/*<Map>*/:
    result := []
    diagnostics.do: | diagnostic |
      // The diagnostics come from the client and the document might have
      // changed since they were reported. A fix that fails must neither
      // prevent the other fixes, nor leave the request unanswered.
      catch:
        if diagnostic is Map: result.add-all (compute_ [diagnostic])
    return result

  /** Variant of $compute that doesn't guard against failures. */
  compute_ diagnostics/List -> List/*<Map>*/:
    result := []
    diagnostics.do: | diagnostic/Map |
      message := diagnostic.get "message"
      range := diagnostic.get "range"
      if message is string and is-valid-range_ range:
        result.add-all (import-actions_ diagnostic message)
        action := deprecated-operator-action_ diagnostic message range
        if action: result.add action
    return result

  /** Whether the $range, which comes from the client, is well-formed. */
  static is-valid-range_ range/any -> bool:
    if range is not Map: return false
    ["start", "end"].do: | key/string |
      position := range.get key
      if position is not Map: return false
      if (position.get "line") is not int or (position.get "character") is not int: return false
    return true

  deprecated-operator-action_ diagnostic/Map message/string range/Map -> Map?:
    if not message.contains "has been deprecated for": return null
    start := offset-for-position content_ --line=range["start"]["line"] --character=range["start"]["character"]
    end := offset-for-position content_ --line=range["end"]["line"] --character=range["end"]["character"]
    if start >= end: return null
    entry := DEPRECATED-OPERATORS_.get content_[start..end]
    if not entry: return null
    operator/string := entry[0]
    // The document might have changed since the diagnostic was reported, in
    // which case the range could cover a part of a different operator.
    // The range of 'is!' doesn't cover the whole operator.
    uncovered := operator.size - (end - start)
    if start < uncovered: return null
    uncovered.repeat:
      if (content_.at --raw start - uncovered + it) != (operator.at --raw it): return null
    if operator == "!" and end < content_.size and (content_.at --raw end) == '=': return null
    // In contrast to the old operators, the new ones are words and must be
    // separated from their operands: 'a&&b' becomes 'a and b'.
    new-text/string := entry[2]
    // The bytes around the range can be part of multi-byte characters.
    if uncovered == 0 and start > 0 and is-identifier-part_ (content_.at --raw start - 1):
      new-text = " $new-text"
    if end < content_.size and not is-space_ (content_.at --raw end): new-text = "$new-text "
    return action_
        --title="Replace '$operator' with '$entry[1]'"
        --diagnostic=diagnostic
        --is-preferred
        --edit=(edit_ range new-text)

  static is-space_ c/int -> bool:
    return c == ' ' or c == '\t' or c == '\n' or c == '\r'

  /**
  Whether the byte $c could be part of an identifier or literal.

  Operators like ')' don't need to be separated from a word that follows.
    Bytes of multi-byte characters are conservatively treated as part of an
    identifier.
  */
  static is-identifier-part_ c/int -> bool:
    return 'a' <= c <= 'z' or 'A' <= c <= 'Z' or '0' <= c <= '9' or c == '_' or c == '"' or c == '\'' or c >= 0x80

  import-actions_ diagnostic/Map message/string -> List:
    // An identifier that is qualified ('prefix.foo') is looked up in the
    // library of the prefix. Importing another library wouldn't help.
    if is-qualified_ diagnostic: return []
    name/string? := null
    UNRESOLVED-PREFIXES_.do: | prefix/string |
      if message.starts-with prefix and message.ends-with "'":
        name = message[prefix.size..message.size - 1]
    if not name or name == "": return []
    // The edit uses the name as it was written. The canonical name is only
    // used to find the declarations.
    canonical-name := canonical_ name

    imports := ImportScanner_ content_
    // The libraries that declare the identifier. A map from their URI to
    // whether they declare it themselves (and don't just re-export it).
    candidates := {:}
    summaries_.do: | module-uri/string module/Module? |
      if module and module-uri != uri_ and (declares_ module canonical-name):
        candidates[module-uri] = declares-directly_ module canonical-name
    // A map from the import path to its rank. See $sorted-paths_.
    ranks := {:}
    candidate-uris := candidates.keys
    paths := resolve-import-paths_ candidate-uris
    paths.size.repeat: | index/int |
      path/string? := paths[index]
      uri/string := candidate-uris[index]
      // Private identifiers are only visible to libraries of the same package.
      is-visible := not name.ends-with "_" or path and path.starts-with "."
      // A library that is already imported can only be used, if it is
      // imported with a 'show' clause.
      is-usable := path and (not imports.paths.contains (canonical-path_ path)
          or imports.shows.contains (canonical-path_ path))
      if is-visible and is-usable and not ranks.contains path:
        // A library that re-exports the identifier is the public entry point
        // of the library that declares it.
        ranks[path] = (rank_ uri) + (candidates[uri] ? 1 : 0)
    import-paths := sorted-paths_ ranks

    // A map from the import path to its rank.
    prefix-ranks := {:}
    if is-prefix_ diagnostic:
      // The identifier might be the prefix of a library that isn't imported
      // yet: 'json.encode' without 'import encoding.json'. The prefix of
      // a library is the last segment of its import path, which is the name
      // of its file.
      prefix-uris := summaries_.keys.filter: | module-uri/string |
        // The separator depends on the platform.
        module-path := (translator.to-path module-uri).replace --all "\\" "/"
        file-name := module-path[(module-path.index-of --last "/") + 1..].trim --right ".toit"
        summaries_[module-uri] and module-uri != uri_ and (canonical-path_ file-name) == (canonical-path_ name)
      paths = resolve-import-paths_ prefix-uris
      paths.size.repeat: | index/int |
        path/string? := paths[index]
        if path and (canonical-path_ (path.split ".").last) == (canonical-path_ name)
            and not imports.paths.contains (canonical-path_ path):
          prefix-ranks[path] = rank_ prefix-uris[index]
    prefix-paths := sorted-paths_ prefix-ranks

    if import-paths.size > MAX-IMPORT-SUGGESTIONS: import-paths = import-paths[..MAX-IMPORT-SUGGESTIONS]
    remaining := MAX-IMPORT-SUGGESTIONS - import-paths.size
    if prefix-paths.size > remaining: prefix-paths = prefix-paths[..remaining]
    is-preferred := import-paths.size + prefix-paths.size == 1

    result := import-paths.map: | path/string |
      edit/Map := ?
      show-position/Map? := imports.extensible-shows.get (canonical-path_ path)
      if show-position:
        // Add the name to the existing 'show' clause.
        edit = edit_ { "start": show-position, "end": show-position } " $name"
      else:
        edit = edit_ imports.insertion-range (imports.insertion-text "import $path show $name")
      action_
          --title="Import '$name' from '$path'"
          --diagnostic=diagnostic
          --is-preferred=is-preferred
          --edit=edit
    prefix-paths.do: | path/string |
      result.add
          action_
              --title="Import '$path'"
              --diagnostic=diagnostic
              --is-preferred=is-preferred
              --edit=(edit_ imports.insertion-range (imports.insertion-text "import $path"))
    return result

  /**
  Returns the rank of the library with the given $uri.

  Libraries with a lower rank are suggested first.
  */
  rank_ uri/string -> int:
    module/Module? := summaries_.get uri
    // Deprecated libraries are only suggested after all other libraries.
    // Reading the summary of a library can fail. See $declares_.
    catch: return (module and module.is-deprecated) ? 2 : 0
    return 0

  /**
  Returns the import paths of the given $ranks sorted by relevance.

  The $ranks map from import path to rank. Libraries with a lower rank
    come first. Among these, local libraries come first; the closest ones
    at the top.
  */
  static sorted-paths_ ranks/Map -> List:
    return ranks.keys.sort: | a/string b/string |
      (ranks[a] / 2).compare-to (ranks[b] / 2) --if-equal=:
        (distance_ a).compare-to (distance_ b) --if-equal=:
          ranks[a].compare-to ranks[b] --if-equal=: a.compare-to b

  /**
  Returns how far away the library with the given import $path is.

  Local libraries are closer the fewer directories one has to go up. The
    libraries of the SDK are the furthest away.
  */
  static distance_ path/string -> int:
    if not path.starts-with ".": return int.MAX
    dots := 0
    while dots < path.size and path[dots] == '.': dots++
    return dots

  /**
  Whether the identifier of the given $diagnostic follows a '.', as in
    'prefix.foo'.
  */
  is-qualified_ diagnostic/Map -> bool:
    start := diagnostic["range"]["start"]
    offset := offset-for-position content_ --line=start["line"] --character=start["character"]
    // The offset can be in the middle of a multi-byte character if the
    // range is stale.
    if offset == 0 or (content_.at --raw offset - 1) != '.': return false
    // The '..' of a slice ('list[..foo]') doesn't qualify the identifier.
    return offset == 1 or (content_.at --raw offset - 2) != '.'

  /**
  Whether the identifier of the given $diagnostic is followed by a '.', as
    in 'prefix.foo'.
  */
  is-prefix_ diagnostic/Map -> bool:
    end := diagnostic["range"]["end"]
    offset := offset-for-position content_ --line=end["line"] --character=end["character"]
    if offset >= content_.size or (content_.at --raw offset) != '.': return false
    // The '..' of a slice ('list[foo..]') doesn't make the identifier a prefix.
    return offset + 1 >= content_.size or (content_.at --raw offset + 1) != '.'

  /**
  Whether the $module declares or exports a toplevel element with the given $name.

  Follows the 'export *' clauses of the module. The $visited set contains
    the URIs of the modules that have already been searched.
  */
  declares_ module/Module name/string --visited/Set={} -> bool:
    if visited.contains module.uri: return false
    visited.add module.uri
    // Reading the summary of a library can fail. For example, if the library
    // has an 'export *' and an import that can't be resolved. Such a library
    // must not prevent the suggestion of the other libraries.
    catch:
      if declares-directly_ module name: return true
      module.exported-modules.do: | exported-uri/string |
        exported/Module? := summaries_.get exported-uri
        if exported and (declares_ exported name --visited=visited): return true
    return false

  /**
  Whether the $module itself declares or explicitly exports a toplevel
    element with the given $name.
  */
  static declares-directly_ module/Module name/string -> bool:
    module.classes.do: | klass/Class | if (canonical_ klass.name) == name: return true
    module.functions.do: | method/Method | if (canonical_ method.name) == name: return true
    module.globals.do: | method/Method | if (canonical_ method.name) == name: return true
    module.exports.do: | exported/Export | if (canonical_ exported.name) == name: return true
    return false

  /**
  The segments of an import path can be written with '_' or '-'.

  The canonical path is only used to compare paths.
  */
  static canonical-path_ path/string -> string:
    return path.replace --all "_" "-"

  /** Identifiers can be written with '_' or '-'. */
  static canonical_ name/string -> string:
    if name.size <= 1: return name
    // A trailing '_' marks a private identifier, and isn't interchangeable.
    return (name[..name.size - 1].replace --all "_" "-") + name[name.size - 1..]

  /**
  Returns the import paths for the given $uris.

  Only asks for the paths that aren't known yet.
  */
  resolve-import-paths_ uris/List -> List:
    unknown := uris.filter: not import-paths_.contains it
    if not unknown.is-empty:
      paths/List := import-paths-for_.call unknown
      unknown.size.repeat: import-paths_[unknown[it]] = it < paths.size ? paths[it] : null
    return uris.map: import-paths_[it]

  edit_ range/Map new-text/string -> Map:
    return {
      "changes": {
        uri_: [{ "range": range, "newText": new-text }],
      },
    }

  static action_ --title/string --diagnostic/Map --is-preferred/bool --edit/Map -> Map:
    result := {
      "title": title,
      "kind": CodeActionKind.quick-fix,
      "diagnostics": [diagnostic],
      "edit": edit,
    }
    if is-preferred: result["isPreferred"] = true
    return result

/**
Finds the imports of a document, and the place where a new import should
  be inserted.

This is a line-based approximation of the parser. It is good enough for
  documents that are formatted the usual way, and works for documents that
  can't be parsed.
*/
class ImportScanner_:
  lines / List
  /** The canonical paths that the document imports. */
  paths / Set ::= {}
  /** The canonical paths that are imported with a 'show' clause. */
  shows / Set ::= {}
  /**
  The imports with a 'show' clause to which an identifier can be appended.

  A map from the canonical import path to the position at which the
    identifier must be inserted.
  */
  extensible-shows / Map ::= {:}
  /** The (empty) range at which a new import is inserted. */
  insertion-range / Map := {:}
  /** The text that must be inserted before a new import. */
  insertion-prefix / string := ""
  /** The text that must be inserted after a new import. */
  insertion-suffix / string := ""
  /** The line terminator of the document. */
  newline / string

  constructor content/string:
    lines = content.split "\n"
    newline = (lines.size > 1 and lines[0].ends-with "\r") ? "\r\n" : "\n"
    // The line after the last import, including its continuation lines.
    after-imports := -1
    // The first line that is neither a comment nor empty.
    first-code := -1
    // The first line of the multi-line comment we are in. -1 if we aren't
    // in a comment.
    comment-start := -1
    // A map from the lines of multi-line comments to the first line of
    // their comment.
    comment-starts := {:}
    in-string := false
    in-import := false
    last-import-path/string? := null
    // A shebang must stay on the first line.
    has-shebang := content.starts-with "#!"
    lines.size.repeat: | index/int |
      line/string := lines[index]
      trimmed := line.trim
      if comment-start >= 0:
        comment-starts[index] = comment-start
        if trimmed.contains "*/": comment-start = -1
      else if in-string:
        // The lines of a multi-line string aren't code, even if they look
        // like imports.
        if has-unbalanced-string_ line: in-string = false
      else if index == 0 and has-shebang:
        // Neither code nor a comment.
      else if line.starts-with "import ":
        in-import = true
        after-imports = index + 1
        last-import-path = add-import_ trimmed index
      else if in-import and trimmed != "" and (line.starts-with " " or line.starts-with "\t"):
        // An import that spans multiple lines: 'import foo\n    show bar'.
        after-imports = index + 1
        if last-import-path:
          // Only single-line imports are extended.
          extensible-shows.remove last-import-path
          if trimmed.starts-with "show " and not trimmed.contains "*": shows.add last-import-path
      else:
        if trimmed != "": in-import = false
        if trimmed.starts-with "/*":
          if not (trimmed[2..].contains "*/"):
            comment-start = index
            comment-starts[index] = index
        else if trimmed != "" and not trimmed.starts-with "//":
          if first-code == -1: first-code = index
          if has-unbalanced-string_ line: in-string = true

    first-line := has-shebang ? 1 : 0
    insertion-line/int := ?
    if after-imports >= 0:
      insertion-line = after-imports
    else:
      // The first import of a document is separated from the code that follows.
      insertion-suffix = newline
      if first-code == -1:
        // There is no code. Insert after everything else.
        insertion-line = lines.size
      else:
        insertion-line = first-code
        // Comments directly above a declaration are its documentation. The
        // license header is separated by an empty line.
        while insertion-line > first-line:
          previous := insertion-line - 1
          start/int? := comment-starts.get previous
          if start:
            // Multi-line comments can contain empty lines.
            insertion-line = max start first-line
          else if lines[previous].trim != "":
            insertion-line--
          else:
            break
    if insertion-line >= lines.size:
      // The last line doesn't end with a newline.
      insertion-line = lines.size - 1
      last/string := lines[insertion-line]
      position := { "line": insertion-line, "character": utf-16-size last 0 last.size }
      insertion-range = { "start": position, "end": position }
      if last != "": insertion-prefix = newline
      // Don't add empty lines at the end of the document.
      if first-code == -1: insertion-suffix = ""
    else:
      position := { "line": insertion-line, "character": 0 }
      insertion-range = { "start": position, "end": position }

  /** Returns the text that inserts the given $import-clause at the $insertion-range. */
  insertion-text import-clause/string -> string:
    return "$insertion-prefix$import-clause$newline$insertion-suffix"

  /**
  Whether the given $line has an odd number of multi-line string
    delimiters. Such a line starts or ends a multi-line string.
  */
  static has-unbalanced-string_ line/string -> bool:
    return (line.split "\"\"\"").size % 2 == 0

  /**
  Records the import of the given $line.

  Returns the canonical path of the import, or null if the line couldn't
    be understood.
  */
  add-import_ line/string index/int -> string?:
    // Drop comments at the end of the line.
    comment := line.index-of "//"
    if comment >= 0: line = line[..comment]
    parts := (line.split " ").filter: it != ""
    if parts.size < 2: return null
    path := CodeActionProvider.canonical-path_ parts[1]
    paths.add path
    // 'import foo show a b' can be extended, but 'import foo show *' already
    // shows everything.
    if parts.size > 3 and parts[2] == "show" and not parts.contains "*":
      shows.add path
      // A '/*' comment could be anywhere in the clause. Such an import isn't
      // extended. Instead, the library is imported a second time.
      if not line.contains "/*":
        // The identifier is inserted in front of a trailing comment.
        line = line.trim --right
        extensible-shows[path] = { "line": index, "character": utf-16-size line 0 line.size }
    return path
