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

#include "signature_help.h"

#include <vector>

#include "../token.h"

namespace toit {
namespace compiler {

namespace {

/// Finds the call whose arguments surround a position.
///
/// There are two ways a position can be in the arguments of a call:
/// - It is inside the range of the call, after the target. For example, on
///   an existing argument.
/// - It comes after the call, only separated by spaces, or by line breaks
///   if the position is indented more than the call. This is the case
///   when the user is about to type the next argument. The call might not
///   have any argument yet, in which case the parser doesn't even see a call,
///   but just an identifier or a dotted expression.
///
/// Only expressions are considered. Identifiers that are types, names of
/// declarations, or part of an import can't be called, even if they are
/// followed by a space.
class EnclosingCallFinder : public ast::TraversingVisitor {
 public:
  EnclosingCallFinder(Source* source, Source::Position cursor)
      : source_(source), cursor_(cursor) {}

  /// The target of the call, or null if there is none.
  ast::Expression* target() const {
    if (enclosing_ != null) return enclosing_target_;
    if (trailing_target_ != null) return trailing_target_;
    return delimited_target_;
  }

  /// The arguments of the call that was found.
  List<ast::Expression*> arguments() const {
    auto call = enclosing_ != null ? enclosing_ : trailing_call_;
    if (call == null && trailing_target_ == null) call = delimited_;
    if (call == null) return List<ast::Expression*>();
    return call->arguments();
  }

  /// Whether the position is after the call, where a new argument would go.
  bool is_trailing() const {
    return enclosing_ == null && (trailing_target_ != null || delimited_ == null);
  }

  void visit_Call(ast::Call* node) override {
    auto target = node->target();
    auto target_range = target->full_range();
    auto range = node->full_range();
    if (range.is_valid() && target_range.is_valid()) {
      if (target_range.to().is_before(cursor_) && !range.to().is_before(cursor_)) {
        // The traversal visits outer calls first. As such, inner calls
        // replace the outer ones.
        enclosing_ = node;
        enclosing_target_ = target;
      }
      check_trailing(node, target, range);
    }
    TraversingVisitor::visit_Call(node);
  }

  void visit_Identifier(ast::Identifier* node) override {
    check_trailing(null, node, node->full_range());
  }

  void visit_Dot(ast::Dot* node) override {
    check_trailing(null, node, node->full_range());
    // The name is not an expression on its own.
    node->receiver()->accept(this);
  }

  void visit_Block(ast::Block* node) override {
    visit_code(node, [&]() { TraversingVisitor::visit_Block(node); });
  }

  void visit_Lambda(ast::Lambda* node) override {
    visit_code(node, [&]() { TraversingVisitor::visit_Lambda(node); });
  }

  // The following nodes contain identifiers that aren't expressions. A
  // space after them doesn't start the arguments of a call.

  void visit_Import(ast::Import* node) override {}
  void visit_Export(ast::Export* node) override {}

  void visit_Class(ast::Class* node) override {
    // Skip the name, the super class, the interfaces and the mixins.
    for (auto member : node->members()) member->accept(this);
  }

  void visit_Field(ast::Field* node) override {
    // Skip the name and the type.
    if (node->initializer() != null) node->initializer()->accept(this);
  }

  void visit_Method(ast::Method* node) override {
    // Skip the name and the return type.
    for (auto parameter : node->parameters()) parameter->accept(this);
    if (node->body() != null) node->body()->accept(this);
  }

  void visit_Parameter(ast::Parameter* node) override {
    // Skip the name and the type.
    if (node->default_value() != null) node->default_value()->accept(this);
  }

  void visit_DeclarationLocal(ast::DeclarationLocal* node) override {
    // Skip the name and the type.
    visit(node->value());
  }

  void visit_NamedArgument(ast::NamedArgument* node) override {
    if (node->expression() != null) node->expression()->accept(this);
  }

  void visit_BreakContinue(ast::BreakContinue* node) override {
    if (node->value() != null) node->value()->accept(this);
  }

  void visit_Nullable(ast::Nullable* node) override {}

  void visit_Binary(ast::Binary* node) override {
    node->left()->accept(this);
    // The right-hand side of 'as', 'is', and 'is not' is a type.
    bool has_type_operand = node->kind() == Token::AS ||
        node->kind() == Token::IS ||
        node->kind() == Token::IS_NOT;
    if (!has_type_operand) node->right()->accept(this);
  }

