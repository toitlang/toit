// Copyright (C) 2022 Toitware ApS.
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

#include <string.h>

#include "selection.h"
#include "../package.h"

namespace toit {
namespace compiler {

// Unwraps an ir::Reference* node to its underlying definition.
//
// The resolver callbacks provide resolved nodes that may be wrapped in
// ir::Reference nodes (ReferenceLocal, ReferenceGlobal, ReferenceMethod,
// ReferenceClass). This function strips the wrapper to get the actual
// definition node (Local, Global, Method, Class), which is needed for
// pointer identity comparisons when searching for references.
ir::Node* unwrap_reference(ir::Node* node) {
  if (node == null) return null;
  if (node->is_Reference()) return node->as_Reference()->target();
  return node;
}

// Returns the name of the given target node as a C string.
//
// Supports Method, Class, Field, and Local nodes. Returns null for
// unsupported node types.
const char* target_name(ir::Node* target) {
  if (target == null) return null;
  if (target->is_Method()) return target->as_Method()->name().c_str();
  if (target->is_Class()) return target->as_Class()->name().c_str();
  if (target->is_Field()) return target->as_Field()->name().c_str();
  if (target->is_Local()) return target->as_Local()->name().c_str();
  return null;
}

// Returns the name range of the given target node.
//
// Supports Method, Class, Field, and Local nodes. Returns an invalid
// range for unsupported node types.
Source::Range target_range(ir::Node* target) {
  if (target == null) return Source::Range::invalid();
  if (target->is_Method()) return target->as_Method()->range();
  if (target->is_Class()) return target->as_Class()->range();
  if (target->is_Field()) return target->as_Field()->range();
  if (target->is_Local()) return target->as_Local()->range();
  return Source::Range::invalid();
}

// Returns whether the given target node is defined in the SDK.
//
// SDK symbols cannot be renamed because their source files are not
// user-editable.
bool is_sdk_target(ir::Node* target, SourceManager* source_manager) {
  Source::Range range = target_range(target);
  if (!range.is_valid()) return false;
  auto* source = source_manager->source_for_position(range.from());
  if (source == null) return false;
  return source->package_id() == Package::SDK_PACKAGE_ID;
}

static bool is_identifier_character(uint8 c) {
  return ('a' <= c && c <= 'z') || ('A' <= c && c <= 'Z') || ('0' <= c && c <= '9') || c == '_';
}

// Returns whether the text at the given offset is the name.
// Underscores and dashes are interchangeable in identifiers.
static bool text_is_name(const uint8* text, int offset, const char* name, int name_length) {
  for (int i = 0; i < name_length; i++) {
    char actual = static_cast<char>(text[offset + i]);
    char wanted = name[i];
    if (actual == wanted) continue;
    if ((actual == '_' && wanted == '-') || (actual == '-' && wanted == '_')) continue;
    return false;
  }
  return true;
}

NamePlacement find_name_in_range(const Source::Range& range,
                                 const char* name,
                                 SourceManager* source_manager) {
  if (!range.is_valid() || name == null) return NamePlacement::NONE;
  auto* source = source_manager->source_for_position(range.from());
  if (source == null) return NamePlacement::NONE;

  int from = source->offset_in_source(range.from());
  int to = source->offset_in_source(range.to());
  int name_length = static_cast<int>(strlen(name));
  if (from < 0 || name_length == 0 || to - from < name_length) return NamePlacement::NONE;

  const uint8* text = source->text();
  int name_from = to - name_length;
  if (text_is_name(text, name_from, name, name_length)) {
    if (name_from == from) return NamePlacement::AT_END;
    // The name must not be the end of a longer identifier.
    uint8 before = text[name_from - 1];
    if (before == '-') {
      // A dash is part of an identifier, unless it is the "--" of a named
      // argument or parameter, or the "--no-" of an inverted flag.
      bool is_option = name_from - from >= 2 && text[name_from - 2] == '-';
      bool is_inverted_option = name_from - from >= 5 &&
          strncmp(reinterpret_cast<const char*>(&text[name_from - 5]), "--no-", 5) == 0;
      if (is_option || is_inverted_option) return NamePlacement::AT_END;
    } else if (!is_identifier_character(before)) {
      return NamePlacement::AT_END;
    }
  }
  if (text_is_name(text, from, name, name_length)) {
    // The name must not be the start of a longer identifier.
    uint8 after = text[from + name_length];
    if (after != '-' && !is_identifier_character(after)) return NamePlacement::AT_START;
  }
  return NamePlacement::NONE;
}

} // namespace toit::compiler
} // namespace toit
