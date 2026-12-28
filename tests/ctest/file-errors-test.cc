// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The error paths of the file primitives:
// - read_file_content_posix of a file that is shorter than the given size
//   fails without leaking the descriptor;
// - realpath frees the string that realpath(3) mallocs;
// - read of a descriptor that fails (a non-blocking pipe without data)
//   reports an error instead of adding -1 to its fill count and reading
//   again (which looped forever).

#include <stdlib.h>  // Defines __GLIBC__ and __GLIBC_MINOR__.

#include "../../src/top.h"

// mallinfo2 is in glibc 2.33 and newer.
#if defined(__linux__) && defined(__GLIBC__) && \
    (__GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 33))

#include <dirent.h>
#include <errno.h>
#include <fcntl.h>
#include <malloc.h>
#include <stdio.h>
#include <stdlib.h>
#include <string.h>
#include <unistd.h>

#include <initializer_list>

#include "../../src/compiler/compiler.h"
#include "../../src/flags.h"
#include "../../src/flash_registry.h"
#include "../../src/heap.h"
#include "../../src/objects_inline.h"
#include "../../src/os.h"
#include "../../src/primitive.h"
#include "../../src/process.h"
#include "../../src/process_group.h"
#include "../../src/scheduler.h"
#include "../../src/snapshot.h"
#include "../../src/vm.h"

