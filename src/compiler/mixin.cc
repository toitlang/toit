// Copyright (C) 2023 Toitware ApS.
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

#include "zone.h"

#include <deque>
#include "ir.h"
#include "map.h"
#include "mixin.h"
#include "set.h"
#include "shape.h"
#include "resolver_scope.h"

namespace toit {
namespace compiler {

/// A visitor that special cases the actual super call.
///
/// The 'Super' node has an expression field, but that field might not
/// contain the actual static call to the super constructor. Instead,
/// it might have hoisted argument fields, ...
///
/// This visitor adds an additional `visit_static_super_call` which is
/// called with `null` (if `Super` has no expression), or with the
/// `CallStatic` of the actual call to the super constructor.
///
/// This visitor is still a replacing visitor, so all methods must
/// return an expression that replaces the node that was given to the
/// visit_X method.
class SuperCallVisitor : protected ir::ReplacingVisitor {
 public:
  explicit SuperCallVisitor(ir::Class* holder) : holder_(holder) {}

 protected:
  ir::Node* visit_Method(ir::Method* node) override {
    ASSERT(!in_super_);
    has_seen_super_ = false;
    return ir::ReplacingVisitor::visit_Method(node);
  }

  ir::Node* visit_Super(ir::Super* node) override {
    if (node->expression() == null) {
      auto replacement = visit_static_super_call(null, node->range());
      if (replacement != null) {
        node->replace_expression(replacement->as_Expression());
      }
      return node;
    }
    // A super expressions must be at the top-level of the constructor. As such,
    // they can't be nested. The only exception is the code that follows a
    // `defer`, which is in a block. See [block_depth_].
    // Also, there can only be one.
    // These are checked in resolver-method.
    ASSERT(!in_super_);
    ASSERT(!has_seen_super_);
    in_super_ = true;
    auto result = ir::ReplacingVisitor::visit_Super(node);
    in_super_ = false;
    has_seen_super_ = true;
    return result;
  }

  ir::Node* visit_CallStatic(ir::CallStatic* node) override {
    if (!in_super_ || node->is_CallConstructor()) {
      return ir::ReplacingVisitor::visit_CallStatic(node);
    }
    // The call-static might be an argument to the constructor.
    // Make sure it is actually the call to the constructor.
    // Note that other calls to constructors that intend to instantiate a new
    // object would use `CallConstructor` (which we already checked).
    auto method = node->target()->target();
    if (method->is_constructor() && method->holder() == holder_->super()) {
      return visit_static_super_call(node, node->range());
    }
    return ir::ReplacingVisitor::visit_CallStatic(node);
  }

  ir::Node* visit_Code(ir::Code* node) override {
    if (node->is_block()) block_depth_++;
    auto result = ir::ReplacingVisitor::visit_Code(node);
    if (node->is_block()) block_depth_--;
    return result;
  }

  /// May be null if there wasn't any explicit call.
  virtual ir::Node* visit_static_super_call(ir::CallStatic* node, const Source::Range& range) = 0;

  /// The number of blocks between the constructor and the current node.
  /// All references to variables of the constructor must take it into account.
  int block_depth_ = 0;

 private:
  ir::Class* const holder_;
  bool in_super_ = false;
  // This boolean only tracks whether we have seen the `Super` node; not the actual static call.
  bool has_seen_super_ = false;
};

static List<ir::Parameter*> duplicate_parameters(List<ir::Parameter*> parameters) {
  auto result = ListBuilder<ir::Parameter*>::allocate(parameters.length());
  for (int i = 0; i < parameters.length(); i++) {
    auto parameter = parameters[i];
    result[i] = zone_new<ir::Parameter>(parameter->name(),
                                   parameter->type(),
                                   parameter->is_block(),
                                   parameter->index(),
                                   parameter->has_default_value(),
                                   parameter->default_value_range(),
                                   parameter->range());
  }
  return result;
}

/// Finds out whether a constructor of a mixin must be specialized.
///
/// Normally, the constructor works with local variables instead of the fields,
/// and hands their values to the class when it calls super. That isn't possible
/// if it accesses the fields after the super call: without an explicit super call,
/// it is inserted before the first expression that needs 'this', and that expression
/// can still contain direct accesses to fields. For example, in `field = method`.
/// Lambdas can't use the local variables either, as they might run later.
class ConstructorFieldVisitor : protected SuperCallVisitor {
 public:
  explicit ConstructorFieldVisitor(ir::Class* mixin) : SuperCallVisitor(mixin), mixin_(mixin) {}

  bool needs_fields(ir::Method* constructor) {
    SuperCallVisitor::visit(constructor);
    return needs_fields_;
  }

 protected:
  ir::Node* visit_static_super_call(ir::CallStatic* node, const Source::Range& range) override {
    has_seen_static_super_ = true;
    return node;
  }

  ir::Node* visit_Code(ir::Code* node) override {
    if (!node->is_block()) lambda_depth_++;
    auto result = SuperCallVisitor::visit_Code(node);
    if (!node->is_block()) lambda_depth_--;
    return result;
  }

  ir::Node* visit_FieldLoad(ir::FieldLoad* node) override {
    check(node->field());
    return SuperCallVisitor::visit_FieldLoad(node);
  }

  ir::Node* visit_FieldStore(ir::FieldStore* node) override {
    // The value is evaluated first, and might contain the super call.
    auto result = SuperCallVisitor::visit_FieldStore(node);
    check(node->field());
    return result;
  }

 private:
  ir::Class* const mixin_;
  bool has_seen_static_super_ = false;
  int lambda_depth_ = 0;
  bool needs_fields_ = false;

