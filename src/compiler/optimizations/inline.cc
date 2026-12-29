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
#include "../zone.h"

#include "inline.h"
#include "utils.h"

namespace toit {
namespace compiler {

using namespace ir;

/// The body of a small method, while it is copied to one of its callers.
class InlinedBody {
 public:
  InlinedBody(CallStatic* call, CallInliner* inliner)
      : method_(call->target()->target())
      , this_(call->target()->target()->parameters()[0])
      , receiver_(call->arguments()[0])
      , range_(call->range())
      , inliner_(inliner) {}

  /// Counts the operations of the [node], if it is a chain of operations on `this`.
  ///
  /// As `this` is evaluated exactly once, and before everything else, it can be
  ///   replaced with any expression.
  ///
  /// Returns -1, if the [node] has another form, or if it could throw and [can_throw] is
  ///   false.
  int count_operations(Expression* node, bool can_throw) {
    int count = 0;
    while (!is_this(node)) {
      count++;
      if (node->is_FieldLoad()) {
        if (node->as_FieldLoad()->is_box_load()) return -1;
        node = node->as_FieldLoad()->receiver();
      } else if (node->is_Not()) {
        node = node->as_Not()->value();
      } else if (node->is_Typecheck()) {
        if (node->as_Typecheck()->is_as_check() && !can_throw) return -1;
        node = node->as_Typecheck()->expression();
      } else if (node->is_CallVirtual()) {
        auto call = node->as_CallVirtual();
        if (!is_null_comparison(call) && !(can_throw && call->arguments().is_empty())) return -1;
        node = call->receiver();
      } else if (can_throw && is_simple_static_call(node)) {
        node = node->as_CallStatic()->arguments()[0];
      } else {
        return -1;
      }
    }
    return count;
  }

  /// Copies the [node], but with the receiver of the call instead of `this`.
  ///
  /// The new nodes have the position of the call, as the position in the inlined method
  ///   might be in a different file.
  Expression* build(Expression* node) {
    if (is_this(node)) return receiver_;
    if (node->is_FieldLoad()) {
      auto load = node->as_FieldLoad();
      return zone_new<FieldLoad>(build(load->receiver()), load->field(), range_);
    }
    if (node->is_Not()) return zone_new<Not>(build(node->as_Not()->value()), range_);
    if (node->is_Typecheck()) {
      auto check = node->as_Typecheck();
      return zone_new<Typecheck>(check->kind(),
                                 build(check->expression()),
                                 check->type(),
                                 check->type_name(),
                                 range_);
    }
    if (node->is_CallVirtual()) {
      auto call = node->as_CallVirtual();
      List<Expression*> arguments;
      if (!call->arguments().is_empty()) {
        arguments = ListBuilder<Expression*>::build(zone_new<LiteralNull>(range_));
      }
      auto dot = zone_new<Dot>(build(call->receiver()), call->selector());
      auto copy = zone_new<CallVirtual>(dot, call->shape(), arguments, range_);
      copy->set_opcode(call->opcode());
      return inliner_->optimize_virtual(copy);
    }
    ASSERT(is_simple_static_call(node));
    auto call = node->as_CallStatic();
    auto target = zone_new<ReferenceMethod>(call->target()->target(), range_);
    auto arguments = ListBuilder<Expression*>::build(build(call->arguments()[0]));
    auto result = zone_new<CallStatic>(target, call->shape(), arguments, range_);
    return inliner_->inline_static(result);
  }

 private:
  Method* method_;
  Parameter* this_;
  Expression* receiver_;
  Source::Range range_;
  CallInliner* inliner_;

  bool is_this(Expression* node) {
    return node->is_ReferenceLocal() && node->as_ReferenceLocal()->target() == this_;
  }

  bool is_simple_static_call(Expression* node) {
    if (!node->is_CallStatic() || node->is_Lambda() || node->is_CallConstructor()) return false;
    auto call = node->as_CallStatic();
    auto target = call->target()->target();
    // Calls with `super`, and the ones of stubs, must stay in their method: the tree
    //   shaker expects that other calls only have targets that aren't overridden.
    if (target->name() == method_->name()) return false;
    return target->is_instance() && call->arguments().length() == 1;
  }
};

Expression* CallInliner::inline_static(CallStatic* call) {
  auto method = call->target()->target();
  if (!method->is_instance() || method->is_dead() || !method->has_body()) return call;
  if (method->parameters().length() != 1 || call->arguments().length() != 1) return call;
  if (method->does_not_return()) return call;

  auto body = method->body();
  while (body->is_Sequence() && body->as_Sequence()->expressions().length() == 1) {
    body = body->as_Sequence()->expressions()[0];
  }
  if (!body->is_Return() || body->as_Return()->depth() != -1) return call;
  auto value = body->as_Return()->value();

  InlinedBody inlined(call, this);
  int operations = inlined.count_operations(value, can_throw_);
  if (operations < 0 || operations > budget_) return call;
  // The calls in the body can also be inlined, but only with what is left of the budget.
  // This also ends the recursion if methods call each other. A method that just returns
  //   `this` has no operations, but also no calls.
  int old_budget = budget_;
  budget_ -= operations;
  auto result = inlined.build(value);
  budget_ = old_budget;
  return result;
}

} // namespace toit::compiler
} // namespace toit
