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
#include <algorithm>
#include <unordered_map>
#include <unordered_set>
#include <vector>

#include "non_null.h"
#include "utils.h"

namespace toit {
namespace compiler {

using namespace ir;

typedef std::unordered_set<Local*> LocalSet;

static Local* original_local(Local* local) {
  while (local->is_CapturedLocal()) local = local->as_CapturedLocal()->local();
  return local;
}

/// Finds the locals that change after their definition.
class AssignmentCollector : public TraversingVisitor {
 public:
  void visit_AssignmentLocal(AssignmentLocal* node) {
    auto local = original_local(node->local());
    assigned.insert(local);
    // Blocks can run at any time.
    if (node->block_depth() != 0) assigned_in_blocks.insert(local);
    TraversingVisitor::visit_AssignmentLocal(node);
  }

  LocalSet assigned;
  LocalSet assigned_in_blocks;
};

/// The locals that aren't null at some point of the program.
class NonNullState {
 public:
  bool contains(Local* local) const {
    return std::find(locals_.begin(), locals_.end(), local) != locals_.end();
  }

  void add(Local* local) {
    if (!contains(local)) locals_.push_back(local);
  }

  void remove(Local* local) {
    locals_.erase(std::remove(locals_.begin(), locals_.end(), local), locals_.end());
  }

  void remove_all(const LocalSet& locals) {
    auto is_removed = [&](Local* local) { return locals.count(local) != 0; };
    locals_.erase(std::remove_if(locals_.begin(), locals_.end(), is_removed), locals_.end());
  }

  /// Whether the program can't get here.
  bool is_unreachable() const { return is_unreachable_; }
  void mark_unreachable() { is_unreachable_ = true; }

  /// The state at a point that can be reached from two others.
  static NonNullState join(const NonNullState& a, const NonNullState& b) {
    if (a.is_unreachable()) return b;
    if (b.is_unreachable()) return a;
    NonNullState result;
    for (auto local : a.locals_) {
      if (b.contains(local)) result.locals_.push_back(local);
    }
    return result;
  }

 private:
  // The sets are small.
  std::vector<Local*> locals_;
  bool is_unreachable_ = false;
};

class NonNullVisitor : public TraversingVisitor {
 public:
  NonNullVisitor(Method* method,
                 Class* holder,
                 List<Type> literal_types,
                 const UnorderedSet<Symbol>& null_selectors)
      : method_(method)
      , holder_(holder)
      , literal_types_(literal_types)
      , null_selectors_(null_selectors) {
    for (auto type : literal_types) {
      if (type.klass()->name() == Symbols::Null_) null_class_ = type.klass();
    }
    ASSERT(null_class_ != null);
  }

  void analyze() {
    method_->body()->accept(&assignments_);
    method_->body()->accept(this);
  }

  void visit_ReferenceLocal(ReferenceLocal* node) {
    bool is_non_null = state_.contains(value_of(node->target()));
    // A node could be used more than once.
    bool is_first = visited_.insert(node).second;
    node->set_is_non_null(is_non_null && (is_first || node->is_non_null()));
  }

  void visit_Assignment(Assignment* node) {
    TraversingVisitor::visit_Assignment(node);
    if (!node->left()->is_Local()) return;
    auto local = original_local(node->left()->as_Local());
    if (node->is_AssignmentDefine() && node->right()->is_ReferenceLocal()) {
      // For example, `x.y++` uses a copy of `x`. What we learn about one of them is also
      //   true for the other one, as long as both keep their value.
      auto source = value_of(node->right()->as_ReferenceLocal()->target());
      if (assignments_.assigned.count(local) == 0 && assignments_.assigned.count(source) == 0) {
        copies_[local] = source;
        return;
      }
    }
    if (is_non_null(node->right())) {
      learn(&state_, local);
    } else {
      state_.remove(local);
    }
  }

  void visit_Not(Not* node) { visit_as_condition(node); }
  void visit_LogicalBinary(LogicalBinary* node) { visit_as_condition(node); }

  void visit_If(If* node) {
    NonNullState when_true;
    NonNullState when_false;
    visit_condition(node->condition(), &when_true, &when_false);
    state_ = when_true;
    node->yes()->accept(this);
    auto after_yes = state_;
    state_ = when_false;
    node->no()->accept(this);
    state_ = NonNullState::join(after_yes, state_);
  }

  void visit_While(While* node) {
    AssignmentCollector in_loop;
    node->accept(&in_loop);
    // The condition is also evaluated after the body and the update.
    state_.remove_all(in_loop.assigned);
    auto at_start = state_;
    NonNullState when_true;
    NonNullState when_false;
    visit_condition(node->condition(), &when_true, &when_false);
    state_ = when_true;
    node->body()->accept(this);
    // A `continue` or `break` can come from anywhere in the loop.
    state_ = at_start;
    node->update()->accept(this);
    state_ = at_start;
  }

  void visit_Code(Code* node) {
    auto outside = state_;
    // We don't know when the code runs. What we know about the locals that change
    //   might not be true then.
    state_.remove_all(assignments_.assigned);
    TraversingVisitor::visit_Code(node);
    state_ = outside;
  }

