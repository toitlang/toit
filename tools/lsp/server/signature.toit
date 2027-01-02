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

import .summary

/**
Renders the declarations of summary elements as Toit source.

The rendered text only contains the declaration, not the body. It is
  used to show the user how an element was declared.
*/
class SignatureRenderer:
  /**
  The names of the classes, interfaces, and mixins that are used as super
    when none is given explicitly.
  */
  static IMPLICIT-SUPERS ::= {"Object", "Interface_", "Mixin_", "__Monitor__"}

  /** The longest default value that is shown verbatim. */
  static MAX-DEFAULT-VALUE-SIZE ::= 40

  /**
  A lambda that takes a $ToplevelRef and returns the corresponding
    $ToplevelElement, or null if the element can't be found.
  */
  resolve_ / Lambda

  constructor .resolve_:

  /**
  Renders the declaration of the given $element.

  The $element must be a $Class, $Method, or $Field.
  If the $element is a member of a class, then the $holder must be the class
    that contains it.
  */
  render element/any --holder/Class?=null -> string:
    if element is Class: return render-class element
    line/string := ?
    if element is Field:
      line = render-field element
    else:
      line = render-method (element as Method) --holder=holder
    if not holder: return line
    return "$(render-class-header_ holder):\n  $line"

  /**
  Renders the declaration of the given $klass.

  For example: `abstract class A extends B implements I`.
  */
  render-class klass/Class -> string:
    result := render-class-header_ klass
    clauses := []
    if klass.superclass:
      name := name-of_ klass.superclass
      if name and not IMPLICIT-SUPERS.contains name: clauses.add "extends $name"
    if not klass.is-interface:
      mixins := direct-refs_ klass klass.mixins: | other/Class | other.mixins
      mixin-names := names-of_ mixins
      if not mixin-names.is-empty: clauses.add "with $(mixin-names.join " ")"
    interfaces := direct-refs_ klass klass.interfaces: | other/Class | other.interfaces
    interface-names := (names-of_ interfaces).filter: not IMPLICIT-SUPERS.contains it
    if not interface-names.is-empty: clauses.add "implements $(interface-names.join " ")"
    clauses.do: result = "$result $it"
    return result

  /**
  Filters the given $refs of the $klass, so that only the ones that were
    declared on the class itself remain.

  The summary contains all interfaces a class implements, including the
    ones that are inherited from the superclass, from mixins, or from other
    interfaces. This method removes the inherited ones.

  The $refs-of block is called with a $Class and must return the same kind
    of refs for that class.
  */
  direct-refs_ klass/Class refs/List [refs-of] -> List:
    inherited := {}
    sources := []
    if klass.superclass:
      sources.add klass.superclass
      // The super of an interface is also listed as one of its interfaces.
      inherited.add (ref-key_ klass.superclass)
    sources.add-all klass.mixins
    sources.add-all refs
    sources.do: | source/ToplevelRef |
      element := resolve_.call source
      // Interfaces list themselves as one of their interfaces.
      if element is Class and element != klass:
        (refs-of.call element).do: | ref/ToplevelRef |
          if not is-same-ref_ ref source: inherited.add (ref-key_ ref)
    return refs.filter: | ref/ToplevelRef |
      // Interfaces list themselves as one of their interfaces.
      is-self := (resolve_.call ref) == klass
      not is-self and not inherited.contains (ref-key_ ref)

  static ref-key_ ref/ToplevelRef -> string:
    return "$ref.id:$ref.module-uri"

  static is-same-ref_ a/ToplevelRef b/ToplevelRef -> bool:
    return a.id == b.id and a.module-uri == b.module-uri

  render-class-header_ klass/Class -> string:
    prefix := klass.is-abstract and klass.is-class ? "abstract " : ""
    return "$prefix$klass.kind $(safe-name_ klass.name)"

  /**
  Renders the declaration of the given $field.

  For example: `name/string := ...`.
  */
  render-field field/Field -> string:
    result := safe-name_ field.name
    type := type-string field.type
    if type: result = "$result/$type"
    return "$result $(field.is-final ? "::=" : ":=") ..."

  /**
  Renders the declaration of the given $method.

  For example: `foo x/int --flag/bool=false [block] -> string`.

  If the $method is a member of a class, then the $holder must be the class
    that contains it.

  If $parameter-ranges is given, it is filled with the ranges of the
    parameters in the returned string. For each parameter (in the order
    of $source-ordered-parameters) it receives a list with the offset where
    the parameter starts, and the offset where it ends (exclusive).
  */
  render-method method/Method --holder/Class?=null --parameter-ranges/List?=null -> string:
    is-static := holder != null
        and (method.kind == Method.GLOBAL-FUN-KIND or method.kind == Method.GLOBAL-KIND)
    static-prefix := is-static ? "static " : ""
    if method.kind == Method.GLOBAL-KIND:
      result := safe-name_ method.name
      type := type-string method.return-type
      if type: result = "$result/$type"
      return "$static-prefix$result"

    name := safe-name_ method.name
    is-constructor := method.kind == Method.CONSTRUCTOR-KIND or method.kind == Method.FACTORY-KIND
    if is-constructor and name != "constructor": name = "constructor.$name"

    prefix := static-prefix
    // The methods of interfaces are implicitly abstract.
    if method.is-abstract and not (holder and holder.is-interface): prefix = "abstract "

    result := "$prefix$name"
    (source-ordered-parameters method).do: | parameter/Parameter |
      rendered := render-parameter parameter
      if parameter-ranges: parameter-ranges.add [result.size + 1, result.size + 1 + rendered.size]
      result = "$result $rendered"
    // Setters never return a value.
    is-setter := name.ends-with "=" and not name.starts-with "operator "
    if not is-constructor and not is-setter:
      return-type := type-string method.return-type
      if return-type: result = "$result -> $return-type"
    return result

  /**
  Returns the parameters of the $method in the order in which they were
    declared.

  The summary stores the parameters in the order of the resolution shape:
    unnamed parameters first, then blocks, and finally the named ones.
  */
  static source-ordered-parameters method/Method -> List/*<Parameter>*/:
    return method.parameters.sort: | a/Parameter b/Parameter |
      a.original-index.compare-to b.original-index

  /**
  Renders the declaration of the given $parameter.

  For example `--name/string="foo"`, or `[--block]`.
  */
  render-parameter parameter/Parameter -> string:
    result := safe-name_ parameter.name
    if parameter.is-named: result = "--$result"
    if parameter.is-block: return "[$result]"
    type := type-string parameter.type
    if type: result = "$result/$type"
    if not parameter.is-required:
      result = "$result=$(default-value-string_ parameter.default-value)"
    return result

  static default-value-string_ value/string? -> string:
    if not value: return "..."
    value = value.trim
    if value.size > MAX-DEFAULT-VALUE-SIZE: return "..."
    // The value is shown in a single line of a code block. Line breaks (the
    // compiler also accepts a lone '\r'), or backticks would allow the source
    // to end the code block and to inject markdown.
    value.do --runes: | c/int |
      if c < ' ' or c == '`': return "..."
    return value

  /**
  Returns the string representation of the given $type.

  Returns null if the type isn't known, or if it wouldn't be written in the
    source (`any`).
  */
  type-string type/Type? -> string?:
    if not type or type.is-any or type.is-block: return null
    if type.is-none: return "none"
    name := name-of_ type.class-ref
    if not name: return null
    return type.is-nullable ? "$name?" : name

  name-of_ ref/ToplevelRef -> string?:
    element/ToplevelElement? := resolve_.call ref
    // A stale reference could refer to something that isn't a class anymore.
    if element is not Class or element.name == "": return null
    return element.name

  names-of_ refs/List -> List:
    result := []
    refs.do:
      name := name-of_ it
      if name: result.add name
    return result

  static safe-name_ name/string -> string:
    return name == "" ? ERROR-NAME : name
