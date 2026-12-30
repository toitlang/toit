// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Regression test for the used-bytes count of the sandbox collector's copying
// mode (src/sandbox_gc.cc, TwoSpaceHeap::copying_allocate_slow): when the
// page provider refuses a new page, the allocation fails and the current page
// stays the one allocated in, so the used bytes (TwoSpaceHeap::new_space_used:
// the closed pages' bytes plus the current page up to the top) are as they
// were. The slow path once added the current page's used bytes to the closed
// pages' bytes before asking for the page and did not take them back on this
// failure: ObjectHeap::bytes_allocated (process stats) counted that page
// twice, once more after each further refusal, and the lifetime count
// (ObjectHeap::total_bytes_allocated) kept the extra bytes for good.
//
// The page provider is made to refuse by taking every page of the host's heap
// range (OS::allocate_pages) before the allocations.

#include <stdio.h>
#include <stdlib.h>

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

#ifdef TOIT_SANDBOX_RUST_GC

static int failures = 0;

static void run(Program* program) {
  ProcessGroup* group = ProcessGroup::create(1, program);
  InitialMemoryManager manager;
  if (!manager.allocate()) FATAL("no memory");
  manager.global_variables = program->global_variables.copy();
  Process* process = _new Process(program, group, null, &manager);
  ObjectHeap* heap = process->object_heap();
  heap->set_max_heap_size(0);
  heap->update_pending_limit();
  heap->leave_primitive();
  TwoSpaceHeap* space = &heap->two_space_heap_;  // -fno-access-control.
  if (!space->is_copying()) FATAL("the heap is not in the copying mode (TOIT_SANDBOX_GC=rust-inplace-all)");

  // Take every page the host's heap range has left (the VM forbids a
  // throwing new: a malloc'ed list).
  uword capacity = OS::get_heap_memory_range().size / TOIT_PAGE_SIZE;
  void** hoard = static_cast<void**>(malloc(capacity * sizeof(void*)));
  if (hoard == null) FATAL("no memory for the page list");
  uword hoarded = 0;
  while (hoarded < capacity) {
    void* page = OS::allocate_pages(TOIT_PAGE_SIZE);
    if (page == null) break;
    hoard[hoarded++] = page;
  }
  if (ObjectMemory::allocate_chunk(null, TOIT_PAGE_SIZE) != null) FATAL("a page is still available");

  // Allocate until the current page is full and further allocations are
  // refused (each refusal asks the page provider again).
  const int WANTED_REFUSALS = 3;
  int refused = 0;
  for (int i = 0; i < 100000 && refused < WANTED_REFUSALS; i++) {
    int64 used_before = heap->bytes_allocated();
    int64 total_before = heap->total_bytes_allocated();
    word new_space_before = space->new_space_used();
    ByteArray* array = process->allocate_byte_array(200, false);
    if (array != null) continue;
    refused++;
    if (space->new_space_used() != new_space_before) {
      printf("FAIL (refusal %d): new_space_used %zd, was %zd\n", refused,
             static_cast<ssize_t>(space->new_space_used()), static_cast<ssize_t>(new_space_before));
      failures++;
    }
    if (heap->bytes_allocated() != used_before) {
      printf("FAIL (refusal %d): bytes_allocated %lld, was %lld\n", refused,
             static_cast<long long>(heap->bytes_allocated()), static_cast<long long>(used_before));
      failures++;
    }
    if (heap->total_bytes_allocated() != total_before) {
      printf("FAIL (refusal %d): total_bytes_allocated %lld, was %lld\n", refused,
             static_cast<long long>(heap->total_bytes_allocated()), static_cast<long long>(total_before));
      failures++;
    }
  }
  if (refused != WANTED_REFUSALS) FATAL("the allocations were not refused");

  for (uword i = 0; i < hoarded; i++) OS::free_pages(hoard[i], TOIT_PAGE_SIZE);
  free(hoard);

  // A collection does not change the lifetime count (TwoSpaceHeap::collect
  // moves the used bytes it frees into it), and the used bytes are at most
  // the pages' bytes.
  int64 total_before_gc = heap->total_bytes_allocated();
  heap->gc(false);
  if (heap->total_bytes_allocated() != total_before_gc) {
    printf("FAIL (collection): total_bytes_allocated %lld, was %lld\n",
           static_cast<long long>(heap->total_bytes_allocated()), static_cast<long long>(total_before_gc));
    failures++;
  }
  if (static_cast<uword>(space->new_space_used()) > space->size()) {
    printf("FAIL (collection): new_space_used %zd above the pages' %zu bytes\n",
           static_cast<ssize_t>(space->new_space_used()), static_cast<size_t>(space->size()));
    failures++;
  }

  group->begin_process_teardown(process);
  delete process;
  group->finish_process_teardown();
  delete group;
}

#endif  // TOIT_SANDBOX_RUST_GC

}  // namespace toit

int main(int argc, char** argv) {
  using namespace toit;
  if (argc != 2) FATAL("expected fixture source");
#ifndef TOIT_SANDBOX_RUST_GC
  printf("SKIP: the VM is built without TOIT_SANDBOX_RUST_GC\n");
  return 0;
#else
  // Every process's heap in the proved collector's copying mode (read when
  // the first heap is made).
  setenv("TOIT_SANDBOX_GC", "rust-inplace-all", 1);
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
  printf("passed\n");
  return 0;
#endif
}
