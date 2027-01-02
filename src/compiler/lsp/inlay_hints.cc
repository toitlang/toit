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
#include <cstring>
#include <string>
#include <unordered_map>
#include <vector>

#include "inlay_hints.h"

#include "../ast.h"
#include "../ir.h"
#include "../symbol.h"
#include "../token.h"

namespace toit {
namespace compiler {

namespace {

// These values are the ones of the LSP specification (InlayHintKind).
static const int KIND_TYPE = 1;
static const int KIND_PARAMETER = 2;

struct InlayHint {
  int line;
  int column;
  int kind;
  std::string label;
};

/// The target of a call, together with the shape of the call.
struct CallTarget {
  ir::Method* method;
  // The number of unnamed arguments that are blocks.
  int unnamed_block_count;
  // Whether a non-block argument was seen after an unnamed block argument.
  // Such a call is an error, and the arguments can't be mapped to the
  // parameters by their position.
  bool has_misplaced_block;
  // Whether different calls ended at the same position.
  bool is_ambiguous;
};

/// Collects the targets of all calls, and the inferred types of all locals.
///
/// The resolver doesn't keep track of which AST node led to which IR node.
/// The IR nodes do have ranges, and these end where the identifier of the
/// AST node ends. As such, all information is keyed by the position where
/// the corresponding identifier ends.
///
/// Positions are unique across all sources, so that the collector can simply
/// run over the whole program.
class TypedProgramCollector : public ir::TraversingVisitor {
 public:
  void collect(ir::Program* program) {
    for (auto klass : program->classes()) {
      for (auto method : klass->methods()) collect_method(method);
    }
    for (auto method : program->methods()) collect_method(method);
    for (auto global : program->globals()) collect_method(global);
  }

  void record_virtual(ir::CallVirtual* node, ir::Method* method) {
    record_call(node->range(), node, method);
  }

  const CallTarget* call_target_at(Source::Position position) const {
    auto probe = calls_.find(position.hash());
    if (probe == calls_.end()) return null;
    if (probe->second.is_ambiguous) return null;
    return &probe->second;
  }

  /// The inferred type of the local whose name ends at the given position.
  ///
  /// Returns an invalid type if there is no such local, or if the local
  /// was declared with a type.
  ir::Type inferred_type_at(Source::Position position) const {
    auto probe = types_.find(position.hash());
    if (probe == types_.end()) return ir::Type::invalid();
    return probe->second;
  }

  void visit_CallStatic(ir::CallStatic* node) override {
    auto method = node->target()->target();
    // The reference to the method ends where the name of the method ends.
    // The call itself usually does too, but not always.
    record_call(node->target()->range(), node, method);
    record_call(node->range(), node, method);
    TraversingVisitor::visit_CallStatic(node);
  }
  void visit_CallConstructor(ir::CallConstructor* node) override {
    visit_CallStatic(node);
  }
  void visit_Lambda(ir::Lambda* node) override {
    // The captured arguments are compiler-generated and have the range
    // of the whole lambda. Only the lambda's code has source references.
    node->code()->accept(this);
  }

  void visit_AssignmentDefine(ir::AssignmentDefine* node) override {
    auto local = node->local();
    if (!local->has_explicit_type() && local->range().is_valid()) {
      types_.insert({ local->range().to().hash(), local->type() });
    }
    TraversingVisitor::visit_AssignmentDefine(node);
  }

 private:
  std::unordered_map<size_t, CallTarget> calls_;
  std::unordered_map<size_t, ir::Type> types_;

  void collect_method(ir::Method* method) {
    if (method->has_body()) method->body()->accept(this);
  }

  void record_call(const Source::Range& range, ir::Call* node, ir::Method* method) {
    if (!range.is_valid() || method == null) return;
    auto key = range.to().hash();
    auto probe = calls_.find(key);
    if (probe != calls_.end()) {
      if (probe->second.method != method) probe->second.is_ambiguous = true;
      return;
    }
    auto shape = node->shape();
    auto arguments = node->arguments();
    int unnamed_count = arguments.length() - shape.names().length();
    bool has_misplaced_block = false;
    bool seen_block = false;
    for (int i = 0; i < unnamed_count; i++) {
      if (arguments[i]->is_block()) {
        seen_block = true;
      } else if (seen_block) {
        has_misplaced_block = true;
      }
    }
    CallTarget call_target = {
      .method = method,
      .unnamed_block_count = shape.unnamed_block_count(),
      .has_misplaced_block = has_misplaced_block,
      .is_ambiguous = false,
    };
    calls_.insert({ key, call_target });
  }
};

/// Walks the AST of a unit and creates the hints.
///
/// The AST provides the exact positions of the arguments, and makes it
/// possible to recognize code that was actually written by the user (in
/// contrast to code that was generated by the compiler).
class HintVisitor : public ast::TraversingVisitor {
 public:
  HintVisitor(const TypedProgramCollector* collector, SourceManager* manager)
      : collector_(collector)
      , manager_(manager) {}

  std::vector<InlayHint>& hints() { return hints_; }