  void visit_Sequence(ast::Sequence* node) override {
    for (auto expression : node->expressions()) {
      if (is_incomplete_typed_local(expression)) continue;
      expression->accept(this);
    }
  }

  // The following nodes are delimited. A call inside the delimiters can
  // still receive arguments, even when the delimited expression is itself
  // an argument of another call: in `foo (bar 1 ) 2` a cursor before the
  // closing parenthesis is in the arguments of `bar`.

  void visit_Parenthesis(ast::Parenthesis* node) override {
    visit_delimited(node, node->full_range().from(), ')', node->expression(), [&]() {
      TraversingVisitor::visit_Parenthesis(node);
    });
  }

  void visit_Index(ast::Index* node) override {
    node->receiver()->accept(this);
    auto arguments = node->arguments();
    visit_delimited(node,
                    node->receiver()->full_range().to(),
                    ']',
                    arguments.is_empty() ? null : arguments.last(),
                    [&]() { for (auto argument : arguments) argument->accept(this); });
  }

  void visit_LiteralList(ast::LiteralList* node) override {
    auto elements = node->elements();
    visit_delimited(node,
                    node->full_range().from(),
                    ']',
                    elements.is_empty() ? null : elements.last(),
                    [&]() { TraversingVisitor::visit_LiteralList(node); });
  }

  void visit_LiteralByteArray(ast::LiteralByteArray* node) override {
    auto elements = node->elements();
    visit_delimited(node,
                    node->full_range().from(),
                    ']',
                    elements.is_empty() ? null : elements.last(),
                    [&]() { TraversingVisitor::visit_LiteralByteArray(node); });
  }

  void visit_LiteralSet(ast::LiteralSet* node) override {
    auto elements = node->elements();
    visit_delimited(node,
                    node->full_range().from(),
                    '}',
                    elements.is_empty() ? null : elements.last(),
                    [&]() { TraversingVisitor::visit_LiteralSet(node); });
  }

  void visit_LiteralMap(ast::LiteralMap* node) override {
    auto values = node->values();
    visit_delimited(node,
                    node->full_range().from(),
                    '}',
                    values.is_empty() ? null : values.last(),
                    [&]() { TraversingVisitor::visit_LiteralMap(node); });
  }

  void visit_LiteralStringInterpolation(ast::LiteralStringInterpolation* node) override {
    auto parts = node->parts();
    auto expressions = node->expressions();
    for (int i = 0; i < expressions.length(); i++) {
      // An interpolated expression is delimited by the string parts that
      // surround it.
      int start = offset_of(parts[i]->full_range().to());
      int end = offset_of(parts[i + 1]->full_range().from());
      int cursor = offset_of(cursor_);
      if (start >= 0 && end >= 0 && start < cursor && cursor < end) enter_delimiters();
      expressions[i]->accept(this);
      if (node->formats()[i] != null) node->formats()[i]->accept(this);
    }
  }

 private:
  Source* source_;
  Source::Position cursor_;

  // The innermost call that contains the cursor in its arguments.
  ast::Call* enclosing_ = null;
  ast::Expression* enclosing_target_ = null;

  // The innermost call that has the cursor in one of its arguments, but
  // inside delimiters. For example `foo` in `foo (bar 1 )`, when the cursor
  // is before the closing parenthesis.
  ast::Call* delimited_ = null;
  ast::Expression* delimited_target_ = null;

  // The best expression that ends just before the cursor.
  ast::Call* trailing_call_ = null;
  ast::Expression* trailing_target_ = null;
  int trailing_end_ = -1;
  int trailing_code_depth_ = -1;

  // The nesting depth of blocks and lambdas.
  int code_depth_ = 0;

  template<typename F>
  void visit_code(ast::Node* node, const F& visit_children) {
    auto range = node->full_range();
    bool contains_cursor = range.is_valid() &&
        range.from().is_before(cursor_) &&
        !range.to().is_before(cursor_);
    // The cursor is in the body of a block or lambda. It's not in the
    // arguments of the calls outside of it anymore.
    if (contains_cursor) leave_enclosing_call();
    code_depth_++;
    visit_children();
    code_depth_--;
  }

