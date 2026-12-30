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

#include <functional>

#include "../ir.h"

namespace toit {
namespace compiler {

/// Replaces calls of small methods, such as getters, with the body of the method.
///
/// Only inlines instance methods without parameters that consist of a chain of operations
///   on `this`. For example: `return x_`, `return x_ != null`, or `return machine as Door`.
///
/// A call needs three bytes, and most operations need two. Therefore, a call is replaced with
///   at most [MAX_OPERATIONS], including the ones of methods that are called by the
///   inlined method.
class CallInliner {
 public:
  static const int MAX_OPERATIONS = 3;

  /// An inlined method isn't in the stack trace, if one of its operations throws. If
  ///   [can_throw] is false, then only methods that can't throw are inlined.
  ///
  /// Uses [optimize_virtual] for virtual calls in the inlined body.
  CallInliner(bool can_throw,
              std::function<ir::Expression* (ir::CallVirtual*)> optimize_virtual)
      : can_throw_(can_throw)
      , optimize_virtual_(std::move(optimize_virtual)) {}

  /// Returns the [call], if it can't be inlined.
  ir::Expression* inline_static(ir::CallStatic* call);

  ir::Expression* optimize_virtual(ir::CallVirtual* call) { return optimize_virtual_(call); }

 private:
  bool can_throw_;
  int budget_ = MAX_OPERATIONS;
  std::function<ir::Expression* (ir::CallVirtual*)> optimize_virtual_;
};

} // namespace toit::compiler
} // namespace toit
