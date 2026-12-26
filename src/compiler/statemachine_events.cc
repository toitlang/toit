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
#include "statemachine.h"

#include "map.h"
#include "monitor.h"
#include "selector.h"
#include "set.h"
#include "zone.h"

namespace toit {
namespace compiler {

// Synchronization of statemachines
// --------------------------------
//
// A statemachine handles one event at a time. Every call from the outside is an event,
// also if the method is private. Calls inside of an event are part of it.
//
// The resolver knows for most calls whether they are in an event, and marks them
// (see [ir::Dot::EventMode]). This pass splits the methods accordingly:
//
//     foo x: return __event_: foo' x   // For calls from the outside.
//     foo' x: <body>                   // For calls inside of an event.
//
// If there are no calls of the second kind, then the body stays in the block.
//
// Methods that only exist in a state are normally called inside of an event. If they are
// also called from `run`, or from a lambda, then there is an additional method that
// checks that the machine is still in that state.
//
// Calls that the resolver doesn't know about, like `machine.foo`, or a block that is
// called inside of an event, call the first variant. `__event_` notices if the task
// already owns the machine.
//
// The code of `enter` and `leave` is put into a block that the machine calls:
//
//     __enter_ -> none: __machine_.__enter-hook_: <body>
//
// The machine catches the exception there. A state without `enter` or `leave` thus
// only costs a call of an empty method when the state changes. In the same way, only
// states with `run`, and their machines, override the methods that start the tasks.
//
// The objects of the states are never visible to the program. Their members get selectors
// that nothing else uses. Otherwise, a state with an event `open` would keep all methods
// with this name in the program, and the tree-shaker could never remove the variant for
// calls from the outside.

using namespace ir;

namespace {  // Anonymous.

CallVirtual* load_active_state(Expression* machine, Source::Range range) {
  return zone_new<CallVirtual>(zone_new<Dot>(machine, Symbols::state__),
                               CallShape::for_instance_getter(),
                               List<Expression*>(),
                               range);
}

/// Collects the calls, and switches them to the correct variant.
class CallVisitor : public TraversingVisitor {
 public:
  void visit_CallVirtual(CallVirtual* node) {
    TraversingVisitor::visit_CallVirtual(node);
    auto dot = node->target();
    switch (dot->event_mode()) {
      case Dot::PLAIN:
        return;

      case Dot::STATE_MEMBER:
        dot->replace_selector(state_member(dot->selector()));
        break;

      case Dot::IN_EVENT: {
        auto member = dot->member();
        bool only_dispatches = member->statemachine_kind() == StateMachineKind::EVENT_DISPATCH &&
            // The method of the machine computes the default values.
            !member->resolution_shape().has_optional_parameters();
        if (only_dispatches) {
          dot->replace_receiver(load_active_state(dot->receiver(), node->range()));
          dot->replace_selector(state_member(dot->selector()));
        } else {
          dot->replace_selector(find_or_create(variants_, dot->selector()));
        }
        break;
      }

      case Dot::NEW_EVENT:
        dot->replace_selector(find_or_create(variants_, dot->selector()));
        break;
    }
    dot->set_event_mode(Dot::PLAIN);
  }

  /// The name of the variant of the given method. Invalid, if there aren't any calls.
  Symbol existing_variant(Symbol name) {
    auto probe = variants_.find(name);
    return probe == variants_.end() ? Symbol::invalid() : probe->second;
  }

  /// The selector of a member that states have.
  Symbol state_member(Symbol name) {
    // The runtime uses these fields.
    if (name == Symbols::machine__ || name == Symbols::parent__ || name == Symbols::run_task__) return name;
    return find_or_create(state_members_, name);
  }

 private:
  // The maps are for all statemachines. If a method has the same name as a method of
  //   another statemachine, then this only leads to unused methods, which are removed
  //   by the tree-shaker.
  UnorderedMap<Symbol, Symbol> variants_;
  UnorderedMap<Symbol, Symbol> state_members_;

