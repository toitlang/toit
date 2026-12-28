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
#include "compiler.h"
#include "executable.h"
#include "native_build.h"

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
  printf("  [--strip]                                // Strip the output of debug information.\n");
  printf("  [--native]                               // Compile the executable to native code.\n");
  printf("  [--native-source]                        // Write the program as C++ instead of an executable.\n");
  printf("  [--native-firmware <snapshot>]           // Write the C++ program for firmware, and its snapshot.\n");
  printf("  [--native-cold]                          // Optimize all of the native code for size.\n");
  printf("  [--combine <path>]...                    // Combine a program with the system program.\n");
  printf("  [--combine-root <dir>]                   // The folder the next combined program was unpacked to.\n");
  printf("  [--system-root <dir>]                    // The folder of the system program that programs are combined with.\n");
  printf("  [--source-root <dir>]                    // The folder the program was unpacked to.\n");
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
  bool optimization_level_is_explicit = false;
  bool should_strip = false;
  bool native = false;
  bool native_source = false;
  bool native_boot = false;
  const char* native_firmware_snapshot = null;
  // The compiler isn't set up yet, so this can't allocate with new.
  auto combined = unvoid_cast<const char**>(malloc(argc * sizeof(const char*)));
  auto combined_roots = unvoid_cast<const char**>(malloc(argc * sizeof(const char*)));
  int combined_count = 0;
  const char* combined_root = null;
  const char* system_root = null;
  const char* source_root = null;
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
      optimization_level_is_explicit = true;
      processed_args++;
    } else if (strcmp(argv[processed_args], "-O1") == 0) {
      optimization_level = 1;
      optimization_level_is_explicit = true;
      processed_args++;
    } else if (strcmp(argv[processed_args], "-O2") == 0) {
      optimization_level = 2;
      optimization_level_is_explicit = true;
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
    } else if (strcmp(argv[processed_args], "--native") == 0) {
      native = true;
      processed_args++;
    } else if (strcmp(argv[processed_args], "--combine") == 0) {
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--combine'\n");
        print_usage(1);
      }
      combined_roots[combined_count] = combined_root;
      combined[combined_count++] = argv[processed_args++];
      combined_root = null;
    } else if (strcmp(argv[processed_args], "--source-root") == 0) {
      // The sources of the program were unpacked to this folder, so their
      // paths are shown as if it was the root.
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--source-root'\n");
        print_usage(1);
      }
      source_root = argv[processed_args++];
    } else if (strcmp(argv[processed_args], "--combine-root") == 0) {
      // The sources of the next combined program were unpacked to this
      // folder, so their paths are shown as if it was the root.
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--combine-root'\n");
        print_usage(1);
      }
      combined_root = argv[processed_args++];
    } else if (strcmp(argv[processed_args], "--system-root") == 0) {
      // The folder with the sources of the system program, so the compiler can
      // tell them from the ones of the program that is combined with it.
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--system-root'\n");
        print_usage(1);
      }
      system_root = argv[processed_args++];
    } else if (strcmp(argv[processed_args], "--native-boot") == 0) {
      // Used for building the SDK. Not interesting for users. The system
      // program mostly waits for things, so it only has to be small.
      native = true;
      native_source = true;
      native_boot = true;
      Flags::native_all_cold = true;
      processed_args++;
    } else if (strcmp(argv[processed_args], "--native-cold") == 0) {
      // Used by the firmware tool for system programs without other programs
      // combined with them.
      Flags::native_all_cold = true;
      processed_args++;
    } else if (strcmp(argv[processed_args], "--native-source") == 0) {
      native = true;
      native_source = true;
      processed_args++;
    } else if (strcmp(argv[processed_args], "--native-firmware") == 0) {
      // The C++ program for firmware, and the snapshot for its envelope.
      processed_args++;
      if (processed_args == argc) {
        fprintf(stderr, "Missing argument to '--native-firmware'\n");
        print_usage(1);
      }
      native = true;
      native_source = true;
      native_firmware_snapshot = argv[processed_args++];
      Flags::native_firmware = true;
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

  if (native) {
    if (exe_filename == null || bundle_filename != null) {
      fprintf(stderr, "The --native flag can only be used when compiling executables\n");
      print_usage(1);
    }
    if (cross_os != null || vessels_root != null) {
      fprintf(stderr, "The --native flag can't be used for cross compilation\n");
      print_usage(1);
    }
    if (optimization_level_is_explicit && optimization_level != 2) {
      fprintf(stderr, "The --native flag needs optimization level 2\n");
      print_usage(1);
    }
    optimization_level = 2;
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
    .combined = List<const char*>(combined, combined_count),
    .combined_roots = List<const char*>(combined_roots, combined_count),
    .system_root = system_root,
    .source_root = source_root,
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
    NativeBuild native_build;
    auto source_path = source_path_count == 0 ? null : source_paths[0];
    if (SnapshotBundle::is_bundle_file(source_path)) {
      if (native) {
        fprintf(stderr, "The --native flag needs a Toit source file; not a snapshot\n");
        exit(1);
      }
      compiled = SnapshotBundle::read_from_file(source_path);
    } else {
      if (native && !native_build.prepare(!native_source)) exit(1);
      if (native_firmware_snapshot != null) native_build.set_firmware_snapshot(native_firmware_snapshot);
      compiled = compiler.compile(source_path,
                                  direct_script,
                                  bundle_filename == null ? exe_filename : bundle_filename,
                                  compiler_config);
    }

    if (should_strip) {
      auto stripped = compiled.stripped();
      free(compiled.buffer());
      compiled = stripped;
    }
    if (bundle_filename != null) {
      if (!compiled.write_to_file(bundle_filename)) {
        print_usage(1);
      }
    } else {
      if (native_source) {
        exit_state = native_build.write_source(exe_filename, compiled, native_boot);
      } else if (native) {
        exit_state = native_build.create_executable(exe_filename, compiled);
      } else {
        exit_state = create_executable(exe_filename, compiled, vessels_root, cross_os, cross_arch);
      }
    }
    free(compiled.buffer());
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
