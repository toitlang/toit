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

#include <functional>

#include "../zone.h"

#include "rename.h"
#include "../ast.h"
#include "../ir.h"
#include "../token.h"
#include "../sources.h"
#include "../package.h"
#include "../resolver_scope.h"
#include "../toitdoc.h"
#include "../../utils.h"

namespace toit {
namespace compiler {

// Returns the package ID of the source file containing the given IR node.
// Falls back to ERROR_PACKAGE_ID if the source cannot be determined.
static std::string package_id_for_range(const Source::Range& range,
                                        SourceManager* source_manager) {
  if (!range.is_valid()) return Package::ERROR_PACKAGE_ID;
  auto* source = source_manager->source_for_position(range.from());
  if (source == null) return Package::ERROR_PACKAGE_ID;
  return source->package_id();
}

// Returns the Source instance for the given IR range.
// Returns null if the source cannot be determined.
static Source* source_for_range(const Source::Range& range,
                                SourceManager* source_manager) {
  if (!range.is_valid()) return null;
  return source_manager->source_for_position(range.from());
}

// Returns whether the text of the range is exactly the expected name.
// With allow_prefix, `prefix.Name` matches as well; the visitor trims
// emitted ranges to the name's length, so such a range yields exactly
// the name.
static bool range_matches_name(const Source::Range& range,
                               const char* expected,
                               SourceManager* source_manager,
                               bool allow_prefix = false) {
  if (!range.is_valid() || expected == null) return false;
  auto* source = source_manager->source_for_position(range.from());
  if (source == null) return false;

  int from = source->offset_in_source(range.from());
  int to = source->offset_in_source(range.to());
  if (from < 0 || to < from) return false;

  const uint8* text = source->text();
  int expected_len = static_cast<int>(strlen(expected));
  int name_from = to - expected_len;
  if (name_from < from) return false;
  if (name_from != from) {
    if (!allow_prefix) return false;
    if (static_cast<char>(text[name_from - 1]) != '.') return false;
  }

  for (int i = 0; i < expected_len; i++) {
    char actual = static_cast<char>(text[name_from + i]);
    char wanted = expected[i];
    if (actual == wanted) continue;
    if ((actual == '_' && wanted == '-') || (actual == '-' && wanted == '_')) continue;
    return false;
  }
  return true;
}

static bool is_identifier_char(uint8 c) {
  return ('a' <= c && c <= 'z') || ('A' <= c && c <= 'Z') || ('0' <= c && c <= '9') || c == '_';
}

// Returns the part of the range that contains the given name.
//
// The source range may include syntax that is not part of the renamable
// identifier: "." for dot-access, "prefix." for prefixed identifiers, ".",
// "this.", "--" and "--." for parameters, or a trailing "=" for setters.
//
// Returns an invalid range if the text isn't the name. For example, a call
// of a super method has the range of 'super'.
static Source::Range trim_to_name(const Source::Range& range,
                                  const char* name,
                                  SourceManager* source_manager) {
  if (!range.is_valid() || name == null) return Source::Range::invalid();
  auto* source = source_manager->source_for_position(range.from());
  if (source == null) return Source::Range::invalid();
  const uint8* text = source->text();
  int from = source->offset_in_source(range.from());
  int to = source->offset_in_source(range.to());
  if (to > from && text[to - 1] == '=') to--;
  int name_from = to - static_cast<int>(strlen(name));
  if (name_from < from) return Source::Range::invalid();
  auto result = source->range(name_from, to);
  if (!range_matches_name(result, name, source_manager)) return Source::Range::invalid();
  if (name_from > from) {
    // Don't match the end of a longer identifier.
    uint8 previous = text[name_from - 1];
    bool is_named_prefix = previous == '-' && name_from - 1 > from && text[name_from - 2] == '-';
    if (!is_named_prefix && (previous == '-' || is_identifier_char(previous))) {
      return Source::Range::invalid();
    }
  }
  return result;
}

// Returns the range of the name in an assignment target or member access.
static Source::Range name_range(ast::Node* node) {
  if (node->is_Dot()) return node->as_Dot()->name()->selection_range();
  return node->selection_range();
}

static Source::Range class_reference_range(ast::Expression* expression) {
  if (expression == null) return Source::Range::invalid();
  // `Foo?` wraps the type; the reference is the inner name.
  if (expression->is_Nullable()) {
    return class_reference_range(expression->as_Nullable()->type());
  }
  return name_range(expression);
}

// Returns whether the method is an unnamed constructor or factory.
// These use the class name at call sites (e.g., `MyObj 42`), so
// when renaming the class, these methods' call sites must also be
// updated.
bool is_unnamed_constructor_or_factory(ir::Method* method) {
  return method != null &&
         (method->is_constructor() || method->is_factory()) &&
         method->holder() != null &&
         method->name() == Symbols::constructor;
}

// Returns whether a class defines an instance method with the given name
// that may be reached by the same calls as a method with the given shape.
static bool class_has_matching_method(ir::Class* klass,
                                      Symbol name,
                                      const ResolutionShape& shape) {
  for (auto method : klass->methods()) {
    if (method->name() == name &&
        method->resolution_shape().overlaps_with(shape)) {
      return true;
    }
  }
  return false;
}


namespace {

// VirtualCallFilter — determines whether a CallVirtual should be included
// in rename results.  See find_and_emit_all_references for usage.
class VirtualCallFilter {
 public:
  static VirtualCallFilter build(ir::Node* target,
                                 ir::Program* program,
                                 SourceManager* source_manager);

  // The receiver class is null if the receiver has type 'any'.
  bool should_include(ir::CallVirtual* node, ir::Class* receiver_class) const;

  // Whether the filter already includes the calls of the given method.
  bool covers(ir::Method* method) const;

  bool is_active() const { return method_ != null; }
  ir::Method* method() const { return method_; }
  const Set<ir::Class*>& participating_classes() const {
    return participating_classes_;
  }

 private:
  VirtualCallFilter()
      : method_(null)
      , is_ambiguous_(false)
      , target_source_(null)
      , source_manager_(null) {}

  void compute_participating_classes(ir::Program* program);
  void detect_ambiguity(ir::Program* program);

  ir::Method* method_;
  Set<ir::Class*> participating_classes_;
  bool is_ambiguous_;
  std::string target_package_id_;
  Source* target_source_;
  SourceManager* source_manager_;
};

// RenameTargets — the nodes that must get the new name together with the one
// the user has selected. Otherwise, the program wouldn't compile anymore, or
// calls would reach a different method:
// - overridden and overriding methods and fields,
// - the getter and the setter of a property,
// - a field and the field-storing parameters that initialize it,
// - the named parameters of overridden and overriding methods,
// - methods that call each other with 'super'. They may have different shapes.
class RenameTargets {
 public:
  RenameTargets(ir::Program* program,
                SourceManager* source_manager,
                UnorderedMap<ir::Node*, ast::Node*>& ir_to_ast)
      : program_(program)
      , source_manager_(source_manager)
      , ir_to_ast_(ir_to_ast) {}

