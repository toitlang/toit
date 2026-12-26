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

#include <vector>
#include <algorithm>
#include <map>

#include "semantic.h"

#include "lsp.h"

#include "../ast.h"
#include "../ir.h"
#include "../map.h"
#include "../resolver_scope.h"
#include "../symbol.h"
#include "../token.h"

namespace toit {
namespace compiler {

namespace {

// This list must be kept in sync with the one in compiler.toit.
enum class TokenType {
  NAMESPACE = 0,
  CLASS,
  INTERFACE,
  PARAMETER,
  VARIABLE,
  PROPERTY,
  METHOD,
  FUNCTION,
};

// The order of these bits must be kept in sync with the one in compiler.toit.
static const int DEFINITION_BIT = 1;
static const int READONLY_BIT = DEFINITION_BIT << 1;
static const int STATIC_BIT = READONLY_BIT << 1;
static const int ABSTRACT_BIT = STATIC_BIT << 1;
static const int DEFAULT_LIBRARY_BIT = ABSTRACT_BIT << 1;

struct SemanticToken {
  int line;
  int column;
  int length;
  TokenType type;
  int modifiers;
};

/// What an identifier in the source resolved to.
///
/// The resolver doesn't keep track of which identifier (AST node) led to
/// which IR node. The IR nodes do have ranges, and these end where the
/// identifier ends. The start of the range is not reliable, as it frequently
/// includes syntax that precedes the identifier (like the '.' of a dot
/// access, or the '--' of a named argument).
struct Resolution {
  // The target of the reference. Null for virtual calls.
  ir::Node* target;
  // The selector of a virtual call.
  Symbol selector;
  // The class, if the virtual call is on 'this'. Null otherwise.
  ir::Class* this_class;
  // Whether the virtual call has arguments (including block arguments).
  bool has_arguments;
  // Whether the virtual call is an assignment ('a.x = value').
  bool is_setter;
};

/// Collects the resolutions of all identifiers that are used in the code of
/// a module.
///
/// The resolutions are keyed by the position where the identifier ends. A
/// position can have multiple resolutions, as the compiler sometimes
/// generates code that reuses the range of an existing node. For example,
/// a typed parameter leads to a reference to the parameter (for the type
/// check) at the position of the parameter's declaration.
///
/// The resolutions of a position are kept in the order in which they were
/// collected, so that the tokens don't depend on the implementation of the
/// standard library.
class ResolutionCollector : public ir::TraversingVisitor {
 public:
  explicit ResolutionCollector(UnorderedMap<ir::Node*, ast::Node*>* ir_to_ast_map)
      : ir_to_ast_map_(ir_to_ast_map) {}

  void collect(Module* module) {
    for (auto klass : module->classes()) {
      holder_ = klass;
      for (auto method : klass->unnamed_constructors()) collect_method(method);
      for (auto method : klass->factories()) collect_method(method);
      for (auto method : klass->statics()->nodes()) collect_method(method);
      for (auto method : klass->methods()) collect_method(method);
    }
    holder_ = null;
    for (auto method : module->methods()) collect_method(method);
    for (auto global : module->globals()) collect_method(global);
  }

  /// Calls [callback] with all resolutions that end at the given [position].
  template<typename F>
  void for_each_at(Source::Position position, const F& callback) const {
    auto range = resolutions_.equal_range(position.hash());
    for (auto it = range.first; it != range.second; it++) {
      callback(it->second);
    }
  }

  void visit_ReferenceLocal(ir::ReferenceLocal* node) override {
    record(node->range(), node->target());
  }
  void visit_ReferenceBlock(ir::ReferenceBlock* node) override {
    record(node->range(), node->target());
  }
  void visit_ReferenceGlobal(ir::ReferenceGlobal* node) override {
    record(node->range(), node->target());
  }
  void visit_ReferenceMethod(ir::ReferenceMethod* node) override {
    record(node->range(), node->target());
  }
  void visit_ReferenceClass(ir::ReferenceClass* node) override {
    record(node->range(), node->target());
  }