  void visit_CallVirtual(CallVirtual* node) {
    auto receiver = node->receiver();
    if (!receiver->is_ReferenceLocal()) {
      TraversingVisitor::visit_CallVirtual(node);
      return;
    }
    auto local = value_of(receiver->as_ReferenceLocal()->target());
    if (is_assigned_in(node->arguments(), local)) {
      // For example, `x.next = x = y`. The receiver is the old value, but the local has the new
      //   one after the call.
      TraversingVisitor::visit_CallVirtual(node);
      return;
    }
    // What we learn from the arguments is also true for the receiver when it is called. For
    //   example, `x.y += 1` is a call with the argument `x.y + 1`.
    for (auto argument : node->arguments()) argument->accept(this);
    receiver->accept(this);
    // If null doesn't have the method, then the call would have thrown.
    if (null_selectors_.contains(node->selector())) return;
    learn(&state_, local);
  }

  void visit_CallStatic(CallStatic* node) {
    TraversingVisitor::visit_CallStatic(node);
    if (node->target()->target()->does_not_return()) state_.mark_unreachable();
  }

  void visit_Return(Return* node) {
    TraversingVisitor::visit_Return(node);
    state_.mark_unreachable();
  }

  void visit_LoopBranch(LoopBranch* node) {
    state_.mark_unreachable();
  }

 private:
  Method* method_;
  Class* holder_;
  List<Type> literal_types_;
  const UnorderedSet<Symbol>& null_selectors_;
  Class* null_class_ = null;
  std::unordered_map<Local*, Local*> copies_;
  AssignmentCollector assignments_;
  std::unordered_set<ReferenceLocal*> visited_;
  NonNullState state_;

  /// The local that defines the value of the [local], if the [local] is a copy.
  Local* value_of(Local* local) const {
    local = original_local(local);
    auto it = copies_.find(local);
    return it == copies_.end() ? local : it->second;
  }

  bool is_assigned_in(List<Expression*> expressions, Local* local) const {
    if (assignments_.assigned.count(local) == 0) return false;
    AssignmentCollector collector;
    for (auto expression : expressions) expression->accept(&collector);
    return collector.assigned.count(local) != 0;
  }

  void learn(NonNullState* state, Local* local) {
    if (assignments_.assigned.count(local) != 0) {
      if (local->is_captured() || assignments_.assigned_in_blocks.count(local) != 0) return;
    }
    state->add(local);
  }

  bool is_non_null(Expression* node) {
    if (node->is_ReferenceLocal() &&
        state_.contains(value_of(node->as_ReferenceLocal()->target()))) {
      return true;
    }
    return excludes_null(compute_guaranteed_type(node, holder_, method_, literal_types_));
  }

  /// Whether null doesn't have the [type].
  ///
  /// It isn't enough that the type isn't nullable, as null is also an `Object`.
  bool excludes_null(Type type) const {
    if (!type.is_valid() || !type.is_class() || type.is_nullable()) return false;
    for (auto klass = null_class_; klass != null; klass = klass->super()) {
      if (klass == type.klass()) return false;
    }
    return true;
  }

  void visit_as_condition(Expression* node) {
    NonNullState when_true;
    NonNullState when_false;
    visit_condition(node, &when_true, &when_false);
    state_ = NonNullState::join(when_true, when_false);
  }

  /// Visits the [node], and computes the states depending on its value.
  void visit_condition(Expression* node, NonNullState* when_true, NonNullState* when_false) {
    if (node->is_Not()) {
      visit_condition(node->as_Not()->value(), when_false, when_true);
      return;
    }
    if (node->is_LogicalBinary()) {
      auto binary = node->as_LogicalBinary();
      bool is_and = binary->op() == LogicalBinary::AND;
      NonNullState left_true;
      NonNullState left_false;
      visit_condition(binary->left(), &left_true, &left_false);
      state_ = is_and ? left_true : left_false;
      visit_condition(binary->right(), when_true, when_false);
      if (is_and) {
        *when_false = NonNullState::join(left_false, *when_false);
      } else {
        *when_true = NonNullState::join(left_true, *when_true);
      }
      return;
    }

    node->accept(this);
    *when_true = state_;
    *when_false = state_;

    if (node->is_ReferenceLocal()) {
      learn(when_true, value_of(node->as_ReferenceLocal()->target()));
    } else if (node->is_AssignmentDefine() || node->is_AssignmentLocal()) {
      // As in `while next := queue.next`.
      auto assignment = static_cast<Assignment*>(node);
      learn(when_true, value_of(assignment->left()->as_Local()));
    } else if (is_null_comparison(node)) {
      auto receiver = node->as_CallVirtual()->receiver();
      if (receiver->is_ReferenceLocal()) {
        learn(when_false, value_of(receiver->as_ReferenceLocal()->target()));
      }
    } else if (node->is_Typecheck()) {
      auto check = node->as_Typecheck();
      if (!check->is_as_check() &&
          excludes_null(check->type()) &&
          check->expression()->is_ReferenceLocal()) {
        learn(when_true, value_of(check->expression()->as_ReferenceLocal()->target()));
      }
    }
  }
};

void mark_non_null_references(Method* method,
                              Class* holder,
                              List<Type> literal_types,
                              const UnorderedSet<Symbol>& null_selectors) {
  if (!method->has_body()) return;
  NonNullVisitor(method, holder, literal_types, null_selectors).analyze();
}

} // namespace toit::compiler
} // namespace toit
