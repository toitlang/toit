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

#pragma once

#include <vector>
#include <functional>

#include "ast.h"
#include "ir.h"
#include "diagnostic.h"
#include "map.h"
#include "resolver_scope.h"
#include "symbol.h"

namespace toit {
namespace compiler {

class LspSelectionHandler;

class MethodResolver : public ast::Visitor {
 private:
  enum LoopStatus {
    NO_LOOP,  // Currently not in a loop.
    IN_LOOP,  // In a loop. (Break/continue is active).
    IN_BLOCKED_LOOP,  // In a loop, but also in a block.
    IN_LAMBDA_LOOP,   // In a loop, but also in a lambda (break/continue is not allowed).
    IN_DEFER_LOOP,    // In a loop, but also in the body of a `defer` (break/continue is not allowed).
  };

  enum ResolutionMode {
    STATIC,                     // Compiling static code.
    CONSTRUCTOR_STATIC,         // Compiling the static part of the constructor.
    CONSTRUCTOR_INSTANCE,       // Compiling the dynamic/instance part of the constructor.
    CONSTRUCTOR_LIMBO_STATIC,   // Compiling the body of a constructor that is still static.
    CONSTRUCTOR_LIMBO_INSTANCE, // Compiling the body of a constructor that has implicitly switched to dynamic.
    CONSTRUCTOR_SUPER,          // Compiling the super call in the constructor.
    FIELD,                      // Compiling the initializer of fields.
    INSTANCE,                   // Compiling instance code.
  };

 public:
  MethodResolver(ir::Method* method,
                 ir::Class* holder,
                 Scope* scope,
                 UnorderedMap<ir::Node*, ast::Node*>* ir_to_ast_map,
                 Module* entry_module,
                 Module* core_module,
                 const std::vector<Module*>* combined_modules,
                 Lsp* lsp,
                 SourceManager* source_manager,
                 Diagnostics* diagnostics)
      : method_(method)
      , holder_(holder)
      , ir_to_ast_map_(ir_to_ast_map)
      , entry_module_(entry_module)
      , core_module_(core_module)
      , combined_modules_(combined_modules)
      , lsp_(lsp)
      , source_manager_(source_manager)
      , diagnostics_(diagnostics)
      , scope_(scope)
      , resolution_mode_(STATIC)
      , super_forcing_expression_(null)
      , block_has_direct_field_access_(true)
      , current_lambda_(null)
      , loop_status_(NO_LOOP)
      , loop_block_depth_(0) {
    auto core_scope = core_module->scope();
    auto entry = core_scope->lookup(Symbols::bool_).entry;
    if (!entry.is_class()) FATAL("MISSING BOOL TYPE");
    bool_type_ = ir::Type(entry.klass());
    entry = core_scope->lookup(Symbols::True).entry;
    if (!entry.is_class()) FATAL("MISSING TRUE TYPE");
    true_type_ = ir::Type(entry.klass());
    entry = core_scope->lookup(Symbols::False).entry;
    if (!entry.is_class()) FATAL("MISSING FALSE TYPE");
    false_type_ = ir::Type(entry.klass());
  }

  void resolve_fill();

  /// Resolves the given field, and generates diagnostic messages.
  void resolve_field(ir::Field* ir_field);

  static Symbol this_identifier() { return Symbols::this_; }

  std::vector<ir::AssignmentGlobal*>& global_assignments() { return global_assignments_; }

 private:
  ir::Type resolve_type(ast::Expression* node, bool is_return_type);
  void resolve_fill_field_stub();
  void resolve_fill_constructor();
  void resolve_fill_global();
  void resolve_fill_method();

  int _find_super_invocation(List<ast::Expression*> expressions);
  ir::Expression* _accumulate_concatenation(ir::Expression* lhs, ir::Expression* rhs, Source::Range range);

 private:
  typedef const std::function<ir::Local* (ir::Expression*)> CreateTemp;
  typedef const std::function<ir::Expression* (ir::Expression*)> StoreOldValue;

