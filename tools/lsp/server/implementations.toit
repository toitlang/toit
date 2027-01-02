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
A summary element that implements another one.
*/
class Implementation:
  /** The URI of the document that contains the $element. */
  uri / string
  /** A $Class, $Method or $Field. */
  element / any

  constructor --.uri --.element:

/**
Finds the implementations of classes and their members in the summaries of
  analyzed documents.

The finder only knows the documents that have been analyzed. These are the
  documents that were opened in the editor, and all the libraries they
  (transitively) import.
*/
class ImplementationFinder:
  /** A map from URI to $Module (or null). */
  summaries_ / Map

  /**
  The direct subtypes of all classes.

  A map from the URI of a module to a map from the toplevel-id of a class to
    the list of its direct subtypes (as $Implementation). Built on demand.
  */
  direct-subtypes-cache_ / Map? := null

  constructor .summaries_:

  /**
  Finds the implementations of the given $element of the $module.

  The $element must be a $Class, $Method or $Field.

  An element that isn't abstract is its own implementation, and comes first.
    It is followed by the subtypes of a class (see $subtypes-of), or the
    overriding members of a member (see $overrides-of). The result doesn't
    contain duplicates.
  */
  implementations-of element/any --module/Module -> List/*<Implementation>*/:
    result := []
    if element is Class:
      klass := element as Class
      // Interfaces, mixins and abstract classes can't be instantiated.
      if klass.is-class and not klass.is-abstract:
        result.add (Implementation --uri=module.uri --element=klass)
      result.add-all (subtypes-of klass --module=module)
    else if element is Method or element is Field:
      holder := module.holder-of element
      if not is-declaration-only_ element --holder=holder:
        result.add (Implementation --uri=module.uri --element=element)
      if holder: result.add-all (overrides-of element --holder=holder --module=module)
    return unique_ result

  /**
  Finds all classes that extend, implement or mix in the given $klass.

  The result includes indirect subtypes, but not the $klass itself. It is
    sorted by URI and position.
  */
  subtypes-of klass/Class --module/Module -> List/*<Implementation>*/:
    direct := direct-subtypes_
    // Broken code can have cyclic hierarchies.
    visited := {klass}
    result := []
    queue := [Implementation --uri=module.uri --element=klass]
    for i := 0; i < queue.size; i++:
      current/Implementation := queue[i]
      module-subtypes/Map? := direct.get current.uri
      subtypes/List? := module-subtypes ? (module-subtypes.get current.element.toplevel-id) : null
      if subtypes:
        subtypes.do: | subtype/Implementation |
          if not visited.contains subtype.element:
            visited.add subtype.element
            result.add subtype
            queue.add subtype
    return sorted_ result

  /**
  Finds all members that override the given $member of the $holder.

  The $member must be an instance $Method or a $Field. A member overrides the
    $member if it has the same name and is declared in a subtype of the
    $holder. Overloads aren't distinguished: all members with the same name
    are returned.

  A subtype that doesn't declare such a member can still have one: when it
    inherits it from a superclass or mixin that isn't a subtype of the
    $holder. This is how a class typically implements the members of its
    interfaces. These inherited members are part of the result.
  */
  overrides-of member/any --holder/Class --module/Module -> List/*<Implementation>*/:
    if member is Method and (member as Method).kind != Method.INSTANCE-KIND: return []
    name/string := member.name
    // A field is overridden by getters and setters.
    names := member is Field ? { name, "$name=" } : { name }
    // The names of the fields whose setter overrides the member.
    setter-fields := {}
    names.do: if it.ends-with "=": setter-fields.add (it.trim --right "=")
    result := []
    (subtypes-of holder --module=module).do: | subtype/Implementation |
      klass := subtype.element as Class
      found := members-named_ names klass --uri=subtype.uri --setter-fields=setter-fields
      if found.is-empty:
        // Members that are inherited through the holder aren't
        // implementations of a subtype. Don't search there.
        found = inherited-members_ names klass --setter-fields=setter-fields --visited={holder}
      result.add-all found
    return sorted_ (unique_ result)

  /**
  Returns the direct subtypes of all classes.

  See $direct-subtypes-cache_.
  */
  direct-subtypes_ -> Map:
    if direct-subtypes-cache_: return direct-subtypes-cache_
    result := {:}
    summaries_.do: | uri/string module/Module? |
      if module:
        module.classes.do: | klass/Class |
          subtype := Implementation --uri=uri --element=klass
          supertype-refs_ klass: | ref/ToplevelRef |
            // The summaries of different modules can be from different
            // analyses. Only use references that still refer to a class.
            if resolve_ ref:
              module-subtypes/Map := result.get ref.module-uri --init=: {:}
              (module-subtypes.get ref.id --init=: []).add subtype
    direct-subtypes-cache_ = result
    return result

  /**
  Returns the class the given $ref refers to.

  Returns null if the module of the class isn't known, or if the $ref is out
    of date.
  */
  resolve_ ref/ToplevelRef -> Class?:
    module/Module? := summaries_.get ref.module-uri
    if not module: return null
    element := module.toplevel-element-with-id ref.id --if-absent=: null
    return element is Class ? (element as Class) : null

  /**
  Returns the members of the $klass that have one of the given $names and
    that have an implementation.
  */
  static members-named_ names/Set klass/Class --uri/string --setter-fields/Set -> List/*<Implementation>*/:
    result := []
    klass.methods.do: | method/Method |
      if names.contains method.name and not (is-declaration-only_ method --holder=klass):
        result.add (Implementation --uri=uri --element=method)
    klass.fields.do: | field/Field |
      // Final fields don't have a setter.
      if names.contains field.name or (not field.is-final and setter-fields.contains field.name):
        result.add (Implementation --uri=uri --element=field)
    return result

  /**
  Finds the members with one of the given $names that the $klass inherits.

  Returns the members of the closest superclass or mixin that has any.
    Classes in $visited are skipped.
  */
  inherited-members_ names/Set klass/Class --setter-fields/Set --visited/Set -> List/*<Implementation>*/:
    // Mixins are applied on top of the superclass, and each mixin on top of
    // the ones before it.
    refs := []
    klass.mixins.do --reversed: refs.add it
    if klass.superclass: refs.add klass.superclass
    refs.do: | ref/ToplevelRef |
      ancestor := resolve_ ref
      // Broken code can have cyclic hierarchies.
      if ancestor and not visited.contains ancestor:
        visited.add ancestor
        found := members-named_ names ancestor --uri=ref.module-uri --setter-fields=setter-fields
        if found.is-empty:
          found = inherited-members_ names ancestor --setter-fields=setter-fields --visited=visited
        if not found.is-empty: return found
    return []

  /**
  Whether the given $member of the $holder doesn't have an implementation.

  The $holder is null for toplevel functions and globals.
  */
  static is-declaration-only_ member/any --holder/Class? -> bool:
    if member is not Method: return false
    method := member as Method
    // Synthetic methods (like the stubs of mixins) aren't in the source.
    // Abstract methods are declarations, and not implementations.
    if method.is-synthetic or method.is-abstract: return true
    // The methods of interfaces aren't marked as abstract.
    return holder != null and holder.is-interface and method.kind == Method.INSTANCE-KIND

  /** Calls the $block with the reference to each direct supertype of the $klass. */
  static supertype-refs_ klass/Class [block] -> none:
    if klass.superclass: block.call klass.superclass
    klass.interfaces.do block
    klass.mixins.do block

  /**
  Removes implementations that are in the list more than once.

  Keeps the first one, and thus the order of the list.
  */
  static unique_ implementations/List -> List:
    // A map from URI to the start positions that were seen in it.
    seen := {:}
    return implementations.filter: | implementation/Implementation |
      starts/Set := seen.get implementation.uri --init=: {}
      start/int := implementation.element.range.start
      is-new := not starts.contains start
      starts.add start
      is-new

  static sorted_ implementations/List -> List:
    return implementations.sort: | a/Implementation b/Implementation |
      a.uri.compare-to b.uri --if-equal=:
        a.element.range.start.compare-to b.element.range.start
