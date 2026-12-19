// Copyright (C) 2021 Toitware ApS.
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

#include <errno.h>
#include <libgen.h>

#include "../top.h"
#include "../flags.h"
#include "../main_utf_8_helper.h"
#include "bytecode_format.h"
#include "compiler.h"
#include "executable.h"
#include "../os.h"
#include "../utils.h"

#ifdef TOIT_POSIX
#include <sys/wait.h>
#include <unistd.h>
#endif

namespace toit {
namespace compiler {

static void print_usage(int exit_code) {
  // We don't expose the `--lsp` flag in the help. It's internal and not
  // relevant for users.
  printf("Usage:\n");
  printf("toit\n");
  printf("  [-h] [--help]                            // This help message.\n");
  printf("  [--version]                              // Prints version information.\n");
  printf("  [-O<level>]                              // Set optimization level (default = 1).\n");
  printf("  [-X<flag>]*                              // Provide a compiler flag.\n");
  printf("  [--dependency-file <file>]               // Write a dependency file ('-' for stdout).\n");
  printf("  [--dependency-format {plain|ninja}]      // The format of the dependency file.\n");
  printf("  [--project-root <path>]                  // Path to the project root. Any package.lock file must be in that folder.\n");
  printf("  [--force]                                // Finish compilation even with errors (if possible).\n");
  printf("  [-Werror]                                // Treat warnings like errors.\n");
  printf("  [--show-package-warnings]                // Show warnings from packages.\n");
  printf("  [--os <system>]                          // Cross-compilation system target.\n");
  printf("  [--arch <architecture>]                  // Cross-compilation architecture target.\n");
  printf("  [--untrusted]                            // Compile for an untrusted (sandboxed) container:\n");
  printf("                                            //   checked opcodes only, with a certificate; the\n");
  printf("                                            //   sandbox verifier checks the result (an error if\n");
  printf("                                            //   it rejects it). Needs -O1 (the default) or -O2.\n");
  printf("  [--strip]                                // Strip the output of debug information.\n");
  printf("  [--verbose]                              // Print compiler phase timings.\n");
  printf("  [--verbosity-level {debug|info|verbose|quiet|silent}]\n");
  printf("                                            // Set compiler statistics verbosity.\n");
  printf("  { -o <executable> <toitfile|snapshot> |  // Write executable.\n");
  printf("    -w <snapshot> <toitfile|snapshot> |    // Write snapshot file.\n");
  printf("    --analyze <toitfiles>...               // Analyze Toit files.\n");
  printf("    --dependencies <toitfiles>...          // List dependencies.\n");
  printf("  }\n");
  exit(exit_code);
}

// Whether the compiler generates bytecode format 2 (see bytecode_format.h:
// -Xbytecode_format, TOIT_BYTECODE_FORMAT, or the build's default).
static bool generates_format2() {
  return compiler::requested_bytecode_format() == 2;
}

// A method of the source map (src/compiler/source_mapper.cc,
// SourceMapper::visit_method_info) and the source position of one of its
// bytecodes.
struct SourceMapMethod {
  std::string name;
  std::string holder;
  std::string path;   // As diagnostics print it.
  int line = 0;       // 1-based.
  int column = 0;
};

// Finds the method whose code contains the absolute bytecode index [bci]
// (method ids are the absolute bci of the method's header) in the source map
// [data], and the position of the call at [offset] (from the method's body)
// if one is recorded there. Returns false if the source map is malformed or
// has no such method.
static bool source_map_lookup(const uint8* data, int size, int bci, int offset, SourceMapMethod* result) {
  int pos = 0;
  bool ok = true;
  auto read_int = [&]() -> int {
    int value = 0;
    int shift = 0;
    while (true) {
      if (pos >= size || shift > 28) { ok = false; return 0; }
      uint8 byte = data[pos++];
      value |= (byte & 0x7f) << shift;
      if (byte < 128) return value;
      shift += 7;
    }
  };
  auto read_u32 = [&]() -> int {
    if (pos + 4 > size) { ok = false; return 0; }
    int value = data[pos] | (data[pos + 1] << 8) | (data[pos + 2] << 16) | (data[pos + 3] << 24);
    pos += 4;
    return value;
  };
  // The string table (tag 70177018), then the methods (tag 70177019).
  if (read_u32() != 70177018) return false;
  read_u32();  // Segment size.
  std::vector<std::string> strings;
  int count = read_int();
  for (int i = 0; ok && i < count; i++) {
    int length = read_int();
    if (!ok || length < 0 || pos + length > size) return false;
    strings.push_back(std::string(reinterpret_cast<const char*>(&data[pos]), length));
    pos += length;
  }
  if (!ok || read_u32() != 70177019) return false;
  read_u32();  // Segment size.
  auto string_at = [&](int index) -> std::string {
    if (index < 0 || index >= static_cast<int>(strings.size())) { ok = false; return ""; }
    return strings[index];
  };
  int best_id = -1;
  count = read_int();
  for (int i = 0; ok && i < count; i++) {
    int id = read_int();
    read_int();  // Bytecode size.
    if (pos + 2 > size) return false;
    pos++;  // The method type.
    if (data[pos++] != 0) read_int();  // The outer method or class.
    SourceMapMethod method;
    method.name = string_at(read_int());
    method.holder = string_at(read_int());
    string_at(read_int());  // The absolute path.
    method.path = string_at(read_int());
    method.line = read_int();
    method.column = read_int();
    bool better = id <= bci && id > best_id;
    int positions = read_int();
    for (int j = 0; ok && j < positions; j++) {
      int position_bci = read_int();
      int line = read_int();
      int column = read_int();
      if (better && position_bci == offset) {
        method.line = line;
        method.column = column;
      }
    }
    int as_names = read_int();
    for (int j = 0; ok && j < as_names; j++) {
      read_int();
      read_int();
    }
    if (ok && better) {
      best_id = id;
      *result = method;
    }
  }
  return ok && best_id >= 0;
}

// Prints the source of a verifier rejection: [report] is what toit.run
// --certify printed, whose "rejected: method M at bci B (+O): <reason>" line
// names the absolute bci B of the rejected instruction and its offset O
// from the method's body.
static void report_rejection(const std::string& report, const SnapshotBundle& compiled, bool from_snapshot) {
  const char* marker = "rejected: method ";
  size_t start = report.find(marker);
  long method = -1, bci = -1, offset = -1;
  const char* reason = "";
  std::string line;
  if (start != std::string::npos) {
    size_t end = report.find('\n', start);
    line = report.substr(start, end == std::string::npos ? std::string::npos : end - start);
    if (sscanf(line.c_str(), "rejected: method %ld at bci %ld (+%ld)", &method, &bci, &offset) != 3) bci = -1;
    size_t colon = line.find("): ");
    if (colon != std::string::npos) reason = line.c_str() + colon + 3;
  }
  const uint8* source_map = null;
  int source_map_size = 0;
  SourceMapMethod found;
  if (bci >= 0 &&
      compiled.source_map(&source_map, &source_map_size) &&
      source_map_lookup(source_map, source_map_size,
                        static_cast<int>(bci - offset), static_cast<int>(offset), &found)) {
    std::string name = found.holder.empty() ? found.name : found.holder + "." + found.name;
    fprintf(stderr, "%s:%d:%d: error: The sandbox verifier rejects '%s' (bci +%ld: %s)\n",
            found.path.c_str(), found.line, found.column, name.c_str(), offset, reason);
  } else if (bci >= 0) {
    fprintf(stderr, "error: The sandbox verifier rejects method %ld at bci %ld (+%ld): %s\n",
            method, bci, offset, reason);
  }
  fprintf(stderr, "error: The program can't run as an untrusted (sandboxed) container\n");
  if (from_snapshot) {
    fprintf(stderr, "note: The input is a snapshot, whose code is not compiled again: compile its source with --untrusted\n");
  }
}

// The last step of compiling a sandboxed program (--untrusted): adds the
// shipped certificate (verified/spec/format/18-shipped-certificate.md) to
// the format-2 snapshot bundle at [path] by running `toit.run --certify`
// (next to this executable; the compiler doesn't link the verifier), which
// infers the certificate from the program as the VM loads it and checks
// the program with it as a launch or a device install does. Returns false,
// after printing the source of the rejection (from [compiled]'s source
// map), if the verifier rejects the program: so a snapshot written with
// --untrusted is one the verifier of the same build (the same verification
// epoch) accepts.
static bool certify_untrusted(const char* path, const SnapshotBundle& compiled, bool from_snapshot) {
#ifdef TOIT_POSIX
  char* executable = OS::get_executable_path();
  if (executable == null) {
    fprintf(stderr, "error: can't find toit.run to check the sandboxed program\n");
    return false;
  }
  const char* dir = dirname(executable);
  int length = strlen(dir) + strlen("/toit.run") + 1;
  char* toit_run = unvoid_cast<char*>(malloc(length));
  snprintf(toit_run, length, "%s/toit.run", dir);
  free(executable);
  Defer free_toit_run { [&] { free(toit_run); } };
  if (access(toit_run, X_OK) != 0) {
    fprintf(stderr, "error: %s not found: can't check the sandboxed program\n", toit_run);
    return false;
  }
  int fds[2];
  if (pipe(fds) != 0) {
    fprintf(stderr, "error: can't check the sandboxed program: %s\n", strerror(errno));
    return false;
  }
  fflush(stdout);
  fflush(stderr);
  pid_t pid = fork();
  if (pid == 0) {
    close(fds[0]);
    dup2(fds[1], 2);
    close(fds[1]);
    // The certificate of a program for the untrusted policy: the untrusted
    // rules and the untrusted policy's primitive table, whose identity the
    // certificate's header records; the device checks it with the same
    // policy and refuses a certificate made for another one.
    const char* args[] = { toit_run, "--certify", path, null };
    execv(toit_run, const_cast<char* const*>(args));
    _exit(127);
  }
  close(fds[1]);
  // The verifier's report, passed on.
  std::string report;
  char buffer[1024];
  while (pid > 0) {
    ssize_t n = read(fds[0], buffer, sizeof(buffer));
    if (n < 0 && errno == EINTR) continue;
    if (n <= 0) break;
    report.append(buffer, n);
    fwrite(buffer, 1, n, stderr);
  }
  close(fds[0]);
  int status = 0;
  bool exited = pid > 0 && waitpid(pid, &status, 0) == pid && WIFEXITED(status);
  if (exited && WEXITSTATUS(status) == 3) {
    // An SDK built without sandbox support has no verifier.
    fprintf(stderr, "error: This SDK is built without sandbox support: it can't check or certify "
                    "sandboxed (--untrusted) programs\n");
    return false;
  }
  bool ok = exited && WEXITSTATUS(status) == 0;
  if (!ok) report_rejection(report, compiled, from_snapshot);
  return ok;
#else
  fprintf(stderr, "error: sandboxed programs can't be checked on this platform\n");
  return false;
#endif
}

// Prints the version and exits.
static void print_version() {
  printf("Toit version: %s\n", vm_git_version());
  exit(0);
}

int main(int argc, char **argv) {
  Flags::process_args(&argc, argv);

  int exit_state = 0;

  OS::set_up();

  if (argc < 2) print_usage(1);

  // Help must be used on its own.
  if (strcmp(argv[1], "-h") == 0 || strcmp(argv[1], "--help") == 0) {
    if (argc != 2) {
      fprintf(stderr, "Can't have options with '%s'\n", argv[1]);
      print_usage(1);
    }
    print_usage(0);
  }

  // Version must be used on its own.
  if (strcmp(argv[1], "--version") == 0) {
    if (argc != 2) {
      fprintf(stderr, "Can't have options with '%s'\n", argv[1]);
      print_usage(1);
    }
    print_version();
  }

  char* bundle_filename = null;
  char* exe_filename = null;

  int source_path_count = 0;
  const char* source_path;
  // By default source_paths just points to the single source path.
  // For the multi-case (when we analyze), we will switch the pointer
  //   to the argv array.
  const char** source_paths = &source_path;

  char** args = null;
  const char* direct_script = null;
  bool force = false;
  bool werror = false;
  bool show_package_warnings = false;
  const char* dep_file = null;
  const char* project_root = null;
  auto dep_format = compiler::Compiler::DepFormat::none;
  bool for_language_server = false;
  bool for_analysis = false;
  bool for_dependencies = false;
  const char* vessels_root = null;
  const char* cross_os = null;
  const char* cross_arch = null;
  int optimization_level = DEFAULT_OPTIMIZATION_LEVEL;
  bool should_strip = false;
  int verbosity = 0;

  int processed_args = 1;  // The executable name has already been processed.

  int ways_to_run = 0;
  while (processed_args < argc) {
    if (strcmp(argv[processed_args], "-h") == 0 ||
        strcmp(argv[processed_args], "--help") == 0 ||
        strcmp(argv[processed_args], "--version") == 0) {
      fprintf(stderr,
              "The '%s' flag must not be used in combination with other arguments\n",
              argv[processed_args]);
      print_usage(1);
    }
    if (strcmp(argv[processed_args], "-O0") == 0) {
      optimization_level = 0;
      processed_args++;
    } else if (strcmp(argv[processed_args], "-O1") == 0) {
      optimization_level = 1;
      processed_args++;
    } else if (strcmp(argv[processed_args], "-O2") == 0) {
      optimization_level = 2;
      processed_args++;
    } else if (strcmp(argv[processed_args], "-w") == 0) {
      // Bundle writing.
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '-w'\n");
        print_usage(1);
      }
      if (bundle_filename != null) {
        fprintf(stderr, "Only one '-w' flag is allowed.\n");
        print_usage(1);
      }
      bundle_filename = argv[processed_args++];
    } else if (strcmp(argv[processed_args], "-o") == 0) {
      // Generating an executable.
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '-o'\n");
        print_usage(1);
      }
      if (exe_filename != null) {
        fprintf(stderr, "Only one '-o' flag is allowed.\n");
        print_usage(1);
      }
      exe_filename = argv[processed_args++];
    } else if (strcmp(argv[processed_args], "--force") == 0) {
      force = true;
      processed_args++;
    } else if (strcmp(argv[processed_args], "-Werror") == 0) {
      werror = true;
      processed_args++;
    } else if (strcmp(argv[processed_args], "--show-package-warnings") == 0) {
      show_package_warnings = true;
      processed_args++;
    } else if (strcmp(argv[processed_args], "--dependency-file") == 0) {
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--dependency-file'\n");
        print_usage(1);
      }
      if (dep_file != null) {
        fprintf(stderr, "Only one '--dependency-file' flag is allowed.\n");
        print_usage(1);
      }
      dep_file = argv[processed_args++];
    } else if (strcmp(argv[processed_args], "--dependency-format") == 0) {
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--dependency-format'\n");
        print_usage(1);
      }
      if (dep_format != compiler::Compiler::DepFormat::none) {
        fprintf(stderr, "Only one '--dependency-format' flag is allowed.\n");
        print_usage(1);
      }
      if (strcmp(argv[processed_args], "plain") == 0) {
        dep_format = compiler::Compiler::DepFormat::plain;
      } else if (strcmp(argv[processed_args], "ninja") == 0) {
        dep_format = compiler::Compiler::DepFormat::ninja;
      } else {
        fprintf(stderr, "Unknown dependency format '%s'\n", argv[processed_args]);
        print_usage(1);
      }
      processed_args++;
    } else if (strcmp(argv[processed_args], "--project-root") == 0) {
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--project-root'\n");
        print_usage(1);
      }
      if (project_root != null) {
        fprintf(stderr, "Only one '--project-root' flag is allowed.\n");
        print_usage(1);
      }
      project_root = argv[processed_args++];
    } else if (strcmp(argv[processed_args], "--vessels-root") == 0) {
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--vessels-root'\n");
        print_usage(1);
      }
      if (vessels_root != null) {
        fprintf(stderr, "Only one '--vessels-root' flag is allowed.\n");
        print_usage(1);
      }
      vessels_root = argv[processed_args++];
    } else if (strcmp(argv[processed_args], "--arch") == 0) {
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--arch'\n");
        print_usage(1);
      }
      if (cross_arch != null) {
        fprintf(stderr, "Only one '--arch' flag is allowed.\n");
        print_usage(1);
      }
      cross_arch = argv[processed_args++];
    } else if (strcmp(argv[processed_args], "--os") == 0) {
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--os'\n");
        print_usage(1);
      }
      if (cross_os != null) {
        fprintf(stderr, "Only one '--os' flag is allowed.\n");
        print_usage(1);
      }
      cross_os = argv[processed_args++];
    } else if (strcmp(argv[processed_args], "--lsp") == 0 ||
                strcmp(argv[processed_args], "--analyze") == 0) {
      for_language_server = strcmp(argv[processed_args], "--lsp") == 0;
      for_analysis = strcmp(argv[processed_args], "--analyze") == 0;
      processed_args++;
      ways_to_run++;
    } else if (strcmp(argv[processed_args], "--dependencies") == 0) {
      for_dependencies = true;
      processed_args++;
      ways_to_run++;
    } else if (strcmp(argv[processed_args], "--untrusted") == 0) {
      // Code that may run as an untrusted container: format 2 without the
      // trusted-only opcodes, with a shipped certificate
      // (docs/format2-migration.md). Equivalent to -Xuntrusted.
      Flags::untrusted = true;
      processed_args++;
    } else if (strcmp(argv[processed_args], "--strip") == 0) {
      should_strip = true;
      processed_args++;
    } else if (strcmp(argv[processed_args], "--verbose") == 0) {
      verbosity = 1;
      processed_args++;
    } else if (strcmp(argv[processed_args], "--verbosity-level") == 0) {
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--verbosity-level'\n");
        print_usage(1);
      }
      const char* level = argv[processed_args++];
      if (strcmp(level, "debug") == 0) {
        verbosity = 2;
      } else if (strcmp(level, "verbose") == 0) {
        verbosity = 1;
      } else if (strcmp(level, "info") == 0 ||
                 strcmp(level, "quiet") == 0 ||
                 strcmp(level, "silent") == 0) {
        verbosity = 0;
      } else {
        fprintf(stderr, "Unknown verbosity level '%s'\n", level);
        print_usage(1);
      }
    } else if (argv[processed_args][0] == '-' &&
                strcmp(argv[processed_args], "--") != 0) {
      fprintf(stderr, "Unknown flag '%s'\n", argv[processed_args]);
      print_usage(1);
    } else {
      if (strcmp(argv[processed_args], "--") == 0) processed_args++;
      if (ways_to_run == 0) {
        ASSERT(!for_analysis && !for_dependencies);  // Otherwise ways_to_run would be 1.
        if (processed_args == argc) {
          fprintf(stderr, "Missing toit-file, snapshot, or string-expression\n");
          print_usage(1);
        }
        ways_to_run++;
        ASSERT(source_path_count == 0);
        source_path = argv[processed_args++];
        source_path_count = 1;
      }
      break;
    }
  }

  // We break after the first argument that isn't a flag.
  // This means that there is always at most one source-file.
  if (ways_to_run != 1) {
    if (for_analysis || for_dependencies) {
      ASSERT(direct_script != null);
      fprintf(stderr, "Can't analyze string expressions\n");
    } else {
      fprintf(stderr, "Toit-file, snapshot, or string-expressions are exclusive\n");
    }
    print_usage(1);
  }

  if (vessels_root != null && exe_filename == null) {
    fprintf(stderr, "The --vessels-root flag can only be used when compiling executables\n");
    print_usage(1);
  }

  if (cross_arch != null && cross_os == null) {
    fprintf(stderr, "The --arch flag can only be used together with the --os flag\n");
    print_usage(1);
  }
  if (cross_os != null && cross_arch == null) {
    fprintf(stderr, "The --os flag can only be used together with the --arch flag\n");
    print_usage(1);
  }
  if (exe_filename == null && cross_os != null) {
    fprintf(stderr, "The --os/--arch flags can only be used when compiling executables\n");
    print_usage(1);
  }
  if (Flags::untrusted) {
    if (Flags::bytecode_format == 1) {
      fprintf(stderr, "--untrusted needs bytecode format 2\n");
      print_usage(1);
    }
    Flags::bytecode_format = 2;
    if (optimization_level == 0 && (bundle_filename != null || exe_filename != null)) {
      // Decision of 2026-12-19: the compiler refuses to compile sandboxed
      // programs at -O0 (docs/sandbox-guarantee.md, section 7 item 12).
      fprintf(stderr, "%s\n", compiler::UNTRUSTED_NEEDS_OPTIMIZATION);
      exit(1);
    }
  }
  // Only the native host VM has the verified core that runs format 2 (the
  // VMs of the cross builds do not): executables for other targets default
  // to format 1 unless a format was asked for.
  if (cross_os != null && Flags::bytecode_format == 0 && getenv("TOIT_BYTECODE_FORMAT") == null) {
    Flags::bytecode_format = 1;
  }

  args = &argv[processed_args];

  if (for_language_server || for_analysis || for_dependencies) {
    if (bundle_filename != null) {
      fprintf(stderr, "Can't have snapshot-name with '--analyze' or '--lsp'\n");
      print_usage(1);
    }
    if (for_language_server) {
      if (args[0] != NULL) {
        fprintf(stderr, "Language server can't have arguments\n");
        print_usage(1);
      }
    } else {
      if (args[0] == NULL) {
        fprintf(stderr,
                "Missing toit-files to '%s'\n",
                for_analysis ? "--analyze" : "--dependencies");
        print_usage(1);
      }
      // Add all remaining arguments to the `--analyze`|`--dependencies` as source paths.
      source_paths = const_cast<const char**>(args);
      source_path_count = argc - processed_args;
      // We are not using the `args` local anymore, but it feels cleaner to set it
      //   to the end of the argv list.
      args = &argv[argc];
    }
  }
  if ((dep_file == null) != (dep_format == compiler::Compiler::DepFormat::none)) {
    fprintf(stderr, "When writing dependencies, both '--dependency-file' and '--dependency-format' must be provided\n");
    print_usage(1);
  }
  if (dep_format == compiler::Compiler::DepFormat::ninja && bundle_filename == null && exe_filename == null) {
    fprintf(stderr, "Ninja dependency-format can only be used when compiling a snapshot or an executable\n");
    print_usage(1);
  }

  if (for_language_server && dep_file != null) {
    fprintf(stderr, "Can't generate dependency file with --lsp\n");
    print_usage(1);
  }

  compiler::Compiler::Configuration compiler_config = {
    .dep_file = dep_file,
    .dep_format = dep_format,
    .project_root = project_root,
    .force = force,
    .werror = werror,
    .show_package_warnings = show_package_warnings,
    .print_diagnostics_on_stdout = true,
    .optimization_level = optimization_level,
    .verbosity = for_language_server ? 0 : verbosity,
  };

  if (for_language_server) {
    compiler::Compiler compiler;
    compiler.language_server(compiler_config);
  } else if (for_analysis || for_dependencies) {
    compiler::Compiler compiler;
    compiler.analyze(List<const char*>(source_paths, source_path_count),
                     compiler_config,
                     for_dependencies);
  } else if (bundle_filename != null || exe_filename != null) {
    auto compiled = SnapshotBundle::invalid();
    compiler::Compiler compiler;
    auto source_path = source_path_count == 0 ? null : source_paths[0];
    if (SnapshotBundle::is_bundle_file(source_path)) {
      compiled = SnapshotBundle::read_from_file(source_path);
    } else {
      compiled = compiler.compile(source_path,
                                  direct_script,
                                  bundle_filename == null ? exe_filename : bundle_filename,
                                  compiler_config);
    }

    // The source map of a sandboxed program names the source of a verifier
    // rejection, also when the written snapshot is stripped.
    auto unstripped = SnapshotBundle::invalid();
    if (should_strip) {
      auto stripped = compiled.stripped();
      if (Flags::untrusted) {
        unstripped = compiled;
      } else {
        free(compiled.buffer());
      }
      compiled = stripped;
    }
    if (bundle_filename != null) {
      if (!compiled.write_to_file(bundle_filename)) {
        print_usage(1);
      }
      // Only code for untrusted containers needs the certificate: trusted
      // (first-party) programs are not verified on the device. The
      // certification is the last step of compiling a sandboxed program: a
      // program the verifier rejects is a compile error, and no snapshot is
      // written. (-Xcertificate=false skips it: development only.)
      if (generates_format2() && Flags::untrusted && Flags::certificate) {
        if (!certify_untrusted(bundle_filename, unstripped.is_valid() ? unstripped : compiled,
                               SnapshotBundle::is_bundle_file(source_path))) {
          remove(bundle_filename);
          exit_state = 1;
        }
      }
    } else {
      exit_state = create_executable(exe_filename, compiled, vessels_root, cross_os, cross_arch);
    }
    free(compiled.buffer());
    free(unstripped.buffer());
  } else {
    fprintf(stderr, "invalid argument\n");
    print_usage(1);
  }

  OS::tear_down();
  return exit_state;
}

} // namespace compiler
} // namespace toit

int main(int argc, char** argv) {
  return run_with_utf_8_args(toit::compiler::main, argc, argv);
}