  void check(ir::Field* field) {
    // Boxes of captured variables have fields, too.
    if (field->holder() != mixin_) return;
    if (has_seen_static_super_ || lambda_depth_ > 0) needs_fields_ = true;
  }
};

/// The methods and constructors of mixins that access fields directly.
///
/// The fields of a mixin are copied into every class that applies it, and have
/// a different index in each of them. A mixin can even be applied several times in
/// a class hierarchy, in which case an object has several copies of its fields.
/// Most methods access fields with virtual calls, and can be shared by all classes.
/// The ones that access them directly only work for one class, and are specialized
/// for each of them. See [MixinSpecializer].
///
/// These are:
/// - methods with super calls that end up at a field,
/// - methods with super calls to other methods of this set,
/// - constructors that need the fields (see [ConstructorFieldVisitor]), or that
///   have such super calls.
class FieldDependentMethods {
 public:
  explicit FieldDependentMethods(ir::Program* program) {
    for (auto klass : program->classes()) {
      if (!klass->is_mixin()) continue;
      // Parents of mixins come first, but a stub can call another method of the same mixin.
      bool changed;
      do {
        changed = false;
        for (auto method : klass->methods()) {
          if (methods_.contains(method)) continue;
          if (!has_dependent_super_call(method)) continue;
          methods_.insert(method);
          changed = true;
        }
      } while (changed);
      ASSERT(klass->unnamed_constructors().length() == 1);  // A single default constructor.
      auto constructor = klass->unnamed_constructors()[0];
      if (has_dependent_super_call(constructor) || ConstructorFieldVisitor(klass).needs_fields(constructor)) {
        methods_.insert(constructor);
      }
    }
  }

  bool contains(ir::Method* method) const { return methods_.contains(method); }

  /// Whether the given method is the accessor of a field in a mixin.
  static bool is_accessor(ir::Method* method) {
    return method->is_FieldStub() &&
        method->holder()->is_mixin() &&
        // Setters of final fields just throw.
        !method->as_FieldStub()->is_throwing();
  }

 private:
  UnorderedSet<ir::Method*> methods_;

  class SuperVisitor : public ir::TraversingVisitor {
   public:
    explicit SuperVisitor(FieldDependentMethods* methods) : methods_(methods) {}

    bool found() const { return found_; }

    void visit_CallStatic(ir::CallStatic* node) override {
      ir::TraversingVisitor::visit_CallStatic(node);
      auto target = node->target()->target();
      // Constructors are handled separately.
      if (!target->is_instance()) return;
      if (is_accessor(target) || methods_->contains(target)) found_ = true;
    }

   private:
    FieldDependentMethods* const methods_;
    bool found_ = false;
  };

  bool has_dependent_super_call(ir::Method* method) {
    SuperVisitor visitor(this);
    visitor.visit(method);
    return visitor.found();
  }
};

/// Creates the versions of field-dependent mixin methods for one class.
///
/// The class must apply the mixins itself.
///
/// The specialized methods still belong to the mixin. They have unique names and
/// are only called statically.
class MixinSpecializer {
 public:
  /// The [field_map] maps the fields of the mixins to the ones of the class.
  MixinSpecializer(const FieldDependentMethods& dependent, const Map<ir::Field*, ir::Field*>& field_map)
      : dependent_(dependent)
      , field_map_(field_map) {}

  bool is_specialized(ir::Method* method) const { return dependent_.contains(method); }

  /// The version of the method for this class.
  ir::Method* version_of(ir::Method* method) {
    if (!is_specialized(method)) return method;
    auto probe = versions_.find(method);
    if (probe != versions_.end()) return probe->second;
    auto version = Copier(this).copy_method(method);
    versions_[method] = version;
    return version;
  }

  /// Replaces a super call to a method of a mixin, if that is necessary.
  ir::Expression* adjust_super_call(ir::CallStatic* node) {
    auto target = node->target()->target();
    if (!target->is_instance()) return node;
    auto range = node->range();
    if (!FieldDependentMethods::is_accessor(target)) {
      auto version = version_of(target);
      if (version != target) node->replace_method(zone_new<ir::ReferenceMethod>(version, range));
      return node;
    }
    auto field_stub = target->as_FieldStub();
    auto field = field_map_.at(field_stub->field());
    auto arguments = node->arguments();
    if (field_stub->is_getter()) return zone_new<ir::FieldLoad>(arguments[0], field, range);
    auto value = arguments[1];
    if (field->type().is_class()) {
      value = zone_new<ir::Typecheck>(ir::Typecheck::FIELD_AS_CHECK,
                                 value,
                                 field->type(),
                                 field->type().klass()->name(),
                                 range);
    }
    return zone_new<ir::FieldStore>(arguments[0], field, value, range);
  }

  /// Adds the specialized methods to the program.
  void add_to_program(ir::Program* program);

 private:
  const FieldDependentMethods& dependent_;
  const Map<ir::Field*, ir::Field*> field_map_;
  Map<ir::Method*, ir::Method*> versions_;

  /// Copies methods.
  ///
  /// The replacing visitor stores the results of the visits in the visited node. By
  /// giving it copies of the nodes, the original stays as it is.
  class Copier : public ir::ReplacingVisitor {
   public:
    explicit Copier(MixinSpecializer* specializer) : specializer_(specializer) {}

    ir::Method* copy_method(ir::Method* method);

