// Copyright (C) 2023 Toitware ApS.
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

#include "heap.h"

#include <limits.h>

#include "flags.h"
#include "heap_report.h"
#include "heap_roots.h"
#include "interpreter.h"
#include "objects_inline.h"
#include "os.h"
#include "primitive.h"
#include "printing.h"
#include "process.h"
#include "scheduler.h"
#include "utils.h"
#include "vm.h"

#ifdef TOIT_ESP32
#include "esp_heap_caps.h"
#endif

namespace toit {

Instance* ObjectHeap::allocate_instance(Smi* class_id) {
  word size = program()->allocation_instance_size_for(class_id);
  TypeTag class_tag = program()->class_tag_for(class_id);
  word result_word = allocate_new_space(size);
  if (!result_word) return null;  // Allocation failure.
  // Initialize object.
  Object* null_object = program()->null_object();
  for (word i = WORD_SIZE; i < size; i += WORD_SIZE) {
    *reinterpret_cast<Object**>(result_word + i) = null_object;
  }
  HeapObject* result = HeapObject::from_address(result_word);
  result->_set_header(class_id, class_tag);
  return Instance::cast(result);
}

Array* ObjectHeap::allocate_array(word length, Object* filler) {
  if (length < 0 || length > Array::max_length_in_process()) return null;
  HeapObject* result = _allocate_raw(Array::allocation_size(length));
  if (result == null) {
    return null;  // Allocation failure.
  }
  // Initialize object.
  result->_set_header(program_, program_->array_class_id());
  Array::cast(result)->_initialize_no_write_barrier(length, filler);
  return Array::cast(result);
}

ByteArray* ObjectHeap::allocate_internal_byte_array(word length) {
  // Byte array should fit within one heap block.
  if (length < 0 || length > ByteArray::max_internal_size_in_process()) return null;
  ByteArray* result = unvoid_cast<ByteArray*>(_allocate_raw(ByteArray::internal_allocation_size(length)));
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program_, program_->byte_array_class_id());
  result->_initialize(length);
  return result;
}

Double* ObjectHeap::allocate_double(double value) {
  HeapObject* result = _allocate_raw(Double::allocation_size());
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program_, program_->double_class_id());
  Double::cast(result)->_initialize(value);
  return Double::cast(result);
}

LargeInteger* ObjectHeap::allocate_large_integer(int64 value) {
  HeapObject* result = _allocate_raw(LargeInteger::allocation_size());
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program_, program_->large_integer_class_id());
  LargeInteger::cast(result)->_initialize(value);
  return LargeInteger::cast(result);
}

String* ObjectHeap::allocate_internal_string(word length) {
  ASSERT(length >= 0);
  ASSERT(length <= String::max_internal_size_in_process());
  HeapObject* result = _allocate_raw(String::internal_allocation_size(length));
  if (result == null) return null;
  // Initialize object.
  Smi* string_id = program()->string_class_id();
  result->_set_header(string_id, program()->class_tag_for(string_id));
  String::cast(result)->_set_length(length);
  String::cast(result)->_raw_set_hash_code(String::NO_HASH_CODE);
  String::MutableBytes bytes(String::cast(result));
  bytes._set_end();
  ASSERT(bytes.length() == length);
  return String::cast(result);
}

bool InitialMemoryManager::allocate() {
  initial_chunk = ObjectMemory::allocate_chunk(null, TOIT_PAGE_SIZE);
  if (!initial_chunk) return false;
  heap_mutex = OS::allocate_mutex(6, "ObjectHeapMutex");
  return heap_mutex != null;
}

InitialMemoryManager::~InitialMemoryManager() {
  if (initial_chunk) {
    ObjectMemory::free_chunk(initial_chunk);
  }
  if (heap_mutex) {
    OS::dispose(heap_mutex);
  }
}