  void leave_enclosing_call() {
    enclosing_ = null;
    enclosing_target_ = null;
    delimited_ = null;
    delimited_target_ = null;
  }

  /// Records that the cursor is inside delimiters.
  ///
  /// A call inside the delimiters wins over the call that surrounds them.
  /// The surrounding call is only used if there is no call inside.
  void enter_delimiters() {
    if (enclosing_ == null) return;
    delimited_ = enclosing_;
    delimited_target_ = enclosing_target_;
    enclosing_ = null;
    enclosing_target_ = null;
  }

  /// The offset of the given [position], or -1 if it isn't in the source.
  int offset_of(Source::Position position) const {
    if (!position.is_valid()) return -1;
    return source_->offset_in_source(position);
  }

  /// Visits a [node] whose content is delimited (parentheses, brackets, or
  /// braces).
  ///
  /// The content starts after the [open] position. The [last] expression is
  /// the last one inside the delimiters, or null if there is none.
  template<typename F>
  void visit_delimited(ast::Node* node,
                       Source::Position open,
                       char closing,
                       ast::Expression* last,
                       const F& visit_children) {
    if (last != null && is_cursor_inside(node->full_range(), open, closing, last->full_range())) {
      enter_delimiters();
    }
    visit_children();
  }

  /// Whether the cursor is inside the delimiters of a node with the given
  /// [range], and after the [last] expression in it.
  bool is_cursor_inside(const Source::Range& range,
                        Source::Position open,
                        char closing,
                        const Source::Range& last) const {
    if (!range.is_valid() || !last.is_valid()) return false;
    int start = offset_of(open);
    int end = offset_of(range.to());
    int last_end = offset_of(last.to());
    int cursor = offset_of(cursor_);
    if (start < 0 || end < 0 || last_end < 0 || cursor < 0) return false;
    if (cursor <= start || cursor < last_end) return false;
    const uint8* text = source_->text();
    bool is_closed = end > last_end && text[end - 1] == closing;
    if (is_closed) return cursor < end;
    // The closing delimiter is missing, or isn't part of the range. The
    // cursor is only known to be inside if nothing but whitespace separates
    // it from the last expression.
    for (int i = last_end; i < cursor; i++) {
      if (!is_whitespace(text[i])) return false;
    }
    return true;
  }

  static bool is_whitespace(uint8 c) {
    return c == ' ' || c == '\n' || c == '\r';
  }

  /// Whether the [expression] is a local with a type, but without a value:
  /// `x/Type`.
  ///
  /// While the user is writing the declaration of a local, the parser sees
  /// a division. The right-hand side would then be treated as the target of
  /// a call. A division without spaces, used as statement, is far less
  /// likely than a declaration that is still missing its value.
  bool is_incomplete_typed_local(ast::Expression* expression) const {
    if (!expression->is_Binary()) return false;
    auto binary = expression->as_Binary();
    if (binary->kind() != Token::DIV || !binary->left()->is_Identifier()) return false;
    int left_end = offset_of(binary->left()->full_range().to());
    int right_start = offset_of(binary->right()->full_range().from());
    return left_end >= 0 && right_start == left_end + 1;
  }

  /// The number of spaces at the beginning of the line that contains the
  /// given [offset].
  int indentation_of_line_at(int offset) const {
    const uint8* text = source_->text();
    int line_start = offset;
    while (line_start > 0 && text[line_start - 1] != '\n') line_start--;
    int result = 0;
    while (text[line_start + result] == ' ') result++;
    return result;
  }