  static Symbol find_or_create(UnorderedMap<Symbol, Symbol>& map, Symbol name) {
    auto probe = map.find(name);
    if (probe != map.end()) return probe->second;
    // Different symbol, but the same text, so that stack traces are readable.
    auto fresh = Symbol::fresh(name);
    map.add(name, fresh);
    return fresh;
  }
};

List<Parameter*> copy_parameters(List<Parameter*> parameters) {
  auto result = ListBuilder<Parameter*>::allocate(parameters.length());
  for (int i = 0; i < parameters.length(); i++) {
    auto parameter = parameters[i];
    result[i] = zone_new<Parameter>(parameter->name(),
                               parameter->type(),
                               parameter->is_block(),
                               parameter->index(),
                               parameter->has_default_value(),
                               Source::Range::invalid(),
                               parameter->range());
  }
  return result;
}

/// Creates a method that has the same signature, but no body yet.
MethodInstance* create_variant(MethodInstance* method, Symbol name) {
  bool is_abstract;
  auto result = zone_new<MethodInstance>(name,
                                    method->holder(),
                                    method->resolution_shape(),
                                    is_abstract = false,
                                    method->range(),
                                    method->outline_range());
  result->set_return_type(method->return_type());
  return result;
}

/// Calls the target with the parameters of the current method.
///
/// The missing optional parameters are `null`. The target replaces them.
Expression* forward(MethodInstance* target, List<Parameter*> parameters) {
  auto range = target->range();
  auto arguments = ListBuilder<Expression*>::allocate(parameters.length());
  for (int i = 0; i < arguments.length(); i++) {
    arguments[i] = zone_new<ReferenceLocal>(parameters[i], 0, range);
  }
  auto shape = target->resolution_shape().to_plain_shape().to_equivalent_call_shape();
  return zone_new<CallStatic>(zone_new<ReferenceMethod>(target, range), shape, arguments, range);
}

MethodInstance* find_method(Class* klass, Symbol name) {
  for (auto method : klass->methods()) {
    if (method->name() == name) return method;
  }
  UNREACHABLE();
}

/// Creates an override of the runtime's method [name] that calls its method [target_name].
///
/// The runtime uses this for work that only some states or machines need: the
/// method is empty, and the classes that need the work override it.
MethodInstance* create_override(Class* klass, Symbol name, Symbol target_name) {
  auto runtime_class = klass;
  while (!runtime_class->is_runtime_class()) runtime_class = runtime_class->super();
  auto declaration = find_method(runtime_class, name);
  auto target = find_method(runtime_class, target_name);
  bool is_abstract;
  auto result = zone_new<MethodInstance>(declaration->name(),
                                         klass,
                                         declaration->resolution_shape(),
                                         is_abstract = false,
                                         klass->range(),
                                         klass->outline_range());
  result->set_return_type(declaration->return_type());
  auto parameters = copy_parameters(declaration->parameters());
  result->set_parameters(parameters);
  result->set_body(zone_new<Return>(forward(target, parameters), false, klass->range()));
  return result;
}

/// The field of a state that contains its machine.
///
/// The class of a state extends the class with this field.
Field* machine_field_of(Class* state_class) {
  auto result = state_class->super()->fields()[0];
  ASSERT(result->name() == Symbols::machine__);
  return result;
}

Expression* call_with_block(Expression* receiver, Symbol name, Expression* argument, Code* code) {
  CallBuilder builder(code->range());
  if (argument != null) builder.add_argument(argument, Symbol::invalid());
  builder.add_argument(code, Symbol::invalid());
  return builder.call_instance(zone_new<Dot>(receiver, name));
}

}  // Anonymous namespace.

void add_statemachine_events(Program* program) {
  CallVisitor calls;
  program->accept(&calls);

  // The machines that have a state with `run`.
  Set<Class*> machines_with_run;

  for (auto klass : program->classes()) {
    ListBuilder<MethodInstance*> new_methods;
    bool is_state = is_state_class(klass);
    for (auto method : klass->methods()) {
      auto variant_name = calls.existing_variant(method->name());
      bool is_hook = method->statemachine_kind() == StateMachineKind::HOOK ||
          method->statemachine_kind() == StateMachineKind::HOOK_RUN;
      if (is_state && !is_hook) {
        method->replace_name(calls.state_member(method->name()));
      }
      if (!method->has_body()) continue;
      auto range = method->range();

      switch (method->statemachine_kind()) {
        case StateMachineKind::NONE:
        case StateMachineKind::GENERATED:
        case StateMachineKind::EVENT_DEFAULT:
        case StateMachineKind::EVENT_OVERRIDE:
          break;

        case StateMachineKind::HOOK_RUN: {
          new_methods.add(create_override(klass, Symbols::start_run__, Symbols::start_existing_run__));
          machines_with_run.insert(machine_field_of(klass)->type().klass());
          break;
        }

        case StateMachineKind::EVENT:
        case StateMachineKind::EVENT_DISPATCH: {
          if (variant_name.is_valid()) {
            auto body = create_variant(method, variant_name);
            body->set_parameters(method->parameters());
            body->set_body(method->body());
            new_methods.add(body);
            auto parameters = copy_parameters(method->parameters());
            method->replace_parameters(parameters);
            method->replace_body(zone_new<Return>(forward(body, parameters), false, range));
          }
          wrap_body_in_block(method, [&](Code* code) {
            auto self = zone_new<ReferenceLocal>(method->parameters()[0], 0, range);
            return call_with_block(self, Symbols::event__, null, code);
          });
          break;
        }

        case StateMachineKind::STATE_LOCAL:
        case StateMachineKind::STATE_DISPATCHED: {
          if (!variant_name.is_valid()) break;
          auto event = create_variant(method, variant_name);
          auto parameters = copy_parameters(method->parameters());
          event->set_parameters(parameters);
          auto machine_field = machine_field_of(klass);
          auto self = [&](int depth) { return zone_new<ReferenceLocal>(parameters[0], depth, range); };
          auto call = forward(method, parameters);
          if (method->statemachine_kind() == StateMachineKind::STATE_DISPATCHED) {
            // The innermost state decides which implementation is called.
            auto static_call = call->as_CallStatic();
            auto arguments = static_call->arguments();
            auto machine = zone_new<FieldLoad>(self(0), machine_field, range);
            auto innermost = load_active_state(machine, range);
            call = zone_new<CallVirtual>(zone_new<Dot>(innermost, method->name()),
                                    static_call->shape(),
                                    arguments.sublist(1, arguments.length()),
                                    range);
          }
          event->set_body(zone_new<Return>(call, false, range));
          wrap_body_in_block(event, [&](Code* code) {
            auto machine = zone_new<FieldLoad>(self(0), machine_field, range);
            return call_with_block(machine, Symbols::event_in__, self(0), code);
          });
          new_methods.add(event);
          break;
        }

        case StateMachineKind::HOOK: {
          // The code protects itself against exceptions. This way, states without
          // `enter` or `leave` don't need a `try` when the state changes.
          bool is_enter = method->name() == Symbols::enter__;
          ASSERT(is_enter || method->name() == Symbols::leave__);
          auto machine_field = machine_field_of(klass);
          wrap_body_in_block(method, [&](Code* code) {
            auto self = zone_new<ReferenceLocal>(method->parameters()[0], 0, range);
            auto machine = zone_new<FieldLoad>(self, machine_field, range);
            return call_with_block(machine, is_enter ? Symbols::enter_hook__ : Symbols::leave_hook__, null, code);
          });
          break;
        }
      }
    }
    if (new_methods.is_empty()) continue;
    new_methods.add(klass->methods());
    klass->replace_methods(new_methods.build());
  }

  // Only these machines look for code to start when the state changes.
  for (auto machine : machines_with_run) {
    ListBuilder<MethodInstance*> methods;
    methods.add(create_override(machine, Symbols::start_runs__, Symbols::start_existing_runs__));
    methods.add(machine->methods());
    machine->replace_methods(methods.build());
  }
}

} // namespace toit::compiler
} // namespace toit
