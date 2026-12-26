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

#include "../top.h"

#include <errno.h>
#ifdef TOIT_POSIX
#include <sys/param.h>
#include <sys/wait.h>
#endif
#include <string>
#include <type_traits>
#include <ctype.h>
#include <limits.h>
#include <unistd.h>
#include <algorithm>
#include <stdarg.h>
#include <stdio.h>
#include <fcntl.h>

#include "compiler.h"
#include "diagnostic.h"
#include "definite.h"
#include "dep_writer.h"
#include "dispatch_table.h"
#include "filesystem_hybrid.h"
#include "filesystem_local.h"
#include "filesystem_lsp.h"
#include "lambda.h"
#include "list.h"
#include "lsp/lsp.h"
#include "lsp/completion.h"
#include "lsp/goto_definition.h"
#include "lsp/rename.h"
#include "lsp/selection_range.h"
#include "lsp/import_paths.h"
#include "lsp/inlay_hints.h"
#include "lsp/signature_help.h"
#include "lsp/fs_connection_socket.h"
#include "lsp/fs_protocol.h"
#include "lsp/multiplex_stdout.h"
#include "lock.h"
#include "map.h"
#include "mixin.h"
#include "monitor.h"
#include "optimizations/optimizations.h"
#include "parser.h"
#include "propagation/type_database.h"
#include "resolver.h"
#include "resolver_scope.h"
#include "../snapshot_bundle.h"
#include "stubs.h"
#include "symbol_canonicalizer.h"
#include "token.h"
#include "tree.h"
#include "tree_roots.h"
#include "type_check.h"
#include "ulp.h"
#include "util.h"

#include "../objects_inline.h"
#include "../os.h"
#include "../snapshot.h"
#include "../flags.h"
#include "../utils.h"

#include "third_party/semver/semver.h"

namespace toit {
namespace compiler {

const int ENTRY_UNIT_INDEX = 0;
const int CORE_UNIT_INDEX = 1;

struct PipelineConfiguration {
  const char* out_path;
  const char* dep_file;
  Compiler::DepFormat dep_format;

  const char* project_root;

  Filesystem* filesystem;
  SourceManager* source_manager;
  Diagnostics* diagnostics;
  Lsp* lsp;

  /// Whether to continue compiling after having encountered an error (if possible).
  bool force;
  /// Whether warnings should be treated like errors.
  bool werror;
  bool parse_only;
  bool is_for_analysis;
  bool is_for_dependencies;
  /// Optimization level.
  int optimization_level;
  /// Controls compiler timing and statistics output.
  int verbosity;
};

class PipelineStatistics {
 public:
  enum Phase {
    SETUP,
    PARSING,
    DEPENDENCIES,
    RESOLUTION,
    TYPE_CHECKS,
    CODE_GENERATION,
    OPTIMIZATION,
    TYPE_PROPAGATION,
    SNAPSHOT_GENERATION,
    PHASE_COUNT,
  };

  enum Metric {
    SOURCE_FILES,
    SOURCE_BYTES,
    TOKENS,
    CLASSES,
    INSTANTIATED_CLASSES,
    METHODS,
    GLOBALS,
    BYTECODE_BYTES,
    LITERALS,
    PROGRAM_OBJECT_BYTES,
    DISPATCH_TABLE_ENTRIES,
    UNUSED_DISPATCH_TABLE_ENTRIES,
    SNAPSHOT_BYTES,
    SOURCE_MAP_BYTES,
    BUNDLE_BYTES,
    METRIC_COUNT,
  };

  PipelineStatistics() { initialize(0); }
  explicit PipelineStatistics(int verbosity) { initialize(verbosity); }

  void switch_phase(Phase phase) {
    if (verbosity_ == 0) return;
    int64 now = OS::get_monotonic_time();
    finish_phase(now);
    current_phase_ = phase;
    phase_start_us_ = now;
  }

  void set(Metric metric, int64 value) {
    if (verbosity_ >= 2) metrics_[metric] = value;
  }

  void finish() {
    if (total_start_us_ < 0) return;
    int64 now = OS::get_monotonic_time();
    finish_phase(now);
    total_us_ = now - total_start_us_;
    int64 user_cpu_end;
    int64 system_cpu_end;
    if (user_cpu_start_us_ >= 0 &&
        OS::get_process_cpu_times(&user_cpu_end, &system_cpu_end)) {
      user_cpu_us_ = user_cpu_end - user_cpu_start_us_;
      system_cpu_us_ = system_cpu_end - system_cpu_start_us_;
    }
  }

  void print() const {
    if (verbosity_ == 0) return;

    fprintf(stderr, "Compiler timings:\n");
    for (int i = 0; i < PHASE_COUNT; i++) {
      print_duration(phase_name(static_cast<Phase>(i)), phase_times_us_[i]);
    }
    if (verbosity_ >= 2 && user_cpu_us_ >= 0) {
      fprintf(stderr,
              "  %-20s %9.3f ms (user %.3f ms, system %.3f ms)\n",
              "Total",
              total_us_ / 1000.0,
              user_cpu_us_ / 1000.0,
              system_cpu_us_ / 1000.0);
    } else {
      print_duration("Total", total_us_);
    }

    if (verbosity_ < 2) return;
    fprintf(stderr, "Compiler statistics:\n");
    for (int i = 0; i < METRIC_COUNT; i++) {
      if (metrics_[i] < 0) continue;
      fprintf(stderr,
              "  %-32s %lld\n",
              metric_name(static_cast<Metric>(i)),
              static_cast<long long>(metrics_[i]));
    }
  }

 private:
  void initialize(int verbosity) {
    verbosity_ = verbosity;
    for (int i = 0; i < PHASE_COUNT; i++) phase_times_us_[i] = -1;
    for (int i = 0; i < METRIC_COUNT; i++) metrics_[i] = -1;
    current_phase_ = PHASE_COUNT;
    phase_start_us_ = -1;
    total_start_us_ = verbosity > 0 ? OS::get_monotonic_time() : -1;
    total_us_ = -1;
    user_cpu_start_us_ = -1;
    system_cpu_start_us_ = -1;
    user_cpu_us_ = -1;
    system_cpu_us_ = -1;
    if (verbosity >= 2) {
      OS::get_process_cpu_times(&user_cpu_start_us_, &system_cpu_start_us_);
    }
  }

  void finish_phase(int64 now) {
    if (current_phase_ == PHASE_COUNT) return;
    phase_times_us_[current_phase_] = now - phase_start_us_;
    current_phase_ = PHASE_COUNT;
    phase_start_us_ = -1;
  }

  static const char* phase_name(Phase phase) {
    switch (phase) {
      case SETUP: return "Setup";
      case PARSING: return "Parsing";
      case DEPENDENCIES: return "Dependencies";
      case RESOLUTION: return "Resolution";
      case TYPE_CHECKS: return "Type checks";
      case CODE_GENERATION: return "Code generation";
      case OPTIMIZATION: return "Optimization";
      case TYPE_PROPAGATION: return "Type propagation";
      case SNAPSHOT_GENERATION: return "Snapshot generation";
      case PHASE_COUNT: UNREACHABLE();
    }
    UNREACHABLE();
  }

  static const char* metric_name(Metric metric) {
    switch (metric) {
      case SOURCE_FILES: return "Source files";
      case SOURCE_BYTES: return "Source bytes";
      case TOKENS: return "Tokens";
      case CLASSES: return "Classes";
      case INSTANTIATED_CLASSES: return "Instantiated classes";
      case METHODS: return "Methods";
      case GLOBALS: return "Globals";
      case BYTECODE_BYTES: return "Bytecode bytes";
      case LITERALS: return "Literals";
      case PROGRAM_OBJECT_BYTES: return "Program object bytes";
      case DISPATCH_TABLE_ENTRIES: return "Dispatch table entries";
      case UNUSED_DISPATCH_TABLE_ENTRIES: return "Unused dispatch table entries";
      case SNAPSHOT_BYTES: return "Snapshot bytes";
      case SOURCE_MAP_BYTES: return "Source map bytes";
      case BUNDLE_BYTES: return "Bundle bytes";
      case METRIC_COUNT: UNREACHABLE();
    }
    UNREACHABLE();
  }

  static void print_duration(const char* name, int64 microseconds) {
    if (microseconds < 0) return;
    fprintf(stderr, "  %-20s %9.3f ms\n", name, microseconds / 1000.0);
  }

  int verbosity_;
  int64 phase_times_us_[PHASE_COUNT];
  int64 metrics_[METRIC_COUNT];
  Phase current_phase_;
  int64 phase_start_us_;
  int64 total_start_us_;
  int64 total_us_;
  int64 user_cpu_start_us_;
  int64 system_cpu_start_us_;
  int64 user_cpu_us_;
  int64 system_cpu_us_;
};

static_assert(std::is_trivially_copyable<PipelineStatistics>::value,
              "Pipeline statistics must be transferable between compiler processes");

class Pipeline {
 public:
  struct Result {
    uint8* snapshot;
    int snapshot_size;
    uint8* source_map_data;
    int source_map_size;
    PipelineStatistics statistics;

    bool is_valid() const { return snapshot != null; }

    void free_all() {
      free(snapshot);
      snapshot = null;
      free(source_map_data);
      source_map_data = null;
    }

    static Result invalid() {
      return {
        .snapshot = null,
        .snapshot_size = 0,
        .source_map_data = null,
        .source_map_size = 0,
        .statistics = PipelineStatistics(),
      };
    }
  };

  explicit Pipeline(const PipelineConfiguration& configuration)
      : configuration_(configuration) {}

  Result run(List<const char*> source_paths, bool propagate);

 protected:
  virtual Source* _load_file(const char* path, const PackageLock& package_lock);
  virtual ast::Unit* parse(Source* source);
  virtual void setup_lsp_selection_handler();
  /// Called after parsing, before resolution.
  ///
  /// Subclasses that only need the parsed AST (e.g. SelectionRangePipeline)
  /// can override this to act on the units and call exit(0).
  virtual void parsed_units(const std::vector<ast::Unit*>& units);
  virtual void post_resolve(Resolver* resolver, ir::Program* program);
  virtual void post_type_check();

  virtual List<const char*> adjust_source_paths(List<const char*> source_paths);
  virtual PackageLock load_package_lock(List<const char*> source_paths);

  SourceManager* source_manager() const { return configuration_.source_manager; }
  Diagnostics* diagnostics() const { return configuration_.diagnostics; }
  SymbolCanonicalizer* symbol_canonicalizer() { return &symbols_; }
  Filesystem* filesystem() const { return configuration_.filesystem; }
  Lsp* lsp() { return configuration_.lsp; }
  // The toitdoc registry is filled during the resolution stage.
  ToitdocRegistry* toitdocs() { return &toitdoc_registry_; }


 private:
  PipelineConfiguration configuration_;
  SymbolCanonicalizer symbols_;
  ToitdocRegistry toitdoc_registry_;
  int token_count_ = 0;

  ast::Unit* _parse_source(Source* source);

  Source* _load_import(ast::Unit* unit,
                       ast::Import* import,
                       const PackageLock& package_lock);
  std::vector<ast::Unit*> _parse_units(List<const char*> source_paths,
                                       const PackageLock& package_lock);
  ir::Program* resolve(const std::vector<ast::Unit*>& units,
                       int entry_unit_index,
                       int core_unit_index,
                       bool quiet = false);
  void check_types_and_deprecations(ir::Program* program, bool quiet = false);
};


class LanguageServerPipeline : public Pipeline {
 public:
  enum class Kind {
    analyze,
    semantic_tokens,
    selection_range,
    signature_help,
    inlay_hints,
    completion,
    goto_definition,
    find_references,
    prepare_rename,
    hover,
  };

  LanguageServerPipeline(Kind kind,
                         const PipelineConfiguration& configuration)
      : Pipeline(configuration)
      , kind_(kind) {}

 protected:
  bool is_for_analysis() const { return true; }

  Kind kind() const { return kind_; }

 private:
  Kind kind_;
};

class LocationLanguageServerPipeline : public LanguageServerPipeline {
 public:
  LocationLanguageServerPipeline(Kind kind,
                                 const char* path,
                                 int line_number,    // 1-based.
                                 int column_number,  // 1-based.
                                 const PipelineConfiguration& configuration)
      : LanguageServerPipeline(kind, configuration)
      , lsp_selection_path_(path)
      , line_number_(line_number)
      , column_number_(column_number) {}

 protected:
  ast::Unit* parse(Source* source);

  /// Whether the scanner should make keywords to identifiers if they are
  /// at the LSP-selection point.
  virtual bool is_lsp_selection_identifier() = 0;

