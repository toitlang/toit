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

#include <vector>
#include <string>
#include <stdarg.h>

#include "../../top.h"

#include "../diagnostic.h"
#include "../list.h"
#include "../map.h"
#include "../sources.h"
#include "completion_kind.h"

namespace toit {
class SnapshotBundle;

namespace compiler {

class Module;
class ToitdocRegistry;

/// This range class uses the LSP conventions.
/// Contrary to the compiler range all integers are 0-indexed.
struct LspRange {
  // All entries are 0-indexed.
  int from_line;
  int from_column;
  int to_line;
  int to_column;
};

/// This location class uses the LSP conventions.
struct LspLocation {
  const char* path;
  LspRange range;
};

int utf16_offset_in_line(Source::Location location);
LspLocation range_to_lsp_location(Source::Range range, SourceManager* manager);
LspRange range_to_lsp_range(Source::Range range, SourceManager* manager);

struct LspWriter {
  virtual ~LspWriter() {}
  virtual void printf(const char* format, va_list& arguments) = 0;
  virtual void write(const uint8* data, int size) = 0;
};

struct LspWriterStdout : public LspWriter {
  void printf(const char* format, va_list& arguments) {
    vprintf(format, arguments);
  }

  void write(const uint8* data, int size) {
    int written = fwrite(data, 1, size, stdout);
    fflush(stdout);
    if (written != size) FATAL("Couldn't write data");
  }
};

class LspProtocolBase {
 public:
  LspProtocolBase(LspWriter* writer) : writer_(writer) {}

 protected:
  void write_location(const LspLocation& location);
  void write_range(const LspRange& range);

  void printf(const char* format, va_list& arguments) {
    writer_->printf(format, arguments);
  }

  void printf(const char* format, ...) {
    va_list arguments;
    va_start(arguments, format);
    printf(format, arguments);
    va_end(arguments);
  }

  void write(const uint8* data, int size) {
    writer_->write(data, size);
  }

  LspWriter* writer() { return writer_; }

 private:
  LspWriter* writer_;
};

class LspDiagnosticsProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  void emit(Diagnostics::Severity severity, const char* format, va_list& arguments);
  void emit(Diagnostics::Severity severity,
            const LspLocation& location,
            const char* format,
            va_list& arguments);
  void start_group();
  void end_group();
};

class LspGotoDefinitionProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  void emit(const LspLocation& location);
};

class LspCompletionProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  void emit_prefix(const char* prefix);
  void emit_prefix_range(const LspRange& range);
  /// Emits a completion.
  ///
  /// The [definition_path], [definition_start] and [definition_end] identify
  /// the declaration the completion refers to. The start and end are offsets
  /// in the source. If there is no such declaration, the path is empty.
  void emit(const std::string& name,
            CompletionKind kind,
            const char* definition_path,
            int definition_start,
            int definition_end);
};

class LspSummaryProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  void emit(const std::vector<Module*>& modules,
            int core_index,
            const ToitdocRegistry& toitdocs);
};

class LspHoverProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  void emit_toitdoc_ref(const char* path, int start, int end);
  void emit_string(const char* content);
};

/// The references are followed by exactly one call to [emit_done] or
/// [emit_refused]. Without it, the server knows that the compiler died, and
/// that there might be more references.
class LspFindReferencesProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  /// Emits a reference.
  ///
  /// If [is_declaration] is true, the location is the name of a declaration
  /// (the target itself, or one that overrides it), and not a use.
  void emit(const char* path,
            int start_line,
            int start_col,
            int end_line,
            int end_col,
            bool is_declaration);

  /// Signals that all references have been emitted.
  void emit_done();

  /// Signals that the target can't be renamed. For example, because it has to
  /// have the same name as a method of the SDK.
  void emit_refused();
};

class LspPrepareRenameProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  void emit(const char* path, int start_line, int start_col,
            int end_line, int end_col, const char* placeholder);
};

class LspSnapshotProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  void fail();
  void emit(const SnapshotBundle& bundle);
};

class LspSemanticTokensProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  // The number of tokens.
  void emit_size(int size);

  void emit_token(int delta_line,
                  int delta_column,
                  int token_length,
                  int encoded_token_type,
                  int token_modifiers);
};

class LspSelectionRangeProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  /// Emits the number of ranges for one cursor position.
  void emit_range_count(int count);
  /// Emits a single range (4 values: from_line, from_column, to_line, to_column).
  void emit_range(const LspRange& range);
};

class LspSignatureHelpProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  /// Emits the call that surrounds the cursor.
  ///
  /// The [target_line] and [target_column] (both 0-based) are the position
  /// of the name of the function that is called.
  /// The [argument_kind] is one of "positional", "block", or "named". For
  /// the first two, the [argument_index] is the index of the active argument
  /// among the arguments of the same kind. For named arguments, the
  /// [argument_name] is the name of the active argument.
  ///
  /// The [positional_count] and [block_count] are the numbers of positional
  /// and block arguments of the call, including the ones after the cursor.
  /// The [names] are the names of its named arguments, without the active
  /// one, as the user might still be typing its name.
  void emit(int target_line,
            int target_column,
            const char* argument_kind,
            int argument_index,
            const char* argument_name,
            int positional_count,
            int block_count,
            const std::vector<const char*>& names);
};

class LspInlayHintsProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  /// Emits the number of hints that follow.
  void emit_size(int size);
  /// Emits a single hint.
  ///
  /// The [line] and [column] are 0-based. The column is in UTF-16 code units.
  void emit_hint(int line, int column, int kind, const char* label);
};

class LspImportPathsProtocol : public LspProtocolBase {
 public:
  // Inherit constructor.
  using LspProtocolBase::LspProtocolBase;

  /// Emits the import path for one of the requested libraries.
  ///
  /// The path is empty if the library can't be imported.
  void emit(const char* import_path);
};

/// The protocol with which the compiler talks to the LSP server.
///
/// *Note*: this protocol is not the same as the one between an LSP client and
/// the LSP server.
///
/// The protocol has been split into sub-protocols. This is for convenience and
/// readability. All protocol functions could also just be merged into the same
/// class.
class LspProtocol {
 public:
  explicit LspProtocol(LspWriter* writer)
      : diagnostics_(writer)
      , goto_definition_(writer)
      , completion_(writer)
      , summary_(writer)
      , snapshot_(writer)
      , semantic_(writer)
      , hover_(writer)
      , find_references_(writer)
      , prepare_rename_(writer)
      , selection_range_(writer)
      , signature_help_(writer)
      , inlay_hints_(writer)
      , import_paths_(writer) {}

  LspDiagnosticsProtocol* diagnostics() { return &diagnostics_; }
  LspGotoDefinitionProtocol* goto_definition() { return &goto_definition_; }
  LspCompletionProtocol* completion() { return &completion_; }
  LspSummaryProtocol* summary() { return &summary_; }
  LspSnapshotProtocol* snapshot() { return &snapshot_; }
  LspSemanticTokensProtocol* semantic() { return &semantic_; }
  LspHoverProtocol* hover() { return &hover_; }
  LspFindReferencesProtocol* find_references() { return &find_references_; }
  LspPrepareRenameProtocol* prepare_rename() { return &prepare_rename_; }
  LspSelectionRangeProtocol* selection_range() { return &selection_range_; }
  LspSignatureHelpProtocol* signature_help() { return &signature_help_; }
  LspInlayHintsProtocol* inlay_hints() { return &inlay_hints_; }
  LspImportPathsProtocol* import_paths() { return &import_paths_; }

 private:
  LspDiagnosticsProtocol diagnostics_;
  LspGotoDefinitionProtocol goto_definition_;
  LspCompletionProtocol completion_;
  LspSummaryProtocol summary_;
  LspSnapshotProtocol snapshot_;
  LspSemanticTokensProtocol semantic_;
  LspHoverProtocol hover_;
  LspFindReferencesProtocol find_references_;
  LspPrepareRenameProtocol prepare_rename_;
  LspSelectionRangeProtocol selection_range_;
  LspSignatureHelpProtocol signature_help_;
  LspInlayHintsProtocol inlay_hints_;
  LspImportPathsProtocol import_paths_;
};

} // namespace toit::compiler
} // namespace toit
