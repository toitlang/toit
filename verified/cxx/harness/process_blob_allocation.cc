// Copyright (C) 2026 Toit contributors.

#include "prelude.h"
#ifdef CXXV_ESP32_CONFIG
#include "device_esp32.h"
#endif
static void* reserve_bytes(size_t);
static void release_bytes(void*);
static void* zero_external_string(void*, int, size_t);
#define private public
#define protected public
#define malloc reserve_bytes
#define free release_bytes
#include "process.h"
#undef malloc
#undef free
#define memset zero_external_string
#include "process.cc"
#undef memset
#include "interpreter_v2.cc"
#undef protected
#undef private

using namespace toit;
extern Process process_under_test;
extern String string_header;
extern ByteArray array_header;
static word length, quota, cost, charged;
static bool string;
static uint8* memory;
static bool malloc_fails, header_fails;
static unsigned internal, external, limits, requests, releases, charges, refunds, string_clears;

static void* zero_external_string(void* p, int value, size_t n) {
  CXXV_ASSERT(string && memory != nullptr && p == memory && value == 0 &&
              n == static_cast<uword>(length) && !string_clears,
              "clear the admitted external string payload before publishing");
  ++string_clears;
  return p;
}

static void* reserve_bytes(size_t n) {
  CXXV_ASSERT(limits == 1 && cost >= 0 && cost <= quota && !requests &&
              n == static_cast<uword>(cost == 0 ? 1 : cost),
              "reserve the admitted storage, including padding for an empty external array");
  ++requests;
  if (malloc_fails) return nullptr;
  memory = static_cast<uint8*>(malloc(n));
  CXXV_ASSUME(memory != nullptr);
  if (string) memory[length] = 42;
  return memory;
}
static void release_bytes(void* p) {
  CXXV_ASSERT(p == memory && charged == cost && !releases && external && header_fails,
              "release the reserved bytes on header failure");
  ++releases;
  free(p);
}

word ObjectHeap::max_external_allocation() {
  CXXV_ASSERT(this == process_under_test.object_heap(), "consult the requesting process quota");
  ++limits;
  return quota;
}
void ObjectHeap::register_external_allocation(word n) {
  CXXV_ASSERT(this == process_under_test.object_heap() && memory && n == cost && !charges, "charge the complete reservation");
  ++charges;
  charged = n;
}
void ObjectHeap::unregister_external_allocation(word n) {
  CXXV_ASSERT(this == process_under_test.object_heap() && releases == 1 && n == charged && !refunds, "refund the same reservation");
  ++refunds;
  charged = 0;
}
String* ObjectHeap::allocate_internal_string(word n) {
  CXXV_ASSERT(this == process_under_test.object_heap() && string && n == length && !internal, "pass the original length to internal allocation");
  ++internal;
  return header_fails ? nullptr : &string_header;
}
String* ObjectHeap::allocate_external_string(word n, uint8* p, bool dispose) {
  CXXV_ASSERT(this == process_under_test.object_heap() && string && n == length && p == memory && p[n] == 0 &&
              string_clears == 1 && charged == n + 1 && dispose && !external,
              "publish the terminated, charged buffer with disposal enabled");
  ++external;
  return header_fails ? nullptr : &string_header;
}

ByteArray* ObjectHeap::allocate_internal_byte_array(word n) {
  CXXV_ASSERT(this == process_under_test.object_heap() && !string && n == length && !internal,
              "pass the original array length to internal allocation");
  ++internal;
  return header_fails ? nullptr : &array_header;
}
ByteArray* ObjectHeap::allocate_external_byte_array(word n, uint8* p, bool dispose, bool clear) {
  CXXV_ASSERT(this == process_under_test.object_heap() && !string && n == length && p == memory &&
              charged == n && dispose && clear && !external, "request a cleared, owned external array of the charged length");
  ++external;
  return header_fails ? nullptr : &array_header;
}

