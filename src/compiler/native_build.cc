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

#include "native_build.h"

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include <fstream>
#include <sstream>
#include <vector>

#include "../flags.h"
#include "../snapshot.h"
#include "../snapshot_bundle.h"
#include "../uuid.h"
#include "../top.h"

#include "filesystem_local.h"
#include "util.h"

#ifndef TOIT_WINDOWS
#include <errno.h>
#include <signal.h>
#include <spawn.h>
#include <sys/stat.h>
#include <sys/wait.h>
#include <unistd.h>

extern char** environ;
#endif

namespace toit {
namespace compiler {

#ifdef TOIT_WINDOWS

NativeBuild::~NativeBuild() {}

bool NativeBuild::prepare(bool needs_sdk) {
  fprintf(stderr, "Native code isn't supported on this platform\n");
  return false;
}

int NativeBuild::create_executable(const char* out_path, SnapshotBundle bundle) {
  return -1;
}

int NativeBuild::write_source(const char* out_path, SnapshotBundle bundle, bool is_boot) {
  return -1;
}

#else

// The name of the file in the SDK. It has the flags for
// compiling on the first line and the ones for linking on the second.
static const char* FLAGS_FILE = "native.flags";
// Marks the flags that are files in the SDK.
static const char* SDK_PREFIX = "@SDK@/";

// The compiler exits directly if the program has errors.
static NativeBuild* active_build = null;
// The compiler can do its work in a forked process, which must leave the folder alone.
static pid_t active_build_pid = 0;

// The compilers to try. The user can choose a specific one. Otherwise it is Clang, or
// GCC if there is no Clang. GCC works since version 15, and the generated code
// has a check for that.
static std::vector<std::string> cxx_compilers() {
  const char* compiler = getenv("TOIT_CXX");
  if (compiler != null && compiler[0] != '\0') return { compiler };
  return { "clang++", "g++" };
}

// The system program of the SDK is linked in, unless the program is a system
// program itself.
static const char* SYSTEM_OBJECTS[] = { "@SDK@/system.o", "@SDK@/system.cc" };

static void add_flags(const std::string& line, const std::string& sdk_folder,
                      std::vector<std::string>* result, bool has_system = false) {
  std::istringstream stream(line);
  std::string flag;
  size_t prefix_length = strlen(SDK_PREFIX);
  while (stream >> flag) {
    if (has_system && (flag == SYSTEM_OBJECTS[0] || flag == SYSTEM_OBJECTS[1])) continue;
    if (flag.compare(0, prefix_length, SDK_PREFIX) == 0) {
      flag = sdk_folder + "/" + flag.substr(prefix_length);
    }
    result->push_back(flag);
  }
}

// Returns whether the command could be started. The status is from waitpid.
static bool run_command(const std::vector<std::string>& command, int* status) {
  std::vector<char*> argv;
  for (auto& argument : command) argv.push_back(const_cast<char*>(argument.c_str()));
  argv.push_back(null);
  // Ctrl-C goes to both processes. We ignore it while we wait, like the
  // 'system' function does, so we get to remove the temporary files.
  struct sigaction ignore;
  struct sigaction old;
  memset(&ignore, 0, sizeof(ignore));
  ignore.sa_handler = SIG_IGN;
  sigaction(SIGINT, &ignore, &old);
  sigset_t defaults;
  sigemptyset(&defaults);
  if (old.sa_handler != SIG_IGN) sigaddset(&defaults, SIGINT);
  posix_spawnattr_t attributes;
  posix_spawnattr_init(&attributes);
  posix_spawnattr_setsigdefault(&attributes, &defaults);
  posix_spawnattr_setflags(&attributes, POSIX_SPAWN_SETSIGDEF);
  pid_t pid;
  int error = posix_spawnp(&pid, argv[0], null, &attributes, argv.data(), environ);
  posix_spawnattr_destroy(&attributes);
  if (error == 0) {
    while (waitpid(pid, status, 0) == -1) {
      if (errno == EINTR) continue;
      error = errno;
      break;
    }
  }
  sigaction(SIGINT, &old, null);
  if (error != 0) return false;
  // The shell convention for commands that weren't found. A
  // 'posix_spawnp' implementation is allowed to report it this way.
  return !(WIFEXITED(*status) && WEXITSTATUS(*status) == 127);
}

NativeBuild::~NativeBuild() {
  remove_temp_folder();
  active_build = null;
}

void NativeBuild::remove_temp_folder() {
  if (!output_folder_.empty()) {
    unlink(output_path_.c_str());
    rmdir(output_folder_.c_str());
    output_folder_.clear();
  }
  if (temp_folder_.empty()) return;
  unlink(code_path_.c_str());
  rmdir(temp_folder_.c_str());
  temp_folder_.clear();
}

// The executable is built in a folder next to where it goes, and moved when it
// is done. That way, a failure leaves an existing file alone, and we find out
// that we can't write there before we spend time on compiling.
bool NativeBuild::prepare_output(const char* out_path) {
  struct stat info;
  if (stat(out_path, &info) == 0 && S_ISDIR(info.st_mode)) {
    fprintf(stderr, "Unable to write '%s': It is a folder\n", out_path);
    return false;
  }
  std::string pattern = std::string(out_path) + "-XXXXXX";
  std::vector<char> buffer(pattern.begin(), pattern.end());
  buffer.push_back('\0');
  if (mkdtemp(buffer.data()) == null) {
    fprintf(stderr, "Unable to write '%s': %s\n", out_path, strerror(errno));
    return false;
  }
  output_folder_ = buffer.data();
  // The name of the file can end up in its signature on macOS.
  const char* separator = strrchr(out_path, '/');
  output_path_ = output_folder_ + "/" + (separator == null ? out_path : separator + 1);
  return true;
}

void NativeBuild::remove_active_temp_folder() {
  if (active_build != null && getpid() == active_build_pid) active_build->remove_temp_folder();
}

bool NativeBuild::prepare(bool needs_sdk) {
  if (Flags::native != null) {
    fprintf(stderr, "The --native flag can't be combined with -Xnative\n");
    return false;
  }
  FilesystemLocal fs;
  PathBuilder builder(&fs);
  builder.join(fs.sdk_path(), "lib", "toit", "native");
  sdk_folder_ = builder.buffer();
  std::string flags_path = sdk_folder_ + "/" + FLAGS_FILE;
  if (needs_sdk && access(flags_path.c_str(), R_OK) != 0) {
    fprintf(stderr, "This SDK doesn't support native code (missing '%s')\n", flags_path.c_str());
    return false;
  }
  const char* temp = getenv("TMPDIR");
  std::string pattern = std::string((temp != null && temp[0] != '\0') ? temp : "/tmp") + "/toit-native-XXXXXX";
  std::vector<char> buffer(pattern.begin(), pattern.end());
  buffer.push_back('\0');
  if (mkdtemp(buffer.data()) == null) {
    perror("mkdtemp");
    return false;
  }
  temp_folder_ = buffer.data();
  active_build = this;
  active_build_pid = getpid();
  atexit(&NativeBuild::remove_active_temp_folder);
  code_path_ = temp_folder_ + "/code.cc";
  Flags::native = strdup(code_path_.c_str());
  return true;
}

// The lines of bytes fit in 80 columns.
static const int BYTES_PER_LINE = 16;

static void write_bytes(FILE* file, const char* name, const uint8* bytes, int size, bool with_size) {
  // All characters are escaped, so the C++ compiler doesn't care much
  // about the size. The anonymous namespace is where the code expects them.
  fprintf(file, "\nnamespace {\n");
  if (with_size) fprintf(file, "extern const int %s_size;\nconst int %s_size = %d;\n", name, name, size);
  fprintf(file, "extern const uint8_t %s[];\n", name);
  fprintf(file, "__attribute__((aligned(16))) const uint8_t %s[] =", name);
  if (size == 0) fprintf(file, "\n    \"\"");
  for (int i = 0; i < size; i += BYTES_PER_LINE) {
    fprintf(file, "\n    \"");
    for (int j = i; j < i + BYTES_PER_LINE && j < size; j++) fprintf(file, "\\%03o", bytes[j]);
    fprintf(file, "\"");
  }
  fprintf(file, ";\n}  // namespace\n");
}

// Native programs are stored as images, and the code
// only needs the snapshot for building them.
bool NativeBuild::add_program(SnapshotBundle bundle, bool is_system) {
  uint8 id[UUID_SIZE];
  if (!bundle.uuid(id)) return false;
  ProgramImage image = bundle.snapshot().read_image(id);
  ImageInputStream input(image);
  // The image has big holes, because it is laid out in pages.
  std::vector<word> words;
  std::vector<int32> ranges;
  int total_words = 0;
  int skipped = 0;
  int read = 0;
  while (!input.eos()) {
    word chunk[ImageOutputStream::CHUNK_SIZE];
    int size = input.read(chunk);
    total_words += size;
    bool is_zero = true;
    for (int i = 0; i < size; i++) is_zero = is_zero && chunk[i] == 0;
    if (is_zero) {
      if (read != 0) {
        ranges.push_back(skipped);
        ranges.push_back(read);
        skipped = read = 0;
      }
      skipped++;
    } else {
      words.insert(words.end(), chunk, chunk + size);
      read++;
    }
  }
  if (read != 0) {
    ranges.push_back(skipped);
    ranges.push_back(read);
  }

  FILE* file = fopen(code_path_.c_str(), "ab");
  if (file == null) {
    perror(code_path_.c_str());
    return false;
  }
  fprintf(file, "\nnamespace {\nextern const bool native_is_system;\nconst bool native_is_system = %s;\n}  // namespace\n",
          is_system ? "true" : "false");
  // Firmware has the program in flash, so all it needs here is the code.
  bool is_firmware = firmware_snapshot_path_ != null;
  if (is_firmware) {
    words.clear();
    ranges.clear();
    if (!bundle.write_to_file(firmware_snapshot_path_)) return false;
  }
  write_bytes(file, "native_uuid", id, UUID_SIZE, false);
  write_bytes(file, "native_image", reinterpret_cast<const uint8*>(words.data()), words.size() * WORD_SIZE, false);
  write_bytes(file, "native_image_ranges", reinterpret_cast<const uint8*>(ranges.data()), ranges.size() * sizeof(int32), true);
  fprintf(file, "\nnamespace {\nextern const int native_image_words;\nconst int native_image_words = %d;\n}  // namespace\n", total_words);
  if (is_firmware) {
    write_bytes(file, "native_bundle", null, 0, true);
  } else {
    SnapshotBundle traces = bundle.without_snapshot();
    write_bytes(file, "native_bundle", traces.buffer(), traces.size(), true);
    free(traces.buffer());
  }
  bool is_written = ferror(file) == 0;
  is_written = fclose(file) == 0 && is_written;
  if (!is_written) fprintf(stderr, "Unable to write '%s'. The disk may be full.\n", code_path_.c_str());
  return is_written;
}

int NativeBuild::write_source(const char* out_path, SnapshotBundle bundle, bool is_boot) {
  if (!add_program(bundle, is_boot || bundle.is_boot())) return -1;
  std::ifstream source(code_path_, std::ios::binary);
  std::ofstream output(out_path, std::ios::binary);
  output << source.rdbuf();
  output.close();
  if (!output) {
    fprintf(stderr, "Unable to write '%s'\n", out_path);
    return -1;
  }
  return 0;
}

int NativeBuild::create_executable(const char* out_path, SnapshotBundle bundle) {
  if (!prepare_output(out_path)) return -1;
  // A system program with the applications compiled into it replaces the one
  // from the SDK.
  bool is_system = bundle.is_boot();
  if (!add_program(bundle, is_system)) return -1;
  std::ifstream flags_file(sdk_folder_ + "/" + FLAGS_FILE);
  std::string compile_flags;
  std::string link_flags;
  if (!std::getline(flags_file, compile_flags) || !std::getline(flags_file, link_flags)) {
    fprintf(stderr, "Invalid file '%s/%s'\n", sdk_folder_.c_str(), FLAGS_FILE);
    return -1;
  }

  std::vector<std::string> command;
  command.push_back("");  // The compiler.
  add_flags(compile_flags, sdk_folder_, &command);
  // The generated code marks everything but the hot code as optimize-for-size.
  command.push_back("-O2");
  command.push_back(code_path_);
  command.push_back("-o");
  command.push_back(output_path_);
  add_flags(link_flags, sdk_folder_, &command, is_system);

  int status = 0;
  bool is_started = false;
  std::vector<std::string> compilers = cxx_compilers();
  for (auto& compiler : compilers) {
    command[0] = compiler;
    is_started = run_command(command, &status);
    if (is_started) break;
  }
  if (!is_started) {
    fprintf(stderr, "Unable to run '%s'. Native code is compiled with Clang, or with GCC 15 or\n"
                    "later. Install one of them, or set TOIT_CXX to the path of the compiler.\n",
            compilers[0].c_str());
    return 1;
  }
  if (WIFSIGNALED(status) && WTERMSIG(status) == SIGINT) {
    // The user has stopped us, so we stop like we would have done without the
    // compiler.
    remove_temp_folder();
    raise(SIGINT);
  }
  if (!WIFEXITED(status) || WEXITSTATUS(status) != 0) {
    fprintf(stderr, "Unable to build native code. The errors above are from '%s'.\n", command[0].c_str());
    return 1;
  }
  if (rename(output_path_.c_str(), out_path) != 0) {
    fprintf(stderr, "Unable to write '%s': %s\n", out_path, strerror(errno));
    return 1;
  }
  return 0;
}

#endif  // TOIT_WINDOWS

} // namespace toit::compiler
} // namespace toit