  void visit_FieldLoad(ir::FieldLoad* node) override {
    record(node->range(), node->field());
    TraversingVisitor::visit_FieldLoad(node);
  }
  void visit_FieldStore(ir::FieldStore* node) override {
    record(node->range(), node->field());
    TraversingVisitor::visit_FieldStore(node);
  }

  void visit_CallStatic(ir::CallStatic* node) override {
    record(node->range(), node->target()->target());
    TraversingVisitor::visit_CallStatic(node);
  }
  void visit_CallConstructor(ir::CallConstructor* node) override {
    visit_CallStatic(node);
  }
  void visit_Lambda(ir::Lambda* node) override {
    // The captured arguments are compiler-generated references that have the
    // range of the whole lambda. Only the lambda's code has source references.
    node->code()->accept(this);
  }

  void visit_CallVirtual(ir::CallVirtual* node) override {
    Resolution resolution = {
      .target = null,
      .selector = node->selector(),
      .this_class = null,
      .has_arguments = node->arguments().length() > 0,
      .is_setter = node->shape().is_setter(),
    };
    auto receiver = node->receiver();
    if (receiver->is_ReferenceLocal() &&
        receiver->as_ReferenceLocal()->target()->name() == Symbols::this_) {
      resolution.this_class = holder_;
    }
    record(node->range(), resolution);
    // The range of setter calls is the assignment operator. The resolver
    // stores the AST node of the name for these.
    auto ast_name = ir_to_ast_map_->lookup(node);
    if (ast_name != null) record(name_range(ast_name), resolution);
    TraversingVisitor::visit_CallVirtual(node);
  }

  void visit_AssignmentLocal(ir::AssignmentLocal* node) override {
    record_assignment(node, node->local());
    TraversingVisitor::visit_AssignmentLocal(node);
  }
  void visit_AssignmentGlobal(ir::AssignmentGlobal* node) override {
    record_assignment(node, node->global());
    TraversingVisitor::visit_AssignmentGlobal(node);
  }

 private:
  UnorderedMap<ir::Node*, ast::Node*>* ir_to_ast_map_;
  // A multimap keeps entries with the same key in insertion order.
  std::multimap<size_t, Resolution> resolutions_;
  // The class of the method that is currently visited.
  ir::Class* holder_ = null;

  void collect_method(ir::Method* method) {
    if (method->has_body()) method->body()->accept(this);
  }

  static Source::Range name_range(ast::Node* node) {
    if (node->is_Dot()) return node->as_Dot()->name()->selection_range();
    return node->selection_range();
  }

  void record_assignment(ir::Assignment* node, ir::Node* target) {
    // The range of an assignment is the operator ("=", "+=", ...). The
    // resolver stores the AST node of the left-hand side.
    auto ast_left = ir_to_ast_map_->lookup(node);
    if (ast_left != null) record(name_range(ast_left), target);
  }

  void record(const Source::Range& range, ir::Node* target) {
    if (target == null) return;
    Resolution resolution = {
      .target = target,
      .selector = Symbol::invalid(),
      .this_class = null,
      .has_arguments = false,
      .is_setter = false,
    };
    record(range, resolution);
  }

  void record(const Source::Range& range, const Resolution& resolution) {
    if (!range.is_valid()) return;
    resolutions_.insert({ range.to().hash(), resolution });
  }
};

/// Walks the AST of a unit and emits a token for every identifier that could
/// be classified.
///
/// The AST provides the exact ranges of the identifiers, and makes it possible
/// to recognize declarations and types. For all other identifiers the visitor
/// uses the resolutions of the [ResolutionCollector].
class TokenVisitor : public ast::TraversingVisitor {
 public:
  TokenVisitor(Module* module,
               const char* path,
               SourceManager* manager,
               const ResolutionCollector* resolutions)
      : module_(module)
      , path_(path)
      , manager_(manager)
      , resolutions_(resolutions) {}

