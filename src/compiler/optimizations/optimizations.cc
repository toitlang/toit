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

#include "../zone.h"

#include "optimizations.h"

#include "constant_propagation.h"
#include "dead_code.h"
#include "inline.h"
#include "non_null.h"
#include "virtual_call.h"
#include "return_peephole.h"
#include "simplify_sequence.h"
#include "typecheck.h"

#include "../queryable_class.h"
#include "../resolver_scope.h"
#include "../set.h"

namespace toit {
namespace compiler {

using namespace ir;

class KillerVisitor : public TraversingVisitor {
 public:
  explicit KillerVisitor(TypeOracle* oracle)
      : oracle_(oracle) {}

  void visit_Method(Method* node) {
    TraversingVisitor::visit_Method(node);
    if (oracle_->is_dead(node)) node->kill();
  }

  void visit_Code(Code* node) {
    TraversingVisitor::visit_Code(node);
    if (oracle_->is_dead(node)) node->kill();
  }

  void visit_Global(Global* node) {
    TraversingVisitor::visit_Method(node);
    mark_if_eager(node);
    if (node->is_lazy() && oracle_->is_dead(node)) node->kill();
  }

 private:
  TypeOracle* const oracle_;

  void mark_if_eager(Global* global) {
    // This runs after the constant propagation phase, so it is
    // simple to check if the body is a return of a potentially
    // folded literal.
    auto body = global->body();
    if (body->is_Sequence()) {
      List<ir::Expression*> sequence = body->as_Sequence()->expressions();
      if (sequence.length() != 1) return;
      body = sequence[0];
    }
    if (!body->is_Return()) return;
    auto value = body->as_Return()->value();
    if (value->is_Literal()) {
      ASSERT(!value->is_LiteralUndefined());
      global->mark_eager();
    }
  }
};

class OptimizationVisitor : public ReplacingVisitor {
 public:
  OptimizationVisitor(TypeOracle* oracle,
                      int optimization_level,
                      List<ir::Type> literal_types,
                      UnorderedMap<Class*, QueryableClass> queryables,
                      UnorderedSet<Symbol> field_names,
                      UnorderedSet<Symbol> null_selectors)
      : oracle_(oracle)
      , holder_(null)
      , method_(null)
      , literal_types_(literal_types)
      , queryables_(std::move(queryables))
      , field_names_(std::move(field_names))
      , null_selectors_(std::move(null_selectors))
      // Keep the stack traces complete, unless we should optimize as much as possible.
      , inliner_(optimization_level >= 2, [this](CallVirtual* call) { return optimize_call(call); }) {}

  Node* visit_Method(Method* node) {
    if (node->is_dead()) return node;
    method_ = node;
    eliminate_dead_code(node, oracle_);
    mark_non_null_references(node, holder_, literal_types_, null_selectors_);
    Node* result = ReplacingVisitor::visit_Method(node);
    eliminate_dead_code(node, oracle_);
    method_ = null;
    return result;
  }

  /// Transforms virtual calls into static calls (when possible).
  /// Transforms virtual getters/setters into field accesses (when possible).
  Node* visit_CallVirtual(CallVirtual* node) {
    node = ReplacingVisitor::visit_CallVirtual(node)->as_CallVirtual();
    return optimize_call(node);
  }

  Node* visit_CallStatic(CallStatic* node) {
    node = ReplacingVisitor::visit_CallStatic(node)->as_CallStatic();
    return inliner_.inline_static(node);
  }

  /// Pushes `return`s into `if`s.
  Node* visit_Return(Return* node) {
    node = ReplacingVisitor::visit_Return(node)->as_Return();
    return return_peephole(node);
  }

  Node* visit_Sequence(Sequence* node) {
    node = ReplacingVisitor::visit_Sequence(node)->as_Sequence();
    return simplify_sequence(node);
  }

  Node* visit_Typecheck(Typecheck* node) {
    node = ReplacingVisitor::visit_Typecheck(node)->as_Typecheck();
    return optimize_typecheck(node, holder_, method_, literal_types_);
  }

  Node* visit_Super(Super* node) {
    node = ReplacingVisitor::visit_Super(node)->as_Super();
    if (node->expression() == null) return zone_new<Nop>(node->range());
    return node->expression();
  }

  void set_class(Class* klass) { holder_ = klass; }

 private:
  TypeOracle* const oracle_;

  Class* holder_;  // Null, if not in class (or a static method/field).
  Method* method_;
  List<ir::Type> literal_types_;
  UnorderedMap<Class*, QueryableClass> queryables_;
  UnorderedSet<Symbol> field_names_;
  UnorderedSet<Symbol> null_selectors_;
  CallInliner inliner_;

  Expression* optimize_call(CallVirtual* node) {
    auto result = optimize_virtual_call(node, holder_, method_, literal_types_, field_names_, queryables_);
    if (!result->is_CallStatic()) return result;
    return inliner_.inline_static(result->as_CallStatic());
  }
};

void optimize(Program* program, TypeOracle* oracle, int optimization_level) {
  // The constant propagation runs independently, as it builds up its own
  // dependency graph.
  propagate_constants(program);
  KillerVisitor killer(oracle);
  killer.visit(program);

  auto classes = program->classes();
  bool include_abstracts;
  // We construct the direct_queryables from the original "full" queryable set,
  // and then remove methods that are overwritten.
  auto direct_queryables = build_queryables_from_plain_shapes(classes, include_abstracts=false);

  UnorderedSet<Symbol> field_names;

  // Runs through all classes for two purposes:
  // 1. get all selectors that could be field accesses.
  // 2. nuke members that are overridden. Those cannot be made to direct calls.
  for (auto klass : classes) {
    for (auto method : klass->methods()) {
      Selector<PlainShape> selector(method->name(), method->plain_shape());

      // Get all selectors that could potentially be field accesses.
      if (method->is_FieldStub()) field_names.insert(selector.name());

      // Nuke members in the superclass if they have been overridden.
      auto current = klass->super();
      while (current != null) {
        auto& queryable = direct_queryables[current];
        bool was_present = queryable.remove(selector);
        // No need to go further if the super didn't have it.
        if (!was_present) break;
        current = current->super();
      }
    }
  }

  UnorderedSet<Symbol> null_selectors;
  for (auto type : program->literal_types()) {
    if (type.klass()->name() != Symbols::Null_) continue;
    for (auto klass = type.klass(); klass != null; klass = klass->super()) {
      for (auto method : klass->methods()) null_selectors.insert(method->name());
    }
  }

  OptimizationVisitor visitor(oracle,
                              optimization_level,
                              program->literal_types(),
                              std::move(direct_queryables),
                              std::move(field_names),
                              std::move(null_selectors));

  for (auto klass : classes) {
    visitor.set_class(klass);
    // We need to handle constructors (named and unnamed) here, as we use a
    //   different visitor, than for the globals.
    // Unnamed constructors:
    for (auto constructor : klass->unnamed_constructors()) {
      visitor.visit(constructor);
    }
    // Named constructors are mixed together with the other static entries.
    for (auto statik : klass->statics()->nodes()) {
      if (!statik->is_constructor()) continue;
      visitor.visit(statik);
    }
    for (auto method : klass->methods()) {
      ASSERT(method->is_instance());
      visitor.visit(method);
    }
  }

  visitor.set_class(null);
  for (auto method : program->methods()) {
    if (method->is_constructor()) continue;  // Already handled within the class.
    visitor.visit(method);
  }
  for (auto global : program->globals()) {
    visitor.visit(global);
  }
}


} // namespace toit::compiler
} // namespace toit