  const char* lsp_selection_path_;
  int line_number_;
  int column_number_;
};

class CompletionPipeline : public LocationLanguageServerPipeline {
 public:
  CompletionPipeline(const char* completion_path,
                     int line_number,    // 1-based.
                     int column_number,  // 1-based.
                     const PipelineConfiguration& configuration)
      : LocationLanguageServerPipeline(LanguageServerPipeline::Kind::completion,
                                       completion_path,
                                       line_number,
                                       column_number,
                                       configuration) {}

 protected:
  void setup_lsp_selection_handler();
  Source* _load_file(const char* path, const PackageLock& package_lock);

  bool is_lsp_selection_identifier() { return true; }

 private:
  CompletionHandler* handler() {
    return static_cast<CompletionHandler*>(lsp()->selection_handler());
  }

  friend class LocationLanguageServerPipeline;
};

class GotoDefinitionPipeline : public LocationLanguageServerPipeline {
 public:
  GotoDefinitionPipeline(const char* goto_definition_path,
                         int line_number,    // 1-based.
                         int column_number,  // 1-based.
                         const PipelineConfiguration& configuration)
      : LocationLanguageServerPipeline(LanguageServerPipeline::Kind::goto_definition,
                                       goto_definition_path,
                                       line_number,
                                       column_number,
                                       configuration) {}

 protected:
  void setup_lsp_selection_handler();

  bool is_lsp_selection_identifier() { return false; }
};

class FindReferencesPipeline : public LocationLanguageServerPipeline {
 public:
  FindReferencesPipeline(const char* find_references_path,
                         int line_number,    // 1-based.
                         int column_number,  // 1-based.
                         bool only_editable,
                         const PipelineConfiguration& configuration)
      : LocationLanguageServerPipeline(LanguageServerPipeline::Kind::find_references,
                                       find_references_path,
                                       line_number,
                                       column_number,
                                       configuration)
      , only_editable_(only_editable) {}

 protected:
  void setup_lsp_selection_handler() override;
  void post_resolve(Resolver* resolver, ir::Program* program) override;
  void post_type_check() override;

  bool is_lsp_selection_identifier() override { return false; }

 private:
  // Whether only references that the user can edit (and thus rename) are
  // reported.
  bool only_editable_;

  // State saved during post_resolve for deferred use in post_type_check.
  // When the cursor is on a virtual call site, the target is not available
  // until after type checking (when the call_virtual callback fires).
  ir::Program* program_ = null;
  UnorderedMap<ir::Node*, ast::Node*> ir_to_ast_map_;

  // Show/export clause references collected from the resolver.
  // Each entry maps a resolved target definition to the source range
  // of the show/export identifier that references it.
  std::vector<Resolver::ShowExportReference> show_export_references_;

  // Class hierarchy references (implements/with) collected from the resolver.
  // Each entry maps a holder class and a resolved interface/mixin to the
  // AST expression in the source clause.  Collected before the resolver's
  // flattening passes destroy the 1:1 AST/IR correspondence.
  std::vector<Resolver::ClassHierarchyReference> class_hierarchy_references_;
};

class PrepareRenamePipeline : public LocationLanguageServerPipeline {
 public:
  PrepareRenamePipeline(const char* path,
                        int line_number,    // 1-based.
                        int column_number,  // 1-based.
                        const PipelineConfiguration& configuration)
      : LocationLanguageServerPipeline(LanguageServerPipeline::Kind::prepare_rename,
                                       path,
                                       line_number,
                                       column_number,
                                       configuration) {}

 protected:
  void setup_lsp_selection_handler() override;
  void post_resolve(Resolver* resolver, ir::Program* program) override;
  void post_type_check() override;

  bool is_lsp_selection_identifier() override { return false; }

 private:
  /// Emits the prepareRename response and exits.
  ///
  /// If [range_override] is valid, it is used instead of the target's own range.
  /// This is needed for named constructors/factories where the IR range points
  /// to the "constructor"/"factory" keyword but we want the name part (e.g., "bar").
  void emit_prepare_rename(ir::Node* target,
                           Source::Range range_override = Source::Range::invalid());

  // Saved during post_resolve for the use in post_type_check. A virtual
  // call only has the range of its name in this map.
  UnorderedMap<ir::Node*, ast::Node*> ir_to_ast_map_;
};

class HoverPipeline : public LocationLanguageServerPipeline {
 public:
  HoverPipeline(const char* hover_path,
                int line_number,    // 1-based.
                int column_number,  // 1-based.
                bool accepts_unresolved_calls,
                const PipelineConfiguration& configuration)
      : LocationLanguageServerPipeline(LanguageServerPipeline::Kind::hover,
                                       hover_path,
                                       line_number,
                                       column_number,
                                       configuration)
      , accepts_unresolved_calls_(accepts_unresolved_calls) {}

 protected:
  void setup_lsp_selection_handler() override {
    lsp()->setup_hover_handler(source_manager(), toitdocs(), accepts_unresolved_calls_);
  }

  void post_resolve(Resolver* resolver, ir::Program* program) override {
    if (lsp() == null || !lsp()->has_selection_handler()) return;
    auto* handler = static_cast<HoverHandler*>(lsp()->selection_handler());
    // Retry emitting hover for nodes that had invalid ranges during
    // resolution — cross-module targets may now be resolved.
    handler->finalize();
  }

  void post_type_check() override {
    if (lsp() == null || !lsp()->has_selection_handler()) return;
    auto* handler = static_cast<HoverHandler*>(lsp()->selection_handler());
    // Final attempt: type checking may have resolved ranges that were
    // still unavailable after resolution (e.g., mixin forwarding stubs).
    handler->finalize();
    // The types of locals are only inferred during type checking.
    handler->finalize_local();
  }

  bool is_lsp_selection_identifier() override { return false; }

 private:
  bool accepts_unresolved_calls_;
};

class SignatureHelpPipeline : public LanguageServerPipeline {
 public:
  SignatureHelpPipeline(const char* path,
                        int line_number,    // 1-based.
                        int column_number,  // 1-based.
                        const PipelineConfiguration& configuration)
      : LanguageServerPipeline(LanguageServerPipeline::Kind::signature_help, configuration)
      , path_(path)
      , line_number_(line_number)
      , column_number_(column_number) {}

 protected:
  void parsed_units(const std::vector<ast::Unit*>& units) override {
    // The call is found by just looking at the AST. There is no need to
    // resolve the program.
    for (auto* unit : units) {
      if (unit->is_error_unit()) continue;
      if (strcmp(unit->absolute_path(), path_) == 0) {
        compiler::emit_enclosing_call(unit,
                                      line_number_,
                                      column_number_,
                                      source_manager(),
                                      lsp()->protocol());
        break;
      }
    }
    exit(0);
  }

 private:
  const char* path_;
  int line_number_;
  int column_number_;
};

class InlayHintsPipeline : public LanguageServerPipeline {
 public:
  InlayHintsPipeline(const char* path, const PipelineConfiguration& configuration)
      : LanguageServerPipeline(LanguageServerPipeline::Kind::inlay_hints, configuration)
      , path_(path) {}

 protected:
  void parsed_units(const std::vector<ast::Unit*>& units) override {
    for (auto* unit : units) {
      if (unit->is_error_unit()) continue;
      if (strcmp(unit->absolute_path(), path_) == 0) {
        unit_ = unit;
        break;
      }
    }
  }

  void post_resolve(Resolver* resolver, ir::Program* program) override {
    program_ = program;
  }

  void post_type_check() override {
    // The hints need the inferred types of the locals, and the targets of
    // the virtual calls. Both are only available after the type check.
    if (unit_ != null && program_ != null) {
      compiler::emit_inlay_hints(unit_,
                                 program_,
                                 lsp()->virtual_targets(),
                                 source_manager(),
                                 lsp()->protocol());
    }
    exit(0);
  }

 private:
  const char* path_;
  ast::Unit* unit_ = null;
  ir::Program* program_ = null;
};

class SelectionRangePipeline : public LanguageServerPipeline {
 public:
  SelectionRangePipeline(const char* path,
                         const std::vector<std::pair<int, int>>& positions,
                         const PipelineConfiguration& configuration)
      : LanguageServerPipeline(LanguageServerPipeline::Kind::selection_range, configuration)
      , selection_range_path_(path)
      , selection_range_positions_(positions) {}

 protected:
  void parsed_units(const std::vector<ast::Unit*>& units) override {
    for (auto* unit : units) {
      if (unit->is_error_unit()) continue;
      if (strcmp(unit->absolute_path(), selection_range_path_) == 0) {
        compiler::emit_selection_ranges(unit,
                                        selection_range_positions_,
                                        source_manager(),
                                        lsp()->protocol());
        exit(0);
      }
    }
    // File not found among parsed units — emit empty results.
    for (size_t i = 0; i < selection_range_positions_.size(); i++) {
      lsp()->protocol()->selection_range()->emit_range_count(0);
    }
    exit(0);
  }

 private:
  const char* selection_range_path_;
  std::vector<std::pair<int, int>> selection_range_positions_;
};

class LineReader {
 public:
  explicit LineReader(FILE* file) : file_(file), line_(null), line_size_(0) {}
  ~LineReader() {
    free(line_);
  }

 /// Returns the next line without terminating `\n`.
 ///
 /// The returned string belongs to the current compilation zone.
 char* next(const char* kind, bool must_be_non_empty = true) {
  auto characters_read = getline(&line_, &line_size_, file_);
  if (characters_read <= (must_be_non_empty ? 1 : 0)) {
    FATAL("LANGUAGE SERVER ERROR - Expected %s", kind);
  }
  line_[characters_read - 1] = '\0';  // Remove trailing newline.
  return Zone::current()->strdup(line_);
 }

 int next_int(const char* kind) {
  auto characters_read = getline(&line_, &line_size_, file_);
  if (characters_read <= 1) {
    FATAL("LANGUAGE SERVER ERROR - Expected %s", kind);
  }
  return atoi(line_);
 }

