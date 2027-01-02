// Copyright (C) 2024 Toitware ApS.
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

import .semantic-version
import .parsers.constraint-parser
import .parsers.semantic-version-parser

class Constraint:
  simple-constraints/List
  source/string
  hash-code_/int? := null

  constructor --.simple-constraints --.source:

  static parse source/string -> Constraint:
    return parse source --on-error=: throw it

  static parse source/string [--on-error] -> Constraint:
    parsed := (ConstraintParser source).constraints --consume-all --on-error=on-error
    constraints := []
    parsed.do: | constraint/ConstraintParseResult |
      version := SemanticVersion.from-parse-result constraint.semantic-version
      if constraint.prefix == "^":
        // All versions compatible with the given version.
        if version.major != 0:
          constraints.add (SimpleConstraint ">=" version)
          constraints.add (SimpleConstraint "<" (SemanticVersion --major=version.major + 1))
        else:
          // If the major version is 0, then the minor version may not be increased.
          constraints.add (SimpleConstraint ">=" version)
          constraints.add (SimpleConstraint "<" (SemanticVersion --major=version.major --minor=version.minor + 1))
      else if constraint.prefix == "~" or constraint.prefix == "~>":
        constraints.add (SimpleConstraint ">=" version)
        constraints.add (SimpleConstraint "<" (SemanticVersion --major=version.major --minor=version.minor + 1))
      else if constraint.prefix == "":
        constraints.add (SimpleConstraint "=" version)
      else:
        constraints.add (SimpleConstraint constraint.prefix version)
    return Constraint --simple-constraints=constraints --source=source

  static parse-range source/string -> Constraint:
    parser := SemanticVersionParser source --allow-missing-minor
    parse-result := parser.semantic-version --consume-all
    triple := parse-result.triple.triple
    constraints := []
    if not triple[1]:
      // No minor.
      constraints.add (SimpleConstraint ">=" (SemanticVersion --major=triple[0]))
      constraints.add (SimpleConstraint "<" (SemanticVersion --major=triple[0] + 1))
    else if not triple[2]:
      // No patch.
      constraints.add (SimpleConstraint ">=" (SemanticVersion --major=triple[0] --minor=triple[1]))
      constraints.add (SimpleConstraint "<" (SemanticVersion --major=triple[0] --minor=triple[1] + 1))
    else:
      constraints.add (SimpleConstraint "=" (SemanticVersion.from-parse-result parse-result))

    return Constraint --simple-constraints=constraints --source=source

  /**
  Whether the given $version satisfies this constraint.

  An upper bound "<2.0.0" also excludes the pre-releases of 2.0.0. They are lower
    than 2.0.0, but contain the changes that the constraint wants to avoid. They
    are only allowed if the constraint has another bound that is a pre-release of
    the same version, like ">=2.0.0-alpha,<2.0.0".
  */
  satisfies version/SemanticVersion -> bool:
    is-excluded-pre-release := false
    names-pre-release := false
    simple-constraints.do: | simple/SimpleConstraint |
      if not simple.satisfies version: return false
      bound := simple.constraint-version
      if not version.pre-releases.is-empty and bound.triplet == version.triplet:
        if not bound.pre-releases.is-empty:
          names-pre-release = true
        else if simple.comparator == "<":
          is-excluded-pre-release = true
    return names-pre-release or not is-excluded-pre-release

  filter versions/List -> List:
    return versions.filter: satisfies it

  first-satisfying versions/List -> SemanticVersion?:
    versions.do: | version/SemanticVersion |
      if satisfies version:
        return version
    return null

  stringify -> string:
    return source

  to-string -> string:
    if simple-constraints.size == 2 and
        simple-constraints[0].comparator == ">=" and
        simple-constraints[1].comparator == "<":
      min/SemanticVersion := simple-constraints[0].constraint-version
      max/SemanticVersion := simple-constraints[1].constraint-version
      // Must match the ranges produced by $parse.
      if min.major != 0 and max.patch == 0 and max.minor == 0 and min.major + 1 == max.major:
        // E.g., ">=1.2.3,<2.0.0" -> "^1.2.3" (major != 0):
        return "^$min"
      if min.major == 0 and max.major == 0 and max.patch == 0 and min.minor + 1 == max.minor:
        // E.g., ">=0.1.2,<0.2.0" -> "^0.1.2" (major == 0) - only allow patch updates:
        return "^$min"
      if max.patch == 0 and min.major == max.major and min.minor + 1 == max.minor:
        return "~$min"
    return (simple-constraints.map: it.to-string).join ","

  operator == other -> bool:
    if other is not Constraint: return false
    // We simplify our life by requiring the constraints to be in the same order.
    return simple-constraints == other.simple-constraints

  hash-code -> int:
    if not hash-code_:
      hash := 1831
      simple-constraints.do: | constraint/SimpleConstraint |
        hash = hash * 31 + constraint.hash-code
      hash-code_ = hash
    return hash-code_

  /**
  Whether the constraint has a minimum version.

  See $to-min-version.
  */
  has-min-version -> bool:
    return simple-constraints.any: | constraint/SimpleConstraint |
      constraint.comparator == ">=" or constraint.comparator == "="

  /**
  Returns the minimum version that satisfies the constraint.

  This constraint must have a lower bound that is included in the range. For
    example, `"^x.y.z"`, `">=x.y.z"`, or `">=x.y.z,<a.b.c"`, in which case it
    returns `x.y.z`.
  */
  to-min-version -> SemanticVersion:
    result/SemanticVersion? := null
    simple-constraints.do: | constraint/SimpleConstraint |
      if constraint.comparator == ">=" or constraint.comparator == "=":
        version := constraint.constraint-version
        if not result or version > result: result = version
    if not result: throw "Constraint without minimum version: $source"
    return result

class SimpleConstraint:
  comparator/string
  constraint-version/SemanticVersion
  check/Lambda
  constructor .comparator/string .constraint-version:
    this.check = CONSTRAINT-COMPARATORS_[comparator]

  satisfies version/SemanticVersion -> bool:
    return check.call version constraint-version

  to-string -> string:
    return "$comparator$constraint-version"

  stringify -> string:
    return to-string

  operator == other -> bool:
    if other is not SimpleConstraint: return false
    return comparator == other.comparator and constraint-version == other.constraint-version

  hash-code -> int:
    return comparator.hash-code * 31 + constraint-version.hash-code

CONSTRAINT-COMPARATORS_ ::= {
  ">=": :: | v c | v >= c,
  "<=": :: | v c | v <= c,
  "<": :: | v c | v < c,
  ">": :: | v c | v > c,
  "=": :: | v c | v == c,
  "!=": :: | v c | v != c
}

