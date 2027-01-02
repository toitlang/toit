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

#include <utility>
#include <vector>

#include "../ast.h"
#include "../ir.h"
#include "../sources.h"
#include "protocol.h"

namespace toit {
namespace compiler {

/// Emits the inlay hints of the given [unit].
///
/// There are two kinds of hints:
/// - Type hints: the inferred type of a local variable that was declared
///   without a type.
/// - Parameter hints: the name of the parameter that receives a positional
///   argument.
///
/// The [program] must be resolved and type-checked. The [virtual_targets]
/// are the targets of the virtual calls that the type checker was able to
/// resolve.
void emit_inlay_hints(ast::Unit* unit,
                      ir::Program* program,
                      const std::vector<std::pair<ir::CallVirtual*, ir::Method*>>& virtual_targets,
                      SourceManager* source_manager,
                      LspProtocol* protocol);

} // namespace compiler
} // namespace toit
