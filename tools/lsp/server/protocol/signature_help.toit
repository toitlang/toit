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

/**
A parameter of a callable-signature.
*/
class ParameterInformation extends MapWrapper:
  /**
  Creates a parameter-information object.

  The parameter is identified by the offsets $from (inclusive) and
    $to (exclusive) in the label of its $SignatureInformation. The offsets
    count UTF-16 code units.
  */
  constructor --from/int --to/int:
    map_["label"] = [from, to]

/**
The signature of something callable.
*/
class SignatureInformation extends MapWrapper:
  /**
  Creates a signature-information object.

  Parameters:
  - $label: the label of this signature.
  - $documentation: optional, the documentation of the signature, as markdown.
  - $parameters: the $ParameterInformation objects of the signature.
  - $active-parameter: optional, the index of the active parameter. If given,
    it is used instead of the one of the $SignatureHelp. Can be $JSON-NULL
    to state that no parameter is active, if the client supports it
    (`noActiveParameterSupport`, LSP 3.18).
  */
  constructor
      --label /string
      --documentation /string? = null
      --parameters /List
      --active-parameter /any = null:
    map_["label"] = label
    if documentation: map_["documentation"] = {"kind": "markdown", "value": documentation}
    map_["parameters"] = parameters
    if active-parameter: map_["activeParameter"] = active-parameter

/**
The signatures of something callable.

There can be multiple signatures, but only one active one, and only one
  active parameter.
*/
class SignatureHelp extends MapWrapper:
  /**
  Creates a signature-help object.

  Parameters:
  - $signatures: one or more $SignatureInformation objects.
  - $active-signature: the index of the active signature.
  - $active-parameter: the index of the active parameter of the active
    signature. It is used for all signatures that don't have their own
    active parameter. Can be $JSON-NULL to state that no parameter is
    active, if the client supports it (`noActiveParameterSupport`,
    LSP 3.18).
  */
  constructor
      --signatures /List
      --active-signature /int
      --active-parameter /any:
    map_["signatures"] = signatures
    map_["activeSignature"] = active-signature
    map_["activeParameter"] = active-parameter