  void visit_Call(ast::Call* node) override {
    TraversingVisitor::visit_Call(node);
    if (node->is_call_primitive()) return;
    auto call_target = target_of(node->target());
    if (call_target == null) return;
    if (call_target->has_misplaced_block) return;
    auto method = call_target->method;
    auto parameters = method->parameters();
    int parameter_offset = method->has_implicit_this() ? 1 : 0;

    auto arguments = node->arguments();
    int unnamed_count = 0;
    for (auto argument : arguments) {
      if (!argument->is_NamedArgument()) unnamed_count++;
    }
    // The unnamed block arguments are always after the non-block arguments.
    int unnamed_non_block_count = unnamed_count - call_target->unnamed_block_count;

    // The resolver reports an error if a block is followed by a non-block
    // argument, but still resolves the call. The remaining arguments can't
    // be reliably mapped to parameters.
    int unnamed_position = 0;
    for (auto argument : arguments) {
      if (argument->is_NamedArgument()) continue;
      if (unnamed_position++ >= unnamed_non_block_count) break;
      if (is_block_literal(argument)) return;
    }

    int unnamed_index = 0;
    for (auto argument : arguments) {
      if (argument->is_NamedArgument()) continue;
      int index = unnamed_index++;
      if (index >= unnamed_non_block_count) break;
      int parameter_index = index + parameter_offset;
      if (parameter_index >= parameters.length()) break;
      auto parameter = parameters[parameter_index];
      if (parameter->is_block()) break;
      auto name = parameter->name();
      if (!is_helpful(name, method, argument)) continue;
      add(start_of(argument), KIND_PARAMETER, std::string(name.c_str()) + ":");
    }
  }

  void visit_DeclarationLocal(ast::DeclarationLocal* node) override {
    TraversingVisitor::visit_DeclarationLocal(node);
    if (node->type() != null) return;
    auto name = node->name();
    if (name == null || !name->selection_range().is_valid()) return;
    auto position = name->selection_range().to();
    auto type = collector_->inferred_type_at(position);
    if (!type.is_valid() || !type.is_class()) return;
    if (has_obvious_type(node->value())) return;
    std::string label = "/";
    label += type.klass()->name().c_str();
    if (type.is_nullable()) label += "?";
    add(position, KIND_TYPE, label);
  }

 private:
  const TypedProgramCollector* collector_;
  SourceManager* manager_;
  std::vector<InlayHint> hints_;

  /// Returns the target of a call whose AST target is the given [node].
  const CallTarget* target_of(ast::Expression* node) const {
    ast::Identifier* name = null;
    if (node->is_Identifier()) {
      name = node->as_Identifier();
    } else if (node->is_Dot()) {
      name = node->as_Dot()->name();
    }
    if (name == null || !name->selection_range().is_valid()) return null;
    return collector_->call_target_at(name->selection_range().to());
  }

  /// Whether the given [node] is a block that is written at this place.
  static bool is_block_literal(ast::Expression* node) {
    while (node->is_Parenthesis()) node = node->as_Parenthesis()->expression();
    return node->is_Block();
  }

  /// Returns the position where the given [node] starts.
  ///
  /// The full range of a node doesn't always include the expression the
  /// node starts with. For example, the range of an index expression only
  /// covers the brackets, but not the receiver.
  static Source::Position start_of(ast::Expression* node) {
    auto result = node->full_range().from();
    ast::Expression* first = null;
    if (node->is_Index()) {
      first = node->as_Index()->receiver();
    } else if (node->is_IndexSlice()) {
      first = node->as_IndexSlice()->receiver();
    } else if (node->is_Dot()) {
      first = node->as_Dot()->receiver();
    } else if (node->is_Call()) {
      first = node->as_Call()->target();
    } else if (node->is_Binary()) {
      first = node->as_Binary()->left();
    } else if (node->is_Unary() && !node->as_Unary()->prefix()) {
      first = node->as_Unary()->expression();
    }
    if (first != null && first->full_range().is_valid()) {
      auto first_start = start_of(first);
      if (!result.is_valid() || first_start.is_before(result)) result = first_start;
    }
    return result;
  }

  /// Whether the type of the given expression is obvious to a reader.
  bool has_obvious_type(ast::Expression* node) const {
    if (node == null) return true;
    if (node->is_Parenthesis()) return has_obvious_type(node->as_Parenthesis()->expression());
    if (node->is_LiteralNull() ||
        node->is_LiteralUndefined() ||
        node->is_LiteralBoolean() ||
        node->is_LiteralInteger() ||
        node->is_LiteralCharacter() ||
        node->is_LiteralString() ||
        node->is_LiteralStringInterpolation() ||
        node->is_LiteralFloat() ||
        node->is_LiteralList() ||
        node->is_LiteralByteArray() ||
        node->is_LiteralSet() ||
        node->is_LiteralMap()) {
      return true;
    }
    if (node->is_Unary()) {
      auto unary = node->as_Unary();
      // The result of 'not' is always a boolean.
      if (unary->kind() == Token::NOT) return true;
      // Negative numbers. For other operands the operator can return
      // anything.
      auto operand = unary->expression();
      return operand->is_LiteralInteger() || operand->is_LiteralFloat();
    }
    if (node->is_Binary()) {
      auto kind = node->as_Binary()->kind();
      // The type is written right there.
      return kind == Token::AS;
    }
    // Instantiations: 'Foo', 'Foo 1 2', 'Foo.named', 'prefix.Foo 3'.
    auto target = node->is_Call() ? node->as_Call()->target() : node;
    auto call_target = target_of(target);
    if (call_target == null) return false;
    auto method = call_target->method;
    return method->is_constructor() || method->is_factory();
  }