  ir::Method* method_;
  ir::Class* holder_;
  UnorderedMap<ir::Node*, ast::Node*>* ir_to_ast_map_;
  Module* entry_module_;
  Module* core_module_;
  const std::vector<Module*>* combined_modules_;
  Lsp* lsp_;
  SourceManager* source_manager_;
  Diagnostics* diagnostics_;
  std::vector<ir::Node*> stack_;
  Scope* scope_;
  ResolutionMode resolution_mode_;
  // The expression that forced to switch the constructor to instance mode.
  ast::Expression* super_forcing_expression_;
  /// Assuming we are in the static part of a constructor, whether
  /// the current block is allowed to access a field directly.
  ///
  /// Specifically, we do allow:
  ///     class A:
  ///       field-x/int
  ///       field-y/int
  ///       constructor:
  ///         field-y = 499
  ///         [1].do:
  ///           field-x = field-y + it
  ///
  /// However, we don't allow:
  ///     constructor:
  ///        b := :
  ///          field-x = 499
  ///          field-y = 499
  ///        field-x = 42
  ///        field-y = 42
  ///        super
  ///        b.call
  bool block_has_direct_field_access_;
  ast::Node* current_lambda_;
  LoopStatus loop_status_;
  int loop_block_depth_;
  bool has_primitive_invocation_ = false;
  std::vector<std::pair<Symbol, ast::Node*>> break_continue_label_stack_;
  // The innermost `defer` whose body we are currently resolving.
  // Null, if we are in a lambda inside that body.
  ast::Defer* current_defer_ = null;
  // The size of the label stack at the beginning of the innermost `defer`
  // body. Labels below that index can't be reached.
  int defer_label_boundary_ = 0;

  std::vector<ir::AssignmentGlobal*> global_assignments_;

  ir::Type bool_type_ = ir::Type::invalid();
  ir::Type true_type_ = ir::Type::invalid();
  ir::Type false_type_ = ir::Type::invalid();

  SourceManager* source_manager() const { return source_manager_; }
  Diagnostics* diagnostics() const { return diagnostics_; }
  Scope* scope() const { return scope_; }

  void push(ir::Node* value) {
    ASSERT(value != null);
    stack_.push_back(value);
  }

  ir::Node* pop() {
    ASSERT(!stack_.empty());
    ir::Node* result = stack_.back();
    stack_.pop_back();
    return result;
  }

  ir::Expression* resolve_expression(ast::Node* node, const char* error_when_block, bool allow_assignment = false);
  ir::Expression* resolve_statement(ast::Node* node, const char* error_when_block);
  // Resolves an expression that was already reported as error.
  // Doesn't restrict the expression to avoid dependent errors.
  ir::Expression* resolve_error(ast::Node* node);

  Scope::LookupResult lookup(Symbol name) const { return scope_->lookup(name); }
  Scope::LookupResult lookup(ast::Identifier* id) const { return lookup(id->data()); }

  void report_abstract_class_instantiation_error(const ast::Node* position_node,
                                                 ir::Class* ir_class);
  void report_error(ir::Node* position_node, const char* format, ...);
  void report_error(const ast::Node* position_node, const char* format, ...);
  void report_error(Source::Range range, const char* format, ...);
  void report_error(const char* format, ...);
  void report_note(ir::Node* position_node, const char* format, ...);
  void report_note(const ast::Node* position_node, const char* format, ...);
  void report_note(Source::Range range, const char* format, ...);

  void _add_parameters_to_scope(LocalScope* scope, List<ir::Parameter*> parameters);
  void _resolve_fill_parameters_return_type(Set<ir::Parameter*>* field_storing_parameters,
                                            std::vector<ir::Expression*>* parameter_expressions,
                                            bool is_constructor);
  void _resolve_fill_return_type();
  void _resolve_parameters(List<ast::Parameter*> ast_parameters,
                           bool has_implicit_this,
                           // The rest are output parameters.
                           List<ir::Parameter*>* ir_parameters,
                           Set<ir::Parameter*>* field_storing_parameters,
                           std::vector<ir::Expression*>* parameter_expressions,
                           bool is_constructor,
                           int id_offset = 0);