 private:
  FILE* file_;
  char* line_;
  size_t line_size_;
};

Compiler::Compiler() {
  // Compiler can use throwing new, which causes null pointer crashes on out-of-memory.
  toit::throwing_new_allowed = true;
}

Compiler::~Compiler() {
  toit::throwing_new_allowed = false;
}

void Compiler::language_server(const Compiler::Configuration& compiler_config) {
  Zone zone;
  // The language server uses a strict protocol over stdin/stdout, so switching
  // to binary mode on windows.
#ifdef TOIT_WINDOWS
  setmode(fileno(stdin), O_BINARY);
  setmode(fileno(stdout), O_BINARY);
#endif
  LineReader reader(stdin);
  const char* port = reader.next("port");

  Filesystem* fs = null;
  LspFsProtocol* fs_protocol = null;
  LspFsConnection* connection = null;
  LspWriter* writer = null;
  if (strcmp("-1", port) == 0) {
    fs = _new FilesystemLocal();
    writer = new LspWriterStdout();
  } else {
    if (strcmp("-2", port) == 0) {
      // Multiplex the FS protocol and the LSP output over stdout/stdin.
      connection = _new LspFsConnectionMultiplexStdout();
      writer = _new LspWriterMultiplexStdout();
    } else {
      // Communicate over a socket for the filesystem, and over stdout
      // for the LSP output.
      connection = _new LspFsConnectionSocket(port);
      writer = new LspWriterStdout();
    }
    fs_protocol = _new LspFsProtocol(connection);
    fs = _new FilesystemLsp(fs_protocol);
  }
  LspProtocol* lsp_protocol = new LspProtocol(writer);

  // These objects own external resources and are destroyed before the zone.
  Defer del { [&] {
      delete fs;
      delete fs_protocol;
      delete connection;
      delete writer;
      delete lsp_protocol;
    }
  };

  Lsp lsp(lsp_protocol);

  const char* mode = reader.next("mode");
  SourceManager source_manager(fs);
  PipelineConfiguration configuration = {
    .out_path = null,
    .dep_file = null,
    .dep_format = DepFormat::none,
    .project_root = compiler_config.project_root,
    .filesystem = fs,
    .source_manager = &source_manager,
    .diagnostics = null,  // Needs to be set later.
    .lsp = &lsp,
    .force = compiler_config.force,
    .werror = compiler_config.werror,
    .parse_only = false,
    .is_for_analysis = true,
    .is_for_dependencies = false,
    .optimization_level = compiler_config.optimization_level,
    .verbosity = compiler_config.verbosity,
  };

  if (strcmp("ANALYZE", mode) == 0) {
    int path_count = reader.next_int("path count");
    if (path_count < 1) {
      FATAL("LANGUAGE SERVER ERROR - analyze must have at least one source");
    }
    auto source_paths = ListBuilder<const char*>::allocate(path_count);
    for (int i = 0; i < path_count; i++) {
      source_paths[i] = reader.next("path");
    }
    LanguageServerAnalysisDiagnostics diagnostics(&source_manager, &lsp);
    configuration.diagnostics = &diagnostics;
    lsp.set_needs_summary(true);
    lsp_analyze(source_paths, configuration);
  } else if (strcmp("PARSE", mode) == 0) {
    int path_count = reader.next_int("path count");
    if (path_count < 1) {
      FATAL("LANGUAGE SERVER ERROR - parse must have at least one source");
    }
    auto source_paths = ListBuilder<const char*>::allocate(path_count);
    for (int i = 0; i < path_count; i++) {
      source_paths[i] = reader.next("path");
    }

    NullDiagnostics diagnostics(&source_manager);
    configuration.diagnostics = &diagnostics;
    configuration.parse_only = true;
    lsp.set_needs_summary(false);
    lsp_analyze(source_paths, configuration);
  } else if (strcmp("SNAPSHOT BUNDLE", mode) == 0) {
    const char* path = reader.next("path");
    NullDiagnostics diagnostics(&source_manager);
    configuration.diagnostics = &diagnostics;
    configuration.is_for_analysis = false;
    lsp_snapshot(path, configuration);
  } else if (strcmp("SEMANTIC TOKENS", mode) == 0) {
    const char* path = reader.next("path");
    NullDiagnostics diagnostics(&source_manager);
    configuration.diagnostics = &diagnostics;
    configuration.is_for_analysis = true;
    lsp_semantic_tokens(path, configuration);
  } else if (strcmp("IMPORT PATHS", mode) == 0) {
    const char* from_path = reader.next("path");
    int target_count = reader.next_int("target count");
    if (target_count < 0) FATAL("Invalid target count");
    std::vector<const char*> target_paths;
    target_paths.reserve(target_count);
    for (int i = 0; i < target_count; i++) {
      target_paths.push_back(reader.next("target path"));
    }
    NullDiagnostics diagnostics(&source_manager);
    configuration.diagnostics = &diagnostics;
    lsp_import_paths(from_path, target_paths, configuration);
  } else if (strcmp("INLAY HINTS", mode) == 0) {
    const char* path = reader.next("path");
    NullDiagnostics diagnostics(&source_manager);
    configuration.diagnostics = &diagnostics;
    configuration.is_for_analysis = true;
    lsp_inlay_hints(path, configuration);
  } else if (strcmp("SELECTION RANGE", mode) == 0) {
    const char* path = reader.next("path");
    int position_count = reader.next_int("position count");
    std::vector<std::pair<int, int>> positions;
    positions.reserve(position_count);
    for (int i = 0; i < position_count; i++) {
      // Input is 0-based; convert to 1-based.
      int line = 1 + reader.next_int("line number (0-based)");
      int col  = 1 + reader.next_int("column number (0-based)");
      positions.push_back({line, col});
    }
    NullDiagnostics diagnostics(&source_manager);
    configuration.diagnostics = &diagnostics;
    configuration.is_for_analysis = true;
    lsp_selection_range(path, positions, configuration);
  } else {
    const char* path = reader.next("path");
    // We generally use 1-based line/column numbers.
    int line_number = 1 + reader.next_int("line number (0-based)");
    int column_number = 1 + reader.next_int("column number (0-based)");
    NullDiagnostics diagnostics(&source_manager);
    configuration.diagnostics = &diagnostics;
    if (strcmp("COMPLETE", mode) == 0) {
      lsp_complete(path, line_number, column_number, configuration);
    } else if (strcmp("GOTO DEFINITION", mode) == 0) {
      lsp_goto_definition(path, line_number, column_number, configuration);
    } else if (strcmp("HOVER", mode) == 0) {
      lsp_hover(path, line_number, column_number, false, configuration);
    } else if (strcmp("HOVER CALL TARGET", mode) == 0) {
      // The hover of a function for which signature help is requested. The
      // call is typically incomplete.
      lsp_hover(path, line_number, column_number, true, configuration);
    } else if (strcmp("SIGNATURE HELP", mode) == 0) {
      lsp_signature_help(path, line_number, column_number, configuration);
    } else if (strcmp("REFERENCES", mode) == 0) {
      // Only finds references that can be renamed.
      const char* entry_path = reader.next("entry path");
      bool only_editable = true;
      lsp_references(path, entry_path, line_number, column_number, only_editable, configuration);
    } else if (strcmp("ALL REFERENCES", mode) == 0) {
      // Also finds references to and from the SDK and packages.
      const char* entry_path = reader.next("entry path");
      bool only_editable = false;
      lsp_references(path, entry_path, line_number, column_number, only_editable, configuration);
    } else if (strcmp("PREPARE RENAME", mode) == 0) {
      const char* entry_path = reader.next("entry path");
      lsp_prepare_rename(path, entry_path, line_number, column_number, configuration);
    } else {
      FATAL("LANGUAGE SERVER ERROR - Mode not recognized: '%s'", mode);
    }
  }
}

void Compiler::lsp_complete(const char* source_path,
                            int line_number,
                            int column_number,
                            const PipelineConfiguration& configuration) {
  ASSERT(configuration.diagnostics != null);
  CompletionPipeline pipeline(source_path, line_number, column_number, configuration);
  pipeline.run(ListBuilder<const char*>::build(source_path), false);
}

void Compiler::lsp_goto_definition(const char* source_path,
                                   int line_number,
                                   int column_number,
                                   const PipelineConfiguration& configuration) {
  ASSERT(configuration.diagnostics != null);
  GotoDefinitionPipeline pipeline(source_path, line_number, column_number, configuration);

  pipeline.run(ListBuilder<const char*>::build(source_path), false);
}

void Compiler::lsp_references(const char* source_path,
                              const char* entry_path,
                              int line_number,
                              int column_number,
                              bool only_editable,
                              const PipelineConfiguration& configuration) {
  ASSERT(configuration.diagnostics != null);
  // source_path: the file containing the cursor (for LspSelection injection).
  // entry_path: the compilation entry point (may differ for cross-file rename).
  // When all references are requested, the type checker records the targets
  // of virtual calls. Renames must not depend on them: a rename needs to
  // work on programs that don't type-check yet.
  configuration.lsp->set_should_collect_virtual_targets(!only_editable);
  FindReferencesPipeline pipeline(source_path, line_number, column_number, only_editable, configuration);
  pipeline.run(ListBuilder<const char*>::build(entry_path), false);
}

void Compiler::lsp_prepare_rename(const char* source_path,
                                  const char* entry_path,
                                  int line_number,
                                  int column_number,
                                  const PipelineConfiguration& configuration) {
  ASSERT(configuration.diagnostics != null);
  PrepareRenamePipeline pipeline(source_path, line_number, column_number, configuration);
  pipeline.run(ListBuilder<const char*>::build(entry_path), false);
}

void Compiler::lsp_hover(const char* source_path,
                         int line_number,
                         int column_number,
                         bool accepts_unresolved_calls,
                         const PipelineConfiguration& configuration) {
  ASSERT(configuration.diagnostics != null);
  HoverPipeline pipeline(source_path, line_number, column_number, accepts_unresolved_calls, configuration);

  pipeline.run(ListBuilder<const char*>::build(source_path), false);
}

void Compiler::lsp_analyze(List<const char*> source_paths,
                           const PipelineConfiguration& configuration) {
  ASSERT(configuration.diagnostics != null);
  LanguageServerPipeline pipeline(LanguageServerPipeline::Kind::analyze, configuration);
  pipeline.run(source_paths, false);
}

void Compiler::lsp_snapshot(const char* source_path,
                            const PipelineConfiguration& configuration) {
  Flags::no_fork = true; // No need to fork the compiler when running in LSP mode.
  SnapshotBundle bundle = compile(source_path, configuration);
  if (!bundle.is_valid()) {
    configuration.lsp->snapshot()->fail();
    return;
  }
  configuration.lsp->snapshot()->emit(bundle);
  free(bundle.buffer());
}

void Compiler::lsp_semantic_tokens(const char* source_path,
                                   const PipelineConfiguration& configuration) {
  configuration.lsp->set_should_emit_semantic_tokens(true);
  ASSERT(configuration.diagnostics != null);
  LanguageServerPipeline pipeline(LanguageServerPipeline::Kind::semantic_tokens, configuration);
  pipeline.run(ListBuilder<const char*>::build(source_path), false);
}

void Compiler::lsp_import_paths(const char* from_path,
                                const std::vector<const char*>& target_paths,
                                const PipelineConfiguration& configuration) {
  ASSERT(configuration.diagnostics != null);
  // The import paths only depend on the package lock file. There is no need
  // to parse any source.
  auto fs = configuration.filesystem;
  fs->initialize(configuration.diagnostics);
  std::string lock_file;
  if (configuration.project_root != null) {
    lock_file = find_lock_file_at(configuration.project_root, fs);
  } else {
    lock_file = find_lock_file(from_path, fs);
  }
  auto package_lock = PackageLock::read(lock_file,
                                        from_path,
                                        configuration.source_manager,
                                        fs,
                                        configuration.diagnostics);
  for (auto target_path : target_paths) {
    auto import_path = compute_import_path(from_path, target_path, package_lock, fs);
    configuration.lsp->protocol()->import_paths()->emit(import_path.c_str());
  }
}

void Compiler::lsp_inlay_hints(const char* source_path,
                               const PipelineConfiguration& configuration) {
  configuration.lsp->set_should_collect_virtual_targets(true);
  ASSERT(configuration.diagnostics != null);
  InlayHintsPipeline pipeline(source_path, configuration);
  pipeline.run(ListBuilder<const char*>::build(source_path), false);
}

void Compiler::lsp_signature_help(const char* source_path,
                                  int line_number,
                                  int column_number,
                                  const PipelineConfiguration& configuration) {
  ASSERT(configuration.diagnostics != null);
  SignatureHelpPipeline pipeline(source_path, line_number, column_number, configuration);
  pipeline.run(ListBuilder<const char*>::build(source_path), false);
}

void Compiler::lsp_selection_range(const char* source_path,
                                   const std::vector<std::pair<int, int>>& positions,
                                   const PipelineConfiguration& configuration) {
  ASSERT(configuration.diagnostics != null);
  SelectionRangePipeline pipeline(source_path, positions, configuration);
  pipeline.run(ListBuilder<const char*>::build(source_path), false);
}

static bool _sorted_by_inheritance(List<ir::Class*> classes) {
  UnorderedSet<ir::Class*> seen_mixins;
  std::vector<ir::Class*> super_hierarchy;
  ir::Class* current_super = null;
  ir::Class* last = null;
  for (auto klass : classes) {
    if (klass->is_mixin()) {
      // For mixins we don't require subclasses to be in depth-first order.
      // We just require that all its parents have already been seen.
      if (klass->super() != null && !seen_mixins.contains(klass->super())) return false;
      for (auto mixin : klass->mixins()) {
        if (!seen_mixins.contains(mixin)) return false;
      }
      seen_mixins.insert(klass);
      continue;
    }

    // Check that the hierarchy is depth-first.
    // Directly after a class must be its first subclass.
    if (klass->super() == current_super) {
      // Do nothing.
    } else if (klass->super() == last) {
      // The 'last' has subclasses.
      super_hierarchy.push_back(current_super);
      current_super = last;
    } else {
      // A subclass is done. Walk up the chain to find again the super of this
      // class.
      while (!super_hierarchy.empty() && current_super != klass->super()) {
        current_super = super_hierarchy.back();
        super_hierarchy.pop_back();
      }
      if (current_super != klass->super()) return false;
    }
    last = klass;
  }
  return true;
}

bool read_from_pipe(int fd, void* buffer, int requested_bytes) {
  do {
    int read_count = read(fd, buffer, requested_bytes);
    if (read_count <= 0) {
      if (read_count == -1) {
        perror("read_from_pipe");
      }
      return false;
    }
    requested_bytes -= read_count;
    buffer = static_cast<char*>(buffer) + read_count;
  } while(requested_bytes > 0);
  return true;
}

void Compiler::analyze(List<const char*> source_paths,
                       const Compiler::Configuration& compiler_config,
                       bool for_dependencies) {
  Zone zone;
  // We accept '/' paths on Windows as well.
  // For simplicity (and consistency) switch to localized ones in the compiler.
  source_paths = FilesystemLocal::to_local_path(source_paths);
  bool single_source = source_paths.length() == 1;
  FilesystemHybrid fs(single_source ? source_paths[0] : null);
  SourceManager source_manager(&fs);
  AnalysisDiagnostics analysis_diagnostics(&source_manager,
                                           compiler_config.show_package_warnings,
                                           compiler_config.print_diagnostics_on_stdout);
  NullDiagnostics null_diagnostics(&source_manager);
  Diagnostics* diagnostics = (Flags::migrate_dash_ids || for_dependencies)
      ? static_cast<Diagnostics*>(&null_diagnostics)
      : static_cast<Diagnostics*>(&analysis_diagnostics);
  const char* dep_file = (for_dependencies && compiler_config.dep_file == null)
      ? "-"
      : compiler_config.dep_file;
  DepFormat dep_format = (for_dependencies && compiler_config.dep_format == DepFormat::none)
      ? DepFormat::list
      : compiler_config.dep_format;
  PipelineConfiguration configuration = {
    .out_path = null,
    .dep_file = dep_file,
    .dep_format = dep_format,
    .project_root = compiler_config.project_root,
    .filesystem = &fs,
    .source_manager = &source_manager,
    .diagnostics = diagnostics,
    .lsp = null,
    .force = compiler_config.force,
    .werror = compiler_config.werror,
    .parse_only = false,
    .is_for_analysis = !for_dependencies,
    .is_for_dependencies = for_dependencies,
    .optimization_level = compiler_config.optimization_level,
    .verbosity = compiler_config.verbosity,
  };
  Pipeline pipeline(configuration);
  pipeline.run(source_paths, false);
}

#ifdef TOIT_POSIX

static Pipeline::Result receive_pipeline_result(int read_fd) {
  int snapshot_size = -1;
  uint8* snapshot = null;
  int source_map_size = -1;
  uint8* source_map_data = null;
  PipelineStatistics statistics;

  if (!read_from_pipe(read_fd, &snapshot_size, sizeof(int))) return Pipeline::Result::invalid();
  if (!read_from_pipe(read_fd, &statistics, sizeof(statistics))) FATAL("Incomplete data");
  snapshot = unvoid_cast<uint8*>(malloc(snapshot_size));
  if (!read_from_pipe(read_fd, snapshot, snapshot_size)) FATAL("Incomplete data");
  if (!read_from_pipe(read_fd, &source_map_size, sizeof(int))) FATAL("Incomplete data");
  source_map_data = unvoid_cast<uint8*>(malloc(source_map_size));
  if (!read_from_pipe(read_fd, source_map_data, source_map_size)) FATAL("Incomplete data");

  ASSERT(snapshot_size != -1);
  ASSERT(source_map_size != -1);
  return {
    .snapshot = snapshot,
    .snapshot_size = snapshot_size,
    .source_map_data = source_map_data,
    .source_map_size = source_map_size,
    .statistics = statistics,
  };
}

static void send_pipeline_result(int write_fd, const Pipeline::Result& pipeline_result) {
  auto write_to_fd = [&] (const void* data, size_t size) {
    while (size > 0) {
      auto written = write(write_fd, data, size);
      if (written == -1 && errno == EAGAIN) continue;
      // The parent went away (for example, it was killed). Nobody is
      // interested in the result anymore, so exit without dumping core.
      if (written == -1 && errno == EPIPE) exit(EXIT_FAILURE);
      if (written == -1) {
        FATAL("Couldn't write to pipe");
      }
      data = void_cast(unvoid_cast<const char*>(data) + written);
      size -= written;
    }
  };

  write_to_fd(&pipeline_result.snapshot_size, sizeof(int));
  write_to_fd(&pipeline_result.statistics, sizeof(pipeline_result.statistics));
  write_to_fd(pipeline_result.snapshot, pipeline_result.snapshot_size);
  write_to_fd(&pipeline_result.source_map_size, sizeof(int));
  write_to_fd(pipeline_result.source_map_data, pipeline_result.source_map_size);
}

static void wait_for_child(int cpid, Diagnostics* diagnostics) {
  int status;
  while (true) {
    int result = waitpid(cpid, &status, 0);
    if (result == -1) {
      if (errno != EINTR) {
        perror("wait");
        exit(EXIT_FAILURE);
      }
    } else {
      break;
    }
  }
  if (WIFEXITED(status)) {
    int exit_code = WEXITSTATUS(status);
    if (exit_code != 0) exit(exit_code);
    // Otherwise we were successful and all the data should be correct.
  } else {
    if (!diagnostics->encountered_error()) {
      diagnostics->start_group();
      diagnostics->report_error("Compilation failed");
      if (WCOREDUMP(status)) {
        diagnostics->report_note("Core dumped");
      } else if (WIFSIGNALED(status)) {
        diagnostics->report_note("Received signal %d", WTERMSIG(status));
      } else if (WIFSTOPPED(status)) {
        diagnostics->report_note("Stopped by signal %d", WSTOPSIG(status));
      }
      diagnostics->end_group();
    }
    exit(-1);
  }
}

#endif

static const uint8* wrap_direct_script_expression(const char* direct_script, Diagnostics* diagnostics);

SnapshotBundle Compiler::compile(const char* source_path,
                                 const char* direct_script,
                                 const char* out_path,
                                 const Compiler::Configuration& compiler_config) {
  Zone zone;
  // We accept '/' paths on Windows as well.
  // For simplicity (and consistency) switch to localized ones in the compiler.
  source_path = Zone::current()->own_malloc(FilesystemLocal::to_local_path(source_path));
  out_path = Zone::current()->own_malloc(FilesystemLocal::to_local_path(out_path));
  FilesystemHybrid fs(source_path);
  SourceManager source_manager(&fs);
  CompilationDiagnostics diagnostics(&source_manager,
                                     compiler_config.show_package_warnings,
                                     compiler_config.print_diagnostics_on_stdout);

  if (direct_script != null) {
    const uint8* direct_script_file_content = wrap_direct_script_expression(direct_script, &diagnostics);
    // We should use the VIRTUAL_FILE_PREFIX constant from the SourceManager, but
    // it's a bit inconvenient to build the path, so we just verify that the prefix
    // is correct.
    source_path = "///<script>";
    ASSERT(SourceManager::is_virtual_file(source_path));
    fs.register_intercepted(source_path,
                            direct_script_file_content,
                            strlen(char_cast(direct_script_file_content)));
  }
  ASSERT(source_path != null);

  PipelineConfiguration configuration = {
    .out_path = out_path,
    .dep_file = compiler_config.dep_file,
    .dep_format = compiler_config.dep_format,
    .project_root = compiler_config.project_root,
    .filesystem = &fs,
    .source_manager = &source_manager,
    .diagnostics = &diagnostics,
    .lsp = null,
    .force = compiler_config.force,
    .werror = compiler_config.werror,
    .parse_only = false,
    .is_for_analysis = false,
    .is_for_dependencies = false,
    .optimization_level = compiler_config.optimization_level,
    .verbosity = compiler_config.verbosity,
  };

  return compile(source_path, configuration);
}

SnapshotBundle Compiler::compile(const char* source_path,
                                 const PipelineConfiguration& configuration) {
  PipelineConfiguration main_configuration = configuration;

  auto source_paths = ListBuilder<const char*>::build(source_path);

  auto pipeline_main_result = Pipeline::Result::invalid();

  if (Flags::no_fork) {
    if (Flags::compiler_sandbox) {
      fprintf(stderr, "Can't specify separate compiler sandbox with no_fork option\n");
      exit(1);
    }
    Pipeline main_pipeline(main_configuration);
    pipeline_main_result = main_pipeline.run(source_paths, Flags::propagate);
  } else {
#ifdef TOIT_POSIX
    int pipefd[2];
    if (pipe(pipefd) == -1) {
      perror("pipe");
      exit(EXIT_FAILURE);
    }
    int read_fd = pipefd[0];
    int write_fd = pipefd[1];

    pid_t cpid = fork();
    if (cpid == 0) {
      // The child.
      close(read_fd);

      Pipeline pipeline(main_configuration);
      auto pipeline_result = pipeline.run(source_paths, Flags::propagate);
      send_pipeline_result(write_fd, pipeline_result);
      close(write_fd);
      exit(0);
    }
    close(write_fd);  // Not needing that direction.
    pipeline_main_result = receive_pipeline_result(read_fd);
    close(read_fd);
    wait_for_child(cpid, main_configuration.diagnostics);
#else
    FATAL("fork not supported");
#endif
  }
  if (!pipeline_main_result.is_valid()) {
    pipeline_main_result.free_all();
    return SnapshotBundle::invalid();
  }
  SnapshotBundle result(List<uint8>(pipeline_main_result.snapshot,
                                    pipeline_main_result.snapshot_size),
                        List<uint8>(pipeline_main_result.source_map_data,
                                    pipeline_main_result.source_map_size));
  pipeline_main_result.statistics.set(PipelineStatistics::BUNDLE_BYTES, result.size());
  pipeline_main_result.statistics.print();
  // The snapshot bundle copies all given data. It's thus safe to free
  //   the pipeline data.
  pipeline_main_result.free_all();
  return result;
}

/// Returns the offset in the source for the given line and column number.
/// The column_number is in UTF-16 and needs to be adjusted to UTF-8.
///
/// The line number should be 1-based.
/// The column number should be 1-based.
///
/// If the requested position is past the end of the file (or past the end of
/// the requested line), the offset is clamped to the closest valid position.
/// LSP clients can legitimately send positions that don't align with the
/// server's view of the buffer (e.g. a stale request after a buffer edit), so
/// we must not abort.
static int compute_source_offset(const uint8* source, int line_number, int utf16_column_number) {
  int offset = 0;
  int line = 1;  // The line number of the offset position.
  // Skip to the correct line first.
  while (line < line_number) {
    int c = source[offset];
    if (c == '\0') {
      // Didn't find enough lines -- clamp to end of file.
      return offset;
    }
    offset++;
    if (c == 10 || c == 13) {
      int other = (c == 10) ? 13 : 10;
      if (source[offset] == other) offset++;
      line++;
    }
  }
  // Advance in the same line.
  //  [offset] is pointing to the first character of the line.
  // We need to convert the utf-16 column number to utf-8 offsets, and stop
  // at the end of the line (or end of file) instead of walking past it.
  for (int i = 1; i < utf16_column_number; i++) {
    int c = source[offset];
    if (c == '\0' || c == 10 || c == 13) {
      // Reached end of line / end of file before consuming the requested
      // number of UTF-16 code units -- clamp.
      break;
    }
    int nb_bytes = Utils::bytes_in_utf_8_sequence(c);
    offset += nb_bytes;
    // If the UTF-8 sequence takes more than 3 bytes, it is encoded as surrogate pair in UTF-16.
    if (nb_bytes > 3) i++;
  }
  return offset;
}

ast::Unit* Pipeline::parse(Source* source) {
  Scanner scanner(source, symbol_canonicalizer(), diagnostics());
  Parser parser(source, &scanner, diagnostics());
  auto result = parser.parse_unit();
  token_count_ += scanner.token_count();
  return result;
}

void Pipeline::setup_lsp_selection_handler() {
  // Do nothing.
}

void Pipeline::parsed_units(const std::vector<ast::Unit*>& units) {
  // Do nothing. Subclasses (like SelectionRangePipeline) can override
  // to act on the parsed AST before resolution.
}

void Pipeline::post_resolve(Resolver* resolver, ir::Program* program) {
  // Do nothing. Subclasses (like HoverPipeline) can override
  // to perform work after all modules have been resolved.
}

void Pipeline::post_type_check() {
  // Do nothing. Subclasses (like HoverPipeline) can override
  // to perform work after type checking completes.
}

ir::Program* Pipeline::resolve(const std::vector<ast::Unit*>& units,
                               int entry_unit_index,
                               int core_unit_index,
                               bool quiet) {
  // Resolve all units.
  NullDiagnostics null_diagnostics(this->diagnostics());
  Diagnostics* diagnostics = quiet ? &null_diagnostics : this->diagnostics();
  Resolver resolver(lsp(), source_manager(), diagnostics, &toitdoc_registry_);
  auto result = resolver.resolve(units,
                                 entry_unit_index,
                                 core_unit_index);
  // Call post_resolve while the resolver (and its ir_to_ast_map) is still alive.
  post_resolve(&resolver, result);
  return result;
}

void Pipeline::check_types_and_deprecations(ir::Program* program, bool quiet) {
  NullDiagnostics null_diagnostics(this->diagnostics());
  Diagnostics* diagnostics = quiet ? &null_diagnostics : this->diagnostics();
  ::toit::compiler::check_types_and_deprecations(program, configuration_.lsp, toitdocs(), diagnostics);
}

List<const char*> Pipeline::adjust_source_paths(List<const char*> source_paths) {
  auto fs_entry_path = filesystem()->entry_path();
  if (fs_entry_path != null) {
    // The filesystem can override the entry path.
    source_paths = ListBuilder<const char*>::build(fs_entry_path);
  }
  return source_paths;
}

PackageLock Pipeline::load_package_lock(const List<const char*> source_paths) {
  auto entry_path = source_paths.first();
  std::string lock_file;
  if (configuration_.project_root != null) {
    lock_file = find_lock_file_at(configuration_.project_root, filesystem());
  } else {
    lock_file = find_lock_file(entry_path, filesystem());
  }
  return PackageLock::read(lock_file,
                           entry_path,
                           source_manager(),
                           filesystem(),
                           diagnostics());
}

ast::Unit* LocationLanguageServerPipeline::parse(Source* source) {
  if (strcmp(source->absolute_path(), lsp_selection_path_) != 0) return Pipeline::parse(source);

  const uint8* text = source->text();
  int offset = compute_source_offset(text, line_number_, column_number_);

  if (kind() == LanguageServerPipeline::Kind::completion) {
    auto handler = static_cast<CompletionPipeline*>(this)->handler();
    // We only provide completions after a '-' if there isn't a space in
    // front of the '-', and if we don't have 'foo--'. That is, a '--'
    // without a space in front.
    if (offset >= 2 && text[offset - 1] == '-' &&
        (text[offset - 2] == ' ' || text[offset - 2] == '\n')) {
      handler->terminate();
    }
    if (offset >= 3 && text[offset - 1] == '-' && text[offset - 2] == '-' && text[offset - 3] != ' ') {
      handler->terminate();
    }
  }

  LspSource lsp_source(source, offset);
  Scanner scanner(&lsp_source, is_lsp_selection_identifier(), symbol_canonicalizer(), diagnostics());
  Parser parser(&lsp_source, &scanner, diagnostics());
  // The source of the unit is not the source we are giving to the scanner and parser.
  return parser.parse_unit(source);
}

Source* CompletionPipeline::_load_file(const char* path, const PackageLock& package_lock) {
  auto result = LocationLanguageServerPipeline::_load_file(path, package_lock);
  if (strcmp(path, lsp_selection_path_) != 0) return result;

  // Now that we have loaded the file that contains the LSP selection, extract
  // the prefix (if there is any), and the package it is from.

  auto package_id = package_lock.package_for(path, filesystem()).id();
  handler()->set_package_id(package_id);

  const uint8* text = result->text();
  int offset = compute_source_offset(text, line_number_, column_number_);
  int start_offset = offset;
  IdentifierValidator validator;
  validator.disable_start_check();
  while (true) {
    if (start_offset <= 0) break;
    auto peek = [&]() {
      if (offset == start_offset) return LSP_SELECTION_MARKER;
      return text[start_offset];
    };
    // Walk backwards as long as it's a valid identifier character.
    if (!validator.check_next_char(text[start_offset - 1], peek)) {
      break;
    }
    start_offset--;
  }

  if (start_offset == offset || !IdentifierValidator::is_identifier_start(text[start_offset])) {
    handler()->set_and_emit_prefix(Symbols::empty_string, result->range(start_offset, start_offset));
  } else {
    auto range = result->range(start_offset, offset);
    int len = offset - start_offset;
    auto dash_canonicalized = IdentifierValidator::canonicalize(&text[start_offset], len);
    Defer free_canonicalized { [&] {
      if (dash_canonicalized != &text[start_offset]) free(const_cast<uint8*>(dash_canonicalized));
    } };
    auto canonicalized = symbol_canonicalizer()->canonicalize_identifier(dash_canonicalized, &dash_canonicalized[len]);
    if (canonicalized.kind == Token::Kind::IDENTIFIER) {
      handler()->set_and_emit_prefix(canonicalized.symbol, range);
    } else {
      handler()->set_and_emit_prefix(Token::symbol(canonicalized.kind), range);
    }
  }
  return result;
}

void CompletionPipeline::setup_lsp_selection_handler() {
  lsp()->setup_completion_handler(source_manager());
}

void GotoDefinitionPipeline::setup_lsp_selection_handler() {
  lsp()->setup_goto_definition_handler(source_manager());
}

void FindReferencesPipeline::setup_lsp_selection_handler() {
  lsp()->setup_find_references_handler(source_manager());
}

void FindReferencesPipeline::post_resolve(Resolver* resolver, ir::Program* program) {
  if (lsp() == null || !lsp()->has_selection_handler()) return;
  auto* handler = static_cast<FindReferencesHandler*>(lsp()->selection_handler());
  auto* target = handler->target();

  // Capture resolver data before it goes out of scope.
  show_export_references_ = resolver->show_export_references();
  class_hierarchy_references_ = resolver->class_hierarchy_references();

  if (target != null && only_editable_) {
    auto& ir_to_ast = resolver->ir_to_ast_map();
    find_and_emit_all_references(target, program, source_manager(), ir_to_ast,
                                 lsp()->protocol(), toitdocs(),
                                 show_export_references_,
                                 class_hierarchy_references_,
                                 null,
                                 only_editable_);
    // Not reached — find_and_emit_all_references calls exit(0).
  }

  // Either the target was not found during resolution, or we need the
  // targets of the virtual calls.
  // In the first case the cursor may be on a virtual call site whose target
  // is only resolved during type checking (call_virtual callback).
  // In the second case, the type checker tells us which methods the
  // virtual calls of the program resolve to, so that we don't need to guess
  // whether a call with the same selector refers to the target.
  // Save state and return to let type checking proceed.
  program_ = program;
  ir_to_ast_map_ = std::move(resolver->ir_to_ast_map());
}

void FindReferencesPipeline::post_type_check() {
  if (lsp() == null || !lsp()->has_selection_handler()) { exit(0); return; }
  auto* handler = static_cast<FindReferencesHandler*>(lsp()->selection_handler());
  auto* target = handler->target();

  if (target != null && program_ != null) {
    find_and_emit_all_references(target, program_, source_manager(),
                                 ir_to_ast_map_, lsp()->protocol(),
                                 toitdocs(), show_export_references_,
                                 class_hierarchy_references_,
                                 only_editable_ ? null : &lsp()->virtual_targets(),
                                 only_editable_);
    // Not reached.
  }
  exit(0);
}

void PrepareRenamePipeline::setup_lsp_selection_handler() {
  lsp()->setup_find_references_handler(source_manager());
}

void PrepareRenamePipeline::post_resolve(Resolver* resolver, ir::Program* program) {
  if (lsp() == null || !lsp()->has_selection_handler()) return;
  auto* handler = static_cast<FindReferencesHandler*>(lsp()->selection_handler());
  auto* target = handler->target();

  if (target != null) {
    // Use the cursor-site range (from the handler callback) so that the
    // prepareRename response points to the identifier at the cursor, not at
    // the definition.  Falls back to the target's own range when the cursor
    // is directly on the definition (cursor_range is invalid).
    emit_prepare_rename(target, handler->cursor_range());
    // Never reached — emit_prepare_rename calls exit(0).
  }

  // If still not found, the cursor may be on a virtual call site.
  // Virtual calls are resolved during type-checking, so we return here
  // to let the pipeline continue to the type-checker. The post_type_check
  // method handles the result after type-checking.
  ir_to_ast_map_ = std::move(resolver->ir_to_ast_map());
}

void PrepareRenamePipeline::post_type_check() {
  if (lsp() == null || !lsp()->has_selection_handler()) {
    exit(0);
    return;
  }
  auto* handler = static_cast<FindReferencesHandler*>(lsp()->selection_handler());
  auto* target = handler->target();

  if (target != null) {
    auto cursor_range = handler->cursor_range();
    // The range of a setter call (`object.field = value`) is the one of its
    // operator. The resolver recorded where the name is.
    auto* ast_node = handler->cursor_call() == null
        ? null
        : ir_to_ast_map_.lookup(handler->cursor_call());
    if (ast_node != null) {
      if (ast_node->is_Dot()) ast_node = ast_node->as_Dot()->name();
      cursor_range = ast_node->selection_range();
    }
    emit_prepare_rename(target, cursor_range);
  }
  exit(0);
}

void PrepareRenamePipeline::emit_prepare_rename(ir::Node* target,
                                                 Source::Range range_override) {
  const char* name = target_name(target);
  Source::Range range = range_override.is_valid() ? range_override : target_range(target);

  if (name == null || !range.is_valid()) exit(0);

  // Refuse to rename SDK symbols — their source files are not user-editable.
  if (is_sdk_target(target, source_manager())) exit(0);

  // Operators cannot be meaningfully renamed.
  if (target->is_Method() && is_operator_name(target->as_Method()->name())) exit(0);

  auto from = source_manager()->compute_location(range.from());
  auto to = source_manager()->compute_location(range.to());

  int start_col = utf16_offset_in_line(from);
  int end_col = utf16_offset_in_line(to);

  // The source range may include syntax that is not part of the renamable
  // identifier — e.g., "--" for named parameters, "[" for block parameters,
  // "." for dot-access, or the "=" of a setter declaration. Adjust the
  // columns so the emitted range covers exactly the name.
  // Ranges that don't contain the name (like the one of a `super` call) can't
  // be renamed.
  int name_len = static_cast<int>(strlen(name));
  int start_line = from.line_number - 1;
  int end_line = to.line_number - 1;
  switch (find_name_in_range(range, name, source_manager())) {
    case NamePlacement::NONE:
      exit(0);
    case NamePlacement::AT_END:
      start_line = end_line;
      start_col = end_col - name_len;
      break;
    case NamePlacement::AT_START:
      end_line = start_line;
      end_col = start_col + name_len;
      break;
  }

  lsp()->protocol()->prepare_rename()->emit(
      from.source->absolute_path(),
      start_line, start_col,
      end_line, end_col,
      name);
  exit(0);
}

/// Returns the error-unit if the file can't be parsed.
///
/// If `path == ""` assumes that an error has already been reported, and just
///   returns the error unit.
ast::Unit* Pipeline::_parse_source(Source* source) {
  if (Flags::trace) printf("Parsing file '%s'\n", source->absolute_path());
  return parse(source);
}

static const uint8* wrap_direct_script_expression(const char* direct_script, Diagnostics* diagnostics) {
  if (Flags::trace) printf("Parsing provided script\n");
  std::string header =
    "main:\n"
    "  print __entry__expression\n"
    "__entry__expression:\n"
    "  return "; // Expression will be added here.
  if (strchr(direct_script, '\n') != null) {
    diagnostics->report_error("Command line expression does not support newline");
    exit(1);
  }
  const uint8* text = unsigned_cast(Zone::current()->strdup((header + direct_script).c_str()));
  return text;
}

namespace {
enum class AddSegmentResult {
  OK,
  NOT_A_DIRECTORY,
  NOT_A_REGULAR_FILE,
  NOT_FOUND,
};
}  // Anonymous namespace.

/// Adds the given segment to the path_builder.
/// Modifies the builder.
/// If 'should_check_is_toit_file' is true, also adds the '.toit' extension.
/// If 'should_check_is_toit_file' is true, checks that the result is a regular file.
/// If 'should_check_is_toit_file' is false, checks that the result is a directory.
static AddSegmentResult add_segment(PathBuilder* path_builder,
                                    const char* segment,
                                    Filesystem* fs,
                                    bool should_check_is_toit_file,
                                    const Source::Range& error_range,
                                    Diagnostics* diagnostics) {
  char* dir_path = path_builder->strdup();
  Defer free_dir_path { [&] { free(dir_path); } };

  // Checks that the casing of the found path is actually correct.
  // Assumes that the file was found.
  // On Linux this is usually not an issue, but it might happen with mounted filesystems that are
  // not case-sensitive.
  auto check_casing = [&](const char* path) {
    // With the LSP, the 'list_toit_directory_entries' might not provide the file we found.
    // Keep track of whether we found a case-sensitive, and case-insensitive match.
    bool found_sensitive_match = false;  // Whether we found a case-sensitive match.
    const char* insensitive_match = null;  // The case-insensitive match, if we found one.
    fs->list_toit_directory_entries(dir_path, [&] (const char* entry, bool is_dir) {
      bool entry_match_is_cs = true;
      for (int i = 0;; i++) {
        if (entry[i] == '\0' && segment[i] == '\0') {
          // Full match.
          if (entry_match_is_cs) {
            found_sensitive_match = true;
            return false;  // No need to continue.
          } else {
            insensitive_match = strdup(entry);
            return true;
          }
        }
        if (entry[i] == '_' && segment[i] == '-') {
          // Assume they match. This might not always be correct, but we are just
          // trying to provide good warnings.
          continue;
        }
        if (entry[i] != segment[i]) {
          if (tolower(entry[i]) == tolower(segment[i])) {
            if (insensitive_match != null) {
              // No need to continue with this entry. We already found a case-insensitive match.
              return true;
            }
            entry_match_is_cs = false;
          } else {
            return true;  // Try the next entry.
          }
        }
      }
    });
    if (!found_sensitive_match && insensitive_match != null) {
      diagnostics->report_warning(error_range,
                                  "Import segment '%s' does not match case of segment '%s' in the filename",
                                  segment,
                                  insensitive_match);
    }
    free(const_cast<char*>(insensitive_match));
  };

  auto check_path = [&]() {
    if (should_check_is_toit_file) {
      path_builder->add(".toit");
    }
    std::string path = path_builder->buffer();
    auto path_c_str = path.c_str();
    if (should_check_is_toit_file) {
      if (fs->is_regular_file(path_c_str)) {
        check_casing(path_c_str);
        return AddSegmentResult::OK;
      }
      if (fs->exists(path_c_str)) {
        return AddSegmentResult::NOT_A_REGULAR_FILE;
      }
    } else {
      if (fs->is_directory(path_c_str)) {
        check_casing(path_c_str);
        return AddSegmentResult::OK;
      }
      if (fs->exists(path_c_str)) {
        return AddSegmentResult::NOT_A_DIRECTORY;
      }
    }
    return AddSegmentResult::NOT_FOUND;
  };

  // We need to handle cases where the segment contains '-' or '_'.
  // So remember the length of the path before we add the segment.
  int path_length_before_segment = path_builder->length();

  // First add the segment verbatim. In most cases that will just work.
  path_builder->join(segment);
  auto result = check_path();
  if (result != AddSegmentResult::NOT_FOUND) return result;

  const char* old_style = IdentifierValidator::deprecated_underscore_identifier(segment, strlen(segment));
  Defer free_old_style { [&] {
    if (old_style != segment) free(const_cast<char*>(old_style));
  } };
  if (old_style == segment) {
    // Didn't contain any '-'.
    return AddSegmentResult::NOT_FOUND;
  }
  path_builder->reset_to(path_length_before_segment);
  path_builder->join(old_style);
  return check_path();
}

// Provides a better error message for failed imports.
static void _report_failed_import(ast::Import* import,
                                  const Package import_package,
                                  ast::Node* note_node,
                                  AddSegmentResult error_result,
                                  const char* failed_path,
                                  const char* alternative_path,
                                  bool found_alternative_directory,
                                  Filesystem* fs,
                                  Diagnostics* diagnostics) {
  auto segments = import->segments();
  // Build the error-segments. We are rebuilding the original import line.
  // Simply join all segments with "." and make sure the leading
  // dots are correct.
  std::string error_segments;
  if (import->is_relative()) {
    error_segments += '.';
    for (int i = 0; i < import->dot_outs(); i++) error_segments += '.';
  }
  for (int i = 0; i < segments.length(); i++) {
    if (i != 0) error_segments += '.';
    error_segments += segments[i]->data().c_str();
  }

  auto build_error_path = [&](const char* path) {
    return import_package.build_error_path(fs, path);
  };

  diagnostics->start_group();
  diagnostics->report_error(import, "Failed to import '%s'", error_segments.c_str());
  if (found_alternative_directory) {
    // We tried `foo.toit` and `foo/foo.toit`, and found `foo` but `foo/foo.toit`
    // was not found.
    // This is common enough that we can provide a better error message.
    auto note_path = build_error_path(alternative_path);
    if (error_result == AddSegmentResult::NOT_FOUND) {
      diagnostics->report_note(note_node,
                                "Folder '%s' exists, but is missing a '%s.toit' file",
                                note_path.c_str(),
                                segments.last()->data().c_str());
    } else {
      ASSERT(error_result == AddSegmentResult::NOT_A_REGULAR_FILE);
      diagnostics->report_note(note_node,
                                "Cannot read '%s.toit': not a regular file",
                                note_path.c_str(),
                                segments.last()->data().c_str());
    }
  } else if (failed_path != null && alternative_path != null) {
    // We tried `foo.toit` and `foo/foo.toit`, and found neither.
    auto note_path1 = build_error_path(failed_path);
    auto note_path2 = build_error_path(alternative_path);
    diagnostics->report_note(note_node,
                             "Missing library file. Tried '%s' and '%s%c%s.toit'",
                             note_path1.c_str(),
                             note_path2.c_str(),
                             fs->path_separator(),
                             segments.last()->data().c_str());
  } else if (alternative_path != null) {
    // Special case where we only tried `foo/foo.toit`. In fact, we tried
    // `src/foo.toit` as the first segment was used for the package name.
    auto note_path = build_error_path(alternative_path);
    diagnostics->report_note(note_node,
                             "Missing library file. Tried '%s'",
                             note_path.c_str());
  } else {
    auto note_path = build_error_path(failed_path);
    switch (error_result) {
      case AddSegmentResult::NOT_A_REGULAR_FILE:
        diagnostics->report_note(note_node, "Cannot read '%s': not a regular file", note_path.c_str());
        break;
      case AddSegmentResult::NOT_A_DIRECTORY:
        diagnostics->report_note(note_node, "Cannot enter '%s': not a folder", note_path.c_str());
        break;
      case AddSegmentResult::NOT_FOUND:
        diagnostics->report_note(note_node, "Cannot enter '%s': folder does not exist", note_path.c_str());
        break;
      default:
        UNREACHABLE();
    }
  }
  diagnostics->end_group();
}

/// Extracts the path for the [import] that is contained in [unit].
/// Returns null if the import couldn't be found or if there was an error.
/// Returns the corresponding source, otherwise.
Source* Pipeline::_load_import(ast::Unit* unit,
                               ast::Import* import,
                               const PackageLock& package_lock) {
  if (unit->source() == null) FATAL("unit without source");

  if (SourceManager::is_virtual_file(unit->absolute_path()) && import->is_relative()) {
    diagnostics()->report_error(import, "Relative import not possible from virtual file");
    // Virtual files don't have a location in the file system and thus can't have
    // relative imports.
    return null;
  }

  bool is_relative = import->is_relative();

  auto segments = import->segments();
  if (segments.is_empty()) {
    ASSERT(diagnostics()->encountered_error());
    return null;
  }

  auto unit_package = package_lock.package_for(unit->absolute_path(), filesystem());
  ASSERT(unit_package.is_ok());
  std::string unit_package_id = unit_package.id();

  const char* lsp_path = null;
  const char* lsp_segment = null;
  bool lsp_is_first_segment = false;

  std::string expected_import_package_id;
  PathBuilder import_path_builder(filesystem());
  int relative_segment_start = 0;
  bool dotted_out = false;
  Package import_package;

  Source* result = null;
  auto result_package = Package::invalid();

  if (is_relative) {
    // The file is relative to the unit_package.
    import_package = unit_package;
    // Relative paths must stay in the same package.
    expected_import_package_id = unit_package_id;
    import_path_builder.join(unit->absolute_path());
    import_path_builder.join("..");  // Drops the filename.
    for (int i = 0; i < import->dot_outs(); i++) {
      import_path_builder.join("..");
    }
    import_path_builder.canonicalize();
    if (import->dot_outs() > 0) {
      // We check if a file in this folder would still be part of this package.
      PathBuilder fake_path_builder = import_path_builder;
      fake_path_builder.join("fake.toit");
      auto dotted_package = package_lock.package_for(fake_path_builder.buffer(), filesystem());
      if (!dotted_package.is_ok() || dotted_package.id() != expected_import_package_id) {
        dotted_out = true;
        // Note that we don't even allow this if the user comes back into the package.
        // For example, say we are in package `bar` with a path ending in "bar".
        // Then `import ..bar` would get back to the same package. However, that's very
        // brittle and packages shouldn't know where they are located.
        diagnostics()->report_error(import, "Import is dotting out of its own package: '%s'", import_path_builder.c_str());
      }
    }
  } else {
    auto module_segment = segments[0];
    auto prefix = std::string(module_segment->data().c_str());
    if (module_segment->is_LspSelection()) {
      lsp_path = "",
      lsp_segment = module_segment->data().c_str();
      lsp_is_first_segment = true;
    }
    import_package = package_lock.resolve_prefix(unit_package, prefix);
    auto error_range = module_segment->selection_range();
    switch (import_package.error_state()) {
      case Package::STATE_OK:
        // All good.
        break;

      case Package::STATE_INVALID:
        if (package_lock.has_errors()) {
          diagnostics()->report_error(error_range,
                                      "Package for prefix '%s' not found, but lock file has errors",
                                      prefix.c_str());
        } else {
          diagnostics()->report_error(error_range,
                                      "Package for prefix '%s' not found",
                                      prefix.c_str());
        }
        goto done;

      case Package::STATE_ERROR:
        diagnostics()->report_error(error_range,
                                    "Package for prefix '%s' not found due to error in lock file",
                                    prefix.c_str());
        goto done;

      case Package::STATE_NOT_FOUND:
        diagnostics()->report_error(error_range,
                                    "Package '%s' for prefix '%s' not found",
                                    import_package.id().c_str(),
                                    prefix.c_str());
        goto done;
    }
    expected_import_package_id = import_package.id();
    import_path_builder.join(import_package.absolute_path());
    relative_segment_start = import_package.is_sdk_prefix() ? 0 : 1;
    ASSERT(import_path_builder[import_path_builder.length() - 1] != '/');
  }

  if (relative_segment_start == segments.length()) {
    // Something like `import foo` where `foo` is the name of a package.
    // We only allow `foo.toit` (inside the package's `src` directory), but
    // not `foo/foo.toit`.
    // If we know the name of the package, then use that to find the library. Otherwise,
    // use the last segment of the import. The latter is deprecated.
    int length_before_segment = import_path_builder.length();
    auto name = import_package.name();
    const char* next_segment;
    if (name == Package::NO_NAME) {
      next_segment = segments[segments.length() - 1]->data().c_str();
    } else {
      next_segment = IdentifierValidator::canonicalize(name.c_str(), name.size());
      if (next_segment != name.c_str()) Zone::current()->own_malloc(next_segment);
    }
    auto result = add_segment(&import_path_builder,
                              next_segment,
                              filesystem(),
                              true,  // Must be a toit file.
                              segments[segments.length() - 1]->selection_range(),
                              diagnostics());
    if (result != AddSegmentResult::OK) {
      // To make it easier to share the error reporting with the code below
      // we have to remove the segment again.
      import_path_builder.reset_to(length_before_segment);
      _report_failed_import(import,
                            import_package,
                            segments[segments.length() - 1],
                            result,
                            null,  // No default path.
                            import_path_builder.c_str(),  // We only tried the alternative path.
                            true, // Did find the alternative directory, since we found a package and its 'src' directory.
                            filesystem(),
                            diagnostics());
      goto done;
    }
  }
  for (int i = relative_segment_start; i < segments.length(); i++) {
    auto segment_id = segments[i];
    auto segment = segment_id->data();
    if (segment_id->is_LspSelection()) {
      lsp_path = Zone::current()->strdup(import_path_builder.c_str());
      lsp_segment = segment.c_str();
    }
    bool is_last_segment = i == segments.length() - 1;
    int length_before_new_segment = import_path_builder.length();
    auto result = add_segment(&import_path_builder,
                              segment.c_str(),
                              filesystem(),
                              is_last_segment, // Check whether it's a toit file for the last segment.
                              segment_id->selection_range(),
                              diagnostics());
    if (result != AddSegmentResult::OK) {
      if (!is_last_segment || result != AddSegmentResult::NOT_FOUND) {
        _report_failed_import(import,
                              import_package,
                              segment_id,
                              result,
                              import_path_builder.c_str(),
                              null,  // No alternative path.
                              false, // Didn't find the alternative directory.
                              filesystem(),
                              diagnostics());
        // Don't return just yet, but give the lsp handler an opportunity to run.
        goto done;
      } else {
        // We didn't find the toit file.
        // Keep the toit file path for error reporting.
        const char* error_path = Zone::current()->strdup(import_path_builder.c_str());

        // Give it another try, this time duplicating the last segment.
        // For example, for `import foo` we search for `foo.toit` and `foo/foo.toit`.
        import_path_builder.reset_to(length_before_new_segment);
        result = add_segment(&import_path_builder,
                             segment.c_str(),
                             filesystem(),
                             false,  // Now it must be a directory.
                             segment_id->selection_range(),
                             diagnostics());
        bool found_alternative_directory = result == AddSegmentResult::OK;
        int length_after_folder = import_path_builder.length();

        if (result == AddSegmentResult::OK) {

          // We found a directory, so we duplicate the last segment.
          result = add_segment(&import_path_builder,
                               segment.c_str(),
                               filesystem(),
                               true,  // Now it must be a toit file.
                               segment_id->selection_range(),
                               diagnostics());
        }
        if (result != AddSegmentResult::OK) {
          import_path_builder.reset_to(length_after_folder);
          _report_failed_import(import,
                                import_package,
                                segment_id,
                                result,
                                error_path,
                                import_path_builder.c_str(),
                                found_alternative_directory,
                                filesystem(),
                                diagnostics());
          // Don't return just yet, but give the lsp handler an opportunity to run.
          goto done;
        }
      }
    }
  }
  {
    std::string import_path = import_path_builder.buffer();
    result_package = package_lock.package_for(import_path, filesystem());
    auto load_result = source_manager()->load_file(import_path, result_package);
    if (load_result.status == SourceManager::LoadResult::OK) {
      result = load_result.source;
    } else {
      load_result.report_error(import->selection_range(), diagnostics());
      // Don't return just yet, but give the lsp handler an opportunity to run.
      goto done;
    }
  }

  done:


  if (lsp_path != null) {
    lsp()->selection_handler()->import_path(lsp_path,
                                            lsp_segment,
                                            lsp_is_first_segment,
                                            result == null ? null : result->absolute_path(),
                                            unit_package,
                                            package_lock,
                                            filesystem());
  }

  if (result == null) {
    return null;
  }

  ASSERT(result_package.is_ok());
  if (result_package.id() != expected_import_package_id) {
    if (!dotted_out) {  // If we dotted out, then we already reported an error.
      // We ended up in a nested package.
      // In theory we could allow this, but it feels brittle.
      diagnostics()->report_error(import, "Import traverses package boundary: '%s'", import_path_builder.c_str());
    }
  }

  return result;
}

Source* Pipeline::_load_file(const char* path, const PackageLock& package_lock) {
  PathBuilder builder(filesystem());
  if (filesystem()->is_absolute(path)) {
    builder.join(path);
  } else {
    builder.join(filesystem()->relative_anchor(path));
    builder.join(path);
  }
  builder.canonicalize();
  auto package = package_lock.package_for(builder.buffer(), filesystem());
  auto load_result = source_manager()->load_file(builder.buffer(), package);
  if (load_result.status == SourceManager::LoadResult::OK) {
    return load_result.source;
  }

  load_result.report_error(diagnostics());
  exit(1);
}

std::vector<ast::Unit*> Pipeline::_parse_units(List<const char*> source_paths,
                                               const PackageLock& package_lock) {
  const char* sdk_lib_dir = source_manager()->library_root();

  std::vector<ast::Unit*> units;

  UnorderedMap<Source*, ast::Unit*> parsed_units;

  std::vector<std::string> canonicalized_source_paths;

  // Add the entry file first.
  // We are only allowed to add one source file here (even if there are
  //   multiple source_paths entries), so that the core library can
  //   be the second unit.
  // If there is more than one source_path, they are added after the core
  //   library.
  ASSERT(!source_paths.is_empty());
  auto entry_path = source_paths[0];
  auto entry_source = _load_file(entry_path, package_lock);
  auto entry_unit = _parse_source(entry_source);
  parsed_units[entry_source] = entry_unit;
  ASSERT(units.size() == ENTRY_UNIT_INDEX);
  units.push_back(entry_unit);

  // Add the core library which is implicitly imported.
  {
    PathBuilder builder(filesystem());
    builder.join(sdk_lib_dir);
    builder.join("core", "core.toit");
    auto source = _load_file(builder.c_str(), package_lock);
    // If the entry is the same as the core lib we will parse the core library
    // twice. That shouldn't be a problem.
    auto unit = _parse_source(source);
    parsed_units[unit->source()] = unit;
    ASSERT(units.size() == CORE_UNIT_INDEX);
    units.push_back(unit);
  }

  // All source paths except for the entry-path come after the core unit.
  for (int i = 1; i < source_paths.length(); i++) {
    auto path = source_paths[i];
    auto source = _load_file(path, package_lock);
    if (parsed_units.lookup(source) != null) {
      // The same filename was given multiple times.
      continue;
    }
    auto unit = _parse_source(source);
    parsed_units[source] = unit;
    units.push_back(unit);
  }

  // Transitively parse the source_files.
  // Note that we modify the vector inside the loop, growing it.
  for (size_t i = 0; i < units.size(); i++) {
    auto unit = units[i];
    auto imports = unit->imports();
    for (auto import : imports) {
      if (import->unit() != null) continue;
      auto import_source = _load_import(unit, import, package_lock);

      if (import_source == null) {
        ASSERT(diagnostics()->encountered_error());
        bool is_error_unit = true;
        auto error_unit = zone_new<ast::Unit>(is_error_unit);
        import->set_unit(error_unit);
        units.push_back(error_unit);
        continue;
      }

      auto parsed_unit = parsed_units.lookup(import_source);
      if (parsed_unit != null) {
        // Already parsed.
        import->set_unit(parsed_unit);
        continue;
      }

      auto import_unit = _parse_source(import_source);
      import->set_unit(import_unit);
      units.push_back(import_unit);
      parsed_units[import_source] = import_unit;
    }
  }

  return units;
}

static void assign_field_indexes(List<ir::Class*> classes) {
  ASSERT(_sorted_by_inheritance(classes));
  // We rely on the fact that the classes are sorted by inheritance.
  for (auto klass : classes) {
    int super_count = klass->has_super() ? klass->super()->total_field_count() : 0;
    klass->set_total_field_count(super_count + klass->fields().length());

    int index = super_count;
    for (auto field : klass->fields()) {
      field->set_resolved_index(index++);
    }
  }
}

static void assign_global_ids(List<ir::Global*> globals) {
  for (int i = 0; i < globals.length(); i++) {
    globals[i]->set_global_id(i);
  }
}

static bool check_sdk(const std::string& constraint, Diagnostics* diagnostics) {
  semver_t constraint_semver = {};
  Defer free_constraint { [&] { semver_free(&constraint_semver); } };
  ASSERT(constraint[0] == '^');
  int status = semver_parse(&constraint.c_str()[1], &constraint_semver);
  // We checked the version already during parsing of the lock file. So we know
  // the parsing must work.
  ASSERT(status == 0);

  semver_t compiler_semver = {};
  Defer free_version { [&] { semver_free(&compiler_semver); } };
  const char* compiler_version = vm_git_version();
  ASSERT(compiler_version[0] == 'v');
  status = semver_parse(&compiler_version[1], &compiler_semver);
  ASSERT(status == 0);

  if (semver_lt(compiler_semver, constraint_semver)) {
    diagnostics->report_error("The SDK constraint defined in the package.lock file is not satisfied: %s < %s",
                              compiler_version,
                              constraint.c_str());
    return false;
  };
  return true;
}

static void drop_abstract_methods(ir::Program* ir_program) {
  for (auto klass : ir_program->classes()) {
    switch (klass->kind()) {
      case ir::Class::Kind::CLASS:
      case ir::Class::Kind::MIXIN:
      case ir::Class::Kind::MONITOR:
        break;
      case ir::Class::Kind::INTERFACE:
        continue;
    }
    bool has_abstract_methods = false;
    for (auto method : klass->methods()) {
      if (method->is_abstract()) {
        has_abstract_methods = true;
        break;
      }
    }
    if (!has_abstract_methods) continue;
    ListBuilder<ir::MethodInstance*> remaining_methods;
    for (auto method : klass->methods()) {
      if (method->is_abstract()) continue;
      remaining_methods.add(method);
    }
    klass->replace_methods(remaining_methods.build());
  }
}

// Checks architectural bytecode-format limits that are independent of
// backend code generation and should be reported during analysis as well as
// compilation:
// - Method, constructor, block, and lambda arity (including implicit
//   parameters and lambda-captured variables).
// - Simultaneously-in-scope local blocks (and nested try/finally unwind
//   frames), which are stack-bound in the VM and cannot be spilled.
class MethodLimitChecker : public ir::TraversingVisitor {
 public:
  explicit MethodLimitChecker(Diagnostics* diagnostics)
      : diagnostics_(diagnostics) {}

