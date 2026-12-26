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

#include <algorithm>
#include <functional>
#include <stdarg.h>
#include <string.h>
#include <string>
#include <vector>

#include "map.h"
#include "monitor.h"
#include "resolver.h"
#include "set.h"
#include "zone.h"

namespace toit {
namespace compiler {

// How a statemachine is translated
// --------------------------------
//
//     statemachine Door:
//       open -> none: throw "NOT_ALLOWED"
//       knock: print "knock"
//       initial state closed:
//         open: become opened Time.now
//       state opened since/Time:
//         enter: light.on
//
// is translated to these classes:
//
//     class Door extends __StateMachine__:
//       constructor: __start_: Door.closed this  // At the end of every constructor.
//       open -> none: __state_.open
//       knock: print "knock"
//
//     class Door.<default> extends __State__:    // The super class of all states.
//       __machine_/Door
//       open -> none: throw "NOT_ALLOWED"
//
//     class Door.closed extends Door.<default>:
//       open -> none: become opened Time.now
//
//     class Door.opened extends Door.<default>:
//       since/Time := ?
//       __enter_ -> none: light.on
//
// A state with outer states has a `__parent_`. The events that are implemented by
// one of its outer states are forwarded to it.
//
// The rest needs scopes and is done by the resolver:
// - In the states, `this` is the machine. Names are first searched in the state, then
//   in the outer states, and then in the machine.
// - `become` creates the object of the new state.
//
// Finally, [add_statemachine_events] adds the synchronization.

using namespace ast;

namespace {  // Anonymous.

struct State;

/// The name of a method together with everything that distinguishes overloads.
std::string signature_of(Symbol name, bool is_setter, List<Parameter*> parameters) {
  std::string result = name.c_str();
  if (is_setter) result += "=";
  int unnamed = 0;
  int unnamed_blocks = 0;
  std::vector<std::string> names;
  for (auto parameter : parameters) {
    if (parameter->is_named()) {
      names.push_back(std::string(parameter->is_block() ? " [--" : " --") + parameter->name()->data().c_str());
    } else if (parameter->is_block()) {
      unnamed_blocks++;
    } else {
      unnamed++;
    }
  }
  std::sort(names.begin(), names.end());
  result += " " + std::to_string(unnamed) + " " + std::to_string(unnamed_blocks);
  for (auto& named : names) result += named;
  return result;
}

/// The class with the machine's implementations. Can't clash with the name of a state.
static const char* const INTERNAL_CLASS_NAME = "<default>";

/// A method of a state or of the machine. Fields have two members: a getter and a setter.
struct Member {
  Method* method = null;     // Null for fields and parameters.
  Field* field = null;
  bool is_setter = false;
  ast::Node* node = null;    // For error reporting.
  // Where the method is declared. Null for the machine.
  State* owner = null;
  // The signature including the types that were inherited.
  List<Parameter*> parameters;
  Expression* return_type = null;
  bool is_abstract = false;

  Symbol name() const { return field != null ? field->name()->data() : method->safe_name()->data(); }
  std::string signature() const { return signature_of(name(), is_setter, parameters); }
};

struct State {
  Class* source;
  State* outer;
  // Symbols are compared by identity. There must only be one for each class.
  Symbol class_name = Symbol::invalid();
  StateInfo* info = zone_new<StateInfo>();
  std::vector<State*> inner;
  State* initial = null;
  Map<std::string, Member> members;
  std::vector<Method*> hooks;
  bool is_entered = false;

  Symbol name() const { return source->name()->data(); }
};

/// Finds the states that are entered by `become`.
class BecomeCollector : public TraversingVisitor {
 public:
  void visit_Become(Become* node) {
    TraversingVisitor::visit_Become(node);
    if (node->state() != null) names.insert(node->state()->data());
  }
  Set<Symbol> names;
};

template<typename T> T* with_range(T* node, Source::Range range) {
  node->set_range(range);
  return node;
}

Identifier* identifier(Symbol name, Source::Range range) {
  return with_range(zone_new<Identifier>(name), range);
}

bool is_hook(Symbol name) {
  return name == Symbols::enter || name == Symbols::leave || name == Symbols::run;
}

bool is_none(Expression* type) {
  return type != null && type->is_Identifier() && type->as_Identifier()->data() == Symbols::none;
}

/// Copies a type, but without the marker for the LSP. Otherwise, there would be
///   several results. Errors are only reported for the original.
Expression* copy_type(Expression* type) {
  if (type == null) return null;
  auto range = type->selection_range();
  if (type->is_Identifier()) {
    auto result = identifier(type->as_Identifier()->data(), range);
    result->mark_as_copy();
    return result;
  }
  if (type->is_Nullable()) {
    return with_range(zone_new<Nullable>(copy_type(type->as_Nullable()->type())), range);
  }
  if (type->is_Dot()) {
    auto dot = type->as_Dot();
    auto name = identifier(dot->name()->data(), dot->name()->selection_range());
    name->mark_as_copy();
    return with_range(zone_new<Dot>(copy_type(dot->receiver()), name), range);
  }
  return type;
}

class Translator {
 public:
  Translator(Class* machine, Diagnostics* diagnostics)
      : machine_(machine)
      , diagnostics_(diagnostics)
      , range_(machine->name()->selection_range()) {}

  List<Class*> translate();