int main() {
#ifdef CXXV_ESP32_CONFIG
  // The ESP32 configuration (ILP32-esp32, device_esp32.h): the floor
  // settings are the Kconfig values (H-KCFG), the free system heap is
  // heap_caps_get_free_size's (H-CAPS); no simulated system heap.
  cxxv_esp32_setup();
  // The floor applies to a sandboxed process (Process::sandbox_heap_room):
  // the process has a policy of either kind. (On the hosts the floor is off,
  // -Xsandbox_heap_floor 0, and the policy is not read.)
  static PrimitivePolicy policy;
  policy.kind_ = nondet_bool() ? PrimitivePolicy::UNTRUSTED : PrimitivePolicy::TRUSTED;
  *const_cast<const PrimitivePolicy**>(&process_under_test.policy_) = &policy;
  unsigned reads_before = cxxv_free_reads;
#endif
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  length = nondet_word();
  quota = nondet_word();
  malloc_fails = nondet_bool();
  header_fails = nondet_bool();
  string = nondet_bool();
  bool from_core = nondet_bool();
  bool force_external = !from_core && nondet_bool();
  // The core's entry points also return 0 above V2_MAX_BLOB_LENGTH (the
  // heap models' blob bound, 2^62 - 1 or 2^30 - 1) without allocating.
  bool valid = length >= 0 && (!string || length < INTPTR_MAX) &&
               (!from_core || static_cast<uword>(length) <= UINTPTR_MAX / 4);
  cost = valid ? length + int(string) : -1;
  HeapObject* result;
  HeapObject* expected;
  if (string) {
    result = from_core
        ? reinterpret_cast<HeapObject*>(toit_v2_try_allocate_string(&process_under_test, static_cast<uword>(length)))
        : process_under_test.allocate_string(length);
    expected = &string_header;
  } else {
    result = from_core
        ? reinterpret_cast<HeapObject*>(toit_v2_try_allocate_byte_array(&process_under_test, static_cast<uword>(length)))
        : process_under_test.allocate_byte_array(length, force_external);
    expected = &array_header;
  }
  bool in_heap = valid && (string ? length <= String::max_internal_size_in_process() :
                           !force_external && length <= ByteArray::max_internal_size_in_process());
  bool outside = valid && !in_heap;
  bool floor_room = true;
#ifdef CXXV_ESP32_CONFIG
  // The device's floor (AllocationManager::alloc, after the quota): a
  // sandboxed process's buffer must leave the floor and the growth headroom
  // free in the free system heap it read once for it (H-CAPS: any value).
  word floor = static_cast<word>(cxxv_sandbox_heap_floor_kb) * KB;
  word mark = floor + static_cast<word>(cxxv_sandbox_growth_headroom_kb) * KB;
  bool floor_read = outside && cost <= quota && policy.is_untrusted() && floor > 0;
  CXXV_ASSERT(cxxv_free_reads == reads_before + unsigned(floor_read),
              "read the free system heap once for a sandboxed external buffer");
  if (floor_read) {
    word room = cxxv_last_free_read > mark ? cxxv_last_free_read - mark : 0;
    floor_room = cost <= room;
  }
#endif
  bool admitted = outside && cost <= quota && floor_room;
  bool allocated = admitted && !malloc_fails;
  bool published = allocated && !header_fails;
  CXXV_ASSERT(internal == unsigned(in_heap) && limits == unsigned(outside) &&
              requests == unsigned(admitted) && external == unsigned(allocated), "select exactly the valid allocation path");
  CXXV_ASSERT(result == ((in_heap && !header_fails) || published ? expected : nullptr),
              "report allocation failure or the actual resulting header");
  CXXV_ASSERT(charges == unsigned(allocated) && refunds == unsigned(allocated && header_fails) &&
              releases == refunds && charged == (published ? cost : 0), "balance ownership and quota on every return");
  if (published) free(memory);  // The modeled VM header owns the payload at return.
}