  bool _parameter_has_explicit_type(ir::Parameter* ir_parameter) const {
    if (!ir_parameter->type().is_any()) return true;
    auto ast_parameter = ir_to_ast_map_->at(ir_parameter)->as_Parameter();
    return ast_parameter->type() != null;
  }

  ir::Expression* _resolve_constructor_super_target(ast::Node* target_node, CallShape shape);

  struct Candidates {
    Symbol name;
    int block_depth;
    List<ir::Node*> nodes;
    // If the name resolved to a single class.
    // The nodes contain the unnamed constructor/factories in this case.
    // Erroneous programs may contain more than one class, in which case this
    //   field is not set.
    ir::Class* klass;
    bool encountered_error;
  };
  Candidates _compute_target_candidates(ast::Node* target_node, Scope* scope);
  // Computes the constructor super candidates for the current [method_].
  List<ir::Node*> _compute_constructor_super_candidates(ast::Node* target_node);
  ir::Node* _resolve_call_target(ast::Node* target_node,
                                 CallShape shape,
                                 Scope* scope = null);

  ir::Expression* _this_ref(Source::Range range,
                            bool ignore_resolution_mode = false);
  bool is_literal_this(ast::Node* node) {
    return node->is_Identifier() && node->as_Identifier()->data() == Symbols::this_;
  }
  bool is_literal_super(ast::Node* node) {
    return node->is_Identifier() && node->as_Identifier()->data() == Symbols::super;
  }
  bool is_reserved_identifier(ast::Node* node) {
    return node->is_Identifier() && is_reserved_identifier(node->as_Identifier()->data());
  }
  bool is_reserved_identifier(Symbol symbol) {
    return Symbols::is_reserved(symbol);
  }
  bool is_future_reserved_identifier(Symbol symbol) {
    return Symbols::is_future_reserved(symbol);
  }
  bool is_sdk_protected_identifier(Symbol symbol);

  void check_sdk_protection(Symbol name,
                            const Source::Range& caller_range,
                            const Source::Range& target_range);


  void _handle_lsp_call_dot(ast::Dot* ast_dot, ir::Expression* ir_receiver);
  void _handle_lsp_call_identifier(ast::Node* ast_target, ir::Node* ir_target1, ir::Node* ir_target2);

  void _visit_potential_call_identifier(ast::Node* ast_target,
                                        CallBuilder& call_builder,
                                        ast::LspSelection* named_lsp_selection,
                                        ast::Node* target_name_node,
                                        Symbol target_name);
  void _visit_potential_call_dot(ast::Dot* ast_dot,
                                 CallBuilder& call_builder,
                                 ast::LspSelection* named_lsp_selection);
  void _visit_potential_call_index(ast::Node* ast_target,
                                   CallBuilder& call_builder);
  void _visit_potential_call_index_slice(ast::Node* ast_target,
                                         CallBuilder& call_builder);
  void _visit_potential_call_super(ast::Node* ast_target,
                                   CallBuilder& call_builder,
                                   bool is_constructor_super_call,
                                   ast::LspSelection* named_lsp_selection);
  void _visit_potential_call(ast::Expression* potential_call,
                             ast::Node* ast_target,
                             List<ast::Expression*> ast_arguments = List<ast::Expression*>());

  ir::Expression* _instantiate_runtime(Symbol id,
                                       List<ir::Expression*> arguments,
                                       Source::Range range);

  ir::ReferenceMethod* _resolve_runtime_call(Symbol id, CallShape shape);
  ir::Expression* _call_runtime(Symbol id,
                                List<ir::Expression*> arguments,
                                Source::Range range);