ObjectHeap::ObjectHeap(Program* program, Process* owner, Chunk* initial_chunk, Object** global_variables, Mutex* mutex)
    : program_(program)
    , owner_(owner)
    , two_space_heap_(program, this, initial_chunk)
    , external_memory_(0)
    , total_external_memory_(0)
    , global_variables_(global_variables)
    , mutex_(mutex) {
  if (!initial_chunk) return;
  task_ = allocate_task();
  ASSERT(task_);  // Should not fail, because a newly created heap has at least
                  // enough space for the task structure.
  // Currently the heap is empty and it has one block allocated for objects.
  update_pending_limit();
  limit_ = pending_limit_;
}

static void clean_up_finalizers(FinalizerNodeFifo* list) {
  while (auto finalizer = list->remove_first()) {
    finalizer->heap_dying();
    delete finalizer;
  }
}

// The allocator gives an exact 4096-byte request its own page on ESP32.
// Keep the descriptor outside that page so four 1 KiB buffers fit exactly.
// Slots replace individual malloc-backed finalizer nodes. The only pointers
// into the moving Toit heap are their owner fields.
class ByteArrayPage {
 public:
  static constexpr int SIZE = 4096;
  using Slot = ByteArray::Slot;

  ByteArrayPage(uint8* data, int length) : capacity(SIZE / length) {
    for (int i = 0; i < capacity; i++) {
      slots[i].page = this;
      slots[i].data = data + i * length;
    }
  }

  ~ByteArrayPage() {
    ASSERT(!pinned());
#ifdef TOIT_DEBUG
    memset(slots[0].data, 0xdd, SIZE);
#endif
    free(slots[0].data);
  }

  bool pinned() const {
    for (int i = 0; i < capacity; i++) {
      if (slots[i].pins != 0) return true;
    }
    return false;
  }

  Slot* take(ByteArray* owner) {
    for (int i = 0; i < capacity; i++) {
      Slot* slot = &slots[i];
      if (slot->owner != null) continue;
      ASSERT(slot->pins == 0);
      slot->owner = owner;
      used++;
      owner->_set_external_address(reinterpret_cast<uint8*>(slot));
      owner->_set_external_tag(PooledByteTag);
      return slot;
    }
    UNREACHABLE();
  }

  void release(ByteArray* owner) {
    Slot* slot = owner->slot();
    if (slot->owner != owner || slot->pins != 0) FATAL("Invalid byte array release");
#ifdef TOIT_DEBUG
    memset(slot->data, 0xdd, SIZE / capacity);
#endif
    slot->owner = null;
    used--;
    owner->_initialize_external_memory(0, null, false);
    owner->_set_external_tag(RawByteTag);
  }

  // Pins are strong roots. Unpinned slots are processed only after all
  // objects reachable through Toit finalizers have been marked or copied.
  void visit(RootCallback* cb, bool strong, LivenessOracle* oracle = null) {
    for (int i = 0; i < capacity; i++) {
      Slot& slot = slots[i];
      if (slot.owner == null || (slot.pins != 0) != strong) continue;
      if (oracle && !oracle->is_alive(HeapObject::cast(slot.owner))) {
        release(ByteArray::cast(slot.owner));
      } else {
        cb->do_root(&slot.owner);
      }
    }
  }

  ByteArrayPage* next = null;
  const int capacity;
  int used = 0;
  Slot slots[8];
};

ByteArray::Pin::Pin(ByteArray* array) {
  if (!array->is_pooled()) FATAL("Only pooled byte arrays have slots");
  slot_ = array->slot();
  if (slot_->owner != array || slot_->pins == UINT_MAX) FATAL("Invalid byte array pin");
  slot_->pins++;
}

ByteArray::Pin::~Pin() {
  if (slot_ == null) return;  // Moved.
  ASSERT(slot_->pins != 0);
  slot_->pins--;
  // The process may have exited before the driver completed.
  if (!slot_->owner && !slot_->page->pinned()) delete slot_->page;
}

