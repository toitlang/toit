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

#pragma once

#include "../../top.h"

#include "../map.h"

namespace toit {
namespace compiler {

namespace ast {
class Node;
}
namespace ir {
class Node;
}

class Module;
class LspProtocol;
class SourceManager;

/// Emits semantic tokens that are used to syntax highlight code in the LSP client.
///
/// The [module] must be resolved. The [ir_to_ast_map] is the resolver's map
/// from IR nodes to the AST nodes they were created from.
///
/// Does not return.
void emit_tokens(Module* module,
                 const char* path,
                 SourceManager* manager,
                 UnorderedMap<ir::Node*, ast::Node*>* ir_to_ast_map,
                 LspProtocol* protocol);

} // namespace toit::compiler
} // namespace toit