    ir::Node* visit_Local(ir::Local* node) override { UNREACHABLE(); return null; }

#define COPY(name)                                              \
    ir::Node* visit_##name(ir::name* node) override {           \
      return ReplacingVisitor::visit_##name(zone_new<ir::name>(*node)); \
    }
    COPY(Nop)
    COPY(If)
    COPY(Not)
    COPY(LoopBranch)
    COPY(Super)
    COPY(Dot)
    COPY(ReferenceClass)
    COPY(ReferenceMethod)
    COPY(ReferenceGlobal)
    COPY(Typecheck)
    COPY(Return)
    COPY(LogicalBinary)
    COPY(AssignmentGlobal)
    COPY(LiteralNull)
    COPY(LiteralUndefined)
    COPY(LiteralInteger)
    COPY(LiteralFloat)
    COPY(LiteralString)
    COPY(LiteralByteArray)
    COPY(LiteralBoolean)
    COPY(PrimitiveInvocation)
#undef COPY

    ir::Node* visit_Sequence(ir::Sequence* node) override {
      auto copy = zone_new<ir::Sequence>(*node);
      copy->replace_expressions(copy_list(node->expressions()));
      return ReplacingVisitor::visit_Sequence(copy);
    }

    ir::Node* visit_Error(ir::Error* node) override {
      auto copy = zone_new<ir::Error>(*node);
      copy->set_nested(copy_list(node->nested()));
      return ReplacingVisitor::visit_Error(copy);
    }

    ir::Node* visit_Code(ir::Code* node) override {
      auto copy = zone_new<ir::Code>(*node);
      copy->set_parameters(copy_locals(node->parameters()));
      return ReplacingVisitor::visit_Code(copy);
    }

    ir::Node* visit_TryFinally(ir::TryFinally* node) override {
      auto copy = zone_new<ir::TryFinally>(*node);
      copy->replace_handler_parameters(copy_locals(node->handler_parameters()));
      return ReplacingVisitor::visit_TryFinally(copy);
    }

    ir::Node* visit_While(ir::While* node) override {
      auto copy = zone_new<ir::While>(*node);
      if (node->loop_variable() != null) copy->replace_loop_variable(copy_of(node->loop_variable()));
      return ReplacingVisitor::visit_While(copy);
    }

    ir::Node* visit_ReferenceLocal(ir::ReferenceLocal* node) override {
      return copy_reference(zone_new<ir::ReferenceLocal>(*node));
    }

    ir::Node* visit_ReferenceBlock(ir::ReferenceBlock* node) override {
      return copy_reference(zone_new<ir::ReferenceBlock>(*node));
    }

    ir::Node* visit_AssignmentLocal(ir::AssignmentLocal* node) override {
      auto copy = zone_new<ir::AssignmentLocal>(*node);
      copy->replace_left(copy_of(node->local()));
      return ReplacingVisitor::visit_AssignmentLocal(copy);
    }

    ir::Node* visit_AssignmentDefine(ir::AssignmentDefine* node) override {
      auto copy = zone_new<ir::AssignmentDefine>(*node);
      copy->replace_left(copy_of(node->local()));
      return ReplacingVisitor::visit_AssignmentDefine(copy);
    }

    ir::Node* visit_FieldLoad(ir::FieldLoad* node) override {
      auto copy = zone_new<ir::FieldLoad>(*node);
      copy->replace_field(field_for(node->field()));
      return ReplacingVisitor::visit_FieldLoad(copy);
    }

    ir::Node* visit_FieldStore(ir::FieldStore* node) override {
      auto copy = zone_new<ir::FieldStore>(*node);
      copy->replace_field(field_for(node->field()));
      return ReplacingVisitor::visit_FieldStore(copy);
    }

    ir::Node* visit_CallStatic(ir::CallStatic* node) override {
      auto copy = zone_new<ir::CallStatic>(*node);
      copy_call(copy);
      return specializer_->adjust_super_call(copy);
    }

    ir::Node* visit_CallConstructor(ir::CallConstructor* node) override {
      return copy_call(zone_new<ir::CallConstructor>(*node));
    }

    ir::Node* visit_Lambda(ir::Lambda* node) override {
      auto copy = zone_new<ir::Lambda>(*node);
      Map<ir::Local*, int> captured_depths;
      auto old_depths = node->captured_depths();
      for (auto local : old_depths.keys()) captured_depths.set(copy_of(local), old_depths.at(local));
      copy->replace_captured_depths(captured_depths);
      return copy_call(copy);
    }

    ir::Node* visit_CallVirtual(ir::CallVirtual* node) override {
      auto copy = zone_new<ir::CallVirtual>(*node);
      copy->replace_arguments(copy_list(node->arguments()));
      return ReplacingVisitor::visit_CallVirtual(copy);
    }

    ir::Node* visit_CallBlock(ir::CallBlock* node) override {
      auto copy = zone_new<ir::CallBlock>(*node);
      copy->replace_arguments(copy_list(node->arguments()));
      return ReplacingVisitor::visit_CallBlock(copy);
    }

    ir::Node* visit_CallBuiltin(ir::CallBuiltin* node) override {
      auto copy = zone_new<ir::CallBuiltin>(*node);
      copy->replace_arguments(copy_list(node->arguments()));
      return ReplacingVisitor::visit_CallBuiltin(copy);
    }

   private:
    MixinSpecializer* const specializer_;
    Map<ir::Local*, ir::Local*> locals_;

    template<typename T>
    static List<T> copy_list(List<T> list) {
      auto result = ListBuilder<T>::allocate(list.length());
      for (int i = 0; i < list.length(); i++) result[i] = list[i];
      return result;
    }

    // Works for all static calls. The visit method of the replacing visitor doesn't
    // depend on the kind of call.
    ir::CallStatic* copy_call(ir::CallStatic* copy) {
      copy->replace_arguments(copy_list(copy->arguments()));
      ReplacingVisitor::visit_CallStatic(copy);
      return copy;
    }

