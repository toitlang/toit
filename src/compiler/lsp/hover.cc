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

#include <string>

#include "hover.h"

#include "../ir.h"
#include "../sources.h"

namespace toit {
namespace compiler {

void HoverHandler::import_path(const char* path,
                               const char* segment,
                               bool is_first_segment,
                               const char* resolved,
                               const Package& package,
                               const PackageLock& package_lock,
                               Filesystem* filesystem) {
  // No hover for import paths.
  // The import_path callback fires during import resolution, before all
  // files are loaded. Emitting here would disrupt the file-server protocol.
  // TODO: Could be handled by a delayed callback, similar to the renaming.
}

void HoverHandler::class_interface_or_mixin(ast::Node* node,
                                            IterableScope* scope,
                                            ir::Class* holder,
                                            ir::Node* resolved,
                                            bool needs_interface,
                                            bool needs_mixin) {
  emit_hover(resolved, null);
}

void HoverHandler::type(ast::Node* node,
                        IterableScope* scope,
                        ResolutionEntry entry,
                        bool allow_none) {
  if (entry.is_class()) {
    emit_hover(entry.klass(), entry.klass()->name().c_str());
  }
}

void HoverHandler::call_virtual(ir::CallVirtual* node,
                                ir::Type type,
                                List<ir::Class*> classes) {
  Symbol selector = node->selector();

  if (type.is_none()) return;

  if (type.is_class()) {
    walk_class_hierarchy(type.klass(), classes, [&](ir::Class* current) -> bool {
      for (ir::MethodInstance* method : current->methods()) {
        if (method->name() != selector) continue;
        // Signature help shows all overloads, and its calls are still being
        // written. It thus doesn't matter whether the method accepts the
        // arguments of the call. Taking the first method with that name
        // yields the one that is closest to the class of the receiver. The
        // overloads of the superclasses can then be found from there.
        // For a hover, such a method would be presented as if it was the
        // one that is called.
        if (accepts_unresolved_calls_ || method->resolution_shape().accepts(node->shape())) {
          emit_hover(method, null);
          return true;
        }
      }
      return false;
    });
  }
  // When the type is 'any', we intentionally don't search all classes.
  // Picking an arbitrary match could show the wrong hover info.
}

void HoverHandler::call_prefixed(ast::Dot* node,
                                 ir::Node* resolved1,
                                 ir::Node* resolved2,
                                 List<ir::Node*> candidates,
                                 IterableScope* scope) {
  if (resolved1 != null && !resolved1->is_Error()) {
    emit_hover(resolved1, null);
  } else if (resolved2 != null && !resolved2->is_Error()) {
    emit_hover(resolved2, null);
  } else if (candidates.length() > 0) {
    emit_hover(candidates.first(), null);
  }
}

void HoverHandler::call_class(ast::Dot* node,
                              ir::Class* klass,
                              ir::Node* resolved1,
                              ir::Node* resolved2,
                              List<ir::Node*> candidates,
                              IterableScope* scope) {
  if (resolved1 != null && !resolved1->is_Error()) {
    emit_hover(resolved1, null);
  } else if (resolved2 != null && !resolved2->is_Error()) {
    emit_hover(resolved2, null);
  } else if (candidates.length() > 0) {
    emit_hover(candidates.first(), null);
  } else {
    emit_hover(klass, null);
  }
}

void HoverHandler::call_static(ast::Node* node,
                               ir::Node* resolved1,
                               ir::Node* resolved2,
                               List<ir::Node*> candidates,
                               IterableScope* scope,
                               ir::Method* surrounding) {
  if (accepts_unresolved_calls_ && candidates.length() > 0) {
    // An instance method that is called without receiver. Like for virtual
    // calls, signature help needs the method that is closest to the class
    // of the receiver. The candidates of the class come before the ones of
    // its superclasses.
    auto first = candidates.first();
    if (first != ClassScope::SUPER_CLASS_SEPARATOR && first->is_MethodInstance()) {
      emit_hover(first, null);
    }
  }
  if (resolved1 != null && !resolved1->is_Error()) {
    emit_hover(resolved1, null);
  } else if (resolved2 != null && !resolved2->is_Error()) {
    emit_hover(resolved2, null);
  } else if (candidates.length() > 0) {
    emit_hover(candidates.first(), null);
  }
}

void HoverHandler::call_block(ast::Dot* node, ir::Node* ir_receiver) {
  // No hover for blocks yet.
}

void HoverHandler::call_static_named(ast::Node* name_node, ir::Node* ir_call_target, List<ir::Node*> candidates) {
  if (ir_call_target != null) {
    emit_hover(ir_call_target, null);
  }
}

void HoverHandler::call_primitive(ast::Node* node, Symbol module_name, Symbol primitive_name,
                                  int module, int primitive, bool on_module) {
  // No hover for primitives.
}

void HoverHandler::field_storing_parameter(ast::Parameter* node,
                                           List<ir::Field*> fields,
                                           bool field_storing_is_allowed) {
  // The resolver passes all fields of the holder.
  auto name = node->name()->data();
  for (auto field : fields) {
    if (field->name() == name) {
      emit_hover(field, null);
      break;
    }
  }
}

void HoverHandler::this_(ast::Identifier* node, ir::Class* enclosing_class, IterableScope* scope, ir::Method* surrounding) {
  emit_hover(enclosing_class, null);
}

void HoverHandler::emit_hover_for_entry(ResolutionEntry entry) {
  if (entry.kind() == ResolutionEntry::NODES) {
    if (entry.nodes().length() >= 1) {
      emit_hover(entry.nodes().first(), null);
    }
  } else if (entry.is_class()) {
    emit_hover(entry.klass(), null);
  }
}

void HoverHandler::show(ast::Node* node, ResolutionEntry entry, ModuleScope* scope) {
  emit_hover_for_entry(entry);
}

void HoverHandler::expord(ast::Node* node, ResolutionEntry entry, ModuleScope* scope) {
  emit_hover_for_entry(entry);
}

void HoverHandler::return_label(ast::Node* node,
                                int label_index,
                                const std::vector<std::pair<Symbol, ast::Node*>>& labels,
                                int min_label_index) {
  // No hover for labels.
}

void HoverHandler::toitdoc_ref(ast::Node* ref,
                               List<ir::Node*> candidates,
                               ToitdocScopeIterator* iterator,
                               bool is_signature) {
  if (candidates.length() != 1) return;
  emit_hover(candidates.first(), null);
}

void HoverHandler::emit_hover(ir::Node* node, const char* name) {
  if (node == null) return;

  if (node->is_Reference()) {
    node = node->as_Reference()->target();
  }

  if (node->is_Local()) {
    // Locals and parameters aren't part of the summaries. Their hover
    // consists of their declaration, which requires the inferred type.
    if (deferred_local_ == null) deferred_local_ = node->as_Local();
    return;
  }

  // We only care about emitting hover coordinates if the node is something 
  // that exists in the Toit summary (Method, Class, Field, Global).
  Source::Range node_range = Source::Range::invalid();
  if (node->is_Method()) node_range = node->as_Method()->range();
  else if (node->is_Class()) node_range = node->as_Class()->range();
  else if (node->is_Field()) node_range = node->as_Field()->range();
  else if (node->is_Global()) node_range = node->as_Global()->range();

  // Constructors may have an invalid range (e.g., synthetic constructors).
  // In that case, fall back to the enclosing class's range.
  if (!node_range.is_valid() && node->is_Constructor()) {
    node_range = node->as_Constructor()->klass()->range();
  }

  if (!node_range.is_valid()) {
    if (deferred_node_ == null) {
      deferred_node_ = node;
    }
    return;
  }

  Source::Location location = source_manager_->compute_location(node_range.from());
  if (location.source == null) return;

  int start = location.source->offset_in_source(node_range.from());
  int end = location.source->offset_in_source(node_range.to());

  protocol()->hover()->emit_toitdoc_ref(location.source->absolute_path(), start, end);
  exit(0);
}

void HoverHandler::finalize() {
  if (deferred_node_ == null) return;
  emit_hover(deferred_node_, null);
}

bool HoverHandler::has_declared_type(ir::Local* local) {
  if (!local->is_Parameter()) return local->has_explicit_type();
  // Parameters without declared type are created with type 'any' and are
  // thus indistinguishable from parameters that are declared as 'any'.
  // Look at the source instead: the range of a parameter covers its name, and
  // a declared type follows it directly.
  auto range = local->range();
  if (!range.is_valid()) return false;
  auto location = source_manager_->compute_location(range.from());
  if (location.source == null) return false;
  auto source = location.source;
  int from = source->offset_in_source(range.from());
  int to = source->offset_in_source(range.to());
  std::string name = local->name().c_str();
  if (from < 0 || to >= source->size()) return false;
  auto text = source->text();
  // The range of a named parameter includes the leading '--'.
  if (to - from >= 2 && text[from] == '-' && text[from + 1] == '-') from += 2;
  if (to - from != static_cast<int>(name.size())) return false;
  if (name.compare(0, name.size(), reinterpret_cast<const char*>(text + from), name.size()) != 0) return false;
  return text[to] == '/';
}

void HoverHandler::finalize_local() {
  auto local = deferred_local_;
  if (local == null || !local->name().is_valid()) return;
  // The compiler creates locals without name when it recovers from errors.
  if (local->name().c_str()[0] == '\0') return;

  std::string declaration = local->name().c_str();
  if (local->is_block()) {
    // Only parameters are declared with brackets.
    if (local->is_Parameter()) declaration = "[" + declaration + "]";
  } else {
    auto type = local->type();
    if (type.is_class() && type.klass()->name().is_valid()) {
      declaration += "/";
      declaration += type.klass()->name().c_str();
      if (type.is_nullable()) declaration += "?";
    } else if (type.is_none()) {
      declaration += "/none";
    } else if (type.is_any() && has_declared_type(local)) {
      // Only show 'any' if it was written. Otherwise it just means that no
      // type was inferred.
      declaration += "/any";
    }
  }
  if (!local->is_Parameter()) {
    // The compiler marks block locals as final, even if they are declared
    // with ':='.
    declaration += (local->is_final() && !local->is_block()) ? " ::= ..." : " := ...";
  }

  // The payload has the same shape as a reference to a declaration: path,
  // start and end, followed by the text. Locals don't have a declaration
  // that the server could look up. Instead, the reference points to the
  // class of the local's type (if there is one), so that the server can
  // find the definition of the type.
  std::string payload = "\n0\n0\n";
  auto type = local->type();
  if (!local->is_block() && type.is_class() && type.klass()->range().is_valid()) {
    auto class_range = type.klass()->range();
    auto location = source_manager_->compute_location(class_range.from());
    if (location.source != null) {
      payload = std::string(location.source->absolute_path()) + "\n" +
          std::to_string(location.source->offset_in_source(class_range.from())) + "\n" +
          std::to_string(location.source->offset_in_source(class_range.to())) + "\n";
    }
  }
  payload += declaration;
  protocol()->hover()->emit_string(payload.c_str());
  exit(0);
}

} // namespace toit::compiler
} // namespace toit