ByteArray* ObjectHeap::allocate_application_byte_array(word length) {
  if (length == 512 || length == 1024) {
    // Don't reserve a page for a single long-lived buffer. Only check for
    // an existing standalone buffer on entry into a new size class.
    bool demand = byte_pages_[length == 512 ? 0 : 1] != null;
    if (!demand) {
      for (auto node : registered_vm_finalizers_) {
        if (!is_byte_array(node->key())) continue;
        auto array = ByteArray::cast(node->key());
        if (array->has_owned_external_memory() && array->_external_length() == length) {
          demand = true;
          break;
        }
      }
    }
    if (demand) {
      if (auto result = allocate_pooled_byte_array(length)) return result;
    }
  }
  // An individual buffer may still fit when a page would breach the
  // process limit or the allocator cannot provide a contiguous page.
  return owner()->allocate_byte_array(length, true);
}

ByteArray* ObjectHeap::allocate_pooled_byte_array(word length) {
  if (length != 512 && length != 1024) return null;
  ByteArrayPage*& head = byte_pages_[length == 512 ? 0 : 1];
  ByteArrayPage* page = head;
  while (page && page->used == page->capacity) page = page->next;
  if (!page) {
    if (!owner()->should_allow_external_allocation(ByteArrayPage::SIZE)) return null;
    HeapTagScope scope(ITERATE_CUSTOM_TAGS + EXTERNAL_BYTE_ARRAY_MALLOC_TAG);
    auto data = static_cast<uint8*>(malloc(ByteArrayPage::SIZE));
    if (!data) return null;
    page = _new ByteArrayPage(data, length);
    if (!page) {
      free(data);
      return null;
    }
  }
  ByteArray* result = allocate_external_byte_array(length, null, false, false);
  if (!result) {
    if (!page->used) delete page;
    return null;
  }
  if (!page->used) {
    register_external_allocation(ByteArrayPage::SIZE);
    page->next = head;
    head = page;
  }
  auto slot = page->take(result);
  memset(slot->data, 0, length);
  return result;
}

void ObjectHeap::release_pooled_byte_array(ByteArray* array) {
  if (!array->is_pooled()) FATAL("Expected a pooled byte array");
  auto page = array->slot()->page;
  page->release(array);
  if (page->used != 0) return;
  auto link = &byte_pages_[page->capacity == 8 ? 0 : 1];
  while (*link != page) link = &(*link)->next;
  *link = page->next;
  unregister_external_allocation(ByteArrayPage::SIZE);
  delete page;
}

void ObjectHeap::collect_byte_pages(bool compact) {
  for (auto& head : byte_pages_) {
    int holes = 0;
    for (auto link = &head; *link;) {
      auto page = *link;
      if (page->used == 0) {
        *link = page->next;
        unregister_external_allocation(ByteArrayPage::SIZE);
        delete page;
      } else {
        holes += page->capacity - page->used;
        link = &page->next;
      }
    }
    if (!compact || !head || holes < head->capacity) continue;

    // Every evacuated page costs exactly 'capacity' holes, including
    // those on the page itself. Unlink the sources first, so a destination
    // is never evacuated again. No allocation or scratch page is required.
    ByteArrayPage* sources = null;
    for (auto link = &head; *link && holes >= (*link)->capacity;) {
      auto page = *link;
      if (page->used == page->capacity || page->pinned()) {
        link = &page->next;
        continue;
      }
      *link = page->next;
      page->next = sources;
      sources = page;
      holes -= page->capacity;
    }
    auto dest = head;
    while (sources) {
      auto page = sources;
      sources = page->next;
      for (int i = 0; i < page->capacity; i++) {
        auto& slot = page->slots[i];
        if (!slot.owner) continue;
        while (dest->used == dest->capacity) dest = dest->next;
        auto target = dest->take(ByteArray::cast(slot.owner));
        memcpy(target->data, slot.data, ByteArrayPage::SIZE / page->capacity);
      }
      unregister_external_allocation(ByteArrayPage::SIZE);
      delete page;
    }
  }
}