  void visit_Method(ir::Method* node) {
    int max_arity = toit::Method::max_arity();
    int arity = node->resolution_shape().max_arity();
    if (arity > max_arity) {
      report_error(node->range(),
                   "Too many parameters: %d, including implicit ones (maximum %d)",
                   arity, max_arity);
    }
    if (!node->has_body()) return;

    int old_blocks = current_blocks_;
    int old_max_blocks = max_blocks_;
    int old_try_slots = current_try_slots_;
    int old_max_slots = max_slots_;
    current_blocks_ = 0;
    max_blocks_ = 0;
    current_try_slots_ = 0;
    max_slots_ = 0;

    node->body()->accept(this);
    check_stack_limits(node->range());

    current_blocks_ = old_blocks;
    max_blocks_ = old_max_blocks;
    current_try_slots_ = old_try_slots;
    max_slots_ = old_max_slots;
  }

  void visit_Code(ir::Code* node) {
    int max_arity = toit::Method::max_arity();
    int arity = node->is_block()
        ? node->parameters().length() + 1  // Implicit block argument.
        : node->parameters().length() + node->captured_count();
    if (arity > max_arity) {
      bool has_captured = !node->is_block() && node->captured_count() > 0;
      report_error(node->range(),
                   has_captured
                       ? "Too many parameters and captured variables: %d (maximum %d)"
                       : "Too many parameters: %d, including implicit ones (maximum %d)",
                   arity, max_arity);
    }

    int old_blocks = current_blocks_;
    int old_max_blocks = max_blocks_;
    int old_try_slots = current_try_slots_;
    int old_max_slots = max_slots_;
    current_blocks_ = 0;
    max_blocks_ = 0;
    current_try_slots_ = 0;
    max_slots_ = 0;

    node->body()->accept(this);
    check_stack_limits(node->range());

    current_blocks_ = old_blocks;
    max_blocks_ = old_max_blocks;
    current_try_slots_ = old_try_slots;
    max_slots_ = old_max_slots;
  }

