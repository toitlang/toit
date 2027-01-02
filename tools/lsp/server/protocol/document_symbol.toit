// Copyright (C) 2019 Toitware ApS.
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

import ..rpc
import .document

/**
Parameters for the document-symbol request.
*/
class DocumentSymbolParams extends MapWrapper:
  constructor json-map/Map: super json-map

  text-document -> TextDocumentIdentifier:
    return at_ "textDocument": TextDocumentIdentifier it

class SymbolKind:
  static FILE ::= 1
  static MODULE ::= 2
  static NAMESPACE ::= 3
  static PACKAGE ::= 4
  static CLASS ::= 5
  static METHOD ::= 6
  static PROPERTY ::= 7
  static FIELD ::= 8
  static CONSTRUCTOR ::= 9
  static ENUM ::= 10
  static INTERFACE ::= 11
  static FUNCTION ::= 12
  static VARIABLE ::= 13
  static CONSTANT ::= 14
  static STRING ::= 15
  static NUMBER ::= 16
  static BOOLEAN ::= 17
  static ARRAY ::= 18
  static OBJECT ::= 19
  static KEY ::= 20
  static NULL ::= 21
  static ENUM-MEMBER ::= 22
  static STRUCT ::= 23
  static EVENT ::= 24
  static OPERATOR ::= 25
  static TYPE-PARAMETER ::= 26

/**
Parameters for the workspace-symbol request.
*/
class WorkspaceSymbolParams extends MapWrapper:
  constructor json-map/Map: super json-map

  /**
  A query string to filter symbols by.

  Clients may send an empty string to request all symbols.
  */
  query -> string:
    // The value comes from the client and isn't validated. Treat anything
    // that isn't a string like a missing query.
    value := lookup_ "query"
    return value is string ? value : ""

/**
Information about programming constructs like variables, classes, interfaces etc.

In contrast to $DocumentSymbol, the symbols are not hierarchical, and can
  be in any document.
*/
class SymbolInformation extends MapWrapper:
  /** The tag that marks a symbol as deprecated. */
  static TAG-DEPRECATED ::= 1

  constructor.from-map json-map/Map: super json-map

  /**
  Creates a symbol-information object.

  Parameters:
  - $name: the name of the symbol.
  - $kind: the kind of the symbol.
  - $deprecated: whether the symbol is deprecated.
  - $location: the location of the symbol.
  - $container-name: optional, the name of the symbol that contains this
    symbol. For example, the class of a method.
  */
  constructor
      --name / string
      --kind / int  // A SymbolKind
      --deprecated / bool = false
      --location / Location
      --container-name / string? = null:
    map_["name"] = name
    map_["kind"] = kind
    if deprecated:
      map_["tags"] = [TAG-DEPRECATED]
      // Clients that don't support tags use the older property.
      map_["deprecated"] = true
    // Store the map, so that the $location getter also works for objects
    // that weren't received as JSON.
    map_["location"] = location.map_
    if container-name: map_["containerName"] = container-name

  name -> string:
    return at_ "name"

  kind -> int:
    return at_ "kind"

  location -> Location:
    return at_ "location": Location.from-map it

  container-name -> string?:
    return lookup_ "containerName"

/**
Programming constructs like variables, classes, interfaces etc. that appear in a document.

Document symbols can be hierarchical and they have two ranges:
  * one that encloses its definition, and
  * one that points to its most interesting range, like the range of an identifier.
 */
class DocumentSymbol extends MapWrapper:
  /**
  Creates a document-symbol object.

  Parameters:
  - $name: the name of the symbol. Must not be empty or consist of only whitespace.
  - $detail: more information for that symbol. For example, the signature of a method.
  - $kind: the kind of the symbol.
  - $deprecated: optional, whether the symbol is deprecated.
  - $range: the range enclosing this symbol, excluding whitespaces, but including comments. The
            range should allow the client to highlight the "active" symbol.
  - $selection_range: the range to select when the user picks the symbol.
  - $children: optional, a list of children.
  */
  constructor
      --name / string
      --detail / string? = null
      --kind / int  // A SymbolKind
      --deprecated / bool? = null
      --range / Range
      --selection-range / Range
      --children / List? = null:
    map_["name"]   = name
    map_["kind"]   = kind
    map_["detail"] = detail
    if deprecated != null: map_["deprecated"] = deprecated
    map_["range"] = range
    map_["selectionRange"] = selection-range
    if children != null: map_["children"] = children