  ir::Expression* _create_throw(ir::Expression* exception,
                                Source::Range range);
  ir::Expression* _create_array(List<ir::Expression*> entries,
                                Source::Range range);

  List<ir::Expression*> list_of(ir::Expression* single) {
    return ListBuilder<ir::Expression*>::build(single);
  }
  List<ir::Expression*> list_of(ir::Expression* first, ir::Expression* second) {
    return ListBuilder<ir::Expression*>::build(first, second);
  }
  List<ir::Expression*> list_of(ir::Expression* first, ir::Expression* second, ir::Expression* third) {
    return ListBuilder<ir::Expression*>::build(first, second, third);
  }

  typedef const std::function<ir::Expression* ()> ResolveBody;

  ir::Code* _create_code(ast::Node* node,
                         List<ast::Parameter*> parameters,
                         ResolveBody& resolve_body,
                         bool has_implicit_block_argument,
                         bool has_implicit_it_parameter,
                         Symbol label);
  ir::Code* _create_block(ast::Node* node,
                          List<ast::Parameter*> parameters,
                          ResolveBody& resolve_body,
                          bool has_implicit_it_parameter,
                          bool may_mutate_final,
                          Symbol label);
  ir::Code* _create_block(ast::Block* node,
                          bool has_implicit_it_parameter,
                          bool may_mutate_final,
                          Symbol label);
  ir::Expression* _create_lambda(ast::Lambda* node,
                                 Symbol label);
  /// Resolves the parameters of a finally block or of a `defer` body.
  ///
  /// Returns the locals that receive the values of the interpreter.
  /// Adds the parameters to the current scope, and adds the expressions that
  ///   initialize them to the [handler_expressions].
  List<ir::Local*> _resolve_handler_parameters(List<ast::Parameter*> handler_parameters,
                                               Source::Range range,
                                               ListBuilder<ir::Expression*>* handler_expressions);

  /// A resolved `defer`, without the code it protects.
  struct DeferCleanup {
    List<ir::Local*> handler_parameters;
    ir::Sequence* handler;
  };
  DeferCleanup _resolve_defer_cleanup(ast::Defer* node);
  /// Combines the [cleanup] with the code it protects.
  ///
  /// The [has_protected_code] is only used for warnings.
  ir::Expression* _create_defer(ast::Defer* node,
                                const DeferCleanup& cleanup,
                                bool has_protected_code,
                                ResolveBody& resolve_protected_code);
  /// Resolves the [expressions] as part of the current scope.
  ///
  /// The expressions that follow a `defer` are nested in the expression that
  ///   is created for the `defer`.
  /// When [is_for_effect] is true, the sequence is evaluated only for its side
  ///   effects, so a trailing block-valued statement after a `defer` is
  ///   followed by `null` instead of failing with "Can't return a block".
  List<ir::Expression*> _resolve_statements(List<ast::Expression*> expressions,
                                            bool is_for_effect);
  ir::Sequence* _resolve_sequence(ast::Sequence* node, bool is_for_effect);

