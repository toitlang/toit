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
#pragma once

#include "../ir.h"
#include "../list.h"
#include "../set.h"

namespace toit {
namespace compiler {

/// Finds the references to locals that can't be null, because the code checked
///   that before, or because it already called one of their methods.
///
/// For example, the call in `if x: x.foo` can be a static call, even if the
///   type of `x` is nullable. The same is true for the second call in `x.foo; x.bar`.
///
/// The [null_selectors] are the names of the methods that null has, too.
void mark_non_null_references(ir::Method* method,
                              ir::Class* holder,
                              List<ir::Type> literal_types,
                              const UnorderedSet<Symbol>& null_selectors);

} // namespace toit::compiler
} // namespace toit