  void visit_Unit(ast::Unit* node) override {
    // The imports are handled in [visit_ast_import].
    for (auto ast_export : node->exports()) {
      for (auto identifier : ast_export->identifiers()) {
        emit_imported(identifier);
      }
    }
    for (auto declaration : node->declarations()) declaration->accept(this);
  }

  void visit_ast_import(ast::Import* import, Module* module) {
    auto prefix = import->prefix();
    if (prefix != null) {
      int modifiers = DEFINITION_BIT;
      emit_token(prefix->selection_range(), TokenType::NAMESPACE, modifiers);
    }
    for (auto segment : import->segments()) {
      emit_token(segment->selection_range(), TokenType::NAMESPACE);
    }
    for (auto show : import->show_identifiers()) emit_imported(show);
  }

  void visit_Class(ast::Class* node) override {
    // The name of the class is emitted in [emit_class_definition], which has
    // access to the resolved class.
    if (node->has_super()) emit_type(node->super());
    for (auto interface : node->interfaces()) emit_type(interface);
    for (auto mixin : node->mixins()) emit_type(mixin);
    bool old_is_in_class = is_in_class_;
    auto old_class = class_;
    is_in_class_ = true;
    class_ = null;
    if (node->name() != null) {
      auto entry = lookup_toplevel(node->name()->data());
      if (entry.is_class()) class_ = entry.klass();
    }
    for (auto member : node->members()) member->accept(this);
    is_in_class_ = old_is_in_class;
    class_ = old_class;
  }

  void emit_class_definition(ir::Class* klass) {
    // Classes without name (a syntax error) have the range of the token
    // that was found instead of the name.
    auto name = klass->name();
    if (!name.is_valid() || name.c_str()[0] == '\0') return;
    bool is_definition = true;
    emit_token(klass->range(), klass, is_definition);
  }

  void visit_Field(ast::Field* node) override {
    // Toplevel fields are globals.
    int modifiers = DEFINITION_BIT;
    if (node->is_final()) modifiers |= READONLY_BIT;
    if (node->is_static()) modifiers |= STATIC_BIT;
    bool is_instance_field = is_in_class_ && !node->is_static();
    auto name = node->name();
    if (name != null) {
      emit_token(name->selection_range(),
                 is_instance_field ? TokenType::PROPERTY : TokenType::VARIABLE,
                 modifiers);
    }
    if (node->type() != null) emit_type(node->type());
    if (node->initializer() != null) node->initializer()->accept(this);
  }

  void visit_Method(ast::Method* node) override {
    emit_method_name(node);
    if (node->return_type() != null) emit_type(node->return_type());
    for (auto parameter : node->parameters()) parameter->accept(this);
    if (node->body() != null) node->body()->accept(this);
  }

  void visit_Parameter(ast::Parameter* node) override {
    // Field-storing parameters ('.x' or 'this.x') refer to the field.
    if (node->is_field_storing()) {
      auto range = node->name()->selection_range();
      ir::Field* field = null;
      if (class_ != null) {
        for (auto candidate : class_->fields()) {
          if (candidate->name() == node->name()->data()) field = candidate;
        }
      }
      // Go through the field (if there is one), so that the modifiers are the
      // same as for the other references to the field.
      if (field != null) {
        emit_token(range, field);
      } else {
        emit_token(range, TokenType::PROPERTY);
      }
    } else {
      emit_token(node->name()->selection_range(), TokenType::PARAMETER, DEFINITION_BIT);
    }
    if (node->type() != null) emit_type(node->type());
    if (node->default_value() != null) node->default_value()->accept(this);
  }