 private:
  Class* machine_;
  Diagnostics* diagnostics_;
  Source::Range range_;

  StateInfo* info_ = zone_new<StateInfo>();
  State* initial_ = null;
  std::vector<State*> states_;  // Outer states are before their inner states.
  Map<std::string, Member> events_;
  Map<Symbol, Declaration*> fields_;
  // The signatures of the methods for which it depends on the innermost state what
  //   has to be called. Contains the events, and the methods of outer states.
  Set<std::string> dispatched_events_;
  Map<State*, Set<std::string>> dispatched_locals_;

  void collect_machine();
  void collect_state(Class* source, State* outer);
  void collect_members(State* state);
  void collect_field(State* state, Field* field);
  void collect_method(State* state, Method* method);
  void check_abstract(State* state);
  void check_entered();

  Class* create_machine();
  Class* create_root();
  Class* create_state(State* state);

  /// The implementation that the state gets from one of its outer states.
  /// Null, if the machine's default is used.
  Member* find_outer(State* state, const std::string& signature);

  Symbol create_class_name(const char* state) {
    auto name = machine_->name()->data();
    return Symbol::synthetic(std::string(name.is_valid() ? name.c_str() : "") + "." + state);
  }

  Method* create_method(Symbol name,
                        Source::Range range,
                        Expression* return_type,
                        bool is_setter,
                        List<Parameter*> parameters,
                        List<Expression*> body,
                        StateMachineKind kind);
  Method* create_forwarder(Member* target, Expression* receiver);
  Method* create_missing(Member* declaration);
  List<Expression*> forward_to(Expression* receiver,
                               Symbol name,
                               bool is_setter,
                               List<Parameter*> parameters,
                               Expression* return_type,
                               Source::Range range);
  List<Parameter*> copy_parameters(List<Parameter*> parameters, bool only_names = false);
  Class* create_class(Identifier* name,
                      Symbol super,
                      List<Declaration*> members,
                      Class::Kind kind,
                      StateInfo* info);