  void visit_Sequence(ir::Sequence* node) {
    int old_blocks = current_blocks_;
    TraversingVisitor::visit_Sequence(node);
    current_blocks_ = old_blocks;
  }

  void visit_AssignmentDefine(ir::AssignmentDefine* node) {
    node->right()->accept(this);
    if (node->local()->is_block()) {
      current_blocks_++;
      max_blocks_ = std::max(max_blocks_, current_blocks_);
      max_slots_ = std::max(max_slots_, current_blocks_ + current_try_slots_);
    }
  }

  void visit_TryFinally(ir::TryFinally* node) {
    // The try body is a nested block (ir::Code) with its own stack frame.
    node->body()->accept(this);
    // While the finally handler runs, 4 slots remain on the enclosing stack
    // frame (1 for the try block and 3 for the unwind frame).
    current_try_slots_ += 4;
    max_slots_ = std::max(max_slots_, current_blocks_ + current_try_slots_);
    node->handler()->accept(this);
    current_try_slots_ -= 4;
  }

 private:
  Diagnostics* diagnostics_;
  int current_blocks_ = 0;
  int max_blocks_ = 0;
  int current_try_slots_ = 0;
  int max_slots_ = 0;

  void check_stack_limits(Source::Range range) {
    int max_height = toit::Method::max_encodable_height();
    if (max_blocks_ > max_height) {
      report_error(range,
                   "Too many local blocks: %d (maximum %d)",
                   max_blocks_, max_height);
    } else if (max_slots_ > max_height) {
      report_error(range,
                   "Too many local blocks and nested finally blocks: "
                   "needs at least %d stack slots (maximum %d)",
                   max_slots_, max_height);
    }
  }