  void visit_DeclarationLocal(ast::DeclarationLocal* node) override {
    int modifiers = DEFINITION_BIT;
    if (node->kind() == Token::DEFINE_FINAL) modifiers |= READONLY_BIT;
    emit_token(node->name()->selection_range(), TokenType::VARIABLE, modifiers);
    if (node->type() != null) emit_type(node->type());
    if (node->value() != null) node->value()->accept(this);
  }

  void visit_TryFinally(ast::TryFinally* node) override {
    node->body()->accept(this);
    // The handler parameters ('finally: | is-exception exception |') are
    // compiled to locals. Mark them as variables, so that their declarations
    // agree with their uses.
    for (auto parameter : node->handler_parameters()) {
      emit_token(parameter->name()->selection_range(), TokenType::VARIABLE, DEFINITION_BIT);
      if (parameter->type() != null) emit_type(parameter->type());
    }
    node->handler()->accept(this);
  }

  void visit_BreakContinue(ast::BreakContinue* node) override {
    // The label ('continue.label') isn't a reference to a declaration.
    if (node->value() != null) node->value()->accept(this);
  }

  void visit_Binary(ast::Binary* node) override {
    auto kind = node->kind();
    if (kind == Token::IS || kind == Token::IS_NOT || kind == Token::AS) {
      node->left()->accept(this);
      emit_type(node->right());
      return;
    }
    TraversingVisitor::visit_Binary(node);
  }

  void visit_NamedArgument(ast::NamedArgument* node) override {
    emit_token(node->name()->selection_range(), TokenType::PARAMETER);
    if (node->expression() != null) node->expression()->accept(this);
  }

  void visit_Dot(ast::Dot* node) override {
    auto receiver = node->receiver();
    auto name = node->name();
    receiver->accept(this);
    // Accesses on prefixes and classes are static. If they can't be resolved,
    // the resolver may still create a virtual call for them. Don't classify
    // these by their shape.
    bool allow_virtual = !is_static_receiver(receiver);
    if (emit_resolved(name, allow_virtual)) return;
    // Statically resolved accesses (as in 'prefix.foo', or 'prefix.Class.foo')
    // aren't always in the IR with the range of the name.
    bool allow_functions = true;
    emit_static(name, lookup_static(node), allow_functions);
  }

  void visit_Identifier(ast::Identifier* node) override {
    if (emit_resolved(node)) return;
    // Identifiers that aren't in the IR are prefixes ('prefix.foo'), or
    // classes of static accesses ('Class.foo').
    bool allow_functions = false;
    emit_static(node, lookup_toplevel(node->data()), allow_functions);
  }

  std::vector<SemanticToken> tokens() const { return tokens_; }

 private:
  /// Emits the token for the name of the given method declaration.
  void emit_method_name(ast::Method* node) {
    int modifiers = DEFINITION_BIT;
    if (node->is_abstract()) modifiers |= ABSTRACT_BIT;
    auto name_or_dot = node->name_or_dot();
    if (name_or_dot->is_Dot()) {
      // A named constructor: 'constructor.name'.
      auto name = name_or_dot->as_Dot()->name();
      emit_token(name->selection_range(), TokenType::METHOD, modifiers | STATIC_BIT);
      return;
    }
    if (!name_or_dot->is_Identifier()) return;
    auto name = name_or_dot->as_Identifier();
    // Operators and unnamed constructors ('constructor') aren't identifiers.
    if (!name->data().is_valid() ||
        is_operator_name(name->data()) ||
        name->data() == Symbols::constructor) {
      return;
    }
    if (!is_in_class_) {
      emit_token(name->selection_range(), TokenType::FUNCTION, modifiers);
    } else {
      if (node->is_static()) modifiers |= STATIC_BIT;
      emit_token(name->selection_range(), TokenType::METHOD, modifiers);
    }
  }