  void _visit_block(ast::Block* node);
  void visit_Block(ast::Block* node);
  void visit_Lambda(ast::Lambda* node);
  void visit_Sequence(ast::Sequence* node);
  void visit_DeclarationLocal(ast::DeclarationLocal* node);
  void visit_TryFinally(ast::TryFinally* node);
  void visit_Defer(ast::Defer* node);
  void visit_If(ast::If* node);
  void visit_loop(ast::Node* node,
                  bool is_while,
                  ast::Expression* ast_initializer,
                  ast::Expression* ast_condition,
                  ast::Expression* ast_update,
                  ast::Expression* ast_body);
  void visit_While(ast::While* node);
  void visit_For(ast::For* node);
  void visit_BreakContinue(ast::BreakContinue* node);
  void visit_Error(ast::Error* node);
  void visit_Call(ast::Call* node);
  void visit_Dot(ast::Dot* node);
  void visit_Index(ast::Index* node);
  void visit_IndexSlice(ast::IndexSlice* node);
  void visit_labeled_break_continue(ast::BreakContinue* node);
  void visit_Return(ast::Return* node);
  void visit_Identifier(ast::Identifier* node);
  void visit_LspSelection(ast::LspSelection* node);
  void visit_LiteralNull(ast::LiteralNull* node);
  void visit_LiteralUndefined(ast::LiteralUndefined* node);
  void visit_literal_this(ast::Identifier* node);
  void visit_LiteralInteger(ast::LiteralInteger* node);
  void visit_LiteralString(ast::LiteralString* node) { visit_LiteralString(node, -1, true); }
  void visit_LiteralString(ast::LiteralString* node, int min_indentation, bool should_skip_leading);
  void visit_LiteralStringInterpolation(ast::LiteralStringInterpolation* node);
  void visit_LiteralBoolean(ast::LiteralBoolean* node);
  void visit_LiteralFloat(ast::LiteralFloat* node);
  void visit_LiteralCharacter(ast::LiteralCharacter* node);
  void visit_LiteralList(ast::LiteralList* node);
  void visit_LiteralByteArray(ast::LiteralByteArray* node);
  void visit_LiteralSet(ast::LiteralSet* node);
  void visit_LiteralMap(ast::LiteralMap* node);
  void visit_call_main(ast::Call* node);
  void visit_call_combined_main(ast::Call* node);
  ir::Method* find_main(Module* module, bool* takes_args);
  ir::Expression* call_main(ir::Method* main, bool takes_args, ast::Expression* arguments, Source::Range range);
  void visit_call_primitive(ast::Call* node);
  ir::AssignmentLocal* _typed_assign_local(ir::Local* local,
                                           int block_depth,
                                           ir::Expression* value,
                                           Source::Range range);
  ir::Expression* _as_or_is (ast::Binary* node);
  ir::Expression* _definition_rhs(ast::Expression* node, Symbol name);
  ir::Expression* _bad_define(ast::Binary* node);
  ir::Expression* _define(ast::Expression* node, ir::Expression* ir_right = null);
  ir::Expression* _assign(ast::Binary* node, bool is_postfix = false);
  ir::Expression* _assign_dot(ast::Binary* node,
                              CreateTemp& create_temp,
                              StoreOldValue& store_old);
  ir::Expression* _assign_index(ast::Binary* node,
                                CreateTemp& create_temp,
                                StoreOldValue& store_old);
  ir::Expression* _assign_instance_member(ast::Binary* node,
                                          Symbol selector,
                                          StoreOldValue& store_old);
  /// Returns whether the operation succeeded.
  ///
  /// Fills [ir_setter_node] and, if compound, the [ir_getter_node].
  /// The [block_depth] node is filled, if the setter/getter is a local.
  bool _assign_identifier_resolve_left(ast::Binary* node,
                                       ir::Node** ir_setter_node,
                                       ir::Node** ir_getter_node,
                                       int* block_depth);
  ir::Expression* _assign_identifier(ast::Binary* node,
                                     StoreOldValue& store_old);
  ir::Expression* _potentially_store_field(ast::Node* node,
                                           Symbol field_name,
                                           bool lookup_class_scope,
                                           ast::Expression* value,
                                           StoreOldValue& store_old);
  ir::Expression* _potentially_load_field(Symbol field_name,
                                          bool lookup_class_scope,
                                          Source::Range range);
  ir::Expression* _binary_operator(ast::Binary* node,
                                   ir::Expression* ir_left = null,
                                   ir::Expression* ir_right = null);
  ir::Expression* _binary_comparison_operator(ast::Binary* node,
                                              ir::Local* temporary = null);
  ir::Expression* _logical_operator(ast::Binary* node);

  void visit_Binary(ast::Binary* node);
  void visit_Unary(ast::Unary* node);
  void visit_Parenthesis(ast::Parenthesis* node);
};

} // namespace toit::compiler
} // namespace toit