  void add(ir::Node* node);

  bool contains(ir::Node* node) const { return nodes_.contains(node); }
  const Set<ir::Node*>& nodes() const { return nodes_; }

  // The filters for the virtual calls of the target methods and fields.
  const std::vector<VirtualCallFilter>& call_filters() const { return call_filters_; }
  // The filters for the virtual calls of the methods that have a target as
  // named parameter.
  const std::vector<VirtualCallFilter>& named_parameter_filters() const {
    return named_parameter_filters_;
  }

 private:
  void add_linked_to_field(ir::Field* field);
  void add_linked_to_instance_method(ir::Method* method);
  void add_linked_to_static(ir::Method* method);
  void add_linked_to_parameter(ir::Parameter* parameter);
  void add_linked_by_super_calls(ir::Method* method);
  ir::Method* method_of(ir::Parameter* parameter);

  // Returns null if the calls of the method are already covered, or if the
  // method can't be renamed.
  const VirtualCallFilter* add_filter(ir::Method* method, std::vector<VirtualCallFilter>* filters);

  ir::Program* program_;
  SourceManager* source_manager_;
  UnorderedMap<ir::Node*, ast::Node*>& ir_to_ast_;
  Set<ir::Node*> nodes_;
  std::vector<VirtualCallFilter> call_filters_;
  std::vector<VirtualCallFilter> named_parameter_filters_;
  UnorderedMap<ir::Parameter*, ir::Method*> parameter_methods_;
  // Pairs of a caller and the super method it calls.
  std::vector<std::pair<ir::Method*, ir::Method*>> super_calls_;
  bool has_collected_super_calls_ = false;
};

// Finds the calls of super methods.
class SuperCallVisitor : public ir::TraversingVisitor {
 public:
  explicit SuperCallVisitor(std::vector<std::pair<ir::Method*, ir::Method*>>* calls)
      : calls_(calls) {}

  void visit_Method(ir::Method* node) override {
    method_ = node;
    ir::TraversingVisitor::visit_Method(node);
    method_ = null;
  }

  void visit_CallStatic(ir::CallStatic* node) override {
    // Instance methods are only called statically if they are super methods.
    auto* callee = node->target()->target();
    if (method_ != null && method_->is_instance() && callee->is_instance()) {
      calls_->push_back(std::make_pair(method_, callee));
    }
    ir::TraversingVisitor::visit_CallStatic(node);
  }

 private:
  std::vector<std::pair<ir::Method*, ir::Method*>>* calls_;
  ir::Method* method_ = null;
};

// FindReferencesVisitor — traverses IR trees to find references to the targets.

class FindReferencesVisitor : public ir::TraversingVisitor {
 public:
  FindReferencesVisitor(ir::Node* target,
                        const RenameTargets& targets,
                        SourceManager* source_manager,
                        UnorderedMap<ir::Node*, ast::Node*>& ir_to_ast_map,
                        const UnorderedMap<ir::CallVirtual*, ir::Class*>& receiver_classes,
                        LspProtocol* protocol);

  void visit_Reference(ir::Reference* node) override;
  void visit_CallStatic(ir::CallStatic* node) override;
  void visit_CallVirtual(ir::CallVirtual* node) override;
  void visit_Typecheck(ir::Typecheck* node) override;
  void visit_Code(ir::Code* node) override;
  void visit_Lambda(ir::Lambda* node) override;
  void visit_AssignmentLocal(ir::AssignmentLocal* node) override;
  void visit_AssignmentGlobal(ir::AssignmentGlobal* node) override;
  void visit_FieldLoad(ir::FieldLoad* node) override;
  void visit_FieldStore(ir::FieldStore* node) override;
  void visit_AssignmentDefine(ir::AssignmentDefine* node) override;

  // Emits the part of the range that contains the name of the target.
  // Does nothing if the text at the range is something else.
  void emit_range(const Source::Range& range);

  // Emits the types of the parameters that are the target class.
  void emit_parameter_types(List<ir::Parameter*> parameters);

 private:
  void emit_named_argument_reference(ir::Call* node);
  void emit_assignment_target(ir::Node* node);
  void emit_class_of_static(ast::Node* ast_node);
  void emit_labels(ir::Call* node);

  const RenameTargets& targets_;
  ir::Class* target_class_;
  const char* name_;
  SourceManager* source_manager_;
  UnorderedMap<ir::Node*, ast::Node*>& ir_to_ast_map_;
  const UnorderedMap<ir::CallVirtual*, ir::Class*>& receiver_classes_;
  LspProtocol* protocol_;
};

// Finds the 'continue.label' statements that refer to the call with the given
// blocks.
class LabelVisitor : public ast::TraversingVisitor {
 public:
  LabelVisitor(const char* name, FindReferencesVisitor* references)
      : name_(name), references_(references) {}

  void visit_blocks(ast::Call* call) {
    for (auto argument : call->arguments()) {
      auto block = block_argument(argument);
      if (block != null) block->accept(this);
    }
  }

  // Visits the value of a variable. Labels in a block or lambda refer to the
  // variable it is assigned to.
  void visit_value(ast::Expression* value) {
    auto block = block_argument(value);
    if (block != null) block->accept(this);
  }

  void visit_BreakContinue(ast::BreakContinue* node) override {
    if (node->label() != null && is_name(node->label())) {
      references_->emit_range(node->label()->selection_range());
    }
    ast::TraversingVisitor::visit_BreakContinue(node);
  }

  void visit_Call(ast::Call* node) override {
    auto target = node->target();
    if (target->is_Dot()) target = target->as_Dot()->name();
    if (!target->is_Identifier() || !is_name(target->as_Identifier())) {
      ast::TraversingVisitor::visit_Call(node);
      return;
    }
    // Labels in the blocks of this call refer to this call.
    node->target()->accept(this);
    for (auto argument : node->arguments()) {
      if (block_argument(argument) == null) argument->accept(this);
    }
  }

 private:
  const char* name_;
  FindReferencesVisitor* references_;

  bool is_name(ast::Identifier* identifier) {
    return identifier->data().is_valid() && strcmp(identifier->data().c_str(), name_) == 0;
  }

