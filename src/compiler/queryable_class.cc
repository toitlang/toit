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

#include "queryable_class.h"
#include "set.h"

namespace toit {
namespace compiler {

using namespace ir;

namespace {

class CallSelectorVisitor : public ir::TraversingVisitor {
 public:
  UnorderedMap<Symbol, Set<CallShape>> selectors;

  void visit_CallVirtual(ir::CallVirtual* node) {
    TraversingVisitor::visit_CallVirtual(node);
    selectors[node->selector()].insert(node->shape());
  }
};

} // namespace anonymous

UnorderedMap<Class*, QueryableClass> build_queryables_from_plain_shapes(List<Class*> classes, bool include_abstracts) {
  UnorderedMap<Class*, QueryableClass> result;
  for (auto klass : classes) {
    QueryableClass::SelectorMap methods;

    if (klass->super() != null) {
      // We know we already dealt with the super, because the classes are sorted
      //   by inheritance.
      // Insert the superclass methods first, and then overwrite the ones that this class has.
      methods.add_all(result[klass->super()].methods());
    }
    for (auto method : klass->methods()) {
      if (!include_abstracts && method->is_abstract()) continue;
      Selector<PlainShape> selector(method->name(), method->plain_shape());
      methods[selector] = method;
    }

    result[klass] = QueryableClass(klass, methods);
  }
  return result;
}

UnorderedMap<Class*, QueryableClass> build_queryables_from_resolution_shapes(Program* program, bool include_abstracts) {
  CallSelectorVisitor visitor;
  program->accept(&visitor);
  auto invoked_selectors = visitor.selectors;

  ir::Class* object_class = program->classes()[0];
  ASSERT(object_class->name() == Symbols::Object);

  UnorderedMap<Class*, QueryableClass> result;

  // Adds a method for the given selector. Replaces methods that were added earlier.
  auto add_method = [](QueryableClass::SelectorMap& methods,
                       Selector<PlainShape> selector,
                       ir::Method* method,
                       bool is_from_mixin) {
    // An abstract method of a mixin doesn't hide the implementation of the superclass or of
    // another mixin.
    if (is_from_mixin && method->is_abstract() && methods.lookup(selector) != null) return;
    methods[selector] = method;
  };

  // Adds the methods that are declared in the class or mixin itself.
  auto add_own_methods = [&](QueryableClass::SelectorMap& methods, Class* klass, bool is_from_mixin) {
    for (auto method : klass->methods()) {
      if (!include_abstracts && method->is_abstract()) continue;
      auto name = method->name();
      auto method_shape = method->resolution_shape();
      auto plain_shape = method_shape.to_plain_shape();

      if (!method_shape.has_optional_parameters()) {
        // No need to see which versions of the method-shape are needed.
        add_method(methods, Selector<PlainShape>(name, plain_shape), method, is_from_mixin);
        continue;
      }

      auto probe = invoked_selectors.find(name);
      if (probe == invoked_selectors.end()) {
        // Not called at all. We can just ignore it.
        continue;
      }

      for (auto call_shape : probe->second) {
        if (method_shape.accepts(call_shape)) {
          add_method(methods, Selector<PlainShape>(name, call_shape.to_plain_shape()), method, is_from_mixin);
        }
      }
    }
  };

  // Classes are sorted such that all supers are before their subclasses. The 'Object' class
  // is the first one.
  for (auto klass : program->classes()) {
    QueryableClass::SelectorMap methods;

    if (klass->super() != null) {
      // Insert the superclass methods first, and then overwrite the ones that this class has.
      ASSERT(result.find(klass->super()) != result.end());
      methods.add_all(result[klass->super()].methods());
    } else if (klass != object_class) {
      // Interface or Mixin.
      // Add the Object methods as they have to be available for every object.
      methods.add_all(result[object_class].methods());
    }

    // The list of mixins is flattened, and the first mixin shadows the methods of later
    // mixins (and of the superclass). Later additions replace earlier ones, so we have to
    // go through the list backwards.
    auto mixins = klass->mixins();
    for (int i = mixins.length() - 1; i >= 0; i--) {
      add_own_methods(methods, mixins[i], true);
    }

    add_own_methods(methods, klass, false);

    result[klass] = QueryableClass(klass, methods);
  }
  return result;
}

} // namespace toit::compiler
} // namespace toit