  /// Emits the tokens for a type annotation.
  ///
  /// Types are 'Class', 'prefix.Class', or nullable variants of these.
  void emit_type(ast::Expression* type) {
    if (type == null) return;
    if (type->is_Nullable()) type = type->as_Nullable()->type();
    if (type->is_Identifier()) {
      auto identifier = type->as_Identifier();
      auto entry = lookup_toplevel(identifier->data());
      if (entry.is_class()) emit_token(identifier->selection_range(), entry.klass());
    } else if (type->is_Dot()) {
      auto dot = type->as_Dot();
      if (!dot->receiver()->is_Identifier()) return;
      auto prefix = dot->receiver()->as_Identifier();
      auto prefix_entry = lookup_toplevel(prefix->data());
      if (prefix_entry.kind() != ResolutionEntry::PREFIX) return;
      emit_token(prefix->selection_range(), TokenType::NAMESPACE);
      auto entry = lookup_static(dot);
      if (entry.is_class()) emit_token(dot->name()->selection_range(), entry.klass());
    }
  }

  /// Emits the token for an identifier of a 'show' or 'export' clause.
  void emit_imported(ast::Identifier* identifier) {
    if (!identifier->data().is_valid()) return;
    UnorderedSet<ModuleScope*> already_visited;
    auto entry = module_->scope()->non_prefixed_imported()->lookup(identifier->data(), &already_visited);
    if (entry.is_empty()) return;
    switch (entry.kind()) {
      case ResolutionEntry::Kind::NODES:
      case ResolutionEntry::Kind::AMBIGUOUS:
        // Just take the first node.
        emit_token(identifier->selection_range(), entry.nodes().first());
        break;

      case ResolutionEntry::Kind::PREFIX:
        // This is an error, but we might as well mark it as namespace.
        emit_token(identifier->selection_range(), TokenType::NAMESPACE);
        break;
    }
  }

  /// Looks up the given [name] in the toplevel scope of the module.
  ResolutionEntry lookup_toplevel(Symbol name) {
    if (!name.is_valid()) return ResolutionEntry();
    return module_->scope()->lookup(name).entry;
  }

  /// Looks up the name of the given [dot], if its receiver is a prefix, or
  /// a class.
  ///
  /// Returns an empty entry otherwise.
  ResolutionEntry lookup_static(ast::Dot* dot) {
    auto name = dot->name()->data();
    if (!name.is_valid()) return ResolutionEntry();
    ResolutionEntry receiver_entry;
    auto receiver = dot->receiver();
    if (receiver->is_Identifier()) {
      receiver_entry = lookup_toplevel(receiver->as_Identifier()->data());
    } else if (receiver->is_Dot()) {
      receiver_entry = lookup_static(receiver->as_Dot());
    }
    if (receiver_entry.kind() == ResolutionEntry::PREFIX) {
      UnorderedSet<ModuleScope*> already_visited;
      return receiver_entry.prefix()->lookup(name, &already_visited);
    }
    if (receiver_entry.is_class()) {
      // The resolution map of the statics may already be invalidated. Go
      // through the nodes instead.
      ListBuilder<ir::Node*> nodes;
      for (auto method : receiver_entry.klass()->statics()->nodes()) {
        if (method->name() == name) nodes.add(method);
      }
      return ResolutionEntry(nodes.build());
    }
    return ResolutionEntry();
  }

  /// Whether the given [receiver] of a dot is a prefix or a class.
  bool is_static_receiver(ast::Expression* receiver) {
    ResolutionEntry entry;
    if (receiver->is_Identifier()) {
      auto identifier = receiver->as_Identifier();
      // Locals and members shadow the toplevel scope.
      if (is_resolved_to_non_class(identifier)) return false;
      entry = lookup_toplevel(identifier->data());
    } else if (receiver->is_Dot()) {
      entry = lookup_static(receiver->as_Dot());
    }
    return entry.kind() == ResolutionEntry::PREFIX || entry.is_class();
  }

