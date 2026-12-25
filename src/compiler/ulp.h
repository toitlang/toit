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

#include "ir.h"

namespace toit {
namespace compiler {

class Diagnostics;
class SourceManager;

/// Compiles the lambdas that are given to `ulp.spawn` of the `esp32.ulp`
/// library to machine code of the ESP32's ultra-low-power coprocessor.
///
/// Replaces the lambdas and the calls to `ulp.spawn` with calls to internal
/// functions of the library. The code of the lambda is not part of the bytecode
/// of the program anymore.
void compile_ulp(ir::Program* program,
                 SourceManager* source_manager,
                 Diagnostics* diagnostics);

} // namespace toit::compiler
} // namespace toit
