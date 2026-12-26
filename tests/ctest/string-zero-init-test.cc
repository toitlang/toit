// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Regression test for cross-process confidentiality on fresh string allocations:
// ObjectHeap::allocate_internal_string(word) and Process::allocate_string(word)
// must zero all payload bytes [0..length) in addition to the trailing NUL so
// recycled heap pages and malloc blocks cannot leak prior memory contents.

#include <stdio.h>
#include <stdlib.h>
#include <string.h>

#include "../../src/top.h"
#include "../../src/compiler/compiler.h"
#include "../../src/flash_registry.h"
#include "../../src/heap.h"
#include "../../src/objects_inline.h"
#include "../../src/os.h"
#include "../../src/process.h"
#include "../../src/process_group.h"
#include "../../src/snapshot.h"
#include "../../src/vm.h"

namespace toit {

static int failures = 0;

static void check_all_zero(String* str, word expected_length, const char* label) {
  if (str == null) {
    printf("FAIL (%s): allocation returned null for length %zd\n", label, static_cast<ssize_t>(expected_length));
    failures++;
    return;
  }
  String::Bytes bytes(str);
  if (bytes.length() != expected_length) {
    printf("FAIL (%s): length %zd != %zd\n", label,
           static_cast<ssize_t>(bytes.length()), static_cast<ssize_t>(expected_length));
    failures++;
    return;
  }
  const uint8* addr = bytes.address();
  for (word i = 0; i <= expected_length; i++) {
    if (addr[i] != 0) {
      printf("FAIL (%s): non-zero byte 0x%02x at offset %zd of %zd\n",
             label, addr[i], static_cast<ssize_t>(i), static_cast<ssize_t>(expected_length));
      failures++;
      return;
    }
  }
}

static void run(Program* program) {
  ProcessGroup* group = ProcessGroup::create(1, program);
  InitialMemoryManager manager;
  if (!manager.allocate()) FATAL("no memory");
  manager.global_variables = program->global_variables.copy();
  Process* process = _new Process(program, group, null, &manager);
  process->object_heap()->set_max_heap_size(0);
  process->object_heap()->update_pending_limit();
  process->object_heap()->leave_primitive();

  // Dirty and recycle heap memory across a scavenge so new-space / old-space
  // memory holds non-zero bytes before internal string allocations.
  for (int i = 0; i < 16; i++) {
    ByteArray* poison = process->allocate_byte_array(256, false);
    if (poison != null) {
      ByteArray::Bytes pb(poison);
      memset(pb.address(), 0xa5, pb.length());
    }
  }
  process->object_heap()->gc(false);

  const word internal_lengths[] = { 0, 1, 7, 64, 256, 1024 };
  for (size_t i = 0; i < sizeof(internal_lengths) / sizeof(internal_lengths[0]); i++) {
    word len = internal_lengths[i];
    if (len <= String::max_internal_size_in_process()) {
      String* s = process->allocate_string(len);
      check_all_zero(s, len, "internal");
    }
  }

  // Dirty and free malloc blocks of matching external string sizes so glibc/allocator
  // freelists hand recycled dirty blocks back to Process::allocate_string(word).
  const word ext_base = String::max_internal_size_in_process() + 1;
  const word external_lengths[] = { ext_base, ext_base + 511 };
  for (size_t i = 0; i < sizeof(external_lengths) / sizeof(external_lengths[0]); i++) {
    word len = external_lengths[i];
    void* dirty[8];
    for (int k = 0; k < 8; k++) {
      dirty[k] = malloc(static_cast<size_t>(len) + 1);
      if (dirty[k] != null) memset(dirty[k], 0x5a, static_cast<size_t>(len) + 1);
    }
    for (int k = 0; k < 8; k++) free(dirty[k]);

    process->object_heap()->update_pending_limit();
    process->object_heap()->leave_primitive();
    String* s = process->allocate_string(len);
    check_all_zero(s, len, "external");
  }

  group->begin_process_teardown(process);
  delete process;
  group->finish_process_teardown();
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