  /// Whether the IR has a resolution for the given identifier that isn't a
  /// class (or the constructor of a class).
  bool is_resolved_to_non_class(ast::Identifier* node) {
    auto name = node->data();
    auto range = node->selection_range();
    if (!name.is_valid() || !range.is_valid()) return false;
    bool result = false;
    resolutions_->for_each_at(range.to(), [&](const Resolution& resolution) {
      auto target = resolution.target;
      if (target == null) {
        if (is_same_name(name, resolution.selector)) result = true;
        return;
      }
      if (target->is_Class()) return;
      if (target->is_Method()) {
        auto method = target->as_Method();
        if (method->is_constructor() || method->is_factory()) return;
      }
      if (is_same_name(name, name_of(target))) result = true;
    });
    return result;
  }

  /// Emits a token for an identifier that was resolved through the scopes.
  ///
  /// Always emits tokens for prefixes and classes. Other identifiers of the
  /// toplevel scope could be shadowed by locals or members, and must be
  /// resolved through the IR. As such, static and toplevel functions only
  /// get a token if [allow_functions] is true. This is only safe for
  /// identifiers that are qualified with a prefix or a class.
  void emit_static(ast::Identifier* node, const ResolutionEntry& entry, bool allow_functions) {
    if (entry.kind() == ResolutionEntry::PREFIX) {
      emit_token(node->selection_range(), TokenType::NAMESPACE);
    } else if (entry.is_class() && entry.klass()->name() == node->data()) {
      emit_token(node->selection_range(), entry.klass());
    } else if (allow_functions &&
               entry.kind() == ResolutionEntry::NODES &&
               !entry.nodes().is_empty()) {
      auto first = entry.nodes().first();
      if (first->is_Method() && !first->as_Method()->is_instance()) {
        // A static or toplevel function that was reached through a prefix, or
        // through its class.
        emit_token(node->selection_range(), first);
      }
    }
  }

  /// Emits a token for the given identifier, if the IR has a resolution for it.
  ///
  /// If [allow_virtual] is false, ignores virtual calls.
  ///
  /// Returns whether a token was emitted.
  bool emit_resolved(ast::Identifier* node, bool allow_virtual = true) {
    auto name = node->data();
    auto range = node->selection_range();
    if (!name.is_valid() || !range.is_valid()) return false;
    // 'this' is a keyword, even though it is compiled as a parameter.
    if (name == Symbols::this_) return true;
    bool emitted = false;
    resolutions_->for_each_at(range.to(), [&](const Resolution& resolution) {
      if (emitted) return;
      if (resolution.target == null) {
        if (!allow_virtual) return;
        if (!is_same_name(name, resolution.selector)) return;
        // The tokens are emitted before the types are checked. As such, the
        // target of a virtual call is only known when the call is on 'this'.
        ir::Node* member = null;
        if (resolution.this_class != null) {
          member = lookup_member(resolution.this_class, resolution.selector);
        }
        if (member != null) {
          emitted = emit_token(range, member);
        } else {
          emitted = emit_token(range, virtual_call_type(resolution));
        }
        return;
      }
      auto target = resolution.target;
      if (target->is_Method()) {
        auto method = target->as_Method();
        if ((method->is_constructor() || method->is_factory()) &&
            method->holder() != null &&
            method->holder()->name() == name) {
          // An unnamed constructor. The identifier is the name of the class.
          emit_token(range, method->holder());
          emitted = true;
          return;
        }
      }
      if (!is_same_name(name, name_of(target))) return;
      emitted = emit_token(range, target);
    });
    return emitted;
  }

  static Symbol name_of(ir::Node* node) {
    if (node->is_Local()) return node->as_Local()->name();
    if (node->is_Method()) return node->as_Method()->name();
    if (node->is_Field()) return node->as_Field()->name();
    if (node->is_Class()) return node->as_Class()->name();
    return Symbol::invalid();
  }

