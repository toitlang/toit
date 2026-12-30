// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Primitive::os_error with an operation formats its message into a malloced
// buffer. The buffer must be freed once the error string is allocated.

#include <stdlib.h>  // Defines __GLIBC__ and __GLIBC_MINOR__.

#include "../../src/top.h"

// mallinfo2 is in glibc 2.33 and newer.
#if defined(__GLIBC__) && (__GLIBC__ > 2 || (__GLIBC__ == 2 && __GLIBC_MINOR__ >= 33))

#include <errno.h>
#include <malloc.h>
#include <stdio.h>
#include <string.h>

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

static int failures = 0;

static void expect(bool condition, const char* what, int line) {
  if (condition) return;
  printf("FAIL (line %d): %s\n", line, what);
  failures++;
}
#define EXPECT(condition) expect(condition, #condition, __LINE__)

// Makes an error with an operation in a fresh process and deletes the
// process again, so that only a leak changes the malloced bytes.
static void os_error_in_new_process(Program* program, ProcessGroup* group) {
  InitialMemoryManager manager;
  if (!manager.allocate()) FATAL("no memory");
  manager.global_variables = program->global_variables.copy();
  Process* process;
  {
    Locker locker(VM::current()->scheduler()->mutex());
    process = _new Process(program, group, null, &manager);
  }
  Object* result = Primitive::os_error(EINVAL, process, "test the message");
  EXPECT(Primitive::is_error(result));
  Object* value = Primitive::unmark_from_error(program, result);
  EXPECT(is_string(value));
  if (is_string(value)) {
    EXPECT(strncmp(String::cast(value)->as_cstr(), "Failed to test the message: ", 28) == 0);
  }
  {
    Locker locker(VM::current()->scheduler()->mutex());
    group->remove(process);
  }
  delete process;
}

static void run(Program* program) {
  ProcessGroup* group = ProcessGroup::create(1, program);
  // Warm up: caches and free lists reach their size.
  for (int i = 0; i < 10; i++) os_error_in_new_process(program, group);
  const int CALLS = 1000;
  size_t before = mallinfo2().uordblks;
  for (int i = 0; i < CALLS; i++) os_error_in_new_process(program, group);
  size_t after = mallinfo2().uordblks;
  // Each leaked message is more than 40 bytes.
  if (after > before + CALLS * 8) {
    printf("FAIL: %zu bytes more malloced after %d calls\n", after - before, CALLS);
    failures++;
  }
  delete group;
}

}  // namespace toit

int main(int argc, char** argv) {
  using namespace toit;
  if (argc != 2) FATAL("expected fixture source");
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

// The test counts the malloced bytes with glibc's mallinfo2.
int main(int argc, char** argv) {
  return 0;
}

#endif