ObjectHeap::~ObjectHeap() {
  // If the process is still linked into the ProcessGroup then this is
  // only called with the scheduler lock.  Once the process has been
  // unlinked, this may be called without the scheduler lock.  We don't
  // use the lock of the ObjectHeap itself for this.  Implicitly called
  // from the destructor of the Process.
  for (auto head : byte_pages_) {
    while (head) {
      auto page = head;
      head = page->next;
      for (int i = 0; i < page->capacity; i++) page->slots[i].owner = null;
      if (!page->pinned()) delete page;
    }
  }
  free(global_variables_);

  clean_up_finalizers(&registered_callback_finalizers_);
  clean_up_finalizers(&runnable_finalizers_);
  clean_up_finalizers(&registered_vm_finalizers_);

  OS::dispose(mutex_);

  ASSERT(object_notifiers_.is_empty());
}

word ObjectHeap::update_pending_limit() {
  word length = two_space_heap_.size() + external_memory_;
  // We call a new GC when the heap size has doubled, in an attempt to do
  // meaningful work before the next GC, but while still not allowing the heap
  // to grow too much when there is garbage to be found.
  word MIN = TOIT_PAGE_SIZE;
  word new_limit = Utils::max(MIN, length * 2);
  if (has_max_heap_size()) {
    // If the user set a max then we feel more justified in using up to that
    // much memory, so we allow the heap to quadruple before the next GC, but
    // limited by the max.
    new_limit = Utils::min(max_heap_size_, new_limit * 2);
  }
  if (gc_target_ > 0) {
    // Collect early while the live set is small. Leave at least two pages
    // of growth above it so that exceeding the target does not cause a GC
    // on every allocation. The hard limit still applies during retries.
    word target = Utils::max(gc_target_, length + 2 * TOIT_PAGE_SIZE);
    new_limit = Utils::min(new_limit, target);
  }
  pending_limit_ = new_limit;
  return new_limit;
}

word ObjectHeap::max_external_allocation() {
  if (!has_limit() && !has_max_heap_size()) return _UNLIMITED_EXPANSION;
  word total = external_memory_ + two_space_heap_.size();
  return limit_ - total;
}

void ObjectHeap::register_external_allocation(word size) {
  if (size == 0) return;
  // Update both current and lifetime external-memory accounting atomically.
  external_memory_ += size;
  total_external_memory_.fetch_add(size, std::memory_order_relaxed);
}

void ObjectHeap::unregister_external_allocation(word size) {
  if (size == 0) return;
  // Overloading on an atomic type makes an atomic += and returns new value.
  uword old_external_memory = external_memory_;
  uword external_memory = external_memory_ -= size;
  USE(old_external_memory);
  USE(external_memory);
  // Check that the external memory does not underflow into 'negative' range.
  // This works even if we allocate so much external memory that we exceed the
  // range of signed 'word'.  This is possible on 32 bit Linux.
  ASSERT(old_external_memory >= external_memory);
}

ByteArray* ObjectHeap::allocate_external_byte_array(word length, uint8* memory, bool dispose, bool clear_content) {
  ByteArray* result = unvoid_cast<ByteArray*>(_allocate_raw(ByteArray::external_allocation_size()));
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program_, program_->byte_array_class_id());
  result->_initialize_external_memory(length, memory, clear_content);
  //  We add a specialized finalizer on the result so we can free the external memory.
  if (dispose) {
    if (Flags::allocation) printf("External memory for byte array %p [length = %" PRIdPTR "] setup for finalization.\n", memory, length);
    Process* process = owner();
    ASSERT(process != null);
    if (!add_vm_finalizer(result)) {
      set_last_allocation_result(ALLOCATION_OUT_OF_MEMORY);
      return null;  // Allocation failure.
    }
  }
  return result;
}

String* ObjectHeap::allocate_external_string(word length, uint8* memory, bool dispose) {
  String* result = unvoid_cast<String*>(_allocate_raw(String::external_allocation_size()));
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program(), program()->string_class_id());
  result->_set_external_length(length);
  result->_raw_set_hash_code(String::NO_HASH_CODE);
  result->_set_external_address(memory);
  ASSERT(!result->content_on_heap());
  if (memory[length] != '\0') {
    // TODO(florian): we should not have '\0' at the end of strings anymore.
    String::MutableBytes bytes(String::cast(result));
    bytes._set_end();
  }
  if (dispose) {
    // Ensure finalizer is created for string with external memory.
    if (Flags::allocation) printf("External memory for string %p [length = %" PRIdPTR "] setup for finalization.\n", memory, length);
    Process* process = owner();
    ASSERT(process != null);
    if (!add_vm_finalizer(result)) {
      set_last_allocation_result(ALLOCATION_OUT_OF_MEMORY);
      return null;  // Allocation failure.
    }
  }
  return result;
}