  /// Whether the identifier [name] refers to a target with the given
  /// [target_name].
  ///
  /// Setters have a trailing '=' in their name.
  static bool is_same_name(Symbol name, Symbol target_name) {
    if (!name.is_valid() || !target_name.is_valid()) return false;
    if (name == target_name) return true;
    const char* name_str = name.c_str();
    const char* target_str = target_name.c_str();
    size_t length = strlen(name_str);
    return strncmp(name_str, target_str, length) == 0 &&
        (target_str[length] == '\0' || strcmp(&target_str[length], "=") == 0);
  }

  /// Finds the member with the given [selector] in the given [klass], its
  /// mixins, its superclasses, and its interfaces.
  ///
  /// Returns null if no member was found.
  static ir::Node* lookup_member(ir::Class* klass, Symbol selector) {
    // Prefer implementations over the declarations of interfaces.
    for (int i = 0; i < 2; i++) {
      bool include_interfaces = i == 1;
      std::vector<ir::Class*> visited;
      auto result = lookup_member(klass, selector, include_interfaces, &visited);
      if (result != null) return result;
    }
    return null;
  }

  static ir::Node* lookup_member(ir::Class* klass,
                                 Symbol selector,
                                 bool include_interfaces,
                                 std::vector<ir::Class*>* visited) {
    if (klass == null) return null;
    // Programs with errors may have cycles in their hierarchy.
    if (std::find(visited->begin(), visited->end(), klass) != visited->end()) return null;
    visited->push_back(klass);
    for (auto field : klass->fields()) {
      if (is_same_name(field->name(), selector)) return field;
    }
    for (auto method : klass->methods()) {
      if (is_same_name(method->name(), selector)) return method;
    }
    for (auto mixin : klass->mixins()) {
      auto result = lookup_member(mixin, selector, include_interfaces, visited);
      if (result != null) return result;
    }
    auto result = lookup_member(klass->super(), selector, include_interfaces, visited);
    if (result != null) return result;
    if (include_interfaces) {
      for (auto interface : klass->interfaces()) {
        result = lookup_member(interface, selector, include_interfaces, visited);
        if (result != null) return result;
      }
    }
    return null;
  }

  /// The token type for a virtual call with unknown target.
  ///
  /// Assignments and accesses without arguments are treated as properties,
  /// as they look like one.
  static TokenType virtual_call_type(const Resolution& resolution) {
    if (resolution.is_setter) return TokenType::PROPERTY;
    return resolution.has_arguments ? TokenType::METHOD : TokenType::PROPERTY;
  }

  /// Emits a token for a reference to the given [node].
  ///
  /// Returns whether a token was emitted.
  bool emit_token(const Source::Range& range, ir::Node* node, bool is_definition = false) {
    int modifiers = 0;
    if (is_definition) modifiers |= DEFINITION_BIT;
    if (node->is_Local()) {
      auto local = node->as_Local();
      if (local->is_final()) modifiers |= READONLY_BIT;
      return emit_token(range, local->is_Parameter() ? TokenType::PARAMETER : TokenType::VARIABLE, modifiers);
    }
    if (node->is_Class()) {
      auto klass = node->as_Class();
      if (klass->is_abstract()) modifiers |= ABSTRACT_BIT;
      if (klass->is_runtime_class()) modifiers |= DEFAULT_LIBRARY_BIT;
      TokenType token_type = TokenType::CLASS;  // Initialize with a value, to silence compiler warnings.
      switch (klass->kind()) {
        case ir::Class::CLASS:
        case ir::Class::MONITOR:
        case ir::Class::MIXIN:
          token_type = TokenType::CLASS;
          break;
        case ir::Class::INTERFACE:
          token_type = TokenType::INTERFACE;
          break;
      }
      return emit_token(range, token_type, modifiers);
    }
    if (node->is_Field()) {
      if (node->as_Field()->is_final()) modifiers |= READONLY_BIT;
      return emit_token(range, TokenType::PROPERTY, modifiers);
    }
    if (node->is_Global()) {
      auto global = node->as_Global();
      if (global->is_final()) modifiers |= READONLY_BIT;
      // Globals with a holder are static fields.
      if (global->holder() != null) modifiers |= STATIC_BIT;
      return emit_token(range, TokenType::VARIABLE, modifiers);
    }
    if (node->is_FieldStub()) {
      if (node->as_FieldStub()->field()->is_final()) modifiers |= READONLY_BIT;
      return emit_token(range, TokenType::PROPERTY, modifiers);
    }
    if (node->is_Method()) {
      auto method = node->as_Method();
      if (method->is_abstract()) modifiers |= ABSTRACT_BIT;
      if (method->is_instance()) return emit_token(range, TokenType::METHOD, modifiers);
      // Static methods, and named constructors and factories.
      if (method->holder() != null) return emit_token(range, TokenType::METHOD, modifiers | STATIC_BIT);
      return emit_token(range, TokenType::FUNCTION, modifiers);
    }
    return false;
  }

