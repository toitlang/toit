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

import .document
import ..rpc

/**
How a completion was triggered.
*/
interface CompletionTriggerKind:
  /**
  Completion was triggered by typing an identifier (24x7 code
    complete), manual invocation (e.g Ctrl+Space) or via API.
  */
  static invoked ::= 1

  /**
  Completion was triggered by a trigger character specified by
    the `triggerCharacters` properties of the `CompletionRegistrationOptions`.
  */
  static trigger-character ::= 2

  /**
  Completion was re-triggered as the current completion list is incomplete.
  */
  static trigger-for-incomplete-completions ::= 3


/**
Contains additional information about the context in which a completion request is triggered.
*/
class CompletionContext extends MapWrapper:
  constructor json-map/Map: super json-map

  /**
  How the completion was triggered.
   */
  trigger-kind -> int:  // A CompletionTriggerKind
    return at_ "trigger_kind"

  /**
  The trigger character (a single character) that has trigger code complete.
    Is undefined if `triggerKind !== CompletionTriggerKind.TriggerCharacter`
  */
  trigger-character -> string?:
    return lookup_ "triggerCharacter"

class CompletionParams extends TextDocumentPositionParams:
  constructor json-map/Map: super json-map

  /**
  The completion context. This is only available if the client specifies
    to send this using `ClientCapabilities.textDocument.completion.contextSupport === true`
  */
  context -> CompletionContext?:
    return lookup_ "context": CompletionContext it

class CompletionItem extends MapWrapper:
  /**
  Creates a completion item.
  If $kind is equal to -1, indicates that no kind was provided.
  */
  constructor
      --label /string
      --kind  /int:
    map_["label"] = label
    if kind != -1: map_["kind"] = kind

  constructor.from-map json-map/Map: super json-map

  set-text-edit edit/TextEdit: map_["textEdit"] = edit
  label -> string: return at_ "label"

  /**
  The data that is preserved between a completion request and a
    'completionItem/resolve' request.
  */
  data -> CompletionItemData?:
    return lookup_ "data": CompletionItemData.from-json it

  data= value/CompletionItemData -> none:
    map_["data"] = value.to-json

  /**
  A human-readable string with additional information about this item, like
    type or symbol information.
  */
  detail -> string?:
    return lookup_ "detail"

  detail= value/string -> none:
    map_["detail"] = value

  /** Sets the documentation of this item. The $markdown is in markdown format. */
  set-documentation --markdown/string -> none:
    map_["documentation"] = {
      "kind": "markdown",
      "value": markdown,
    }

/**
The location of the declaration a $CompletionItem refers to.

The server uses this information to provide the signature and the
  documentation of the item when the client resolves it.

Completion lists are big, and every item carries its data. The data is
  thus kept small: it is sent as a list of 4 integers, and the file of the
  declaration is only an index into a table that the server keeps for the
  response the item is part of.
*/
class CompletionItemData:
  /** The id of the completion response the item is part of. */
  response-id / int
  /** The index of the file of the declaration in the table of the response. */
  path-index / int
  /** The offset of the start of the declaration in its file. */
  start / int
  /** The offset of the end of the declaration in its file. */
  end / int

  constructor --.response-id --.path-index --.start --.end:

  /**
  Parses the given $json data.

  The data comes back from the client and can't be trusted. Returns null if
    it isn't data that was created with $to-json.
  */
  static from-json json/any -> CompletionItemData?:
    if json is not List or json.size != 4: return null
    json.do: if it is not int or it < 0: return null
    return CompletionItemData
        --response-id=json[0]
        --path-index=json[1]
        --start=json[2]
        --end=json[3]

  to-json -> List: return [response-id, path-index, start, end]

/**
A collection of $CompletionItem elements.
*/
class CompletionList extends MapWrapper:
  /**
  Creates a completion-list.

  If $is-incomplete is true, indicates that the completion list is not complete.
  */
  constructor
      --items         /List  // of CompletionItem
      --is-incomplete /bool = false
      --item-defaults /CompletionItemDefaults?:
    map_["items"] = items
    if is-incomplete: map_["isIncomplete"] = is-incomplete
    if item-defaults: map_["itemDefaults"] = item-defaults

/**
Properties that are shared among many completion items, and are
the default if not overridden by the individual completion items.
*/
class CompletionItemDefaults extends MapWrapper:
  /**
  Creates a new instance.

  The $edit-range specifies the range of the document that should be replaced by
    the completion item. It's the "prefix" of the completion items.
  */
  constructor
      --edit-range /Range?:
    if edit-range: map_["editRange"] = edit-range