Task* ObjectHeap::allocate_task() {
  // First allocate the stack.
  Stack* stack = allocate_stack(Stack::initial_length());
  if (stack == null) return null;  // Allocation failure.
  // Then allocate the task.
  Smi* task_id = program()->task_class_id();
  Task* result = unvoid_cast<Task*>(allocate_instance(task_id));
  if (result == null) return null;  // Allocation failure.
  Task::cast(result)->_initialize(stack, Smi::from(owner()->next_task_id()));
  int fields = Instance::fields_from_size(program()->instance_size_for(result));
  for (int i = Task::ID_INDEX + 1; i < fields; i++) {
    result->at_put(i, program()->null_object());
  }
  return result;
}

Stack* ObjectHeap::allocate_stack(word length) {
  word size = Stack::allocation_size(length);
  Stack* result = unvoid_cast<Stack*>(_allocate_raw(size));
  if (result == null) return null;  // Allocation failure.
  // Initialize object.
  result->_set_header(program(), program()->stack_class_id());
  Stack::cast(result)->_initialize(length);
  return result;
}

void ObjectHeap::iterate_roots(RootCallback* callback) {
  for (auto head : byte_pages_) {
    for (auto page = head; page; page = page->next) page->visit(callback, true);
  }
  // Process the roots in the object heap.
  callback->do_root(reinterpret_cast<Object**>(&task_));
  callback->do_roots(global_variables_, program()->global_variables.length());
  for (auto root : external_roots_) callback->do_roots(root->slot(), 1);

  // Process roots in the object_notifiers_ list.
  for (ObjectNotifier* n : object_notifiers_) n->roots_do(callback);
}

void ObjectHeap::iterate_chunks(void* context, process_chunk_callback_t* callback) {
  Locker locker(mutex_);
  two_space_heap_.iterate_chunks(context, callback);
}

GcType ObjectHeap::gc(bool try_hard) {
  Locker locker(mutex_);
  GcType type = two_space_heap_.collect_new_space(try_hard);
  collect_byte_pages(try_hard || type != NEW_SPACE_GC);
  gc_count_++;
  if (type != NEW_SPACE_GC) {
    full_gc_count_++;
    if (type == COMPACTING_GC) full_compacting_gc_count_++;
    // Update the pending limit that will be installed after the current
    // primitive (that caused the GC) completes.
    update_pending_limit();
    // Use only the hard limit for the rest of this primitive.  We don't want to
    // trigger any heuristic GCs before the primitive is over or we might cause a
    // triple GC, which throws an exception.
    limit_ = max_heap_size_;
  }
  // Will be cleared again immediately if the GC succeeded in freeing up enough
  // to complete the primitive.
  retrying_primitive_ = true;
  return type;
}

// Install a new allocation limit at the end of a primitive that caused a GC.
void ObjectHeap::install_heap_limit() {
  word total = external_memory_ + two_space_heap_.size();
  if (total > pending_limit_) {
    // If we already went over the heuristic limit that triggers a new GC we set
    // a flag that means the next scavenge won't promote into old space.
    two_space_heap_.set_promotion_failed();
  }
  limit_ = pending_limit_;
}

void ObjectHeap::process_registered_callback_finalizers(RootCallback* ss, LivenessOracle* from_space) {
  process_registered_finalizers_helper(&registered_callback_finalizers_, ss, from_space, false);
}

void ObjectHeap::process_registered_vm_finalizers(RootCallback* ss, LivenessOracle* from_space) {
  for (auto head : byte_pages_) {
    for (auto page = head; page; page = page->next) page->visit(ss, false, from_space);
  }
  process_registered_finalizers_helper(&registered_vm_finalizers_, ss, from_space, false);
}