  void report_error(Source::Range range, const char* format, ...) {
    va_list arguments;
    va_start(arguments, format);
    if (range.is_valid()) {
      diagnostics_->report_error(range, format, arguments);
    } else {
      diagnostics_->report_error(format, arguments);
    }
    va_end(arguments);
  }
};

static void check_method_limits(ir::Program* ir_program, Diagnostics* diagnostics) {
  MethodLimitChecker checker(diagnostics);
  ir_program->accept(&checker);
}

toit::Program* construct_program(ir::Program* ir_program,
                                 SourceMapper* source_mapper,
                                 TypeOracle* oracle,
                                 TypeDatabase* propagated_types,
                                 bool run_optimizations,
                                 MethodSelectorOffsets* method_selector_offsets) {
  source_mapper->register_selectors(ir_program->classes());

  drop_abstract_methods(ir_program);
  add_lambda_boxes(ir_program);
  add_monitor_locks(ir_program);
  add_stub_methods_and_switch_to_plain_shapes(ir_program);
  add_interface_stub_methods(ir_program);

  apply_mixins(ir_program);

  ASSERT(_sorted_by_inheritance(ir_program->classes()));

  if (run_optimizations) optimize(ir_program, oracle);
  tree_shake(ir_program);

  // It is important that we seed and finalize the oracle in the same
  // state, so the IR nodes used to produce the somewhat unoptimized
  // program that we propagate types through can be matched up to the
  // corresponding IR nodes for the fully optimized version.
  if (propagated_types) {
    oracle->finalize(ir_program, propagated_types);
    optimize(ir_program, oracle);
    tree_shake(ir_program);
  } else {
    oracle->seed(ir_program);
  }

  // We assign the field ids very late in case we can inline field-accesses.
  assign_field_indexes(ir_program->classes());
  // Similarly, assign the global ids at the end, in case they can be tree
  // shaken or inlined.
  assign_global_ids(ir_program->globals());

  Backend backend(source_mapper->manager(), source_mapper);
  auto program = backend.emit(ir_program, method_selector_offsets);
  return program;
}

// Sorts all classes.
// Changes the given 'classes' list so that:
// - top is the first class.
// - all other classes follow top in a depth-first order.
//   A super class is always directly preceded by its first sub (if there is any).
//   Any sibling of a sub follows after the first sub's children (and their children...).
// - After all classes, are all mixins.
// - Mixins are order in such a way that all dependencies are before their "subs". In
//   the case of mixins a dependency is either the super, or another mixin that is
//   referenced in a `with` clause. Here these are available as `m->mixins()`.
// - Finally, we have all interfaces.
//   These are, again, in depth-first order.
static void sort_classes(List<ir::Class*> classes) {
  ir::Class* top = null;
  ir::Class* top_mixin = null;
  ir::Class* top_interface = null;
  UnorderedMap<ir::Class*, std::vector<ir::Class*>> subs;

  for (auto klass : classes) {
    if (klass->super() != null) {
      subs[klass->super()].push_back(klass);
      if (klass->is_mixin() && !klass->mixins().is_empty()) {
        for (auto mixin : klass->mixins()) {
          subs[mixin].push_back(klass);
        }
      }
      continue;
    }
    switch (klass->kind()) {
      case ir::Class::Kind::CLASS:
      case ir::Class::Kind::MONITOR:
        top = klass;
        break;
      case ir::Class::Kind::MIXIN:
        top_mixin = klass;
        break;
      case ir::Class::Kind::INTERFACE:
        top_interface = klass;
        break;
    }
  }
  ASSERT(top != null);
  ASSERT(top_mixin != null);
  ASSERT(top_interface != null);

  Set<ir::Class*> done;

  auto are_all_mixin_parents_done = [&](ir::Class* klass) -> bool {
    if (!klass->is_mixin()) return true;
    if (klass->has_super() && !done.contains(klass->super())) return false;
    for (auto mixin : klass->mixins()) {
      if (!done.contains(mixin)) return false;
    }
    return true;
  };

  auto dfs_traverse = [&](ir::Class* klass) -> void {
    std::vector<ir::Class*> queue;
    queue.push_back(klass);
    while (!queue.empty()) {
      ir::Class* current = queue.back();
      queue.pop_back();
      if (done.contains(current)) {
        ASSERT(current->is_mixin());
        continue;
      }
      if (!are_all_mixin_parents_done(current)) {
        continue;
      }
      done.insert(current);
      auto probe = subs.find(current);
      if (probe != subs.end()) {
        queue.insert(queue.end(), probe->second.begin(), probe->second.end());
      }
    }
  };

  dfs_traverse(top);
  dfs_traverse(top_mixin);
  dfs_traverse(top_interface);

  ASSERT(done.size() == classes.length());
  int index = 0;
  for (auto klass : done) {
    classes[index++] = klass;
  }
}

Pipeline::Result Pipeline::run(List<const char*> source_paths, bool propagate) {
  PipelineStatistics statistics(configuration_.verbosity);
  statistics.switch_phase(PipelineStatistics::SETUP);

  // TODO(florian): this is hackish. We want to analyze asserts also in release mode,
  // but then remove the code when we generate code.
  // For now just enable asserts when we are analyzing.
  if (configuration_.is_for_analysis) {
    Flags::enable_asserts = true;
  }

#ifdef TOIT_OPTIMIZATION_OVERRIDE
  configuration_.optimization_level = TOIT_OPTIMIZATION_OVERRIDE;
#endif
#if defined(TOIT_ASSERT_OVERRIDE) && TOIT_ASSERT_OVERRIDE == 0
  Flags::enable_asserts = false;
#elif TOIT_ASSERT_OVERRIDE != 0
  Flags::enable_asserts = true;
#endif

  setup_lsp_selection_handler();

  auto fs = configuration_.filesystem;
  fs->initialize(diagnostics());
  source_paths = adjust_source_paths(source_paths);
  auto package_lock = load_package_lock(source_paths);

  if (package_lock.sdk_constraint() != "") {
    bool succeeded = check_sdk(package_lock.sdk_constraint(), diagnostics());
    if (!succeeded && !configuration_.force && configuration_.lsp == null) {
      diagnostics()->report_error("Compilation failed");
      exit(1);
    }
  }

  statistics.switch_phase(PipelineStatistics::PARSING);
  auto units = _parse_units(source_paths, package_lock);
  int source_count = 0;
  int source_bytes = 0;
  for (auto unit : units) {
    if (unit->source() == null) continue;
    source_count++;
    source_bytes += unit->source()->size();
  }
  statistics.set(PipelineStatistics::SOURCE_FILES, source_count);
  statistics.set(PipelineStatistics::SOURCE_BYTES, source_bytes);
  statistics.set(PipelineStatistics::TOKENS, token_count_);

  if (configuration_.dep_file != null) {
    statistics.switch_phase(PipelineStatistics::DEPENDENCIES);
    ASSERT(configuration_.dep_format != Compiler::DepFormat::none);
    PlainDepWriter plain_writer;
    NinjaDepWriter ninja_writer;
    ListDepWriter list_writer;
    DepWriter* chosen_writer = null;
    switch (configuration_.dep_format) {
      case Compiler::DepFormat::plain:
        chosen_writer = &plain_writer;
        break;
      case Compiler::DepFormat::ninja:
        chosen_writer = &ninja_writer;
        break;
      case Compiler::DepFormat::list:
        chosen_writer = &list_writer;
        break;
      case Compiler::DepFormat::none:
        UNREACHABLE();
    }
    chosen_writer->write_deps_to_file_if_different(configuration_.dep_file,
                                                   configuration_.out_path,
                                                   units,
                                                   CORE_UNIT_INDEX);
    if (configuration_.is_for_dependencies) {
      statistics.finish();
      statistics.print();
      return Result::invalid();
    }
  }

  if (configuration_.parse_only) {
    statistics.finish();
    statistics.print();
    return Result::invalid();
  }

  // Give subclasses a chance to handle parse-only requests (e.g. selection ranges).
  parsed_units(units);

  statistics.switch_phase(PipelineStatistics::RESOLUTION);
  ir::Program* ir_program = resolve(units, ENTRY_UNIT_INDEX, CORE_UNIT_INDEX);
  sort_classes(ir_program->classes());
  check_method_limits(ir_program, diagnostics());

  bool encountered_error_before_type_checks = diagnostics()->encountered_error();

  if (Flags::print_ir_tree) ir_program->print(true);

  statistics.switch_phase(PipelineStatistics::TYPE_CHECKS);
  check_types_and_deprecations(ir_program);
  post_type_check();
  check_definite_assignments_returns(ir_program, diagnostics());

  // The code for the ULP can only be compiled if the program is correct.
  if (!diagnostics()->encountered_error()) {
    compile_ulp(ir_program, source_manager(), diagnostics());
  }

  bool encountered_error = diagnostics()->encountered_error();
  if (configuration_.werror && diagnostics()->encountered_warning()) {
    encountered_error = true;
  }

  if (configuration_.is_for_analysis) {
    if (encountered_error) exit(1);
    int instantiated_class_count = 0;
    int method_count = ir_program->methods().length();
    for (auto klass : ir_program->classes()) {
      if (klass->is_instantiated()) instantiated_class_count++;
      method_count += klass->methods().length();
    }
    statistics.set(PipelineStatistics::CLASSES, ir_program->classes().length());
    statistics.set(PipelineStatistics::INSTANTIATED_CLASSES, instantiated_class_count);
    statistics.set(PipelineStatistics::METHODS, method_count);
    statistics.set(PipelineStatistics::GLOBALS, ir_program->globals().length());
    statistics.finish();
    statistics.print();
    return Result::invalid();
  }

  // If we already encountered errors before the type-check we won't be able
  // to compile the program.
  if (encountered_error_before_type_checks) {
    diagnostics()->report_error("Compilation failed");
    exit(1);
  }
  // If we encountered errors abort unless the `--force` flag is on.
  if (!configuration_.force && encountered_error) {
    diagnostics()->report_error("Compilation failed");
    exit(1);
  }

  // Only optimize the program, if we didn't encounter any errors.
  // If there was an error, we might not be able to trust the type annotations.
  bool run_optimizations = !diagnostics()->encountered_error() &&
      configuration_.optimization_level >= 1;

  SourceMapper unoptimized_source_mapper(source_manager());
  auto source_mapper = &unoptimized_source_mapper;
  TypeOracle oracle(source_mapper);
  MethodSelectorOffsets method_selector_offsets;
  statistics.switch_phase(PipelineStatistics::CODE_GENERATION);
  auto program = construct_program(ir_program,
                                   source_mapper,
                                   &oracle,
                                   null,
                                   run_optimizations,
                                   &method_selector_offsets);

  SourceMapper optimized_source_mapper(source_manager());
  if (run_optimizations && configuration_.optimization_level >= 2) {
    statistics.switch_phase(PipelineStatistics::OPTIMIZATION);
    bool quiet = true;
    ir_program = resolve(units, ENTRY_UNIT_INDEX, CORE_UNIT_INDEX, quiet);
    sort_classes(ir_program->classes());
    // We check the types again, because the compiler computes types as
    // a side-effect of this and the types are necessary for the
    // optimizations. This feels a little bit unfortunate, but it is
    // important that the second compilation pass where we use propagated
    // types is based on the same IR nodes, so we need the optimizations
    // to behave the same way for the output to be correct.
    check_types_and_deprecations(ir_program, quiet);
    compile_ulp(ir_program, source_manager(), diagnostics());
    ASSERT(!diagnostics()->encountered_error());
    TypeDatabase* types = TypeDatabase::compute(program, &method_selector_offsets);
    source_mapper = &optimized_source_mapper;
    method_selector_offsets.clear();
    program = construct_program(ir_program,
                                source_mapper,
                                &oracle,
                                types,
                                true,
                                &method_selector_offsets);
    delete types;
  }

  if (propagate) {
    statistics.switch_phase(PipelineStatistics::TYPE_PROPAGATION);
    TypeDatabase* types = TypeDatabase::compute(program, &method_selector_offsets);
    auto json = types->as_json();
    printf("%s", json.c_str());
    delete types;
  }

  int method_count = ir_program->methods().length();
  for (auto klass : ir_program->classes()) {
    method_count += klass->methods().length();
  }
  statistics.set(PipelineStatistics::CLASSES, ir_program->classes().length());
  statistics.set(PipelineStatistics::INSTANTIATED_CLASSES, program->class_bits.length());
  statistics.set(PipelineStatistics::METHODS, method_count);
  statistics.set(PipelineStatistics::GLOBALS, program->global_variables.length());
  statistics.set(PipelineStatistics::BYTECODE_BYTES, program->bytecodes.length());
  statistics.set(PipelineStatistics::LITERALS, program->literals.length());
  statistics.set(PipelineStatistics::PROGRAM_OBJECT_BYTES, program->object_size());
  statistics.set(PipelineStatistics::DISPATCH_TABLE_ENTRIES, program->dispatch_table.length());
  statistics.set(PipelineStatistics::UNUSED_DISPATCH_TABLE_ENTRIES,
                 program->number_of_unused_dispatch_table_entries());

  int source_map_size;
  uint8* source_map_data;
  int snapshot_size;
  uint8* snapshot;
  statistics.switch_phase(PipelineStatistics::SNAPSHOT_GENERATION);
  SnapshotGenerator generator(program);
  generator.generate(program);
  source_map_data = source_mapper->cook(&source_map_size);
  snapshot = generator.take_buffer(&snapshot_size);
  statistics.set(PipelineStatistics::SNAPSHOT_BYTES, snapshot_size);
  statistics.set(PipelineStatistics::SOURCE_MAP_BYTES, source_map_size);
  statistics.finish();
  return {
    .snapshot = snapshot,
    .snapshot_size = snapshot_size,
    .source_map_data = source_map_data,
    .source_map_size = source_map_size,
    .statistics = statistics,
  };
}

} // namespace toit::compiler
} // namespace toit