    ir::Node* copy_reference(ir::ReferenceLocal* copy) {
      copy->replace_target(copy_of(copy->target()));
      return copy;
    }

    ir::Field* field_for(ir::Field* field) {
      auto probe = specializer_->field_map_.find(field);
      // The fields of the boxes of captured variables aren't in the map.
      return probe == specializer_->field_map_.end() ? field : probe->second;
    }

    ir::Local* copy_of(ir::Local* local) {
      auto probe = locals_.find(local);
      if (probe != locals_.end()) return probe->second;
      ir::Local* copy;
      if (local->is_CapturedLocal()) {
        auto captured = local->as_CapturedLocal();
        copy = zone_new<ir::CapturedLocal>(copy_of(captured->local()), captured->index(), captured->range());
      } else if (local->is_Parameter()) {
        copy = zone_new<ir::Parameter>(*local->as_Parameter());
      } else if (local->is_Block()) {
        copy = zone_new<ir::Block>(*local->as_Block());
      } else {
        copy = zone_new<ir::Local>(*local);
      }
      locals_[local] = copy;
      return copy;
    }

    List<ir::Local*> copy_locals(List<ir::Local*> locals) {
      auto result = ListBuilder<ir::Local*>::allocate(locals.length());
      for (int i = 0; i < locals.length(); i++) result[i] = copy_of(locals[i]);
      return result;
    }

    List<ir::Parameter*> copy_locals(List<ir::Parameter*> parameters) {
      auto result = ListBuilder<ir::Parameter*>::allocate(parameters.length());
      for (int i = 0; i < parameters.length(); i++) result[i] = copy_of(parameters[i])->as_Parameter();
      return result;
    }
  };
};

/// Adjusts the super calls in the methods of a class.
///
/// They are static calls, and might go to a mixin that is applied by the class
/// itself, or by one of its superclasses.
class ClassSuperVisitor : public ir::ReplacingVisitor {
 public:
  ClassSuperVisitor(ir::Class* klass, const Map<ir::Class*, MixinSpecializer*>& specializers)
      : klass_(klass)
      , specializers_(specializers) {}

  ir::Node* visit_CallStatic(ir::CallStatic* node) override {
    ir::ReplacingVisitor::visit_CallStatic(node);
    auto target = node->target()->target();
    if (!target->is_instance() || !target->holder()->is_mixin()) return node;
    // If several classes apply the mixin, then the super call reaches the nearest one.
    for (auto current = klass_; current != null; current = current->super()) {
      for (auto mixin : current->mixins()) {
        if (mixin == target->holder()) return specializers_.at(current)->adjust_super_call(node);
      }
    }
    UNREACHABLE();
    return node;
  }

 private:
  ir::Class* const klass_;
  const Map<ir::Class*, MixinSpecializer*>& specializers_;
};

/// Changes mixin constructors so they take a block and then call the
/// block instead of calling their super.
/// During the construction all field accesses are replaced with
/// local variable accesses.
/// The block receives the values of these fields, so that the caller can
/// initialize the actual fields correctly.
/// Example:
/// Given:
///        mixin M1:
///          field1 := 499
///
///          constructor:
///            print 1
///            super
///            print 2
///
/// Will be changed to:
///        mixin M1:
///          field1  // Not relevant anymore.
///          constructor <implicit-this> [super-next]:
///            local-field1 := 499
///            print 1
///            super-next.call implicit-this local-field1
///            print 2
///
/// Specialized constructors access the fields of the class directly, just like
/// normal constructors do. They have no local variables for the fields, and only
/// pass 'this' to the block.
class MixinConstructorVisitor : protected SuperCallVisitor {
 public:
  MixinConstructorVisitor(ir::Class* holder, List<ir::Field*> fields)
      : SuperCallVisitor(holder)
      , fields_(fields) {}

  bool has_seen_static_super() const { return has_seen_static_super_; }

  // Make `visit` public.
  ir::Node* insert_mixin_block_calls(ir::Method* node) {
    return SuperCallVisitor::visit(node);
  }

 protected:
  /// Updates the constructor.
  /// Adds an additional block argument to the parameter list.
  /// Creates local variables that will be used instead of the fields.
  ir::Node* visit_Method(ir::Method* node) override {
    ASSERT(node->is_constructor());
    ASSERT(node->parameters().length() == 1 && node->parameters()[0]->index() == 0);

    // Add an additional parameter to the constructor.
    // The given block will be called instead of the original static super call.
    bool is_block, default_value;
    int block_index;
    this_ = node->parameters()[0];
    next_super_ = zone_new<ir::Parameter>(Symbol::synthetic("<next-super>"),
                                     ir::Type::any(),
                                     is_block=true,
                                     block_index=1,
                                     default_value=false,
                                     Source::Range::invalid(),
                                     node->range());
    auto new_parameters = ListBuilder<ir::Parameter*>::allocate(2);
    new_parameters[0] = this_;
    new_parameters[1] = next_super_;
    node->replace_parameters(new_parameters);
    PlainShape shape(CallShape(2, 1));  // Two arguments, of which one is a block.
    node->set_plain_shape(shape);

    if (!fields_.is_empty()) {
      // For each field create a local variable that we can then pass to the additional
      // block.
      ListBuilder<ir::Expression*> new_body;
      for (auto field : fields_) {
        auto range = field->range();
        bool is_final, is_block;
        auto local = zone_new<ir::Local>(field->name(),
                                    is_final=false,
                                    is_block=false,
                                    field->type(),
                                    range);
        field_to_local_[field] = local;
        // TODO(florian): can we avoid the `null` assignment?
        auto definition = zone_new<ir::AssignmentDefine>(local, zone_new<ir::LiteralNull>(range), range);
        new_body.add(definition);
      }
      new_body.add(node->body());
      node->replace_body(zone_new<ir::Sequence>(new_body.build(), node->range()));
    }
    return SuperCallVisitor::visit_Method(node);
  }

