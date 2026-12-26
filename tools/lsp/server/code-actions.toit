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
- Replacing deprecated operators (like '&&') with their replacement.
*/
class CodeActionProvider:
  static UNRESOLVED-PREFIXES_ ::= ["Unresolved identifier: '", "Unresolved type: '"]

  /** A map from the deprecated operators to their replacements. */
  static DEPRECATED-OPERATORS_ ::= {
    "!": "not ",
    "&&": "and",
    "||": "or",
  }

  /** The maximum number of libraries that are suggested for an identifier. */
  static MAX-IMPORT-SUGGESTIONS ::= 8

  /** The URI of the document for which fixes are computed. */
  uri_ / string
  content_ / string
  /** A map from URI to $Module (or null). */
  summaries_ / Map
  /** The path of the document. */
  path_ / string
  /** The path of the 'lib' directory of the SDK. Ends with a '/'. */
  sdk-lib-path_ / string
  /** The path of the directory that contains all local sources. Ends with a '/'. */
  project-path_ / string?

  /**
  Creates a provider for the document with the given $uri and $content.

  The $summaries is a map from URI to $Module. It is used to find the
    libraries that declare an unresolved identifier. Only libraries in the
    SDK (below $sdk-lib-path), and local libraries (below $project-path) are
    suggested.
  */
  constructor --uri/string --content/string --summaries/Map --sdk-lib-path/string --project-path/string?:
    uri_ = uri
    content_ = content
    summaries_ = summaries
    path_ = normalized-path_ (translator.to-path uri)
    sdk-lib-path_ = directory-path_ sdk-lib-path
    project-path_ = project-path ? directory-path_ project-path : null

  /** Uses '/' as separator, independent of the platform. */
  static normalized-path_ path/string -> string:
    return path.replace --all "\\" "/"

  static directory-path_ path/string -> string:
    path = normalized-path_ path
    return path.ends-with "/" ? path : "$path/"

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
      if message is string and range is Map:
        result.add-all (import-actions_ diagnostic message)
        action := deprecated-operator-action_ diagnostic message range
        if action: result.add action
    return result

  deprecated-operator-action_ diagnostic/Map message/string range/Map -> Map?:
    if not message.contains "has been deprecated for": return null
    start := offset-for-position content_ --line=range["start"]["line"] --character=range["start"]["character"]
    end := offset-for-position content_ --line=range["end"]["line"] --character=range["end"]["character"]
    if start >= end: return null
    operator := content_[start..end]
    replacement := DEPRECATED-OPERATORS_.get operator
    if not replacement: return null
    return action_
        --title="Replace '$operator' with '$replacement.trim'"
        --diagnostic=diagnostic
        --is-preferred
        --edit=(edit_ range replacement)

  import-actions_ diagnostic/Map message/string -> List:
    // An identifier that is qualified ('prefix.foo') is looked up in the
    // library of the prefix. Importing another library wouldn't help.
    if is-qualified_ diagnostic: return []
    name/string? := null
    UNRESOLVED-PREFIXES_.do: | prefix/string |
      if message.starts-with prefix and message.ends-with "'":
        name = message[prefix.size..message.size - 1]
    if not name or name == "": return []
    name = canonical_ name

    current-imports := existing-imports_
    import-paths := []
    summaries_.do: | module-uri/string module/Module? |
      if module and module-uri != uri_ and (declares_ module name):
        path := import-path-for_ module-uri
        // Private identifiers are only visible to libraries of the same package.
        is-visible := not name.ends-with "_" or path and path.starts-with "."
        if path and is-visible and not current-imports.contains path: import-paths.add path

    // Suggest local libraries first; the closest ones at the top.
    import-paths.sort --in-place: | a/string b/string |
      a-distance := distance_ a
      b-distance := distance_ b
      a-distance.compare-to b-distance --if-equal=: a.compare-to b
    if import-paths.size > MAX-IMPORT-SUGGESTIONS: import-paths = import-paths[..MAX-IMPORT-SUGGESTIONS]

    insertion-line := import-insertion-line_
    // The first import of a document is separated from the code that follows.
    separator := current-imports.is-empty ? "\n" : ""
    return import-paths.map: | path/string |
      position := { "line": insertion-line, "character": 0 }
      action_
          --title="Import '$name' from '$path'"
          --diagnostic=diagnostic
          --is-preferred=(import-paths.size == 1)
          --edit=(edit_ { "start": position, "end": position } "import $path show $name\n$separator")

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

  /** Identifiers can be written with '_' or '-'. */
  static canonical_ name/string -> string:
    if name.size <= 1: return name
    // A trailing '_' marks a private identifier, and isn't interchangeable.
    return (name[..name.size - 1].replace --all "_" "-") + name[name.size - 1..]

  /**
  Computes the path with which the library at the given $module-uri can be
    imported from the current document.

  Returns null if the library can't be imported, or isn't supported.
  */
  import-path-for_ module-uri/string -> string?:
    module-path := normalized-path_ (translator.to-path module-uri)
    if not module-path.ends-with ".toit": return null
    if module-path.starts-with sdk-lib-path_:
      segments := segments_ module-path[sdk-lib-path_.size..]
      if not segments: return null
      // The core library is imported implicitly.
      if segments[0] == "core": return null
      return segments.join "."

    if not project-path_ or not module-path.starts-with project-path_ or not path_.starts-with project-path_:
      return null
    relative := module-path[project-path_.size..]
    // Libraries of packages have to be imported through their package prefix.
    if relative.starts-with ".packages/" or relative.contains "/.packages/": return null
    module-parts := relative.split "/"
    current-parts := path_[project-path_.size..].split "/"
    // Drop the file name of the current document.
    current-parts = current-parts[..current-parts.size - 1]
    common := 0
    while common < current-parts.size and common < module-parts.size - 1
        and current-parts[common] == module-parts[common]:
      common++
    segments := segments_ (module-parts[common..].join "/") --no-shorten
    if not segments: return null
    // One dot for the current directory, and one for each directory up.
    dots := "." * (1 + current-parts.size - common)
    return "$dots$(segments.join ".")"

  /**
  Converts the relative path of a library into the segments of an import.

  Returns null if the path can't be used in an import.
  */
  static segments_ relative-path/string --shorten/bool=true -> List?:
    parts := relative-path[..relative-path.size - ".toit".size].split "/"
    segments := parts.map: | part/string |
      if not is-identifier_ part: return null
      part.replace --all "_" "-"
    // A library 'foo/foo.toit' can be imported as 'foo'.
    if shorten and segments.size >= 2 and segments[segments.size - 1] == segments[segments.size - 2]:
      segments = segments[..segments.size - 1]
    return segments

  static is-identifier_ str/string -> bool:
    if str == "": return false
    str.do: | c/int? |
      if not c: return false
      is-letter := 'a' <= c <= 'z' or 'A' <= c <= 'Z'
      is-digit := '0' <= c <= '9'
      if not (is-letter or is-digit or c == '_' or c == '-'): return false
    first := str[0]
    return not ('0' <= first <= '9') and first != '-'

  /** Returns the set of paths that the document already imports. */
  existing-imports_ -> Set:
    result := {}
    (content_.split "\n").do: | line/string |
      if line.starts-with "import ":
        parts := (line.trim.split " ").filter: it != ""
        if parts.size >= 2: result.add parts[1]
    return result

  /**
  Returns the line at which a new import should be inserted.

  This is the line after the last import. If there is none, it's the first
    line after the comments at the top of the document.
  */
  import-insertion-line_ -> int:
    lines := content_.split "\n"
    last-import := -1
    lines.size.repeat: if lines[it].starts-with "import ": last-import = it
    if last-import >= 0: return last-import + 1
    index := 0
    in-comment := false
    while index < lines.size:
      line/string := lines[index].trim
      if in-comment:
        if line.contains "*/": in-comment = false
      else if line.starts-with "/*":
        // A comment that is followed by a declaration is its documentation.
        if not line.contains "*/": in-comment = true
      else if line != "" and not line.starts-with "//":
        break
      index++
    if index >= lines.size: return 0
    // Toitdoc comments belong to the declaration that follows them.
    while index > 0 and lines[index - 1].trim != "" and not lines[index - 1].starts-with "//": index--
    return index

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