  void report_error(ast::Node* node, const char* format, ...);
  void report_error_with_note(ast::Node* node, ast::Node* other, const char* note, const char* format, ...);
  void report_duplicate(State* state, const std::string& signature, Declaration* declaration);
};

void Translator::report_error(ast::Node* node, const char* format, ...) {
  va_list arguments;
  va_start(arguments, format);
  diagnostics_->report_error(node->selection_range(), format, arguments);
  va_end(arguments);
}

void Translator::report_error_with_note(ast::Node* node,
                                        ast::Node* other,
                                        const char* note,
                                        const char* format, ...) {
  diagnostics_->start_group();
  va_list arguments;
  va_start(arguments, format);
  diagnostics_->report_error(node->selection_range(), format, arguments);
  va_end(arguments);
  diagnostics_->report_note(other->selection_range(), "%s", note);
  diagnostics_->end_group();
}

void Translator::report_duplicate(State* state, const std::string& signature, Declaration* declaration) {
  auto& other = state->members.at(signature);
  report_error_with_note(declaration, other.node, "Other declaration",
                         "The state already has a member '%s'", other.name().c_str());
}

void Translator::collect_machine() {
  for (auto member : machine_->members()) {
    if (!member->name_or_dot()->is_Identifier()) continue;  // A named constructor.
    auto name = member->name_or_dot()->as_Identifier()->data();
    if (!name.is_valid() || name == Symbols::constructor) continue;
    if (is_hook(name)) {
      report_error(member,
                   "Statemachines can't have a member called '%s', as it has a special meaning in states",
                   name.c_str());
      continue;
    }
    if (member->is_Field()) {
      if (!member->as_Field()->is_static()) fields_[name] = member;
      continue;
    }
    auto method = member->as_Method();
    if (method->is_static()) continue;
    if (method->is_abstract() && method->body() != null) {
      report_error(member, "Abstract members can't have bodies");
    }
    Member event;
    event.method = method;
    event.is_setter = method->is_setter();
    event.node = method;
    event.parameters = method->parameters();
    event.return_type = method->return_type();
    event.is_abstract = method->is_abstract();
    auto signature = signature_of(name, method->is_setter(), method->parameters());
    // Duplicates are reported by the resolver.
    if (!events_.contains_key(signature)) events_[signature] = event;
    if (method->is_abstract()) dispatched_events_.insert(signature);
  }
}

void Translator::collect_state(Class* source, State* outer) {
  auto name = source->name()->data();
  for (auto other : states_) {
    if (name.is_valid() && other->name() == name) {
      report_error_with_note(source, other->source, "Other state with this name",
                             "The statemachine already has a state '%s'", name.c_str());
      break;
    }
  }
  if (Symbols::is_reserved(name)) report_error(source, "Can't use '%s' as name for a state", name.c_str());

  auto state = zone_new<State>();
  state->source = source;
  state->outer = outer;
  state->class_name = create_class_name(name.is_valid() ? name.c_str() : "");
  states_.push_back(state);
  if (outer != null) outer->inner.push_back(state);
  auto info = state->info;
  info->name = name;
  info->source = source;
  info->machine = info_;
  info->outer = outer == null ? null : outer->info;
  for (auto parameter : source->parameters()) {
    if (parameter->default_value() == null) info->has_parameters = true;
  }

  if (source->is_initial()) {
    if (info->has_parameters) {
      report_error(source->parameters()[0],
                   "The initial state '%s' can't have parameters without default value",
                   name.c_str());
    }
    State** initial = outer == null ? &initial_ : &outer->initial;
    if (*initial != null) {
      report_error_with_note(source, (*initial)->source, "Other initial state",
                             "There can only be one initial state");
    } else {
      *initial = state;
      (outer == null ? info_ : outer->info)->initial = info;
    }
  }

  // The outer state's members must be known, to be able to find out what is overridden.
  collect_members(state);
  for (auto inner : source->states()) collect_state(inner, state);
}

void Translator::collect_members(State* state) {
  for (auto parameter : state->source->parameters()) {
    if (parameter->is_block()) {
      report_error(parameter, "Parameters of states can't be blocks");
      continue;
    }
    if (parameter->is_field_storing()) {
      report_error(parameter, "Parameters of states are fields. The '.' isn't necessary");
    }
    // The resolver reports duplicated parameters.
    auto name = parameter->name()->data();
    if (name.is_valid() && state->members.contains_key(signature_of(name, false, List<Parameter*>()))) continue;
    auto undefined = with_range(zone_new<LiteralUndefined>(), parameter->selection_range());
    auto field = with_range(zone_new<Field>(parameter->name(), parameter->type(), undefined,
                                       false,  // Not static.
                                       false,  // Not abstract.
                                       false,  // Not final.
                                       Source::Range::invalid()),
                            parameter->name()->selection_range());
    field->set_outline_range(parameter->name()->selection_range());
    collect_field(state, field);
  }
  for (auto member : state->source->members()) {
    if (!member->name_or_dot()->is_Identifier() ||
        member->name_or_dot()->as_Identifier()->data() == Symbols::constructor) {
      report_error(member, "States can't have constructors. Use 'enter' instead");
      continue;
    }
    bool is_static = member->is_Field() ? member->as_Field()->is_static() : member->as_Method()->is_static();
    if (is_static) {
      report_error(member, "States can't have static members");
      continue;
    }
    if (!member->is_Field()) {
      collect_method(state, member->as_Method());
      continue;
    }
    auto field = member->as_Field();
    if (field->is_abstract()) report_error(field, "Fields can't be abstract");
    if (field->initializer() == null || field->initializer()->is_LiteralUndefined()) {
      report_error(field, "Fields of states must have an initial value. Use a parameter instead");
    }
    collect_field(state, field);
  }
}

void Translator::collect_field(State* state, Field* field) {
  auto name = field->name()->data();
  if (!name.is_valid()) return;
  if (is_hook(name)) {
    report_error(field, "Can't use '%s' as name for a field of a state", name.c_str());
    return;
  }
  auto probe = fields_.find(name);
  if (probe != fields_.end()) {
    report_error_with_note(field, probe->second, "Field of the statemachine",
                           "'%s' has the same name as a field of the statemachine", name.c_str());
    return;
  }

  // As in normal classes, a field implements a getter and a setter.
  std::vector<Member> accessors;
  for (bool is_setter : {false, true}) {
    Member member;
    member.field = field;
    member.is_setter = is_setter;
    member.node = field;
    member.owner = state;
    if (is_setter) {
      auto range = field->selection_range();
      auto value = with_range(zone_new<Parameter>(identifier(Symbol::synthetic("<value>"), range),
                                             field->type(),
                                             static_cast<Expression*>(null),
                                             false, false, false),
                              range);
      member.parameters = ListBuilder<Parameter*>::build(value);
    } else {
      member.return_type = field->type();
    }
    if (state->members.contains_key(member.signature())) {
      report_duplicate(state, member.signature(), field);
      return;
    }
    accessors.push_back(member);
  }

  for (auto& member : accessors) {
    auto signature = member.signature();
    for (auto outer = state->outer; outer != null; outer = outer->outer) {
      auto found = outer->members.find(signature);
      if (found == outer->members.end()) continue;
      if (found->second.field != null) {
        report_error_with_note(field, found->second.node, "Field of the outer state",
                               "'%s' has the same name as a field of the outer state '%s'",
                               name.c_str(), outer->name().c_str());
        return;
      }
      member.owner = found->second.owner;
      break;
    }
    if (member.owner == state && events_.contains_key(signature)) member.owner = null;
    if (member.owner == null) {
      dispatched_events_.insert(signature);
    } else if (member.owner != state) {
      dispatched_locals_[member.owner].insert(signature);
    }
    state->members[signature] = member;
  }
}

void Translator::collect_method(State* state, Method* method) {
  auto name = method->safe_name()->data();
  if (!name.is_valid()) return;
  if (is_operator_name(name)) {
    report_error(method, "States can't have operators. Call a normal method in the operator of the statemachine");
    return;
  }
  if (method->is_abstract() && method->body() != null) {
    report_error(method, "Abstract members can't have bodies");
  }
  if (is_hook(name)) {
    if (method->is_setter() || !method->parameters().is_empty()) {
      report_error(method, "'%s' can't have parameters", name.c_str());
    } else if (method->is_abstract()) {
      report_error(method, "'%s' can't be abstract", name.c_str());
    } else {
      if (method->return_type() != null && !is_none(method->return_type())) {
        report_error(method->return_type(), "'%s' can't return a value", name.c_str());
      }
      for (auto other : state->hooks) {
        if (other->safe_name()->data() != name) continue;
        report_error_with_note(method, other, "Other declaration",
                               "The state already has '%s'", name.c_str());
        return;
      }
      state->hooks.push_back(method);
    }
    return;
  }
  auto field = fields_.find(name);
  if (field != fields_.end()) {
    report_error_with_note(method, field->second, "Field of the statemachine",
                           "'%s' has the same name as a field of the statemachine", name.c_str());
    return;
  }

  auto method_parameters = method->parameters();
  for (auto parameter : method->parameters()) {
    if (!parameter->is_field_storing()) continue;
    report_error(parameter, "Field-storing parameters aren't allowed in states");
    method_parameters = copy_parameters(method->parameters(), true);
  }

  auto signature = signature_of(name, method->is_setter(), method_parameters);
  // Find the declaration with the same name, and preferably the same signature.
  Member* declaration = null;
  Member* same_name = null;
  auto search = [&](Map<std::string, Member>& members) {
    for (auto& other : members.keys()) {
      auto& member = members.at(other);
      if (other == signature) {
        declaration = &member;
        return;
      }
      if (member.name() == name && member.is_setter == method->is_setter()) same_name = &member;
    }
  };
  for (auto outer = state->outer; outer != null && declaration == null; outer = outer->outer) {
    search(outer->members);
  }
  if (declaration == null) search(events_);
  if (declaration == null && same_name != null) {
    report_error_with_note(method, same_name->node, "Declaration",
                           "'%s' has different parameters than its declaration outside of the state",
                           name.c_str());
    return;
  }
  if (declaration != null && declaration->field != null) {
    report_error_with_note(method, declaration->node, "Field of the outer state",
                           "'%s' has the same name as a field of the outer state '%s'",
                           name.c_str(), declaration->owner == null
                               ? state->outer->name().c_str()
                               : declaration->owner->name().c_str());
    return;
  }

  if (declaration == null && name == Symbols::stringify && method->parameters().is_empty()) {
    // All objects have this method. Nobody would notice that it's not the one of the machine.
    report_error(method, "States can only implement 'stringify' if the statemachine declares it");
    return;
  }

  Member member;
  member.method = method;
  member.is_setter = method->is_setter();
  member.node = method;
  member.parameters = method_parameters;
  member.return_type = method->return_type();
  member.owner = state;
  member.is_abstract = method->is_abstract();
  if (declaration != null) {
    member.owner = declaration->owner;
    if (member.return_type == null) member.return_type = copy_type(declaration->return_type);
    // Parameters without type have the one of the declaration.
    ListBuilder<Parameter*> parameters;
    int unnamed = 0;
    int unnamed_blocks = 0;
    for (auto parameter : method->parameters()) {
      if (parameter->default_value() != null) {
        report_error(parameter,
                     "The default value of '%s' belongs to the declaration outside of the state",
                     parameter->name()->data().c_str());
      }
      Parameter* declared = null;
      int position = parameter->is_named() ? -1 : (parameter->is_block() ? unnamed_blocks++ : unnamed++);
      for (auto other : declaration->parameters) {
        if (other->is_named() != parameter->is_named() || other->is_block() != parameter->is_block()) continue;
        if (parameter->is_named()) {
          if (other->name()->data() != parameter->name()->data()) continue;
        } else if (position-- != 0) {
          continue;
        }
        declared = other;
        break;
      }
      ASSERT(declared != null);
      if (declaration->owner != null && declared->default_value() != null) {
        // Only the methods of the machine are split into a part that computes the default
        //   values, and a part that calls the implementation of the active state.
        report_error_with_note(parameter, declared, "Default value",
                               "Inner states can't override methods with default values. "
                               "Declare '%s' in the statemachine instead",
                               name.c_str());
      }
      auto type = parameter->type();
      if (type == null) type = copy_type(declared->type());
      auto typed = with_range(zone_new<Parameter>(parameter->name(), type,
                                             // The machine's method has already replaced
                                             // missing arguments.
                                             static_cast<Expression*>(null),
                                             parameter->is_named(),
                                             false,  // Not field-storing.
                                             parameter->is_block()),
                              parameter->selection_range());
      typed->set_migration_types(parameter->migration_types());
      parameters.add(typed);
    }
    member.parameters = parameters.build();
  }
  if (member.owner == null) {
    dispatched_events_.insert(signature);
  } else if (member.owner != state || member.is_abstract) {
    dispatched_locals_[member.owner].insert(signature);
  }
  if (state->members.contains_key(signature)) {
    report_duplicate(state, signature, method);
    return;
  }
  state->members[signature] = member;
}

Member* Translator::find_outer(State* state, const std::string& signature) {
  for (auto outer = state->outer; outer != null; outer = outer->outer) {
    auto probe = outer->members.find(signature);
    if (probe != outer->members.end()) return &probe->second;
  }
  return null;
}

/// Checks that a state in which the machine can be implements all abstract methods.
void Translator::check_abstract(State* state) {
  if (!state->inner.empty()) return;
  Set<std::string> checked;
  std::vector<Member*> missing;
  auto check = [&](Map<std::string, Member>& members) {
    for (auto& signature : members.keys()) {
      // Only the innermost implementation counts.
      if (checked.contains(signature)) continue;
      checked.insert(signature);
      auto& member = members.at(signature);
      if (member.is_abstract) missing.push_back(&member);
    }
  };
  for (auto current = state; current != null; current = current->outer) check(current->members);
  check(events_);
  if (missing.empty()) return;
  diagnostics_->start_group();
  report_error(state->source, "State '%s' is missing implementations", state->name().c_str());
  for (auto member : missing) {
    diagnostics_->report_note(member->node->selection_range(),
                              "Missing implementation for '%s'",
                              member->name().c_str());
  }
  diagnostics_->end_group();
}

void Translator::check_entered() {
  BecomeCollector collector;
  machine_->accept(&collector);
  std::function<void (State*)> enter = [&](State* state) {
    for (auto outer = state; outer != null; outer = outer->outer) outer->is_entered = true;
    if (state->initial != null) enter(state->initial);
  };
  if (initial_ != null) enter(initial_);
  for (auto state : states_) {
    if (collector.names.contains(state->name())) enter(state);
  }
  for (auto state : states_) {
    // One warning is enough if the outer state isn't entered either.
    if (state->is_entered || !state->name().is_valid()) continue;
    if (state->outer != null && !state->outer->is_entered) continue;
    diagnostics_->report_warning(state->source->selection_range(),
                                 "State '%s' is never entered", state->name().c_str());
  }
}

List<Parameter*> Translator::copy_parameters(List<Parameter*> parameters, bool only_names) {
  auto result = ListBuilder<Parameter*>::allocate(parameters.length());
  for (int i = 0; i < parameters.length(); i++) {
    auto parameter = parameters[i];
    auto range = parameter->selection_range();
    auto name = parameter->name()->data();
    if (name == Symbols::_ && only_names) name = Symbol::synthetic("<parameter-" + std::to_string(i) + ">");
    result[i] = with_range(zone_new<Parameter>(identifier(name, parameter->name()->selection_range()),
                                          copy_type(parameter->type()),
                                          static_cast<Expression*>(null),
                                          parameter->is_named(),
                                          parameter->is_field_storing() && !only_names,
                                          parameter->is_block()),
                           range);
  }
  return result;
}

Method* Translator::create_method(Symbol name,
                                  Source::Range range,
                                  Expression* return_type,
                                  bool is_setter,
                                  List<Parameter*> parameters,
                                  List<Expression*> body,
                                  StateMachineKind kind) {
  auto sequence = with_range(zone_new<Sequence>(body), range);
  auto result = with_range(zone_new<Method>(identifier(name, range),
                                       return_type,
                                       is_setter,
                                       false,  // Not static.
                                       false,  // Not abstract.
                                       parameters,
                                       sequence,
                                       Source::Range::invalid()),
                           range);
  result->set_outline_range(range);
  result->set_statemachine_kind(kind);
  return result;
}

/// Calls the method on the receiver, and returns its result.
List<Expression*> Translator::forward_to(Expression* receiver,
                                         Symbol name,
                                         bool is_setter,
                                         List<Parameter*> parameters,
                                         Expression* return_type,
                                         Source::Range range) {
  Expression* target = with_range(zone_new<Dot>(receiver, identifier(name, range)), range);
  ListBuilder<Expression*> arguments;
  for (auto parameter : parameters) {
    auto parameter_name = parameter->name()->data();
    Expression* argument = identifier(parameter_name, range);
    if (parameter->is_named()) {
      argument = with_range(zone_new<NamedArgument>(identifier(parameter_name, range), false, argument), range);
    }
    arguments.add(argument);
  }
  Expression* call;
  if (is_setter) {
    if (arguments.length() != 1) return List<Expression*>();  // Already reported as error.
    call = with_range(zone_new<Binary>(Token::ASSIGN, target, arguments.build()[0]), range);
  } else if (arguments.length() == 0) {
    call = target;
  } else {
    call = with_range(zone_new<Call>(target, arguments.build(), false), range);
  }
  if (!is_setter && !is_none(return_type)) call = with_range(zone_new<Return>(call), range);
  return ListBuilder<Expression*>::build(call);
}

Method* Translator::create_forwarder(Member* target, Expression* receiver) {
  auto name = target->name();
  auto range = target->node->selection_range();
  auto parameters = copy_parameters(target->parameters, true);
  return create_method(name, range, copy_type(target->return_type), target->is_setter, parameters,
                       forward_to(receiver, name, target->is_setter, parameters, target->return_type, range),
                       StateMachineKind::GENERATED);
}

/// The implementation of an abstract method in a state that has inner states.
///
/// It can only be called while there is no active inner state.
Method* Translator::create_missing(Member* declaration) {
  auto name = declaration->name();
  auto range = declaration->node->selection_range();
  Expression* self = identifier(Symbols::this_, range);
  Expression* call = with_range(zone_new<Dot>(self, identifier(Symbols::no_inner_state__, range)), range);
  if (!is_none(declaration->return_type)) call = with_range(zone_new<Return>(call), range);
  return create_method(name, range, copy_type(declaration->return_type),
                       declaration->is_setter,
                       copy_parameters(declaration->parameters),
                       ListBuilder<Expression*>::build(call),
                       StateMachineKind::GENERATED);
}

Class* Translator::create_class(Identifier* name,
                                Symbol super,
                                List<Declaration*> members,
                                Class::Kind kind,
                                StateInfo* info) {
  auto range = name->selection_range();
  Expression* super_type = super.is_valid() ? identifier(super, range) : null;
  auto result = with_range(zone_new<Class>(name,
                                      super_type,
                                      List<Expression*>(),
                                      List<Expression*>(),
                                      members,
                                      kind,
                                      false,  // Not abstract.
                                      Source::Range::invalid()),
                           range);
  result->set_outline_range(range);
  result->set_state_info(info);
  info->klass = result;
  return result;
}

Class* Translator::create_machine() {
  ListBuilder<Declaration*> members;
  bool has_constructor = false;

  auto start = [&](Source::Range range) -> Expression* {
    return with_range(zone_new<Become>(static_cast<Identifier*>(null), List<Expression*>()), range);
  };

  for (auto member : machine_->members()) {
    if (member->is_Field()) {
      members.add(member);
      continue;
    }
    auto method = member->as_Method();
    bool is_constructor = method->name_or_dot()->is_Dot() ||
        method->safe_name()->data() == Symbols::constructor;
    if (is_constructor && !has_explicit_return(method) && method->body() != null) {
      // The machine enters its initial state at the end of the constructor.
      has_constructor = true;
      ListBuilder<Expression*> body;
      body.add(method->body()->expressions());
      if (initial_ != null) body.add(start(method->selection_range()));
      auto sequence = with_range(zone_new<Sequence>(body.build()), method->body()->selection_range());
      auto constructor = with_range(zone_new<Method>(method->name_or_dot(),
                                                method->return_type(),
                                                method->is_setter(),
                                                method->is_static(),
                                                method->is_abstract(),
                                                method->parameters(),
                                                sequence,
                                                Source::Range::invalid()),
                                    method->selection_range());
      constructor->set_toitdoc(method->toitdoc());
      constructor->set_outline_range(method->outline_range());
      members.add(constructor);
      continue;
    }
    if (is_constructor || method->is_static()) {
      members.add(method);
      continue;
    }
    auto name = method->safe_name()->data();
    auto signature = name.is_valid()
        ? signature_of(name, method->is_setter(), method->parameters())
        : std::string();
    if (!dispatched_events_.contains(signature) || events_.at(signature).method != method) {
      method->set_statemachine_kind(StateMachineKind::EVENT);
      members.add(method);
      continue;
    }
    // Parameters that can't be referenced need a name.
    auto parameters = ListBuilder<Parameter*>::allocate(method->parameters().length());
    for (int i = 0; i < parameters.length(); i++) {
      auto parameter = method->parameters()[i];
      if (parameter->name()->data() == Symbols::_) {
        auto fresh = Symbol::synthetic("<parameter-" + std::to_string(i) + ">");
        parameters[i] = with_range(zone_new<Parameter>(identifier(fresh, parameter->name()->selection_range()),
                                                  parameter->type(),
                                                  parameter->default_value(),
                                                  parameter->is_named(),
                                                  parameter->is_field_storing(),
                                                  parameter->is_block()),
                                   parameter->selection_range());
      } else {
        parameters[i] = parameter;
      }
    }
    auto range = method->selection_range();
    auto state = with_range(zone_new<Dot>(identifier(Symbols::this_, range), identifier(Symbols::state__, range)), range);
    auto body = forward_to(state, name, method->is_setter(), parameters, method->return_type(), range);
    auto dispatch = with_range(zone_new<Method>(method->name_or_dot(),
                                           method->return_type(),
                                           method->is_setter(),
                                           false,  // Not static.
                                           false,  // Not abstract.
                                           parameters,
                                           with_range(zone_new<Sequence>(body), range),
                                           Source::Range::invalid()),
                               range);
    dispatch->set_toitdoc(method->toitdoc());
    dispatch->set_outline_range(method->outline_range());
    dispatch->set_statemachine_kind(StateMachineKind::EVENT_DISPATCH);
    members.add(dispatch);
  }
  if (!has_constructor && initial_ != null) {
    auto body = ListBuilder<Expression*>::build(start(range_));
    auto constructor = create_method(Symbols::constructor, range_, null, false, List<Parameter*>(), body,
                                     StateMachineKind::GENERATED);
    members.add(constructor);
  }
  auto result = with_range(zone_new<Class>(machine_->name(),
                                      machine_->super(),
                                      machine_->interfaces(),
                                      machine_->mixins(),
                                      members.build(),
                                      Class::STATEMACHINE,
                                      false,  // Not abstract.
                                      Source::Range::invalid()),
                           machine_->selection_range());
  result->set_toitdoc(machine_->toitdoc());
  result->set_outline_range(machine_->outline_range());
  result->set_state_info(info_);
  info_->klass = result;
  info_->source = machine_;
  return result;
}

/// Creates the class that all states extend.
///
/// It contains what the machine does if the states don't implement an event.
Class* Translator::create_root() {
  ListBuilder<Declaration*> members;
  auto field = with_range(zone_new<Field>(identifier(Symbols::machine__, range_),
                                     identifier(machine_->name()->data(), range_),
                                     static_cast<Expression*>(null),
                                     false,  // Not static.
                                     false,  // Not abstract.
                                     true,   // Final.
                                     Source::Range::invalid()),
                          range_);
  field->set_outline_range(range_);
  members.add(field);
  auto parameter = with_range(zone_new<Parameter>(identifier(Symbols::machine__, range_),
                                             static_cast<Expression*>(null),
                                             static_cast<Expression*>(null),
                                             false,  // Not named.
                                             true,   // Field-storing.
                                             false), // Not a block.
                              range_);
  members.add(create_method(Symbols::constructor, range_, null, false,
                            ListBuilder<Parameter*>::build(parameter),
                            List<Expression*>(),
                            StateMachineKind::GENERATED));
  for (auto& signature : events_.keys()) {
    if (!dispatched_events_.contains(signature)) continue;
    auto& event = events_.at(signature);
    if (event.is_abstract) {
      members.add(create_missing(&event));
      continue;
    }
    auto method = event.method;
    auto range = method->selection_range();
    auto copy = with_range(zone_new<Method>(identifier(method->safe_name()->data(), range),
                                       copy_type(method->return_type()),
                                       method->is_setter(),
                                       false,  // Not static.
                                       false,  // Not abstract.
                                       copy_parameters(method->parameters()),
                                       method->body(),
                                       Source::Range::invalid()),
                           range);
    copy->set_outline_range(range);
    copy->set_statemachine_kind(StateMachineKind::EVENT_DEFAULT);
    members.add(copy);
  }
  auto root_info = zone_new<StateInfo>();
  root_info->machine = info_;
  auto root = create_class(identifier(create_class_name(INTERNAL_CLASS_NAME), range_), Symbol::invalid(),
                           members.build(), Class::STATE, root_info);
  info_->root = root;
  return root;
}

Class* Translator::create_state(State* state) {
  auto source = state->source;
  auto range = source->selection_range();
  ListBuilder<Declaration*> members;
  ListBuilder<Parameter*> constructor_parameters;
  ListBuilder<Expression*> constructor_body;

  auto add_parameter = [&](Symbol name, Identifier* type) {
    constructor_parameters.add(with_range(zone_new<Parameter>(identifier(name, range),
                                                         type,
                                                         static_cast<Expression*>(null),
                                                         false, false, false),
                                          range));
  };
  auto assign = [&](Identifier* name, Expression* value) {
    auto left = identifier(name->data(), name->selection_range());
    constructor_body.add(with_range(zone_new<Binary>(Token::ASSIGN, left, value), name->selection_range()));
  };

  add_parameter(Symbols::machine_param, identifier(machine_->name()->data(), range_));
  if (state->outer != null) {
    auto outer_class = identifier(state->outer->class_name, state->outer->source->selection_range());
    add_parameter(Symbols::parent_param, outer_class);
    auto field = with_range(zone_new<Field>(identifier(Symbols::parent__, range),
                                       outer_class,
                                       static_cast<Expression*>(null),
                                       false,  // Not static.
                                       false,  // Not abstract.
                                       true,   // Final.
                                       Source::Range::invalid()),
                            range);
    field->set_outline_range(range);
    members.add(field);
    assign(field->name(), identifier(Symbols::parent_param, range));
  }

  // The fields. They are initialized in the constructor, so that they can use the parameters.
  for (auto parameter : source->parameters()) {
    if (parameter->is_block()) continue;  // Already reported as error.
    auto name = parameter->name();
    constructor_parameters.add(with_range(zone_new<Parameter>(identifier(name->data(), name->selection_range()),
                                                         static_cast<Expression*>(null),
                                                         parameter->default_value(),
                                                         parameter->is_named(),
                                                         true,    // Field-storing.
                                                         false),  // Not a block.
                                          parameter->selection_range()));
  }
  for (auto& signature : state->members.keys()) {
    auto& member = state->members.at(signature);
    if (member.field == null || member.is_setter) continue;
    auto field = member.field;
    auto initializer = field->initializer();
    bool is_parameter = false;
    for (auto parameter : source->parameters()) {
      if (parameter->name() == field->name()) is_parameter = true;
    }
    if (!is_parameter) {
      if (initializer == null || initializer->is_LiteralUndefined()) {
        // Already reported.
        initializer = with_range(zone_new<Error>(), field->selection_range());
      }
      auto name = field->name();
      auto undefined = with_range(zone_new<LiteralUndefined>(), name->selection_range());
      auto uninitialized = with_range(zone_new<Field>(name, field->type(), undefined,
                                                 false,  // Not static.
                                                 false,  // Not abstract.
                                                 field->is_final(),
                                                 Source::Range::invalid()),
                                      field->selection_range());
      uninitialized->set_toitdoc(field->toitdoc());
      uninitialized->set_outline_range(field->outline_range());
      field = uninitialized;
      assign(name, initializer);
    }
    members.add(field);
  }
  auto machine_argument = ListBuilder<Expression*>::build(identifier(Symbols::machine_param, range));
  constructor_body.add(with_range(zone_new<Call>(identifier(Symbols::super, range), machine_argument, false), range));
  members.add(create_method(Symbols::constructor, range, null, false,
                            constructor_parameters.build(),
                            constructor_body.build(),
                            StateMachineKind::GENERATED));

  // The methods.
  auto add_method = [&](Method* method,
                        Symbol name,
                        Expression* return_type,
                        List<Parameter*> parameters,
                        StateMachineKind kind) {
    auto ast_name = method->safe_name();
    if (ast_name->data() != name) ast_name = identifier(name, ast_name->selection_range());
    auto copy = with_range(zone_new<Method>(ast_name, return_type, method->is_setter(),
                                       false,  // Not static.
                                       false,  // Not abstract.
                                       parameters,
                                       method->body(),
                                       Source::Range::invalid()),
                           method->selection_range());
    copy->set_toitdoc(method->toitdoc());
    copy->set_outline_range(method->outline_range());
    copy->set_statemachine_kind(kind);
    members.add(copy);
  };

  for (auto hook : state->hooks) {
    auto name = hook->safe_name()->data();
    auto hook_range = hook->selection_range();
    if (name == Symbols::run) {
      add_method(hook, Symbols::run__, identifier(Symbols::none, hook_range), List<Parameter*>(),
                 StateMachineKind::HOOK_RUN);
      auto task = with_range(zone_new<Field>(identifier(Symbols::run_task__, hook_range),
                                        static_cast<Expression*>(null),
                                        with_range(zone_new<LiteralNull>(), hook_range),
                                        false,  // Not static.
                                        false,  // Not abstract.
                                        false,  // Not final.
                                        Source::Range::invalid()),
                             hook_range);
      task->set_outline_range(hook_range);
      members.add(task);
    } else {
      add_method(hook, name == Symbols::enter ? Symbols::enter__ : Symbols::leave__,
                 identifier(Symbols::none, hook_range), List<Parameter*>(),
                 StateMachineKind::HOOK);
    }
  }
  for (auto& signature : state->members.keys()) {
    auto& member = state->members.at(signature);
    if (member.method == null) continue;
    auto kind = StateMachineKind::STATE_LOCAL;
    if (member.owner == null) {
      kind = StateMachineKind::EVENT_OVERRIDE;
    } else if (dispatched_locals_[member.owner].contains(signature)) {
      kind = StateMachineKind::STATE_DISPATCHED;
    }
    if (member.is_abstract) {
      auto missing = create_missing(&member);
      missing->set_toitdoc(member.method->toitdoc());
      missing->set_outline_range(member.method->outline_range());
      missing->set_statemachine_kind(kind);
      members.add(missing);
    } else {
      add_method(member.method, member.name(), member.return_type, member.parameters, kind);
    }
  }

  // What the outer states implement.
  if (state->outer != null) {
    auto add_forwarder = [&](const std::string& signature) {
      if (state->members.contains_key(signature)) return;
      auto target = find_outer(state, signature);
      if (target == null) return;  // The machine's default is inherited.
      if (target->is_abstract) {
        // Only possible in states that aren't the innermost one.
        members.add(create_missing(target));
      } else {
        members.add(create_forwarder(target, identifier(Symbols::parent__, range)));
      }
    };
    for (auto& signature : dispatched_events_) add_forwarder(signature);
    for (auto outer = state->outer; outer != null; outer = outer->outer) {
      if (!dispatched_locals_.contains_key(outer)) continue;
      for (auto& signature : dispatched_locals_.at(outer)) add_forwarder(signature);
    }
  }

  auto name = identifier(state->class_name, range);
  if (source->name()->is_LspSelection()) name = with_range(zone_new<LspSelection>(state->class_name), range);
  auto result = create_class(name, info_->root->name()->data(),
                             members.build(), Class::STATE, state->info);
  result->set_toitdoc(source->toitdoc());
  result->set_outline_range(source->outline_range());
  return result;
}

List<Class*> Translator::translate() {
  info_->machine = info_;
  collect_machine();
  for (auto source : machine_->states()) collect_state(source, null);

  if (initial_ == null && machine_->name()->data().is_valid()) {
    report_error(machine_, "The statemachine '%s' has no initial state", machine_->name()->data().c_str());
  }
  for (auto state : states_) check_abstract(state);
  check_entered();

  ListBuilder<StateInfo*> infos;
  for (auto state : states_) infos.add(state->info);
  info_->states = infos.build();

  ListBuilder<Class*> result;
  result.add(create_machine());
  result.add(create_root());
  for (auto state : states_) result.add(create_state(state));
  return result.build();
}

}  // Anonymous namespace.

List<ast::Class*> translate_statemachine(ast::Class* machine, Diagnostics* diagnostics) {
  Translator translator(machine, diagnostics);
  return translator.translate();
}

bool is_state_class(ir::Class* klass) {
  // Other classes can't have a '.' in their name.
  return klass->name().is_valid() && strchr(klass->name().c_str(), '.') != null;
}

bool is_internal_state_class(ir::Class* klass) {
  return is_state_class(klass) && strstr(klass->name().c_str(), INTERNAL_CLASS_NAME) != null;
}

bool is_internal_state_member(ir::Class* holder, ir::Node* member) {
  if (!is_state_class(holder)) return false;
  if (member->is_FieldStub()) member = member->as_FieldStub()->field();
  if (member->is_Method()) return member->as_Method()->statemachine_kind() == StateMachineKind::GENERATED;
  auto name = member->as_Field()->name();
  return name == Symbols::machine__ || name == Symbols::parent__ || name == Symbols::run_task__;
}

Symbol state_method_source_name(ir::Method* method) {
  switch (method->statemachine_kind()) {
    case StateMachineKind::HOOK:
      return method->name() == Symbols::enter__ ? Symbols::enter : Symbols::leave;
    case StateMachineKind::HOOK_RUN:
      return Symbols::run;
    default:
      return method->name();
  }
}

} // namespace toit::compiler
} // namespace toit