  /// Replaces the static super call with a call to the block.
  ir::Node* visit_static_super_call(ir::CallStatic* node, const Source::Range& range) override {
    ASSERT(node == null || node->arguments().length() == 1);
    auto block_ref = zone_new<ir::ReferenceLocal>(next_super_, block_depth_, range);
    int arity = fields_.length() + 1;
    auto arguments = ListBuilder<ir::Expression*>::allocate(arity);
    // The first argument is 'this'.
    arguments[0] = zone_new<ir::ReferenceLocal>(this_, block_depth_, range);
    for (int i = 0; i < fields_.length(); i++) {
      arguments[i + 1] = zone_new<ir::ReferenceLocal>(field_to_local_.at(fields_[i]), block_depth_, range);
    }
    bool is_setter;
    auto shape = CallShape(arity, 0, List<Symbol>(), 0, is_setter=false).with_implicit_this();
    auto block_call = zone_new<ir::CallBlock>(block_ref, shape, arguments, range);
    has_seen_static_super_ = true;
    return SuperCallVisitor::visit(block_call);
  }

  /// Before the super call, field accesses are replaced with local variable accesses.
  ir::Node* visit_FieldLoad(ir::FieldLoad* node) override {
    if (!field_to_local_.contains_key(node->field())) {
      // The field of a specialized constructor, or of the box of a captured variable.
      return SuperCallVisitor::visit_FieldLoad(node);
    }
    ASSERT(!has_seen_static_super_);
    return zone_new<ir::ReferenceLocal>(field_to_local_.at(node->field()), block_depth_, node->range());
  }

  /// Before the super call, field accesses are replaced with local variable accesses.
  ir::Node* visit_FieldStore(ir::FieldStore* node) override {
    if (!field_to_local_.contains_key(node->field())) return SuperCallVisitor::visit_FieldStore(node);
    ASSERT(!has_seen_static_super_);
    auto result = zone_new<ir::AssignmentLocal>(field_to_local_.at(node->field()),
                                           block_depth_,
                                           node->value(),
                                           node->range());
    return SuperCallVisitor::visit(result);
  }