  static ast::Expression* block_argument(ast::Expression* argument) {
    if (argument == null) return null;
    if (argument->is_NamedArgument()) argument = argument->as_NamedArgument()->expression();
    while (argument != null && argument->is_Parenthesis()) {
      argument = argument->as_Parenthesis()->expression();
    }
    if (argument == null) return null;
    return argument->is_Block() || argument->is_Lambda() ? argument : null;
  }
};

}  // anonymous namespace

// FindReferencesHandler method implementations

void FindReferencesHandler::class_interface_or_mixin(ast::Node* node,
                                                     IterableScope* scope,
                                                     ir::Class* holder,
                                                     ir::Node* resolved,
                                                     bool needs_interface,
                                                     bool needs_mixin) {
  // Note: the resolver provides the bare ir::Class* here (not wrapped in a
  // Reference), unlike call_static which passes Reference-wrapped nodes.
  // We still unwrap for safety in case this changes in the future.
  if (resolved) {
    target_ = unwrap_reference(resolved);
    cursor_range_ = node->selection_range();
  }
}

void FindReferencesHandler::type(ast::Node* node,
                                 IterableScope* scope,
                                 ResolutionEntry resolved,
                                 bool allow_none) {
  if (resolved.nodes().length() == 1) {
    target_ = unwrap_reference(resolved.nodes()[0]);
    cursor_range_ = node->selection_range();
  }
}

void FindReferencesHandler::call_virtual(ir::CallVirtual* node,
                                         ir::Type type,
                                         List<ir::Class*> classes) {
  if (target_ != null) return;
  Symbol selector = node->selector();
  auto lsp_dot = node->target()->as_LspSelectionDot();
  if (type.is_class()) {
    walk_class_hierarchy(type.klass(), classes, [&](ir::Class* current) -> bool {
      for (auto method : current->methods()) {
        if (method->name() == selector &&
            method->resolution_shape().accepts(node->shape())) {
          if (lsp_dot->is_for_named()) {
            // The cursor is on the name of a named argument.
            for (auto parameter : method->parameters()) {
              if (parameter->name() == lsp_dot->name()) target_ = parameter;
            }
            return true;
          }
          target_ = method;
          cursor_range_ = node->range();
          return true;
        }
      }
      return false;
    });
  }
  // Note: we intentionally do NOT fall back to searching all classes when
  // type.is_any(). For rename, returning a wrong target would be destructive.
}

void FindReferencesHandler::call_prefixed(ast::Dot* node,
                                          ir::Node* resolved1,
                                          ir::Node* resolved2,
                                          List<ir::Node*> candidates,
                                          IterableScope* scope) {
  call_static(node, resolved1, resolved2, candidates, scope, null);
}

void FindReferencesHandler::call_class(ast::Dot* node,
                                       ir::Class* klass,
                                       ir::Node* resolved1,
                                       ir::Node* resolved2,
                                       List<ir::Node*> candidates,
                                       IterableScope* scope) {
  // When the LSP cursor is on the name part of a Class.member expression
  // (e.g., "bar" in "Foo.bar"), the resolver sometimes takes the LspSelection
  // fallback path and doesn't resolve the static member. Look up the named
  // constructor/factory/static method in the class's statics scope.
  if (resolved1 == null && resolved2 == null && candidates.is_empty() &&
      klass != null && klass->statics() != null) {
    auto selector = node->name()->data();
    for (auto* method : klass->statics()->nodes()) {
      if (method->name() == selector) {
        resolved1 = method;
        break;
      }
    }
  }
  call_static(node, resolved1, resolved2, candidates, scope, null);
}

void FindReferencesHandler::call_static(ast::Node* node,
                                        ir::Node* resolved1,
                                        ir::Node* resolved2,
                                        List<ir::Node*> candidates,
                                        IterableScope* scope,
                                        ir::Method* surrounding) {
  // Don't overwrite target if already set (e.g., by class_interface_or_mixin
  // when the cursor is on the class part of a static call like Foo.bar).
  if (target_ != null && !target_->is_Local()) return;
  ir::Node* target = null;
  if (resolved2 != null) {
    target = resolved2;
  } else if (resolved1 != null) {
    target = resolved1;
  } else if (candidates.length() == 1) {
    target = candidates[0];
  }
  if (target != null) {
    target = unwrap_reference(target);
    // Initializers of fields are resolved once for the field and once for each
    // constructor. Only the locals of the latter are in the program.
    if (target_ != null && !target->is_Local()) return;
    // When the resolved target is an unnamed constructor or factory called
    // by class name (e.g., `MyObj`), the user intends to rename the class,
    // not the constructor. Resolve to the holder class instead.
    // Named constructors (e.g., `constructor.deserialize`) should NOT be
    // redirected — the user wants to rename the constructor's own name.
    if (target->is_Method()) {
      auto* method = target->as_Method();
      if (is_unnamed_constructor_or_factory(method)) {
        target = method->holder();
      }
    }
    target_ = target;
    // For dot-access calls (Foo.bar, prefix.bar), the Dot's selection_range
    // may include the "." prefix. Use the name identifier's range instead
    // so that prepareRename returns just the name portion.
    if (node->is_Dot()) {
      cursor_range_ = node->as_Dot()->name()->selection_range();
    } else {
      cursor_range_ = node->selection_range();
    }
  }
}

void FindReferencesHandler::call_static_named(ast::Node* name_node,
                                              ir::Node* ir_call_target,
                                              List<ir::Node*> candidates) {
  if (ir_call_target == null || ir_call_target->is_Error()) return;
  if (!ir_call_target->is_ReferenceMethod()) return;

  auto name = name_node->as_LspSelection()->data();
  auto cursor_range = name_node->as_LspSelection()->selection_range();
  auto* ir_method = ir_call_target->as_ReferenceMethod()->target();

  // Try matching against the method's parameter list (available for
  // same-module methods that have already been resolved).
  for (auto parameter : ir_method->parameters()) {
    if (parameter->name() == name) {
      target_ = parameter;
      cursor_range_ = cursor_range;
      return;
    }
  }

  // For cross-module methods the parameter list may not yet be populated
  // at resolution time.  Fall back to checking the resolution shape which
  // is always available.
  auto shape = ir_method->resolution_shape();
  for (int i = 0; i < shape.names().length(); i++) {
    if (shape.names()[i] == name) {
      // We don't have an ir::Parameter node for this cross-module
      // parameter.  Create a temporary Local that carries the correct
      // name and the call-site range so that emit_prepare_rename can
      // produce a valid response.
      // Once all methods are resolved, $target returns the real parameter.
      target_ = zone_new<ir::Local>(name, true, false, cursor_range);
      named_argument_method_ = ir_method;
      cursor_range_ = cursor_range;
      return;
    }
  }
}

ir::Node* FindReferencesHandler::target() const {
  if (named_argument_method_ != null) {
    for (auto parameter : named_argument_method_->parameters()) {
      if (parameter->name() == target_->as_Local()->name()) return parameter;
    }
  }
  return target_;
}

void FindReferencesHandler::field_storing_parameter(ast::Parameter* node,
                                                    List<ir::Field*> fields,
                                                    bool field_storing_is_allowed) {
  if (node->name()->is_LspSelection()) {
    auto name = node->name()->data();
    for (auto field : fields) {
      if (field->name() == name) {
        target_ = field;
        cursor_range_ = node->name()->selection_range();
        return;
      }
    }
  }
}

void FindReferencesHandler::show(ast::Node* node, ResolutionEntry entry, ModuleScope* scope) {
  handle_show_or_export(node, entry);
}

void FindReferencesHandler::expord(ast::Node* node, ResolutionEntry entry, ModuleScope* scope) {
  handle_show_or_export(node, entry);
}

void FindReferencesHandler::toitdoc_ref(ast::Node* node,
                                        List<ir::Node*> candidates,
                                        ToitdocScopeIterator* iterator,
                                        bool is_signature_toitdoc) {
  // When the cursor is on a toitdoc reference like `$helper`, capture the
  // resolved target so that rename can proceed. Require exactly one
  // candidate for safety — rename is destructive, so we can't pick from
  // ambiguous overloads.
  if (candidates.length() != 1) return;
  target_ = unwrap_reference(candidates[0]);
  cursor_range_ = node->selection_range();
}

void FindReferencesHandler::definition(ir::Node* ir_node, Source::Range name_range) {
  target_ = ir_node;
  cursor_range_ = name_range;
}

void FindReferencesHandler::handle_show_or_export(ast::Node* node, ResolutionEntry entry) {
  if (entry.nodes().length() == 1) {
    target_ = unwrap_reference(entry.nodes()[0]);
    cursor_range_ = node->selection_range();
  }
}

// VirtualCallFilter

VirtualCallFilter VirtualCallFilter::build(ir::Node* target,
                                           ir::Program* program,
                                           SourceManager* source_manager) {
  VirtualCallFilter filter;
  filter.source_manager_ = source_manager;

  // Only active for instance methods with a holder class.
  if (target == null || !target->is_Method()) return filter;
  auto* method = target->as_Method();
  if (method->holder() == null) return filter;
  if (!method->is_instance()) return filter;

  // Operators cannot be meaningfully renamed.
  if (is_operator_name(method->name())) return filter;

  // SDK methods cannot be renamed — their source files are not
  // user-editable. Don't match virtual call sites for them.
  if (is_sdk_target(target, source_manager)) return filter;

  filter.method_ = method;

  // Determine the target method's source location metadata.
  auto holder_range = method->holder()->range();
  filter.target_package_id_ = package_id_for_range(holder_range, source_manager);
  filter.target_source_ = source_for_range(holder_range, source_manager);

  filter.compute_participating_classes(program);
  filter.detect_ambiguity(program);

  return filter;
}

void VirtualCallFilter::compute_participating_classes(ir::Program* program) {
  auto* holder = method_->holder();
  Symbol name = method_->name();
  // Overriding methods may have additional optional parameters.
  auto method_shape = method_->resolution_shape();

  // Calls the callback for the super class, the interfaces and the mixins.
  auto for_each_parent = [](ir::Class* klass, std::function<void (ir::Class*)> callback) {
    if (klass->has_super()) callback(klass->super());
    for (auto* iface : klass->interfaces()) callback(iface);
    for (auto* mixin : klass->mixins()) callback(mixin);
  };

  std::vector<ir::Class*> queue;
  auto add = [&](ir::Class* klass) {
    if (participating_classes_.insert(klass)) queue.push_back(klass);
  };

  // All ancestors that have been looked at. They only participate if they
  // have a matching method.
  Set<ir::Class*> visited_ancestors;
  std::function<void (ir::Class*)> add_ancestors = [&](ir::Class* klass) {
    for_each_parent(klass, [&](ir::Class* parent) {
      if (!visited_ancestors.insert(parent)) return;
      if (class_has_matching_method(parent, name, method_shape)) add(parent);
      add_ancestors(parent);
    });
  };

  // A call on any descendant of a participating class may reach its method, so
  // all of them participate. They may inherit or implement the method for
  // other ancestors, which then participate as well.
  add(holder);
  while (!queue.empty()) {
    auto* current = queue.back();
    queue.pop_back();
    add_ancestors(current);
    for (auto* klass : program->classes()) {
      for_each_parent(klass, [&](ir::Class* parent) {
        if (parent == current) add(klass);
      });
    }
  }
}

void VirtualCallFilter::detect_ambiguity(ir::Program* program) {
  Symbol name = method_->name();
  auto method_shape = method_->resolution_shape();

  for (auto* klass : program->classes()) {
    // Skip classes that are part of our dispatch hierarchy.
    if (participating_classes_.contains(klass)) continue;

    if (class_has_matching_method(klass, name, method_shape)) {
      is_ambiguous_ = true;
      return;
    }
  }

  is_ambiguous_ = false;
}

bool VirtualCallFilter::should_include(ir::CallVirtual* node, ir::Class* receiver_class) const {
  if (method_ == null) return false;

  if (node->selector() != method_->name()) return false;

  if (!method_->resolution_shape().accepts(node->shape())) return false;

  // With a typed receiver we know whether the call reaches our hierarchy.
  if (receiver_class != null) return participating_classes_.contains(receiver_class);

  // Name and shape match. If the method is unambiguous across the entire
  // program, every matching virtual call must dispatch to our hierarchy.
  if (!is_ambiguous_) return true;

  // Ambiguous case: apply package-based proximity filtering.
  // Determine the call site's source location.
  auto* call_source = source_manager_->source_for_position(node->range().from());
  if (call_source == null) return false;

  // Same source file: highest confidence — the call is almost certainly
  // referencing the local hierarchy. Uses pointer comparison for efficiency.
  if (target_source_ != null && call_source == target_source_) {
    return true;
  }

  // Same package: the call site is in the same library/package as the
  // target method's holder class, so it likely refers to the same hierarchy.
  if (call_source->package_id() == target_package_id_) return true;

  // Different package with an ambiguous name: skip to avoid false positives.
  return false;
}

bool VirtualCallFilter::covers(ir::Method* method) const {
  return participating_classes_.contains(method->holder()) &&
      method_->resolution_shape() == method->resolution_shape();
}

// RenameTargets

void RenameTargets::add(ir::Node* node) {
  // The getters and setters of fields don't exist in the source.
  if (node->is_FieldStub()) node = node->as_FieldStub()->field();
  if (!nodes_.insert(node)) return;
  if (node->is_Field()) {
    add_linked_to_field(node->as_Field());
  } else if (node->is_Parameter()) {
    add_linked_to_parameter(node->as_Parameter());
  } else if (node->is_Method()) {
    auto* method = node->as_Method();
    if (method->is_instance()) {
      add_linked_to_instance_method(method);
      add_linked_by_super_calls(method);
    } else if (!method->is_constructor() && !method->is_factory()) {
      add_linked_to_static(method);
    }
  }
}

const VirtualCallFilter* RenameTargets::add_filter(ir::Method* method,
                                                   std::vector<VirtualCallFilter>* filters) {
  for (const auto& filter : *filters) {
    if (filter.covers(method)) return null;
  }
  auto filter = VirtualCallFilter::build(method, program_, source_manager_);
  if (!filter.is_active()) return null;
  filters->push_back(filter);
  return &filters->back();
}

void RenameTargets::add_linked_to_field(ir::Field* field) {
  auto* holder = field->holder();
  if (holder == null) return;
  for (auto* method : holder->methods()) {
    if (method->is_FieldStub() && method->as_FieldStub()->field() == field) {
      add_linked_to_instance_method(method);
    }
  }
  // Field-storing parameters (e.g., `--.my-field` in constructors).
  auto add_field_storing = [&](ir::Method* method) {
    for (auto* parameter : method->parameters()) {
      if (parameter->name() != field->name()) continue;
      auto* ast_parameter = ir_to_ast_.lookup(parameter);
      if (ast_parameter != null && ast_parameter->is_Parameter() &&
          ast_parameter->as_Parameter()->is_field_storing()) {
        add(parameter);
      }
    }
  };
  for (auto* constructor : holder->unnamed_constructors()) add_field_storing(constructor);
  // Named constructors are in statics.
  if (holder->statics() != null) {
    for (auto* method : holder->statics()->nodes()) {
      if (method->is_constructor()) add_field_storing(method);
    }
  }
}

void RenameTargets::add_linked_to_instance_method(ir::Method* method) {
  auto* filter = add_filter(method, &call_filters_);
  if (filter == null) return;
  auto name = method->name();
  auto shape = method->resolution_shape();
  bool is_setter = method->resolution_shape().is_setter();
  bool is_getter = method->resolution_shape().accepts(CallShape::for_instance_getter());
  // Adding targets may add filters. Don't use the pointer into the vector for
  // the iteration.
  auto classes = filter->participating_classes();
  for (auto* klass : classes) {
    for (auto* other : klass->methods()) {
      if (other->name() != name) continue;
      bool is_override = other->resolution_shape().overlaps_with(shape);
      bool is_other_accessor =
          (is_setter && other->resolution_shape().accepts(CallShape::for_instance_getter())) ||
          (is_getter && other->resolution_shape().is_setter());
      if (is_override || is_other_accessor) add(other);
    }
  }
}

void RenameTargets::add_linked_by_super_calls(ir::Method* method) {
  if (!has_collected_super_calls_) {
    has_collected_super_calls_ = true;
    SuperCallVisitor visitor(&super_calls_);
    program_->accept(&visitor);
  }
  for (auto& call : super_calls_) {
    if (call.first == method) add(call.second);
    if (call.second == method) add(call.first);
  }
}

void RenameTargets::add_linked_to_static(ir::Method* method) {
  bool is_setter = method->resolution_shape().is_setter();
  bool is_getter = !method->is_Global() &&
      method->resolution_shape().accepts(CallShape::for_static_getter());
  if (!is_setter && !is_getter) return;
  auto add_other_accessor = [&](ir::Node* node) {
    if (!node->is_Method() || node->is_Global()) return;
    auto* other = node->as_Method();
    if (other->name() != method->name() || other->holder() != method->holder()) return;
    if (other->is_constructor() || other->is_factory()) return;
    if (source_for_range(other->range(), source_manager_) !=
        source_for_range(method->range(), source_manager_)) {
      return;
    }
    bool is_other_accessor = is_setter
        ? other->resolution_shape().accepts(CallShape::for_static_getter())
        : other->resolution_shape().is_setter();
    if (is_other_accessor) add(other);
  };
  if (method->holder() == null) {
    for (auto* other : program_->methods()) add_other_accessor(other);
  } else if (method->holder()->statics() != null) {
    for (auto* other : method->holder()->statics()->nodes()) add_other_accessor(other);
  }
}

void RenameTargets::add_linked_to_parameter(ir::Parameter* parameter) {
  auto* method = method_of(parameter);
  // The parameters of blocks and lambdas don't have a method.
  if (method == null || method->holder() == null) return;

  auto* ast_parameter = ir_to_ast_.lookup(parameter);
  if (ast_parameter != null && ast_parameter->is_Parameter() &&
      ast_parameter->as_Parameter()->is_field_storing()) {
    for (auto* field : method->holder()->fields()) {
      if (field->name() == parameter->name()) add(field);
    }
  }

  if (!method->is_instance()) return;
  bool is_named = false;
  for (auto name : method->resolution_shape().names()) {
    if (name == parameter->name()) is_named = true;
  }
  if (!is_named) return;
  auto* filter = add_filter(method, &named_parameter_filters_);
  if (filter == null) return;
  auto shape = method->resolution_shape();
  auto classes = filter->participating_classes();
  for (auto* klass : classes) {
    for (auto* other : klass->methods()) {
      if (other->name() != method->name() || !other->resolution_shape().overlaps_with(shape)) continue;
      for (auto* other_parameter : other->parameters()) {
        if (other_parameter->name() == parameter->name()) add(other_parameter);
      }
    }
  }
}

ir::Method* RenameTargets::method_of(ir::Parameter* parameter) {
  if (parameter_methods_.empty()) {
    auto add_method = [&](ir::Method* method) {
      for (auto* p : method->parameters()) parameter_methods_[p] = method;
    };
    for (auto* method : program_->methods()) add_method(method);
    for (auto* klass : program_->classes()) {
      for (auto* method : klass->methods()) add_method(method);
      for (auto* method : klass->unnamed_constructors()) add_method(method);
      for (auto* method : klass->factories()) add_method(method);
      if (klass->statics() != null) {
        for (auto* method : klass->statics()->nodes()) add_method(method);
      }
    }
  }
  return parameter_methods_.lookup(parameter);
}

// FindReferencesVisitor

FindReferencesVisitor::FindReferencesVisitor(ir::Node* target,
                                             const RenameTargets& targets,
                                             SourceManager* source_manager,
                                             UnorderedMap<ir::Node*, ast::Node*>& ir_to_ast_map,
                                             const UnorderedMap<ir::CallVirtual*, ir::Class*>& receiver_classes,
                                             LspProtocol* protocol)
    : targets_(targets)
    , target_class_(target->is_Class() ? target->as_Class() : null)
    , name_(target_name(target))
    , source_manager_(source_manager)
    , ir_to_ast_map_(ir_to_ast_map)
    , receiver_classes_(receiver_classes)
    , protocol_(protocol) {}

void FindReferencesVisitor::emit_range(const Source::Range& range) {
  // The same location may be emitted multiple times. The LSP server
  // deduplicates them.
  auto name_range = trim_to_name(range, name_, source_manager_);
  if (!name_range.is_valid()) return;
  auto from = source_manager_->compute_location(name_range.from());
  auto to = source_manager_->compute_location(name_range.to());

  protocol_->find_references()->emit(from.source->absolute_path(),
                                     from.line_number - 1, utf16_offset_in_line(from),
                                     to.line_number - 1, utf16_offset_in_line(to));
}

void FindReferencesVisitor::visit_Reference(ir::Reference* node) {
  bool matches = targets_.contains(node->target());

  if (target_class_ != null && node->is_ReferenceGlobal() &&
      node->as_ReferenceGlobal()->target()->holder() == target_class_) {
    emit_class_of_static(ir_to_ast_map_.lookup(node));
    return;
  }

  // When renaming a class, match references to the class's unnamed
  // constructors and factories. In the IR, constructor call sites use
  // ReferenceMethod pointing to the constructor, but the source text
  // at the call site is the class name, which needs to be renamed.
  if (!matches && target_class_ != null && node->is_ReferenceMethod()) {
    auto* method = node->as_ReferenceMethod()->target();
    if (method->holder() == target_class_ &&
        (method->is_constructor() || method->is_factory())) {
      if (is_unnamed_constructor_or_factory(method)) {
        matches = true;
      }
    }
  }

  if (matches) {
    auto* ast_node = ir_to_ast_map_.lookup(node);
    if (target_class_ != null && node->is_ReferenceMethod()) {
      auto* method = node->as_ReferenceMethod()->target();
      bool uses_class_name = method->holder() == target_class_ &&
                             ((method->is_constructor() || method->is_factory()) ||
                              !method->is_instance());
      if (!uses_class_name) {
        return;
      }
      if (ast_node != null) {
        auto emit_class_part = [&](ast::Node* candidate) {
          if (candidate == null) return false;
          if (candidate->is_Call()) candidate = candidate->as_Call()->target();
          if (candidate->is_Dot()) {
            auto* receiver = candidate->as_Dot()->receiver();
            if (receiver->is_Identifier() || receiver->is_Dot()) {
              auto range = name_range(receiver);
              if (range_matches_name(range, target_class_->name().c_str(), source_manager_)) {
                emit_range(range);
                return true;
              }
            }
          }
          auto range = candidate->selection_range();
          if (range_matches_name(range, target_class_->name().c_str(), source_manager_)) {
            emit_range(range);
            return true;
          }
          return false;
        };
        if (emit_class_part(ast_node)) {
          return;
        }
      }
      return;
    }

    // Prefer the AST node's selection_range() over the IR node's range().
    // The IR range may include prefix syntax (e.g., "--" for named
    // parameters, "." for dot access), whereas the AST selection_range()
    // gives the exact source range of the identifier.
    if (ast_node != null) {
      emit_range(ast_node->selection_range());
    } else {
      emit_range(node->range());
    }
  }
}

void FindReferencesVisitor::visit_Code(ir::Code* node) {
  // The parameters of blocks and lambdas.
  emit_parameter_types(node->parameters());
  TraversingVisitor::visit_Code(node);
}

void FindReferencesVisitor::visit_Lambda(ir::Lambda* node) {
  // The captured arguments are compiler-generated references that have the
  // range of the whole lambda. Only the lambda's code has source references.
  node->code()->accept(this);
}

// Emits the class of a 'Class.member' or 'prefix.Class.member' expression.
void FindReferencesVisitor::emit_class_of_static(ast::Node* ast_node) {
  if (ast_node == null || !ast_node->is_Dot()) return;
  emit_range(name_range(ast_node->as_Dot()->receiver()));
}

void FindReferencesVisitor::emit_assignment_target(ir::Node* node) {
  // The IR range is the operator ("=", "+=", ...), so use the left-hand side
  // from the map.
  auto* ast_node = ir_to_ast_map_.lookup(node);
  if (ast_node != null && ast_node->is_Binary()) ast_node = ast_node->as_Binary()->left();
  if (ast_node != null) emit_range(name_range(ast_node));
}

void FindReferencesVisitor::visit_AssignmentLocal(ir::AssignmentLocal* node) {
  if (targets_.contains(node->local())) emit_assignment_target(node);
  TraversingVisitor::visit_AssignmentLocal(node);
}

void FindReferencesVisitor::visit_AssignmentGlobal(ir::AssignmentGlobal* node) {
  if (targets_.contains(node->global())) emit_assignment_target(node);
  if (target_class_ != null && node->global()->holder() == target_class_) {
    emit_class_of_static(ir_to_ast_map_.lookup(node));
  }
  TraversingVisitor::visit_AssignmentGlobal(node);
}

void FindReferencesVisitor::visit_FieldLoad(ir::FieldLoad* node) {
  if (targets_.contains(node->field())) emit_range(node->range());
  TraversingVisitor::visit_FieldLoad(node);
}

void FindReferencesVisitor::visit_FieldStore(ir::FieldStore* node) {
  // For field-storing parameters the node isn't in the map.
  if (targets_.contains(node->field())) emit_assignment_target(node);
  TraversingVisitor::visit_FieldStore(node);
}

void FindReferencesVisitor::visit_CallVirtual(ir::CallVirtual* node) {
  auto* receiver_class = receiver_classes_.lookup(node);
  for (const auto& filter : targets_.call_filters()) {
    if (!filter.should_include(node, receiver_class)) continue;
    // For getter calls, CallVirtual::range() covers the selector name in
    // the source (e.g., "bar" in "foo.bar"), which is the range to rename.
    //
    // For calls with arguments and for setter calls the range is something
    // else (e.g., "=" in "foo.bar = value"). The resolver stores a mapping
    // from these nodes to the AST node.
    auto* ast_node = ir_to_ast_map_.lookup(node);
    if (ast_node != null && ast_node->is_Call()) ast_node = ast_node->as_Call()->target();
    emit_range(ast_node != null ? name_range(ast_node) : node->range());
    emit_labels(node);
    break;
  }
  for (const auto& filter : targets_.named_parameter_filters()) {
    if (!filter.should_include(node, receiver_class)) continue;
    emit_named_argument_reference(node);
    break;
  }
  TraversingVisitor::visit_CallVirtual(node);
}

void FindReferencesVisitor::emit_labels(ir::Call* node) {
  auto* ast_node = ir_to_ast_map_.lookup(node);
  if (ast_node == null || !ast_node->is_Call()) return;
  LabelVisitor visitor(name_, this);
  visitor.visit_blocks(ast_node->as_Call());
}

void FindReferencesVisitor::visit_AssignmentDefine(ir::AssignmentDefine* node) {
  auto* ast_node = ir_to_ast_map_.lookup(node);
  if (targets_.contains(node->local()) && ast_node != null) {
    LabelVisitor visitor(name_, this);
    visitor.visit_value(ast_node->as_DeclarationLocal()->value());
  }
  TraversingVisitor::visit_AssignmentDefine(node);
}

void FindReferencesVisitor::visit_CallStatic(ir::CallStatic* node) {
  auto* method = node->target()->target();
  if (target_class_ != null && method->holder() == target_class_ && !method->is_instance()) {
    auto* ast_node = ir_to_ast_map_.lookup(node);
    auto* ast_target = ast_node;
    bool emitted = false;
    if (ast_target != null && ast_target->is_Call()) {
      ast_target = ast_target->as_Call()->target();
    }
    if (ast_target != null) {
      if (ast_target->is_Dot()) {
        auto* dot = ast_target->as_Dot();
        auto* receiver = dot->receiver();
        if (is_unnamed_constructor_or_factory(method) &&
            range_matches_name(dot->name()->selection_range(),
                               target_class_->name().c_str(),
                               source_manager_)) {
          // `prefix.Class`: the class name is the dot's name.
          emit_range(dot->name()->selection_range());
          emitted = true;
        } else if (receiver->is_Identifier()) {
          // `Class.member`.
          emit_range(receiver->selection_range());
          emitted = true;
        } else if (receiver->is_Dot()) {
          // `prefix.Class.member`.
          emit_range(receiver->as_Dot()->name()->selection_range());
          emitted = true;
        }
      } else if (range_matches_name(ast_target->selection_range(),
                                    target_class_->name().c_str(),
                                    source_manager_)) {
        emit_range(ast_target->selection_range());
        emitted = true;
      }
    }
    if (!emitted && is_unnamed_constructor_or_factory(method)) {
      // Only emit the node's range if it actually matches the class name in
      // the source text.  Implicit super calls (e.g., synthesized by the
      // compiler for classes that extend another without an explicit
      // constructor) may have synthesized ranges that don't correspond to
      // the class name.
      // The no-argument `prefix.Class` form is a Dot expression, not a
      // call, so it is not in the ir_to_ast map; its range ends with the
      // class name.
      if (range_matches_name(node->range(), target_class_->name().c_str(), source_manager_,
                             /*allow_prefix=*/true)) {
        emit_range(node->range());
      }
    }
  }

  if (targets_.contains(method) && method->resolution_shape().is_setter()) {
    emit_assignment_target(node);
  }

  if (targets_.contains(method) ||
      (target_class_ != null && method->holder() == target_class_ &&
       is_unnamed_constructor_or_factory(method))) {
    emit_labels(node);
  }

  // When renaming a named parameter, call sites using --param_name must
  // also be updated.
  // TODO: Consider renaming identically-named parameters across all overloads
  // of a function, not just the overload that owns the target parameter.
  for (auto* parameter : method->parameters()) {
    if (targets_.contains(parameter)) {
      emit_named_argument_reference(node);
      break;
    }
  }
  TraversingVisitor::visit_CallStatic(node);
}

void FindReferencesVisitor::emit_named_argument_reference(ir::Call* node) {
  // Look up the AST call expression stored during resolution.
  auto* ast_node = ir_to_ast_map_.lookup(node);
  if (ast_node == null || !ast_node->is_Call()) return;

  for (auto* arg : ast_node->as_Call()->arguments()) {
    if (!arg->is_NamedArgument()) continue;
    // Does nothing if the argument has a different name.
    emit_range(arg->as_NamedArgument()->name()->selection_range());
  }
}

void FindReferencesVisitor::visit_Typecheck(ir::Typecheck* node) {
  if (target_class_ != null &&
      node->type().is_class() &&
      node->type().klass() == target_class_) {
    // For IS_CHECK, AS_CHECK, and LOCAL_AS_CHECK, the resolver stores the
    // AST type node in ir_to_ast_map, giving us the exact source range
    // of the class name (e.g., "MyClass" in `x is MyClass` or `y/MyClass`).
    if (node->kind() == ir::Typecheck::IS_CHECK ||
        node->kind() == ir::Typecheck::AS_CHECK ||
        node->kind() == ir::Typecheck::LOCAL_AS_CHECK) {
      auto* ast_type = ir_to_ast_map_.lookup(node);
      if (ast_type != null && ast_type->is_Expression()) {
        emit_range(class_reference_range(ast_type->as_Expression()));
      }
    }
    // For PARAMETER_AS_CHECK, RETURN_AS_CHECK, and FIELD_* checks, the
    // class name range is extracted separately in emit_all_references
    // using direct AST lookups on parameters, return types, and fields.
  }
  TraversingVisitor::visit_Typecheck(node);
}

void FindReferencesVisitor::emit_parameter_types(List<ir::Parameter*> parameters) {
  if (target_class_ == null) return;
  for (auto* param : parameters) {
    if (!param->type().is_class() || param->type().klass() != target_class_) continue;
    auto* ast_param = ir_to_ast_map_.lookup(param);
    if (ast_param == null || !ast_param->is_Parameter()) continue;
    auto* ast_type = ast_param->as_Parameter()->type();
    if (ast_type != null) emit_range(class_reference_range(ast_type));
  }
}

// Helper functions for find_and_emit_all_references

// Emits class hierarchy references (extends, implements, with clauses).
//
// For `extends` clauses, we use direct pointer comparison on the IR super
// class (which is never flattened) and the corresponding AST expression.
//
// For `implements` and `with` clauses, we use the class_hierarchy_references
// collected during resolution — before the flattening passes replaced the
// IR interface/mixin lists with their transitive closures.  Each entry
// maps an (ir::Class* holder, ir::Class* target) pair to the AST expression
// in the source clause, giving us exact pointer-identity matching without
// any text-based or positional heuristics.
static void emit_class_hierarchy_references(
    ir::Class* target_class,
    ir::Program* program,
    UnorderedMap<ir::Node*, ast::Node*>& ir_to_ast,
    const std::vector<Resolver::ClassHierarchyReference>& class_hierarchy_references,
    FindReferencesVisitor& visitor) {
  // Extends clauses: the super pointer is 1:1 and never flattened.
  for (auto* klass : program->classes()) {
    if (klass->has_super() && klass->super() == target_class) {
      auto* ast_node = ir_to_ast.lookup(klass);
      if (ast_node != null && ast_node->is_Class()) {
        auto* ast_class = ast_node->as_Class();
        if (ast_class->super() != null) {
          visitor.emit_range(class_reference_range(ast_class->super()));
        }
      }
    }
  }

  // Implements/with clauses: use the pre-flattening resolution data.
  for (const auto& ref : class_hierarchy_references) {
    if (ref.target == target_class) {
      visitor.emit_range(class_reference_range(ref.ast_node));
    }
  }
}

// Emits type annotation references for a class target.
static void emit_type_annotation_references(
    ir::Class* target_class,
    ir::Program* program,
    UnorderedMap<ir::Node*, ast::Node*>& ir_to_ast,
    FindReferencesVisitor& visitor) {
  auto scan_method_types = [&](ir::Method* method) {
    visitor.emit_parameter_types(method->parameters());
    if (method->return_type().is_class() &&
        method->return_type().klass() == target_class) {
      auto* ast_method = ir_to_ast.lookup(method);
      if (ast_method != null && ast_method->is_Method()) {
        auto* ast_ret = ast_method->as_Method()->return_type();
        if (ast_ret != null) visitor.emit_range(class_reference_range(ast_ret));
      }
    }
  };

  for (auto* klass : program->classes()) {
    for (auto* method : klass->methods()) scan_method_types(method);
    for (auto* ctor : klass->unnamed_constructors()) scan_method_types(ctor);
    for (auto* factory : klass->factories()) scan_method_types(factory);
    if (klass->statics() != null) {
      for (auto* method : klass->statics()->nodes()) {
        scan_method_types(method);
      }
    }

    for (auto* field : klass->fields()) {
      if (field->type().is_class() && field->type().klass() == target_class) {
        auto* ast_field = ir_to_ast.lookup(field);
        if (ast_field != null && ast_field->is_Field()) {
          auto* ast_type = ast_field->as_Field()->type();
          if (ast_type != null) visitor.emit_range(class_reference_range(ast_type));
        }
      }
    }
  }
  // Global functions and global variables.
  for (auto* method : program->methods()) scan_method_types(method);
  for (auto* global : program->globals()) scan_method_types(global);
}

// Emits toitdoc reference ranges for the target.
static void emit_toitdoc_references(
    const RenameTargets& targets,
    ToitdocRegistry* toitdocs,
    UnorderedMap<ir::Node*, ast::Node*>& ir_to_ast,
    FindReferencesVisitor& visitor) {
  toitdocs->for_each([&](void* key, Toitdoc<ir::Node*> ir_toitdoc) {
    if (!ir_toitdoc.is_valid()) return;
    auto ir_refs = ir_toitdoc.refs();

    // Check if any ref in this toitdoc points to the target.
    bool has_matching_ref = false;
    for (int i = 0; i < ir_refs.length(); i++) {
      auto* ref_target = ir_refs[i];
      if (ref_target == null) continue;
      // FieldStub → Field redirect.
      if (ref_target->is_FieldStub()) ref_target = ref_target->as_FieldStub()->field();
      if (targets.contains(ref_target)) {
        has_matching_ref = true;
        break;
      }
    }
    if (!has_matching_ref) return;

    // Look up the AST node to get source ranges for the toitdoc refs.
    auto* ir_node = static_cast<ir::Node*>(key);
    auto probe = ir_to_ast.find(ir_node);
    if (probe == ir_to_ast.end()) return;
    auto* ast_node = probe->second;

    // Get the AST toitdoc from the declaration.
    Toitdoc<ast::Node*> ast_toitdoc = Toitdoc<ast::Node*>::invalid();
    if (ast_node->is_Class()) {
      ast_toitdoc = ast_node->as_Class()->toitdoc();
    } else if (ast_node->is_Method()) {
      ast_toitdoc = ast_node->as_Method()->toitdoc();
    } else if (ast_node->is_Field()) {
      ast_toitdoc = ast_node->as_Field()->toitdoc();
    }
    if (!ast_toitdoc.is_valid()) return;

    auto ast_refs = ast_toitdoc.refs();
    ASSERT(ast_refs.length() == ir_refs.length());

    for (int i = 0; i < ir_refs.length(); i++) {
      auto* ref_target = ir_refs[i];
      if (ref_target == null) continue;
      if (ref_target->is_FieldStub()) ref_target = ref_target->as_FieldStub()->field();
      if (!targets.contains(ref_target)) continue;

      auto* ast_ref_node = ast_refs[i];
      if (!ast_ref_node->is_ToitdocReference()) continue;
      auto* toitdoc_ref = ast_ref_node->as_ToitdocReference();

      auto* ref_target_expr = toitdoc_ref->target();
      if (ref_target_expr == null) continue;

      // For Dot expressions (e.g., `$Class.method`), emit only the part
      // that corresponds to the rename target.
      if (ref_target_expr->is_Dot()) {
        auto* dot = ref_target_expr->as_Dot();
        // The resolver resolves `$Class.method` to the method, not the class.
        // So a matching ref means we're renaming the method → emit the name part.
        visitor.emit_range(dot->name()->selection_range());
      } else {
        visitor.emit_range(ref_target_expr->selection_range());
      }
    }
  });
}

// Returns the range of the definition. It might include more than the name.
static Source::Range definition_range(ir::Node* target,
                                      UnorderedMap<ir::Node*, ast::Node*>& ir_to_ast) {
  if (target->is_Parameter()) {
    // The parameter's range covers prefixes and brackets (`--name`, `[name]`);
    // the AST has the exact range of the name.
    auto* ast_node = ir_to_ast.lookup(target);
    if (ast_node != null && ast_node->is_Parameter()) {
      return ast_node->as_Parameter()->name()->selection_range();
    }
  } else if (target->is_Method()) {
    // For named constructors and factories, ir::Method::range() covers only the
    // "constructor" keyword (set from ast::Method::selection_range() during
    // resolution). The actual name (e.g., "my-named-ctor" in
    // "constructor.my-named-ctor") lives in the ast::Dot node's name()
    // Identifier. Use its range instead.
    // TODO(floitsch): Investigate whether ir::Method should store a name range
    // that covers the named constructor/factory name, so we don't need to go
    // through the ir_to_ast map here.
    auto* method = target->as_Method();
    if (method->is_constructor() || method->is_factory()) {
      auto* ast_node = ir_to_ast.lookup(target);
      if (ast_node != null && ast_node->is_Method()) {
        auto* name_or_dot = ast_node->as_Method()->name_or_dot();
        if (name_or_dot != null) return name_range(name_or_dot);
      }
    }
  }
  return target_range(target);
}

// find_and_emit_all_references
void find_and_emit_all_references(
    ir::Node* target,
    ir::Program* program,
    SourceManager* source_manager,
    UnorderedMap<ir::Node*, ast::Node*>& ir_to_ast,
    const UnorderedMap<ir::CallVirtual*, ir::Class*>& receiver_classes,
    LspProtocol* protocol,
    ToitdocRegistry* toitdocs,
    const std::vector<Resolver::ShowExportReference>& show_export_references,
    const std::vector<Resolver::ClassHierarchyReference>& class_hierarchy_references) {
  // When the target is a FieldStub (synthetic getter/setter), redirect to the
  // underlying Field. The user intends to rename the field.
  if (target->is_FieldStub()) {
    target = target->as_FieldStub()->field();
  }

  // Operators cannot be meaningfully renamed.
  if (target->is_Method() && is_operator_name(target->as_Method()->name())) exit(0);
  // Unnamed constructors only have the keyword.
  if (target->is_Method() && is_unnamed_constructor_or_factory(target->as_Method())) exit(0);

  RenameTargets targets(program, source_manager, ir_to_ast);
  targets.add(target);

  // Refuse to rename symbols if one of the definitions isn't editable. That is
  // the case for the SDK and for non-path packages (e.g., git dependencies).
  // For example, a method that implements an interface of the SDK must keep its
  // name.
  for (auto* node : targets.nodes()) {
    if (is_sdk_target(node, source_manager)) exit(0);
    auto* source = source_for_range(target_range(node), source_manager);
    if (source == null) continue;
    auto package = source->package();
    if (package.is_valid() &&
        package.id() != Package::ENTRY_PACKAGE_ID &&
        !package.is_path_package()) {
      exit(0);
    }
  }

  FindReferencesVisitor visitor(target, targets, source_manager, ir_to_ast, receiver_classes, protocol);

  // Emit the definitions.
  for (auto* node : targets.nodes()) {
    visitor.emit_range(definition_range(node, ir_to_ast));
  }

  // Class-specific reference scanning.
  if (target->is_Class()) {
    auto* target_class = target->as_Class();
    emit_class_hierarchy_references(target_class, program, ir_to_ast,
                                    class_hierarchy_references, visitor);
    emit_type_annotation_references(target_class, program, ir_to_ast, visitor);
  }

  // Show/export clause references.
  for (const auto& ref : show_export_references) {
    if (targets.contains(unwrap_reference(ref.target))) {
      visitor.emit_range(ref.range);
    }
  }

  // Toitdoc reference scanning.
  emit_toitdoc_references(targets, toitdocs, ir_to_ast, visitor);

  // Expression-level references (static, virtual, typechecks).
  visitor.visit(program);
  exit(0);
}

} // namespace toit::compiler
} // namespace toit