namespace toit {

#define MODULE_INDEX(name, entry) MODULE_INDEX_##name,
enum { MODULES(MODULE_INDEX) };
#undef MODULE_INDEX

#define FILE_INDEX(name, arity) FILE_##name,
enum { MODULE_FILE(FILE_INDEX) };
#undef FILE_INDEX

typedef Object* (*PrimitiveFunction)(Process* process, Object** args);

static int failures = 0;

static void expect(bool condition, const char* what, int line) {
  if (condition) return;
  printf("FAIL (line %d): %s\n", line, what);
  failures++;
}
#define EXPECT(condition) expect(condition, #condition, __LINE__)

static Process* new_process(Program* program, ProcessGroup* group) {
  InitialMemoryManager manager;
  if (!manager.allocate()) FATAL("no memory");
  manager.global_variables = program->global_variables.copy();
  Locker locker(VM::current()->scheduler()->mutex());
  return _new Process(program, group, null, &manager);
}

static void delete_process(ProcessGroup* group, Process* process) {
  {
    Locker locker(VM::current()->scheduler()->mutex());
    group->remove(process);
  }
  delete process;
}

static Object* call(Process* process, int index, std::initializer_list<Object*> args) {
  // The arguments are passed in reverse order.
  Object* slots[8];
  word n = args.size();
  word i = n - 1;
  for (Object* arg : args) slots[i--] = arg;
  const PrimitiveEntry* entry = Primitive::at(MODULE_INDEX_file, index);
  if (entry == null || entry->function == null) FATAL("primitive not found");
  return reinterpret_cast<PrimitiveFunction>(entry->function)(process, &slots[n - 1]);
}

static String* string(Process* process, const char* content) {
  String* result = process->allocate_string(content);
  if (result == null) FATAL("allocation failed");
  return result;
}

static int open_descriptors() {
  int count = 0;
  DIR* dir = opendir("/proc/self/fd");
  if (dir == null) FATAL("no /proc/self/fd");
  while (struct dirent* entry = readdir(dir)) {
    if (entry->d_name[0] != '.') count++;
  }
  closedir(dir);
  return count - 1;  // The directory's own descriptor.
}

static void test_short_file(Program* program, ProcessGroup* group, const char* path) {
  Process* process = new_process(program, group);
  int before = open_descriptors();
  Object* result = call(process, FILE_read_file_content_posix, { string(process, path), Smi::from(10) });
  EXPECT(Primitive::is_error(result));
  EXPECT(open_descriptors() == before);
  delete_process(group, process);
}

static void realpath_in_new_process(Program* program, ProcessGroup* group, const char* path) {
  Process* process = new_process(program, group);
  Object* result = call(process, FILE_realpath, { string(process, path) });
  EXPECT(is_string(result));
  delete_process(group, process);
}

static void test_realpath(Program* program, ProcessGroup* group, const char* path) {
  // Warm up: caches and free lists reach their size.
  for (int i = 0; i < 10; i++) realpath_in_new_process(program, group, path);
  const int CALLS = 1000;
  size_t before = mallinfo2().uordblks;
  for (int i = 0; i < CALLS; i++) realpath_in_new_process(program, group, path);
  size_t after = mallinfo2().uordblks;
  // Each leaked path is more than 20 bytes.
  if (after > before + CALLS * 4) {
    printf("FAIL: realpath: %zu bytes more malloced after %d calls\n", after - before, CALLS);
    failures++;
  }
}

static void test_read_error(Program* program, ProcessGroup* group) {
  int fds[2];
  if (pipe2(fds, O_NONBLOCK) != 0) FATAL("pipe");
  Process* process = new_process(program, group);
  // The buffer of read is external memory, which a new heap only gets
  // after a collection, as when the interpreter retries the primitive.
  process->object_heap()->gc(true);
  // No data: read(2) fails with EAGAIN.
  Object* result = call(process, FILE_read, { Smi::from(fds[0]) });
  EXPECT(Primitive::is_error(result));
  if (Primitive::is_error(result)) {
    // Not a failure for want of memory, which would make the interpreter
    // call the primitive again.
    Object* value = Primitive::unmark_from_error(program, result);
    EXPECT(value != program->allocation_failed() && value != program->malloc_failed());
  }
  // Bytes read before an error are returned.
  if (write(fds[1], "abc", 3) != 3) FATAL("write");
  result = call(process, FILE_read, { Smi::from(fds[0]) });
  EXPECT(is_byte_array(result));
  if (is_byte_array(result)) {
    ByteArray::Bytes bytes(ByteArray::cast(result));
    EXPECT(bytes.length() == 3);
    EXPECT(memcmp(bytes.address(), "abc", 3) == 0);
  }
  delete_process(group, process);
  close(fds[0]);
  close(fds[1]);
}

static void run(Program* program) {
  char path[] = "/tmp/file-errors-test-XXXXXX";
  int fd = mkstemp(path);
  if (fd < 0 || write(fd, "abc", 3) != 3) FATAL("temporary file");
  close(fd);
  ProcessGroup* group = ProcessGroup::create(1, program);
  test_short_file(program, group, path);
  test_realpath(program, group, path);
  test_read_error(program, group);
  delete group;
  unlink(path);
}

}  // namespace toit

int main(int argc, char** argv) {
  using namespace toit;
  if (argc != 2) FATAL("expected fixture source");
  // Unbuffered: a failure is reported even if a later check hangs.
  setvbuf(stdout, null, _IONBF, 0);
  FlashRegistry::set_up();
  OS::set_up();
  ObjectMemory::set_up();
  auto bundle = SnapshotBundle::invalid();
  {
    compiler::Compiler compiler;
    bundle = compiler.compile(argv[1], null, null, {
      .dep_file = null,
      .dep_format = compiler::Compiler::DepFormat::none,
      .project_root = null,
      .force = false,
      .werror = true,
    });
  }
  if (!bundle.is_valid()) FATAL("fixture compilation failed");
  {
    VM vm;
    auto image = bundle.snapshot().read_image(null);
    run(image.program());
    image.release();
  }
  free(bundle.buffer());
  ObjectMemory::tear_down();
  OS::tear_down();
  FlashRegistry::tear_down();
  if (failures != 0) {
    printf("%d failures\n", failures);
    return 1;
  }
  return 0;
}

#else

// The test counts descriptors in /proc/self/fd and malloced bytes with
// glibc's mallinfo2 (2.33 and newer).
int main(int argc, char** argv) {
  return 0;
}

#endif