 private:
  ir::Parameter* this_ = null;
  ir::Parameter* next_super_ = null;
  List<ir::Field*> fields_;
  Map<ir::Field*, ir::Local*> field_to_local_;
  bool has_seen_static_super_ = false;
};

/// Changes the mixin constructor so it takes a block as argument.
/// The block takes as many arguments as there are fields.
/// Instead of doing a super call, it calls the block with the values for
/// the fields.
static void modify_mixin_constructor(ir::Method* constructor, List<ir::Field*> fields) {
  ASSERT(constructor->parameters().length() == 1);  // The object but no other parameter.
  MixinConstructorVisitor visitor(constructor->holder(), fields);
  visitor.insert_mixin_block_calls(constructor);
  ASSERT(visitor.has_seen_static_super());
}

ir::Method* MixinSpecializer::Copier::copy_method(ir::Method* method) {
  ir::Method* copy;
  if (method->is_constructor()) {
    copy = zone_new<ir::Constructor>(*method->as_Constructor());
  } else {
    auto name = Symbol::fresh(method->name());
    auto shape = method->plain_shape();
    auto range = method->range();
    auto outline_range = method->outline_range();
    if (method->is_AdapterStub()) {
      copy = zone_new<ir::AdapterStub>(name, method->holder(), shape, range, outline_range);
    } else {
      copy = zone_new<ir::MethodInstance>(name, method->holder(), shape, false, range, outline_range);
    }
    copy->set_return_type(method->return_type());
    if (method->does_not_return()) copy->mark_does_not_return();
  }
  copy->replace_parameters(copy_locals(method->parameters()));
  copy->replace_body(visit(method->body())->as_Expression());
  if (method->is_constructor()) modify_mixin_constructor(copy, List<ir::Field*>());
  return copy;
}

void MixinSpecializer::add_to_program(ir::Program* program) {
  ListBuilder<ir::Method*> statics;
  statics.add(program->methods());
  versions_.for_each([&](ir::Method* method, ir::Method* version) {
    auto mixin = method->holder();
    if (method->is_constructor()) {
      statics.add(version);
      ListBuilder<ir::Method*> constructors;
      constructors.add(mixin->unnamed_constructors());
      constructors.add(version);
      mixin->replace_unnamed_constructors(constructors.build());
    } else {
      ListBuilder<ir::MethodInstance*> methods;
      methods.add(mixin->methods());
      methods.add(version->as_MethodInstance());
      mixin->replace_methods(methods.build());
    }
  });
  program->replace_methods(statics.build());
}

// Adds the fields of the mixins to the class.
// Returns a map from mixin-field to new-field (where 'new-field' is
// the newly added field in the given class).
static Map<ir::Field*, ir::Field*> add_mixin_fields(ir::Class* klass) {
  Map<ir::Field*, ir::Field*> field_map;  // From mixin-field to class-field.
  for (auto mixin : klass->mixins()) {
    for (auto field : mixin->fields()) {
      auto new_field = zone_new<ir::Field>(field->name(),
                                      klass,
                                      field->is_final(),
                                      field->range(),
                                      field->outline_range());
      new_field->set_type(field->type());
      field_map[field] = new_field;
    }
  }

  if (!field_map.empty()) {
    ListBuilder<ir::Field*> field_builder;
    field_builder.add(klass->fields());
    field_map.for_each([&](ir::Field* key, ir::Field* new_field) {
      field_builder.add(new_field);
    });
    klass->replace_fields(field_builder.build());
  }
  return field_map;
}

// Adds stubs for the methods of the mixins to the class.
static void add_mixin_stubs(ir::Class* klass,
                            const Map<ir::Field*, ir::Field*>& field_map,
                            MixinSpecializer* specializer) {
  UnorderedMap<Symbol, UnorderedSet<PlainShape>> existing_methods;
  for (auto method : klass->methods()) {
    existing_methods[method->name()].insert(method->plain_shape());
  }

  std::vector<ir::MethodInstance*> new_stubs;

  // We only copy a method if it doesn't exist yet. The mixin list
  // is ordered such that the first mixin shadows methods of later
  // mixins (and super).
  // At this stage, all methods are based on plain-shapes and accept a
  // single selector. That means that we don't need to worry about
  // overlapping methods.
  for (auto mixin : klass->mixins()) {
    for (auto method : mixin->methods()) {
      // Don't create forwarder stubs to mixin stubs.
      // The flattened list of mixins will make sure we get all the methods we need.
      if (method->is_MixinStub()) continue;

      Symbol method_name = method->name();
      PlainShape shape = method->plain_shape();
      Source::Range range = method->range();
      int arity = shape.arity();

      auto probe = existing_methods.find(method_name);
      if (probe != existing_methods.end() && probe->second.contains(shape)) {
        // Already exists.
        continue;
      }
      auto original_parameters = method->parameters();
      ASSERT(original_parameters.length() == arity);
      auto stub_parameters = duplicate_parameters(original_parameters);
      ir::MethodInstance* stub;
      ir::Expression* body;

      if (method->is_FieldStub() &&
          (method->as_FieldStub()->is_getter() ||
          // If this is the setter for a final field we just forward the call.
          // That's easier than recreating the 'throw' again.
           !method->as_FieldStub()->field()->is_final())) {
        // Mostly a copy of what's happening in `resolver_method`.
        auto range = method->range();
        auto field_stub = method->as_FieldStub();
        auto probe = field_map.find(field_stub->field());
        ASSERT(probe != field_map.end());
        auto new_field = probe->second;
        ir::FieldStub* new_field_stub = zone_new<ir::FieldStub>(new_field,
                                                           klass,
                                                           field_stub->is_getter(),
                                                           range,
                                                           method->outline_range());
        new_field_stub->set_plain_shape(shape);
        auto this_ref = zone_new<ir::ReferenceLocal>(stub_parameters[0], 0, range);
        if (field_stub->is_getter()) {
          ASSERT(stub_parameters.length() == 1);
          auto load = zone_new<ir::FieldLoad>(this_ref, new_field, range);
          auto ret = zone_new<ir::Return>(load, false, range);
          body = zone_new<ir::Sequence>(ListBuilder<ir::Expression*>::build(ret), range);
        } else {
          ASSERT(stub_parameters.length() == 2);
          auto store = zone_new<ir::FieldStore>(this_ref,
                                           new_field,
                                           zone_new<ir::ReferenceLocal>(stub_parameters[1], 0, range),
                                           range);
          auto ret = zone_new<ir::Return>(store, false, range);
          if (!new_field->type().is_class()) {
            body = zone_new<ir::Sequence>(ListBuilder<ir::Expression*>::build(ret), range);
          } else {
            auto type = new_field->type();
            new_field_stub->set_checked_type(type);
            auto check = zone_new<ir::Typecheck>(ir::Typecheck::PARAMETER_AS_CHECK,
                                            zone_new<ir::ReferenceLocal>(stub_parameters[1], 0, range),
                                            type,
                                            type.klass()->name(),
                                            range);
            body = zone_new<ir::Sequence>(ListBuilder<ir::Expression*>::build(check, ret), range);
          }
        }
        stub = new_field_stub;
      } else if (method->is_IsInterfaceOrMixinStub()) {
        // We copy over the method (used to determine if a class is an interface or mixin).
        // The body will not be compiled, so it's not important what we put in there.
        auto is_stub = method->as_IsInterfaceOrMixinStub();
        stub = zone_new<ir::IsInterfaceOrMixinStub>(method_name,
                                               klass,
                                               shape,
                                               is_stub->interface_or_mixin(),
                                               method->range(),
                                               method->outline_range());

        body = zone_new<ir::Return>(zone_new<ir::LiteralBoolean>(true, range), false, range);
      } else {
        auto forward_arguments = ListBuilder<ir::Expression*>::allocate(arity);
        for (int i = 0; i < arity; i++) {
          auto stub_parameter = stub_parameters[i];
          forward_arguments[i] = zone_new<ir::ReferenceLocal>(stub_parameter, 0, range);
        }

        auto forward_call = zone_new<ir::CallStatic>(zone_new<ir::ReferenceMethod>(specializer->version_of(method), range),
                                                shape.to_equivalent_call_shape(),
                                                forward_arguments,
                                                range);
        forward_call->mark_tail_call();

        stub = zone_new<ir::MixinStub>(method_name, klass, shape, method->range(), method->outline_range());
        body = zone_new<ir::Return>(forward_call, false, range);
      }
      stub->set_parameters(stub_parameters);
      stub->set_body(body);
      stub->set_return_type(method->return_type());
      if (method->does_not_return()) stub->mark_does_not_return();
      new_stubs.push_back(stub);
      existing_methods[method_name].insert(shape);
    }
  }

  if (!new_stubs.empty()) {
    ListBuilder<ir::MethodInstance*> method_builder;
    method_builder.add(klass->methods());
    for (auto stub : new_stubs) method_builder.add(stub);
    klass->replace_methods(method_builder.build());
  }
}

/// This visitor modifies the class that mixes in other mixins.
/// It replaces its static super call with calls to mixins. It provides a block
/// to the mixin which is called when the next super class's constructer should be
/// invoked.
class ConstructorVisitor : protected SuperCallVisitor {
 public:
  ConstructorVisitor(ir::Class* holder,
                     const Map<ir::Field*, ir::Field*>& field_map,
                     MixinSpecializer* specializer)
      : SuperCallVisitor(holder)
      , mixins_(holder->mixins())
      , field_map_(field_map)
      , specializer_(specializer) {}