  /// Checks whether the given [target] (with or without arguments) ends just
  /// before the cursor.
  ///
  /// The [call] is null if the target doesn't have any arguments yet.
  void check_trailing(ast::Call* call, ast::Expression* target, const Source::Range& range) {
    if (!range.is_valid()) return;
    if (!range.to().is_before(cursor_)) return;
    int end = source_->offset_in_source(range.to());
    int cursor = source_->offset_in_source(cursor_);
    // Synthesized nodes can have positions in other sources.
    if (end < 0 || cursor < 0 || end > cursor) return;
    // An expression that ends later is closer to the cursor.
    // For the same end, the expression must be in the innermost block:
    // in `list.do: print x ` the next argument is for `print`.
    // In the same block, the outermost expression wins: in `foo bar ` the
    // next argument is for `foo`. The traversal visits outer nodes first.
    if (end < trailing_end_) return;
    if (end == trailing_end_ && code_depth_ <= trailing_code_depth_) return;
    // There must only be whitespace between the expression and the cursor.
    const uint8* text = source_->text();
    int line_start = -1;
    for (int i = end; i < cursor; i++) {
      if (text[i] == '\n') line_start = i + 1;
      if (!is_whitespace(text[i])) return;
    }
    if (line_start != -1) {
      // The cursor is on a later line. It only continues the call if it is
      // indented more than the line on which the call starts.
      int start = offset_of(range.from());
      if (start < 0 || cursor - line_start <= indentation_of_line_at(start)) return;
      // A block that isn't delimited ends the arguments of its call. An
      // indented line after it is part of the body of the block.
      if (call != null && !call->arguments().is_empty()) {
        auto last = call->arguments().last();
        if (last->is_NamedArgument() && last->as_NamedArgument()->expression() != null) {
          last = last->as_NamedArgument()->expression();
        }
        if (last->is_Block() || last->is_Lambda()) return;
      }
    }
    trailing_call_ = call;
    trailing_target_ = target;
    trailing_end_ = end;
    trailing_code_depth_ = code_depth_;
  }
};

bool is_block_argument(ast::Expression* argument) {
  // Blocks can be passed in parentheses: `foo (: it)`.
  while (argument->is_Parenthesis()) argument = argument->as_Parenthesis()->expression();
  return argument->is_Block();
}

}  // namespace

void emit_enclosing_call(ast::Unit* unit,
                         int line,
                         int utf16_column,
                         SourceManager* source_manager,
                         LspProtocol* protocol) {
  auto* source = unit->source();
  ASSERT(source != null);

  auto cursor = SourceManager::line_column_to_position(source, line, utf16_column);
  EnclosingCallFinder finder(source, cursor);
  unit->accept(&finder);

  auto target = finder.target();
  if (target == null) return;

  // The name of the function that is called.
  ast::Identifier* name = null;
  if (target->is_Identifier()) {
    name = target->as_Identifier();
  } else if (target->is_Dot()) {
    name = target->as_Dot()->name();
  }
  if (name == null || !name->data().is_valid() || !name->selection_range().is_valid()) return;

  // Find the active argument.
  // Arguments are either named, blocks, or positional. The index is the
  // position among the arguments of the same kind.
  const char* kind = "positional";
  int index = 0;
  const char* active_name = "";
  bool found = false;
  // The arguments before the cursor.
  int positional_before = 0;
  int block_before = 0;
  // All arguments of the call, except for the active one if it is named.
  // The name of the active argument might not be complete yet.
  int positional_count = 0;
  int block_count = 0;
  std::vector<const char*> names;
  for (auto argument : finder.arguments()) {
    auto range = argument->full_range();
    bool is_active = !found &&
        !finder.is_trailing() &&
        range.is_valid() &&
        !cursor.is_before(range.from()) &&
        !range.to().is_before(cursor);
    bool is_before_cursor = finder.is_trailing() || (range.is_valid() && range.to().is_before(cursor));
    if (argument->is_NamedArgument()) {
      auto named_name = argument->as_NamedArgument()->name()->data();
      if (is_active) {
        kind = "named";
        active_name = named_name.is_valid() ? named_name.c_str() : "";
        found = true;
      } else if (named_name.is_valid()) {
        names.push_back(named_name.c_str());
      }
    } else if (is_block_argument(argument)) {
      if (is_active) {
        kind = "block";
        index = block_before;
        found = true;
      }
      if (is_before_cursor) block_before++;
      block_count++;
    } else {
      if (is_active) {
        index = positional_before;
        found = true;
      }
      if (is_before_cursor) positional_before++;
      positional_count++;
    }
  }
  if (!found) {
    // The cursor is between arguments, or after the last one. The next
    // argument would be a positional one.
    index = positional_before;
  }

  auto location = source_manager->compute_location(name->selection_range().from());
  protocol->signature_help()->emit(location.line_number - 1,
                                   utf16_offset_in_line(location),
                                   kind,
                                   index,
                                   active_name,
                                   positional_count,
                                   block_count,
                                   names);
}

} // namespace compiler
} // namespace toit