  bool emit_token(const Source::Range& range, TokenType type, int modifiers = 0) {
    if (!range.is_valid()) return false;
    auto location_from = manager_->compute_location(range.from());
    auto location_to = manager_->compute_location(range.to());
    if (location_from.source->absolute_path() != path_) return false;
    if (location_from.line_number != location_to.line_number) return false;
    int column_from = utf16_offset_in_line(location_from);
    int column_to = utf16_offset_in_line(location_to);
    if (column_to <= column_from) return false;
    tokens_.push_back({
      .line = location_from.line_number - 1,
      .column = column_from,
      .length = column_to - column_from,
      .type = type,
      .modifiers = modifiers,
    });
    return true;
  }

  Module* module_;
  const char* path_;
  SourceManager* manager_;
  const ResolutionCollector* resolutions_;
  bool is_in_class_ = false;
  // The class that is currently visited. Null, if it couldn't be found.
  ir::Class* class_ = null;
  std::vector<SemanticToken> tokens_;
};

}

void emit_tokens(Module* module,
                 const char* path,
                 SourceManager* manager,
                 UnorderedMap<ir::Node*, ast::Node*>* ir_to_ast_map,
                 LspProtocol* protocol) {
  ResolutionCollector resolutions(ir_to_ast_map);
  resolutions.collect(module);

  TokenVisitor visitor(module, path, manager, &resolutions);

  for (auto prefixed : module->imported_modules()) {
    if (!prefixed.is_explicitly_imported) continue;
    visitor.visit_ast_import(prefixed.import, module);
  }

  for (auto cls : module->classes()) {
    visitor.emit_class_definition(cls);
  }

  module->unit()->accept(&visitor);

  auto tokens = visitor.tokens();

  // The sort must be stable, so that the first token of a range is the one
  // that is kept below.
  std::stable_sort(tokens.begin(), tokens.end(), [&](const SemanticToken& a,
                                                     const SemanticToken& b) {
    if (a.line < b.line) return true;
    if (a.line > b.line) return false;
    return a.column < b.column;
  });

  // Tokens must not overlap. Drop the ones that overlap with an earlier one.
  std::vector<SemanticToken> unique_tokens;
  for (auto token : tokens) {
    if (!unique_tokens.empty()) {
      auto& last = unique_tokens.back();
      if (last.line == token.line && token.column < last.column + last.length) continue;
    }
    unique_tokens.push_back(token);
  }

  protocol->semantic()->emit_size(static_cast<int>(unique_tokens.size()));
  int last_line = 0;
  int last_column = 0;
  for (auto token : unique_tokens) {
    int delta_line = token.line - last_line;
    int delta_column = delta_line == 0 ? token.column - last_column : token.column;
    int encoded_token_type = static_cast<int>(token.type);
    protocol->semantic()->emit_token(delta_line,
                                     delta_column,
                                     token.length,
                                     encoded_token_type,
                                     token.modifiers);
    last_line = token.line;
    last_column = token.column;
  }
  exit(0);
}

} // namespace toit::compiler
} // namespace toit
