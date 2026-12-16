// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

#include <string.h>
#include <utility>

#include "../../src/top.h"
#include "../../src/compiler/compiler.h"
#include "../../src/flash_registry.h"
#include "../../src/heap.h"
#include "../../src/messaging.h"
#include "../../src/mutex.h"
#include "../../src/objects_inline.h"
#include "../../src/os.h"
#include "../../src/process.h"
#include "../../src/process_group.h"
#include "../../src/scheduler.h"
#include "../../src/snapshot.h"
#include "../../src/vm.h"

namespace toit {

static constexpr int PAGE_BYTES = 4096;
static constexpr int TEST_PAGES = 4;
static constexpr int MAX_ARRAYS = TEST_PAGES * PAGE_BYTES / 512;

static ByteArray* new_array(ObjectHeap* heap, word length, uint8 value) {
  ByteArray* array = heap->allocate_pooled_byte_array(length);
  if (array == null || !array->is_pooled()) FATAL("pooled allocation failed");
  ByteArray::Bytes bytes(array);
  if (bytes.length() != length) FATAL("wrong pooled array length");
  memset(bytes.borrowed_address(), value, length);
  return array;
}

static void check_bytes(const uint8* bytes, word length, uint8 value) {
  for (word i = 0; i < length; i++) {
    if (bytes[i] != value) FATAL("pooled array contents changed");
  }
}

static void check_pages(ObjectHeap* heap, uword baseline, int pages) {
  if (heap->external_memory() != baseline + pages * PAGE_BYTES) {
    FATAL("expected %d pool pages, external memory changed from %" PRIuPTR " to %" PRIuPTR,
          pages, baseline, heap->external_memory());
  }
}

static void test_small_limit(ObjectHeap* heap, word length) {
  // Leave room for two individual buffers but less than one page.
  heap->gc(true);
  uword baseline = heap->external_memory();
  heap->set_max_heap_size(heap->bytes_reserved() + 2 * length);
  heap->gc(true);
  for (int i = 0; i < 2; i++) {
    auto array = heap->allocate_application_byte_array(length);
    if (!array || !array->has_owned_external_memory()) FATAL("missing standalone fallback");
  }
  if (heap->external_memory() != baseline + 2 * length) FATAL("incorrect fallback accounting");
  heap->set_max_heap_size(0);
  heap->gc(true);
  check_pages(heap, baseline, 0);
}

static void test_transfer(ObjectHeap* heap, word length) {
  uword baseline = heap->external_memory();
  auto single = heap->allocate_application_byte_array(length);
  if (!single || !single->has_owned_external_memory()) FATAL("isolated buffer reserved a page");
  auto array = heap->allocate_application_byte_array(length);
  if (!array || !array->is_pooled()) FATAL("second allocation did not use the pool");
  memset(ByteArray::Bytes(array).borrowed_address(), 42, length);
  auto send = [&](bool commit) {
    MessageEncoder size(heap->owner(), null);
    if (!size.encode(array)) FATAL("size pass failed");
    MessageEncoder encoder(heap->owner(), static_cast<uint8*>(malloc(size.size())));
    if (!encoder.encode(array) || encoder.size() != size.size()) FATAL("encode failed");
    if (commit) {
      // Discard without decoding. The message must own standalone memory.
      SystemMessage message(1, 1, 1, &encoder);
    }
  };
  send(false);
  if (!array->is_pooled()) FATAL("uncommitted transfer consumed the array");
  {
    ByteArray::Pin pin(array);
    send(true);
    if (!array->is_pinned()) FATAL("transfer detached a pinned slot");
    check_bytes(pin.pinned_address(), length, 42);
  }
  send(true);
  if (array->is_pooled() || ByteArray::Bytes(array).length() != 0) FATAL("sender still owns the slot");
  if (heap->external_memory() != baseline + length) FATAL("empty page retained");
  heap->gc(true);
  check_pages(heap, baseline, 0);
}

static void test_compaction(ObjectHeap* heap, word length) {
  uword baseline = heap->external_memory();
  int array_count = TEST_PAGES * PAGE_BYTES / length;
  struct {
    HeapRoot root{null};
    uword original_address;
  } arrays[MAX_ARRAYS];

  for (int i = 0; i < array_count; i++) {
    ByteArray* array = new_array(heap, length, i + 1);
    arrays[i].root = array;
    heap->add_external_root(&arrays[i].root);
    arrays[i].original_address = reinterpret_cast<uword>(ByteArray::Bytes(array).borrowed_address());
  }
  check_pages(heap, baseline, TEST_PAGES);

  // Leave half the slots occupied on every page.
  for (int i = 1; i < array_count; i += 2) heap->remove_external_root(&arrays[i].root);
  heap->gc(true);
  check_pages(heap, baseline, TEST_PAGES / 2);

  bool moved = false;
  for (int i = 0; i < array_count; i += 2) {
    ByteArray* array = ByteArray::cast(*arrays[i].root);
    ByteArray::Bytes bytes(array);
    if (!array->is_pooled() || bytes.length() != length) FATAL("wrong compacted array representation");
    check_bytes(bytes.borrowed_address(), bytes.length(), i + 1);
    if (reinterpret_cast<uword>(bytes.borrowed_address()) != arrays[i].original_address) moved = true;
    heap->remove_external_root(&arrays[i].root);
  }
  if (!moved) FATAL("compaction did not move any pooled buffers");
  heap->gc(true);
  check_pages(heap, baseline, 0);
}

static void test_pins(ObjectHeap* heap, word length) {
  uword baseline = heap->external_memory();
  HeapRoot first(new_array(heap, length, 1));
  heap->add_external_root(&first);
  for (int i = 1; i < PAGE_BYTES / length; i++) new_array(heap, length, 2);
  HeapRoot second(new_array(heap, length, 3));
  heap->add_external_root(&second);
  check_pages(heap, baseline, 2);

  {
    ByteArray::Pin first_pin(ByteArray::cast(*first));
    ByteArray::Pin pin(std::move(first_pin));
    uint8* first_pinned_address = pin.pinned_address();
    {
      ByteArray::Pin another_pin(ByteArray::cast(*first));
      if (another_pin.pinned_address() != first_pinned_address) FATAL("pins have different addresses");
    }
    if (!ByteArray::cast(*first)->is_pinned()) FATAL("destroying one pin released another");
    heap->remove_external_root(&first);

    {
      ByteArray::Pin second_pin(ByteArray::cast(*second));
      uint8* second_pinned_address = second_pin.pinned_address();
      heap->gc(true);
      check_pages(heap, baseline, 2);
      if (pin.pinned_address() != first_pinned_address || second_pin.pinned_address() != second_pinned_address) {
        FATAL("compaction moved a pinned buffer");
      }
      check_bytes(first_pinned_address, length, 1);
      check_bytes(second_pinned_address, length, 3);

      bool found_pinned_owner = false;
      heap->do_objects([&](HeapObject* object) {
        if (!is_byte_array(object)) return;
        ByteArray* array = ByteArray::cast(object);
        if (array->is_pinned() && ByteArray::Bytes(array).borrowed_address() == first_pinned_address) found_pinned_owner = true;
      });
      if (!found_pinned_owner) FATAL("pin did not keep its owner alive");
    }

    if (ByteArray::cast(*second)->is_pinned()) FATAL("array stayed pinned after releasing its pin");
    heap->remove_external_root(&second);
    heap->gc(true);
    check_pages(heap, baseline, 1);
    if (pin.pinned_address() != first_pinned_address) FATAL("compaction moved a pinned buffer");
    check_bytes(first_pinned_address, length, 1);
  }

  heap->gc(true);
  check_pages(heap, baseline, 0);
}

class ProcessTest {
 public:
  static void run(Program* program, Scheduler* scheduler) {
    ProcessGroup* group = ProcessGroup::create(scheduler->next_group_id(), program);
    InitialMemoryManager memory;
    if (!memory.allocate()) FATAL("could not allocate process heap");
    memory.global_variables = program->global_variables.copy();
    Process* process;
    {
      Locker locker(scheduler->mutex_);
      process = _new Process(program, group, null, &memory);
    }
    ObjectHeap* heap = process->object_heap();
    for (word length : {512, 1024}) {
      test_small_limit(heap, length);
      test_transfer(heap, length);
      test_compaction(heap, length);
      test_pins(heap, length);
    }

    // A native driver can retain a pin after the process has terminated.
    ByteArray::Pin pin(new_array(heap, 512, 42));
    uint8* pinned_address = pin.pinned_address();
    {
      Locker locker(scheduler->mutex_);
      group->remove(process);
    }
    delete process;
    delete group;
    if (pin.pinned_address() != pinned_address) FATAL("process teardown moved a pinned buffer");
    check_bytes(pinned_address, 512, 42);
  }
};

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
    ProcessTest::run(image.program(), vm.scheduler());
    image.release();
  }
  free(bundle.buffer());
  ObjectMemory::tear_down();
  OS::tear_down();
  FlashRegistry::tear_down();
  return 0;
}
