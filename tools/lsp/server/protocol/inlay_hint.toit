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

class InlayHintParams extends MapWrapper:
  constructor json-map/Map: super json-map

  text-document -> TextDocumentIdentifier:
    return at_ "textDocument": TextDocumentIdentifier it

  /**
  The visible document range for which inlay hints should be computed.
  */
  range -> Range?:
    return lookup_ "range": Range.from-map it

/**
The kind of an $InlayHint.
*/
class InlayHintKind:
  /** An inlay hint that is for a type annotation. */
  static type ::= 1
  /** An inlay hint that is for a parameter. */
  static parameter ::= 2

/**
A hint that is shown inline with the code of a document.
*/
class InlayHint extends MapWrapper:
  constructor.from-map json-map/Map: super json-map

  /**
  Creates an inlay hint.

  Parameters:
  - $position: the position of this hint.
  - $label: the text that is shown.
  - $kind: an $InlayHintKind.
  - $padding-left: whether to render padding before the hint.
  - $padding-right: whether to render padding after the hint.
  - $text-edits: the $TextEdit objects that are applied when the hint is
    accepted. The edits must make the hint obsolete.
  */
  constructor
      --position /Position
      --label /string
      --kind /int? = null
      --padding-left /bool = false
      --padding-right /bool = false
      --text-edits /List? = null:
    map_["position"] = position.map_
    map_["label"] = label
    if kind: map_["kind"] = kind
    if text-edits: map_["textEdits"] = text-edits.map: | edit/TextEdit | edit.map_
    if padding-left: map_["paddingLeft"] = true
    if padding-right: map_["paddingRight"] = true

  position -> Position:
    return at_ "position": Position.from-map it

  label -> string:
    return at_ "label"

  kind -> int?:
    return lookup_ "kind"