  // Make `visit` public.
  ir::Node* visit(ir::Node* node) override {
    return SuperCallVisitor::visit(node);
  }

 protected:
  /// Insert the calls to the super mixins.
  /// We wrap each call to the next super into a block which is passed
  /// to the next constructor.
  /// This means that the call to the actual super is in the most nested block.
  ir::Node* visit_static_super_call(ir::CallStatic* original_super_expression,
                                    const Source::Range& range) override {
    bool is_block, has_default_value, is_final;
    // In Toit code we end up with something like:
    //     class A extends B with M1 M2 M3 M4:
    //       constructor:
    //         arg0 := ...  // Arguments to the super constructor
    //         arg1 := ...  // must be evaluated before the mixin calls.
    //         ...
    //         M4.constructor this: | this4 field_values... |
    //           this.M4-field-1 = field_value1
    //           this.M4-field-2 = field_value2
    //           ...
    //           M3.constructor this4: | this3 field_values... |
    //             ...
    //             M2.constructor this3: | this2 field_values... |
    //               ...
    //               M1.constructor this2: | this1 field_values... |
    //                 ...
    //                 B.constructor this1 arg0 arg1 ...
    ASSERT(outer_this_param_ != null);
    ASSERT(original_super_expression == null || original_super_expression->arguments().length() >= 1);
    ir::Expression* outermost_this_ref = original_super_expression == null
        ? zone_new<ir::ReferenceLocal>(outer_this_param_, block_depth_, range)
        : original_super_expression->as_Call()->arguments()[0];

    // Keep track of how many block calls we do to reach the original expression.
    // At the end we will adjust the original super expression so that expressions
    // with side effects are hoisted, and that references to locals have their
    // block-depth adjusted.
    int original_args_block_depth = 0;

    // Create the 'this' parameter for each block.
    // We do this in advance, since each mixin gets the 'this' passed in,
    // and thus wants to use the one from a block that hasn't been created yet.
    // We will use this list to also update the original super expression at a
    // later point.
    std::vector<ir::Parameter*> this_params(mixins_.length());

    ir::Expression* super_expression = original_super_expression;
    for (int i = 0; i < mixins_.length(); i++) {
      int parameter_index;
      auto this_param = zone_new<ir::Parameter>(Symbols::this_,
                                          ir::Type::any(),
                                          is_block=false,
                                          // Parameter index 0 is reserved for the implicit block parameter.
                                          parameter_index=1,
                                          has_default_value=false,
                                          Source::Range::invalid(),
                                          range);
      this_params[i] = this_param;
    }

    // Note that the 'super_expression' can be null if the super class
    // of the current class is Object.
    for (int i = mixins_.length() - 1; i >= 0; i--) {
      auto mixin = mixins_[i];
      ASSERT(mixin->unnamed_constructors().length() == 1);
      auto constructor = mixin->unnamed_constructors()[0];
      // Create a new block that takes as parameter 'this' and the values of each field.
      // Specialized constructors initialize the fields themselves.
      auto fields = specializer_->is_specialized(constructor) ? List<ir::Field*>() : mixin->fields();
      constructor = specializer_->version_of(constructor);
      auto parameters = ListBuilder<ir::Parameter*>::allocate(fields.length() + 1);
      int body_length = fields.length();            // One for each store, and
      if (super_expression != null) body_length++;  // one for the next super.
      auto body = ListBuilder<ir::Expression*>::allocate(body_length);
      // Blocks reserve the first (0) parameter, and the 'this' parameter (above) took
      // the second (1) one.
      int parameter_index = 2;
      auto this_param = this_params[i];
      parameters[0] = this_param;
      for (int j = 0; j < fields.length(); j++) {
        auto field = fields[j];
        auto range = field->range();
        auto class_field = field_map_.at(field);
        auto parameter = zone_new<ir::Parameter>(field->name(),
                                            ir::Type::any(),
                                            is_block=false,
                                            parameter_index++,
                                            has_default_value=false,
                                            Source::Range::invalid(),
                                            range);
        parameters[j + 1] = parameter;
        // The body has a field-store for each parameter.
        body[j] = zone_new<ir::FieldStore>(zone_new<ir::ReferenceLocal>(this_param, 0, range),
                                      class_field,
                                      zone_new<ir::ReferenceLocal>(parameter, 0, range),
                                      range);
      }

      // Add the expression that was built up so far.
      if (super_expression) body[body.length() - 1] = super_expression;

      // Take these expressions and pass them to the next mixin constructor (wrapped
      // in a code/block object).
      auto body_sequence = zone_new<ir::Sequence>(body, range);
      auto name = Symbol::synthetic("<mixin-super>");
      auto block_code = zone_new<ir::Code>(name,
                                      parameters,
                                      body_sequence,
                                      is_block=true,
                                      range);
      // The original call was just wrapped into a block.
      original_args_block_depth++;

      // Blocks must be inside locals so that they can be referenced with `ReferenceBlock`.
      auto block = zone_new<ir::Block>(name, range);
      auto block_assig = zone_new<ir::AssignmentDefine>(block, block_code, range);
      auto constructor_ref = zone_new<ir::ReferenceMethod>(constructor, range);
      auto arguments = ListBuilder<ir::Expression*>::allocate(2);
      auto outer_this = i == 0
          ? outermost_this_ref
          : zone_new<ir::ReferenceLocal>(this_params[i - 1], 0, range);
      arguments[0] = outer_this;
      arguments[1] = zone_new<ir::ReferenceBlock>(block, 0, range);
      auto call = zone_new<ir::CallStatic>(constructor_ref,
                                      constructor->plain_shape().to_equivalent_call_shape(),
                                      arguments,
                                      range);
      auto expressions = ListBuilder<ir::Expression*>::build(block_assig, call);
      super_expression = zone_new<ir::Sequence>(expressions, range);
    }

    // Adjust the arguments of the original call.
    if (original_super_expression != null) {
      ListBuilder<ir::Expression*> hoisted_args;
      auto arguments = original_super_expression->arguments();
      for (int i = 0; i < arguments.length(); i++) {
        auto arg = original_super_expression->arguments()[i];
        if (i == 0) {
          // Replace the 'this' with the one that is given as argument to the block.
          arguments[0] = zone_new<ir::ReferenceLocal>(this_params.back(), 0, arg->range());
          continue;
        }
        if (arg->is_Literal()) continue;
        if (arg->is_ReferenceLocal()) {
          auto ref = arg->as_ReferenceLocal();
          // Super calls must be at the "top-level" of the constructor, but may
          // be nested in the block of a `defer`.
          int block_depth = ref->block_depth() + original_args_block_depth;
          if (arg->is_ReferenceBlock()) {
            auto block_ref = ref->as_ReferenceBlock();
            arguments[i] = zone_new<ir::ReferenceBlock>(block_ref->target(),
                                                   block_depth,
                                                   arg->range());
            continue;
          }
          if (ref->target()->is_effectively_final()) {
            arguments[i] = zone_new<ir::ReferenceLocal>(ref->target(),
                                                   block_depth,
                                                   ref->range());
            continue;
          }
          // The evaluation of a later argument could change the variable.
        }
        // Hoist the argument.
        auto hoisted = zone_new<ir::Local>(Symbol::synthetic("<hoisted-super-arg>"),
                                      is_final=true,
                                      is_block=arg->is_block(),
                                      ir::Type::any(),
                                      arg->range());
        auto hoisted_def = zone_new<ir::AssignmentDefine>(hoisted, arg, arg->range());
        hoisted_args.add(hoisted_def);
        arguments[i] = zone_new<ir::ReferenceLocal>(hoisted, original_args_block_depth, arg->range());
      }
      if (!hoisted_args.is_empty()) {
        hoisted_args.add(super_expression);
        super_expression = zone_new<ir::Sequence>(hoisted_args.build(), range);
      }
    }
    return super_expression;
  }

