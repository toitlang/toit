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

import ..rpc
import .document

class ReferenceContext extends MapWrapper:
  constructor json-map/Map: super json-map

  /**
  Whether the declaration of the symbol should be included in the result.
  */
  include-declaration -> bool:
    return (lookup_ "includeDeclaration") == true

class ReferenceParams extends TextDocumentPositionParams:
  constructor json-map/Map: super json-map

  context -> ReferenceContext?:
    return lookup_ "context": ReferenceContext it

/**
The kind of a $DocumentHighlight.
*/
class DocumentHighlightKind:
  /** A textual occurrence. */
  static text ::= 1
  /** Read-access of a symbol, like reading a variable. */
  static read ::= 2
  /** Write-access of a symbol, like writing to a variable. */
  static write ::= 3

/**
A range inside a text document which deserves special attention.

Usually a document highlight is visualized by changing the background color
  of its range.
*/
class DocumentHighlight extends MapWrapper:
  constructor.from-map json-map/Map: super json-map

  constructor --range/Range --kind/int?=null:
    map_["range"] = range.map_
    if kind: map_["kind"] = kind

  range -> Range:
    return at_ "range": Range.from-map it

  kind -> int?:
    return lookup_ "kind"
