// Copyright (C) 2018 Toitware ApS.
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

#include <functional>

#include "ir.h"

namespace toit {
namespace compiler {

void add_monitor_locks(ir::Program* program);

/// Moves the body of the method into a block.
///
/// The method then returns the result of the call that is created with the block.
void wrap_body_in_block(ir::Method* method,
                        const std::function<ir::Expression* (ir::Code*)>& create_call);

} // namespace toit::compiler
} // namespace toit
