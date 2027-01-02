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

#include "../ast.h"
#include "../sources.h"
#include "protocol.h"

namespace toit {
namespace compiler {

/// Emits information about the call that surrounds the given position.
///
/// The LSP server uses this information to show the signature of the function
/// that is being called while the user types the arguments.
///
/// The call is found by looking at the AST only. The emitted position of the
/// call's target can then be used to resolve the target.
///
/// The [line] and [utf16_column] are 1-based.
///
/// Doesn't emit anything if the position isn't in the arguments of a call.
void emit_enclosing_call(ast::Unit* unit,
                         int line,
                         int utf16_column,
                         SourceManager* source_manager,
                         LspProtocol* protocol);

} // namespace compiler
} // namespace toit