  ir::Node* visit_Method(ir::Method* node) override {
    ASSERT(node->parameters().length() >= 1);
    outer_this_param_ = node->parameters()[0];
    return SuperCallVisitor::visit_Method(node);
  }

 private:
  List<ir::Class*> mixins_;
  const Map<ir::Field*, ir::Field*>& field_map_;
  MixinSpecializer* const specializer_;
  ir::Parameter* outer_this_param_;
};

/// Changes super calls so that they call mixin constructors as well.
void adjust_super_calls(ir::Class* klass,
                        const Map<ir::Field*, ir::Field*>& field_map,
                        MixinSpecializer* specializer) {
  ConstructorVisitor visitor(klass, field_map, specializer);
  for (auto constructor : klass->unnamed_constructors()) {
    visitor.visit(constructor);
  }
  for (auto node : klass->statics()->nodes()) {
    if (node->is_Method()) {
      auto method = node->as_Method();
      if (method->is_constructor()) {
        visitor.visit(method);
      }
    }
  };
}

void apply_mixins(ir::Program* program) {
  FieldDependentMethods dependent(program);
  for (auto klass : program->classes()) {
    if (!klass->is_mixin()) continue;
    auto constructor = klass->unnamed_constructors()[0];
    // Copies of the others are modified when they are specialized.
    if (!dependent.contains(constructor)) modify_mixin_constructor(constructor, klass->fields());
  }

  Map<ir::Class*, MixinSpecializer*> specializers;
  for (auto klass : program->classes()) {
    if (klass->is_mixin()) continue;
    auto field_map = add_mixin_fields(klass);
    auto specializer = zone_new<MixinSpecializer>(dependent, field_map);
    specializers[klass] = specializer;
    // Superclasses come before their subclasses, so all specializers that are
    // needed for the super calls exist.
    ClassSuperVisitor super_visitor(klass, specializers);
    super_visitor.visit(klass);
    if (klass->mixins().is_empty()) continue;
    add_mixin_stubs(klass, field_map, specializer);
    adjust_super_calls(klass, field_map, specializer);
  }
  // The visitor of a class doesn't go through its constructors.
  for (auto method : program->methods()) {
    if (!method->is_constructor() || method->holder()->is_mixin()) continue;
    ClassSuperVisitor super_visitor(method->holder(), specializers);
    super_visitor.visit(method);
  }
  // Only now, as the lists of the mixins must not change while they are applied.
  specializers.for_each([&](ir::Class* klass, MixinSpecializer* specializer) {
    specializer->add_to_program(program);
  });
}

} // namespace toit::compiler
} // namespace toit