  /// Whether a hint with the given parameter [name] helps to understand
  /// the [argument].
  bool is_helpful(Symbol name, ir::Method* method, ast::Expression* argument) const {
    if (!name.is_valid()) return false;
    const char* name_string = name.c_str();
    size_t name_length = strlen(name_string);
    if (name == Symbols::_) return false;
    // Single-character parameter names (like 'x') don't carry any information.
    if (name_length <= 1) return false;
    // The implicit 'this' of instance methods and constructors isn't an
    // argument the user writes.
    if (method->resolution_shape_no_this().max_unnamed_non_block() <= 1) {
      // If there is only one argument, the name of the method generally
      // says enough: 'throw "ERROR"', 'print message', 'list.add element'.
      // The exception are literals, which don't have any name that could
      // help: 'Channel capacity: 1'.
      if (!is_opaque_literal(argument)) return false;
    }

    // The argument already has the name of the parameter: 'foo.resize width height'.
    ast::Identifier* argument_name = null;
    if (argument->is_Identifier()) {
      argument_name = argument->as_Identifier();
    } else if (argument->is_Dot()) {
      argument_name = argument->as_Dot()->name();
    }
    if (argument_name != null && is_same_name(argument_name->data(), name)) return false;

    // The method name already contains the name of the parameter: 'set-mode mode'.
    auto method_name = method->name();
    if (method_name.is_valid()) {
      const char* method_string = method_name.c_str();
      size_t method_length = strlen(method_string);
      if (method_length == name_length) {
        if (strcmp(method_string, name_string) == 0) return false;
      } else if (method_length > name_length) {
        const char* suffix = method_string + (method_length - name_length);
        if (strcmp(suffix, name_string) == 0 && (suffix[-1] == '-' || suffix[-1] == '_')) return false;
      }
    }
    return true;
  }

  /// Whether the given [node] is a literal that doesn't say what it stands for.
  static bool is_opaque_literal(ast::Expression* node) {
    if (node->is_Parenthesis()) return is_opaque_literal(node->as_Parenthesis()->expression());
    // Negative numbers.
    if (node->is_Unary()) return is_opaque_literal(node->as_Unary()->expression());
    return node->is_LiteralNull() ||
        node->is_LiteralBoolean() ||
        node->is_LiteralInteger() ||
        node->is_LiteralCharacter() ||
        node->is_LiteralFloat();
  }

  /// Whether the two names are the same, ignoring the trailing '_' that
  /// marks private identifiers.
  static bool is_same_name(Symbol a, Symbol b) {
    if (!a.is_valid() || !b.is_valid()) return false;
    if (a == b) return true;
    const char* a_string = a.c_str();
    const char* b_string = b.c_str();
    size_t a_length = strlen(a_string);
    size_t b_length = strlen(b_string);
    if (a_length > 0 && a_string[a_length - 1] == '_') a_length--;
    if (b_length > 0 && b_string[b_length - 1] == '_') b_length--;
    return a_length == b_length && strncmp(a_string, b_string, a_length) == 0;
  }

  void add(Source::Position position, int kind, const std::string& label) {
    auto location = manager_->compute_location(position);
    hints_.push_back({
      .line = location.line_number - 1,
      .column = utf16_offset_in_line(location),
      .kind = kind,
      .label = label,
    });
  }
};

}  // namespace

void emit_inlay_hints(ast::Unit* unit,
                      ir::Program* program,
                      const std::vector<std::pair<ir::CallVirtual*, ir::Method*>>& virtual_targets,
                      SourceManager* source_manager,
                      LspProtocol* protocol) {
  TypedProgramCollector collector;
  collector.collect(program);
  for (auto& entry : virtual_targets) {
    collector.record_virtual(entry.first, entry.second);
  }

  HintVisitor visitor(&collector, source_manager);
  unit->accept(&visitor);

  auto& hints = visitor.hints();
  std::stable_sort(hints.begin(), hints.end(), [](const InlayHint& a, const InlayHint& b) {
    if (a.line != b.line) return a.line < b.line;
    return a.column < b.column;
  });

  protocol->inlay_hints()->emit_size(static_cast<int>(hints.size()));
  for (auto& hint : hints) {
    protocol->inlay_hints()->emit_hint(hint.line, hint.column, hint.kind, hint.label.c_str());
  }
}

} // namespace toit::compiler
} // namespace toit
