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

#include "zone.h"

#include "lambda.h"
#include "list.h"
#include "set.h"

namespace toit {
namespace compiler {

using namespace ir;

class MonitorVisitor : public ReplacingVisitor {
 public:
  Method* visit_MonitorMethod(MonitorMethod* node) {
    if (!node->has_body()) return node;
    // Call the `locked_` instance method:
    //
    //  return locked_: <blocked method-body>
    wrap_body(node, [&](Code* code) {
      auto this_reference = zone_new<ir::ReferenceLocal>(node->parameters()[0], 0, node->range());
      CallBuilder call_builder(node->range());
      call_builder.add_argument(code, Symbol::invalid());
      auto dot = zone_new<ir::Dot>(this_reference, Symbols::locked_);
      // The optimizer will make this a static call.
      return call_builder.call_instance(dot);
    });
    return node;
  }

  void wrap_body(Method* node, const std::function<Expression* (Code*)>& create_call) {
    ASSERT(parameters_.empty());
    for (auto parameter : node->parameters()) {
      parameters_.insert(parameter);
    }
    // Transform the original body into a block.
    // All references to parameters will increase the block-depth so they are
    //   accessed correctly.
    // A `return` of the method body (not inside a nested block or lambda)
    // becomes the exit of the monitor block with its value, so it does not
    // unwind through `locked_`'s try/finally (a non-local return); the
    // method returns what `locked_` returns. Falling off the end of the
    // body exits the block with null.
    code_depth_ = 0;
    auto blocked_body = visit(node->body())->as_Expression();
    parameters_.clear();
    ListBuilder<Expression*> sequence;
    sequence.add(blocked_body);
    sequence.add(zone_new<LiteralNull>(node->range()));
    auto code = zone_new<Code>(Symbol::synthetic("<monitor-block>"),
                          List<Parameter*>(),
                          zone_new<Sequence>(sequence.build(), node->range()),
                          true,  // It's a block.
                          node->range());

    node->replace_body(zone_new<Return>(create_call(code), -1, node->range()));
  }

  Node* visit_Code(Code* node) {
    code_depth_++;
    auto result = ReplacingVisitor::visit_Code(node);
    code_depth_--;
    return result;
  }

  Node* visit_Return(Return* node) {
    auto result = ReplacingVisitor::visit_Return(node);
    if (code_depth_ == 0 && node->depth() == -1) {
      return zone_new<Return>(node->value(), 0, node->range());
    }
    return result;
  }

  Method* visit_Method(Method* node) {
    // No need to go into non-monitor methods.
    return node;
  }

  ReferenceLocal* visit_ReferenceLocal(ReferenceLocal* node) {
    auto target = node->target();
    if (target->is_Parameter() && parameters_.contains(target->as_Parameter())) {
      return zone_new<ir::ReferenceLocal>(target, node->block_depth() + 1, node->range());
    }
    return node;
  }

  AssignmentLocal* visit_AssignmentLocal(AssignmentLocal* node) {
    auto new_assig = ir::ReplacingVisitor::visit_AssignmentLocal(node);
    ASSERT(new_assig == node);
    auto local = node->local();
    if (local->is_Parameter() && parameters_.contains(local->as_Parameter())) {
      return zone_new<ir::AssignmentLocal>(local, node->block_depth() + 1, node->right(), node->range());
    }
    return node;
  }

 private:
  UnorderedSet<Parameter*> parameters_;
  int code_depth_ = 0;
};

void wrap_body_in_block(ir::Method* method,
                        const std::function<ir::Expression* (ir::Code*)>& create_call) {
  MonitorVisitor visitor;
  visitor.wrap_body(method, create_call);
}

void add_monitor_locks(ir::Program* program) {
  MonitorVisitor visitor;
  visitor.visit(program);
}

} // namespace toit::compiler
} // namespace toit