void ObjectHeap::process_finalizer_queue(RootCallback* ss, LivenessOracle* from_space) {
  process_registered_finalizers_helper(&runnable_finalizers_, ss, from_space, true);
}

void ObjectHeap::process_registered_finalizers_helper(FinalizerNodeFifo* list, RootCallback* ss, LivenessOracle* from_space, bool in_closure_queue) {
  list->remove_wherever([ss, from_space, in_closure_queue](FinalizerNode* node) -> bool {
    return node->weak_processing(in_closure_queue, ss, from_space);
  });
}

void ObjectHeap::iterate_finalization_roots(RootCallback* cb) {
  for (auto head : byte_pages_) {
    for (auto page = head; page; page = page->next) page->visit(cb, false);
  }
  for (auto finalizer : registered_callback_finalizers_) finalizer->roots_do(cb);
  for (auto finalizer : registered_vm_finalizers_) finalizer->roots_do(cb);
  for (auto finalizer : runnable_finalizers_) finalizer->roots_do(cb);
}

bool ObjectHeap::add_callable_finalizer(Instance* key, Object* lambda, bool weak_map) {
  // We should already have checked whether the object already has the bit set.
  // It may be on the finalizer list because we remove finalizers by unsetting
  // the bit, but we don't traverse and clean the list before the next GC.
  ASSERT(!key->has_active_finalizer());
  CallableFinalizerNode* node;
  if (weak_map) {
    ASSERT(!key->can_be_toit_finalized(program()));
    ASSERT(!key->has_active_finalizer());
    node = _new WeakMapFinalizerNode(key, lambda, this);
  } else {
    ASSERT(key->can_be_toit_finalized(program()));
    ASSERT(!key->has_active_finalizer());
    node = _new ToitFinalizerNode(key, lambda, this);
  }
  if (node == null) return false;  // Allocation failed.
  // Add it at the head of the list in case there is an old "removed" finalizer
  // lower down on the list, waiting to be unlinked at the next GC.
  registered_callback_finalizers_.prepend(node);
  key->set_has_active_finalizer();
  return true;
}

void ObjectHeap::remove_callable_finalizer(Instance* key) {
  // Unlink the node now instead of at the next GC. Otherwise a program that
  // adds and removes a finalizer in a loop without allocating grows the list
  // (malloced memory) without bound, and the nodes of a key that gets a new
  // finalizer before the next GC stay on the list for as long as the key
  // lives, since the GC only looks at the key's finalizer bit.
  registered_callback_finalizers_.remove_wherever([key](FinalizerNode* node) -> bool {
    if (node->key() != key) return false;
    delete node;
    return true;
  });
  key->clear_has_active_finalizer();
}

bool ObjectHeap::add_vm_finalizer(HeapObject* key) {
  ASSERT(!key->can_be_toit_finalized(program()));
  // We should already have checked whether the object is already registered.
  auto node = _new VmFinalizerNode(key, this);
  if (node == null) return false;  // Allocation failed.
  registered_vm_finalizers_.append(node);
  key->set_has_active_finalizer();
  return true;
}

Object* ObjectHeap::next_finalizer_to_run() {
  ToitFinalizerNode* node = static_cast<ToitFinalizerNode*>(runnable_finalizers_.remove_first());
  if (node == null) {
    return program()->null_object();
  }

  Object* result = node->lambda();
  if (node->keep_after_callback()) {
    registered_callback_finalizers_.prepend(node);
  } else {
    delete node;
  }
  return result;
}

ObjectNotifier::ObjectNotifier(Process* process, Object* object)
    : process_(process)
    , object_(object)
    , message_(null) {
  process_->object_heap()->object_notifiers_.prepend(this);
}

ObjectNotifier::~ObjectNotifier() {
  unlink();
  if (message_ && message_->clear_object_notifier()) delete message_;
}

void ObjectNotifier::roots_do(RootCallback* cb) {
  cb->do_root(reinterpret_cast<Object**>(&object_));
}

}
