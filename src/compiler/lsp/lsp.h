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

#pragma once

#include "../../top.h"

#include "protocol.h"
#include "completion.h"
#include "goto_definition.h"
#include "semantic.h"
#include "hover.h"
#include "rename.h"

namespace toit {
namespace compiler {

/// The facade for Language-Server interaction.
///
/// The compiler is not talking directly to an LSP client, but communicates with
/// an LSP server. Whenever the LSP server needs information (like diagnostics...)
/// it spawns the compiler with the correct argumens and receives the information
/// it needs.
class Lsp {
 public:
  explicit Lsp(LspProtocol* protocol) : protocol_(protocol) {}
  ~Lsp() {
    if (selection_handler_ != null) {
      delete selection_handler_;
      selection_handler_ = null;
    }
  }

  void setup_completion_handler(SourceManager* source_manager) {
    ASSERT(selection_handler_ == null);
    selection_handler_ = _new CompletionHandler(source_manager, protocol());
  }

  void setup_goto_definition_handler(SourceManager* source_manager) {
    ASSERT(selection_handler_ == null);
    selection_handler_ = _new GotoDefinitionHandler(source_manager, protocol());
  }

  void setup_hover_handler(SourceManager* source_manager,
                           ToitdocRegistry* toitdocs,
                           bool accepts_unresolved_calls) {
    ASSERT(selection_handler_ == null);
    selection_handler_ = _new HoverHandler(source_manager, toitdocs, protocol(), accepts_unresolved_calls);
  }

  void setup_find_references_handler(SourceManager* source_manager) {
    ASSERT(selection_handler_ == null);
    selection_handler_ = _new FindReferencesHandler(source_manager, protocol());
  }

  bool has_selection_handler() const { return selection_handler_ != null; }
  LspSelectionHandler* selection_handler() { return selection_handler_; }

  LspProtocol* protocol() { return protocol_; }

  LspDiagnosticsProtocol* diagnostics() { return protocol()->diagnostics(); }
  LspSnapshotProtocol* snapshot() { return protocol()->snapshot(); }

  bool needs_summary() const { return needs_summary_; }
  void set_needs_summary(bool value) { needs_summary_ = value; }
  void emit_summary(const std::vector<Module*>& modules,
                    int core_index,
                    const ToitdocRegistry& toitdocs) {
    protocol()->summary()->emit(modules, core_index, toitdocs);
  }

  /// Whether the type checker should report the targets of virtual calls.
  bool should_collect_virtual_targets() const { return should_collect_virtual_targets_; }
  void set_should_collect_virtual_targets(bool value) { should_collect_virtual_targets_ = value; }
  /// Registers the [target] that the type checker found for the given [node].
  void register_virtual_target(ir::CallVirtual* node, ir::Method* target) {
    virtual_targets_.push_back({ node, target });
  }
  const std::vector<std::pair<ir::CallVirtual*, ir::Method*>>& virtual_targets() const {
    return virtual_targets_;
  }

  bool should_emit_semantic_tokens() const { return should_emit_semantic_tokens_; }
  void set_should_emit_semantic_tokens(bool value) { should_emit_semantic_tokens_ = value; }
  void emit_semantic_tokens(Module* module,
                            const char* path,
                            SourceManager* manager,
                            UnorderedMap<ir::Node*, ast::Node*>* ir_to_ast_map) {
    emit_tokens(module, path, manager, ir_to_ast_map, protocol());
  }

 private:
  LspProtocol* protocol_;
  LspSelectionHandler* selection_handler_ = null;
  bool needs_summary_ = false;
  bool should_emit_semantic_tokens_ = false;
  bool should_collect_virtual_targets_ = false;
  std::vector<std::pair<ir::CallVirtual*, ir::Method*>> virtual_targets_;
};

} // namespace toit::compiler
} // namespace toit
