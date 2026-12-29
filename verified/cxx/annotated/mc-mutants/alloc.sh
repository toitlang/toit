# Copyright (C) 2026 Toit contributors.
#
# The mutants of the allocation model-checker families (sourced by run.sh at
# the end of its first phase): the external-memory accounting, the object
# allocators of the process heap (strings, byte arrays, boxed numbers,
# instances, tasks and their stacks), the old space's chunk expansion,
# installation and retry, the task-id limit, the free lists, the finalizer
# headers and queues, the chunk list and the devices' chunk admission. Each
# mutant runs in the family's own configurations (LP64, ILP32 and one
# device variant where the family has one) with the family's options.
#
# Families whose run.sh function extracts an input from src/ (an awk
# extraction into $ACXX_WORK/...) get it from the mutated copy through
# MUTANT_PREPARE: the alloc_*_inc functions below repeat the family's
# extraction on {SRC}, and alloc_prepared_mutant passes the prepared
# directory as the family's -I.

# alloc_extra ABI: the variant's own flags (ILP32-4k: the devices' 4 KB pages).
alloc_extra() {
  if [ "$1" = ILP32-4k ]; then echo -DTOIT_HOST_SMALL_PAGES; fi
}

# alloc_instance_inc SRC INC: the inputs of instance-allocation and of the
# allocate_task families (instance_allocation in run.sh): heap.cc with the
# instance field fill observed, and the old space's constructor and bump
# allocator.
alloc_instance_inc() {
  local src="$1" inc="$2"
  rm -rf "$inc" && mkdir -p "$inc" || return 1
  awk '{ replaced += sub(/Utils::fill_words<Object\*>\(fields,/, "apply_field_fill(fields,"); print }
       END { if (replaced != 1) exit 1 }' "$src/heap.cc" > "$inc/instance_heap.inc" || return 1
  awk '/^OldSpace::OldSpace\(/ { ctor=1; ctors++ }
       /^uword OldSpace::allocate\(/ { alloc=1; allocs++ }
       ctor || alloc { print }
       ctor && /\{\}$/ { ctor=0 }
       alloc && /^}/ { alloc=0 }
       END { if (ctors != 1 || allocs != 1 || ctor || alloc) exit 1 }' \
    "$src/third_party/dartino/object_memory_mark_sweep.cc" > "$inc/task_old_bump.inc"
}

# alloc_old_chunk_expansion_inc SRC INC: the input of old-chunk-expansion
# (old_chunk_expansion in run.sh).
alloc_old_chunk_expansion_inc() {
  local src="$1" inc="$2"
  rm -rf "$inc" && mkdir -p "$inc" || return 1
  awk '/^OldSpace::OldSpace\(/ { ctor=1; found++ }
       ctor { print; if (/\{\}$/) ctor=0; next }
       /^static uword promotion_chunk_size\(|^uword OldSpace::allocate_in_new_chunk\(/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       /^uword OldSpace::used\(\) const \{.*}$/ { print; found++ }
       END { if (found != 4 || active || ctor) exit 1 }' \
    "$src/third_party/dartino/object_memory_mark_sweep.cc" > "$inc/old_chunk_expansion.inc"
}

# alloc_neuter_inc SRC INC: the input of byte-array-neuter (encoder_handoff
# in run.sh).
alloc_neuter_inc() {
  local src="$1" inc="$2"
  rm -rf "$inc" && mkdir -p "$inc" || return 1
  awk '/^uint8\* ByteArray::neuter\(/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (found != 1 || active) exit 1 }' "$src/objects_runtime.cc" > "$inc/byte_array_neuter.inc"
}

# alloc_chunk_admission_inc SRC INC: the input of freertos-chunk-admission
# (freertos_chunk_admission in run.sh).
alloc_chunk_admission_inc() {
  local src="$1" inc="$2"
  rm -rf "$inc" && mkdir -p "$inc" || return 1
  awk '/^Chunk\* ObjectMemory::allocate_chunk\(/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (found != 1 || active) exit 1 }' "$src/third_party/dartino/object_memory.cc" > "$inc/chunk_admission.inc"
}

# alloc_prepared_mutant PREPARE NAME ABI BITS HARNESS FILE PROPERTY FROM TO
# [OPTIONS...]: cpp_violation with the inputs PREPARE makes from the mutated
# copy of src/, passed as the family's -I (before the family's other options).
alloc_prepared_mutant() {
  local prepare="$1" job="$2" abi="$3" bits="$4"
  shift
  local inc="$ACXX_WORK/mutant-inc/$job-$(abi_tag "$abi" "$bits")"
  local head=("$1" "$2" "$3" "$4" "$5" "$6" "$7" "$8")
  shift 8
  MUTANT_PREPARE="$prepare {SRC} $inc" cpp_violation "${head[@]}" "-I$inc" "$@"
}

# The tiers (README, "Mutation coverage"): the mutants of the families
# behind the heap quota (external accounting, external and internal blobs,
# instances, boxed numbers, byte arrays, the old space's expansion
# allowance) run in the fast tier; the others (old-chunk installation,
# old-space retry, tasks, finalizers, free lists, chunk iteration, the
# FreeRTOS admission) in the slow tier's mutant pass (MUTANT_PASS,
# run.sh --slow-mutants).
for alloc_abi in LP64:64 ILP32:32 ILP32-4k:32; do
  MUTANT_PASS=
  alloc_a="${alloc_abi%:*}" alloc_b="${alloc_abi#*:}"
  alloc_x=($(alloc_extra "$alloc_a"))

  # external-accounting. A release that reads the counter instead of
  # subtracting from it (the refund dropped): the live external bytes stay
  # charged after the memory is freed.
  spawn cpp_violation external-accounting-refund-dropped "$alloc_a" "$alloc_b" external_accounting heap.cc \
    "unregister removes the exact external size" \
    "uword before = external_memory_.fetch_sub(released);" "uword before = external_memory_.load();" \
    "${alloc_x[@]}"
  # A registration that no longer counts the lifetime bytes.
  spawn cpp_violation external-accounting-lifetime-dropped "$alloc_a" "$alloc_b" external_accounting heap.cc \
    "registration updates lifetime bytes modulo 2^64" \
    $'  total_external_memory_.fetch_add(size, std::memory_order_relaxed);\n' "" \
    "${alloc_x[@]}"

  # external-accounting-threads. The live counter updated by a load and a
  # store instead of one atomic addition: a release on another thread
  # between them is lost.
  spawn cpp_violation external-accounting-threads-lost-update "$alloc_a" "$alloc_b" external_accounting_threads heap.cc \
    "concurrent registration and release preserve both changes" \
    "external_memory_.fetch_add(static_cast<uword>(size));" \
    "external_memory_.store(external_memory_.load() + static_cast<uword>(size));" \
    "${alloc_x[@]}"

  # external-blob-allocation. An external byte array whose finalizer node
  # cannot be allocated returns null without recording the out-of-memory
  # result (the primitive then throws instead of collecting and retrying).
  spawn cpp_violation external-blob-allocation-oom-unrecorded "$alloc_a" "$alloc_b" external_blob_allocation heap.cc \
    "record finalizer allocation failure" \
    $'    node = _new VmFinalizerNode(null, this);\n    if (node == null) {\n      set_last_allocation_result(ALLOCATION_OUT_OF_MEMORY);\n      return null;  // Allocation failure.\n    }\n  }\n  ByteArray* result' \
    $'    node = _new VmFinalizerNode(null, this);\n    if (node == null) {\n      return null;  // Allocation failure.\n    }\n  }\n  ByteArray* result' \
    "${alloc_x[@]}"
  # The former order (src/heap.cc before core-store-frame-2's B2): the
  # string's header reserved before its finalizer node, so a refused node
  # returns null with a new object already in the heap.
  spawn cpp_violation external-blob-allocation-header-before-node "$alloc_a" "$alloc_b" external_blob_allocation heap.cc \
    "a failed allocation leaves no object in the heap" \
    $'  VmFinalizerNode* node = null;\n  if (dispose) {\n    node = _new VmFinalizerNode(null, this);\n    if (node == null) {\n      set_last_allocation_result(ALLOCATION_OUT_OF_MEMORY);\n      return null;  // Allocation failure.\n    }\n  }\n  String* result = unvoid_cast<String*>(allocate_raw(String::external_allocation_size()));\n  if (result == null) {\n    delete node;\n    return null;  // Allocation failure.\n  }\n' \
    $'  String* result = unvoid_cast<String*>(allocate_raw(String::external_allocation_size()));\n  if (result == null) return null;\n  VmFinalizerNode* node = null;\n  if (dispose) {\n    node = _new VmFinalizerNode(null, this);\n    if (node == null) {\n      set_last_allocation_result(ALLOCATION_OUT_OF_MEMORY);\n      return null;  // Allocation failure.\n    }\n  }\n' \
    "${alloc_x[@]}"
  # The node of a refused reservation not deleted, in either function: every
  # allocation that fails for lack of heap space leaks one node.
  spawn cpp_violation external-blob-allocation-string-node-leaked "$alloc_a" "$alloc_b" external_blob_allocation heap.cc \
    "free the requested node exactly when the reservation is refused" \
    $'allocate_raw(String::external_allocation_size()));\n  if (result == null) {\n    delete node;\n' \
    $'allocate_raw(String::external_allocation_size()));\n  if (result == null) {\n' \
    "${alloc_x[@]}"
  spawn cpp_violation external-blob-allocation-bytes-node-leaked "$alloc_a" "$alloc_b" external_blob_allocation heap.cc \
    "free the requested node exactly when the reservation is refused" \
    $'allocate_raw(ByteArray::external_allocation_size()));\n  if (result == null) {\n    delete node;\n' \
    $'allocate_raw(ByteArray::external_allocation_size()));\n  if (result == null) {\n' \
    "${alloc_x[@]}"
  # An external string whose hash field is left as the reservation had it.
  spawn cpp_violation external-blob-allocation-string-hash "$alloc_a" "$alloc_b" external_blob_allocation heap.cc \
    "initialize external string over the original terminated payload" \
    $'  result->_raw_set_hash_code(String::NO_HASH_CODE);\n  result->_set_external_address(memory);' \
    $'  result->_set_external_address(memory);' \
    "${alloc_x[@]}"

  # internal-string-allocation. The terminator not counted in the size of
  # an internal string (off by one).
  spawn cpp_violation internal-string-allocation-no-terminator "$alloc_a" "$alloc_b" internal_string_allocation objects.h \
    "reserve exactly the aligned header, payload and terminator" \
    "return _align(_offset_from(length+1));" "return _align(_offset_from(length));" \
    "${alloc_x[@]}"
  # The process's string limit computed without the terminator: the longest
  # admitted string no longer fits one heap block.
  spawn cpp_violation internal-string-allocation-limit-past-block "$alloc_a" "$alloc_b" internal_string_allocation objects_inline.h \
    "fit one process heap block" \
    "word result = ObjectHeap::max_allocation_size() - OVERHEAD;" \
    "word result = ObjectHeap::max_allocation_size() - INTERNAL_HEADER_SIZE;" \
    "${alloc_x[@]}"
  # The hash field not reset.
  spawn cpp_violation internal-string-allocation-hash-unset "$alloc_a" "$alloc_b" internal_string_allocation heap.cc \
    "initialize internal length and uncached hash" \
    $'  String::cast(result)->_raw_set_hash_code(String::NO_HASH_CODE);\n  String::MutableBytes bytes(String::cast(result));' \
    $'  String::MutableBytes bytes(String::cast(result));' \
    "${alloc_x[@]}"
  # The internal string payload not zero-filled.
  spawn cpp_violation internal-string-allocation-unzeroed "$alloc_a" "$alloc_b" internal_string_allocation heap.cc \
    "clear exactly the requested payload bytes" \
    "  memset(bytes.address(), 0, length);" \
    "  memset(bytes.address(), 1, length);" \
    "${alloc_x[@]}"

  # boxed-allocation. A large integer stored through a 32-bit value (its
  # upper half lost).
  spawn cpp_violation boxed-allocation-integer-truncated "$alloc_a" "$alloc_b" boxed_allocation objects.h \
    "preserve the boxed numeric value" \
    "void _initialize(int64 value) { _set_value(value); }" \
    "void _initialize(int64 value) { _set_value(static_cast<uint32>(value)); }" \
    "${alloc_x[@]}"

  # instance-allocation. The new-space bump allocator without room for the
  # end sentinel (< for <=; the VeriFast mutant semispace-sentinel-room).
  spawn alloc_prepared_mutant alloc_instance_inc instance-allocation-no-sentinel-room "$alloc_a" "$alloc_b" instance_allocation \
    third_party/dartino/object_memory.h \
    "grant only a nonempty instance with room for the sentinel" \
    "if (limit_ - top_ <= size) return 0;" "if (limit_ - top_ < size) return 0;" \
    "${alloc_x[@]}"
  # The field count of an instance includes its header word.
  spawn alloc_prepared_mutant alloc_instance_inc instance-allocation-header-as-field "$alloc_a" "$alloc_b" instance_allocation \
    objects.h \
    "fill exactly the granted instance payload with program null" \
    "return (instance_size - HEADER_SIZE) / WORD_SIZE;" "return instance_size / WORD_SIZE;" \
    "${alloc_x[@]}"

  # byte-array-initialization. The process's byte-array limit without the
  # header: the longest admitted array no longer fits one heap block.
  spawn cpp_violation byte-array-initialization-limit-past-block "$alloc_a" "$alloc_b" byte_array_initialization objects_inline.h \
    "reserve the aligned in-heap header and payload" \
    $'word ByteArray::max_internal_size_in_process() {\n  return ObjectHeap::max_allocation_size() - HEADER_SIZE;' \
    $'word ByteArray::max_internal_size_in_process() {\n  return ObjectHeap::max_allocation_size();' \
    "${alloc_x[@]}"
  # An in-heap byte array not cleared (the reservation's old bytes stay).
  spawn cpp_violation byte-array-initialization-not-cleared "$alloc_a" "$alloc_b" byte_array_initialization objects.h \
    "reject invalid in-heap lengths and write only after obtaining the requested reservation" \
    $'    _set_length(length);\n    _clear();\n  }' $'    _set_length(length);\n  }' \
    "${alloc_x[@]}"

  # old-chunk-expansion. The external bytes left out of the process's
  # reserved bytes (a charge dropped): the expansion headroom ignores them.
  spawn alloc_prepared_mutant alloc_old_chunk_expansion_inc old-chunk-expansion-external-uncharged "$alloc_a" "$alloc_b" old_chunk_expansion \
    heap.cc \
    "derive expansion headroom from both spaces and the external charge" \
    "return combined_heap_bytes(two_space_heap_.size(), external_memory());" "return two_space_heap_.size();" \
    "${alloc_x[@]}"
  # The sentinel word (and promotion header) not counted against the
  # expansion allowance.
  spawn alloc_prepared_mutant alloc_old_chunk_expansion_inc old-chunk-expansion-overhead-ignored "$alloc_a" "$alloc_b" old_chunk_expansion \
    third_party/dartino/object_memory_mark_sweep.cc \
    "installed pages fit within the process expansion allowance" \
    "if (capacity < overhead || size > capacity - overhead) return 0;" "if (size > capacity) return 0;" \
    "${alloc_x[@]}"
  # A page provider failure not reported.
  spawn alloc_prepared_mutant alloc_old_chunk_expansion_inc old-chunk-expansion-failure-unreported "$alloc_a" "$alloc_b" old_chunk_expansion \
    third_party/dartino/object_memory_mark_sweep.cc \
    "distinguish budget rejection from provider failure and retain failure flags" \
    $'    heap_->report_malloc_failed();\n' "" \
    "${alloc_x[@]}"

  MUTANT_PASS=slow-mutants
  # old-chunk-install. The chunk's sentinel word charged as used.
  spawn cpp_violation old-chunk-install-sentinel-charged "$alloc_a" "$alloc_b" old_chunk_install \
    third_party/dartino/object_memory_mark_sweep.cc \
    "install the payload window, sentinel and exact charge" \
    "used_ += chunk->size() - WORD_SIZE;" "used_ += chunk->size();" \
    --unwind 3 "${alloc_x[@]}"
  # The window installed before the chunk's metadata is initialized: the
  # promotion header's start and dirty card are cleared again.
  spawn cpp_violation old-chunk-install-track-before-tables "$alloc_a" "$alloc_b" old_chunk_install \
    third_party/dartino/object_memory_mark_sweep.cc \
    "preserve the promotion header's dirty card and recorded start after installation" \
    $'    append(chunk);\n    use_whole_chunk(chunk);' $'    use_whole_chunk(chunk);\n    append(chunk);' \
    --unwind 3 "${alloc_x[@]}"

  # old-space-retry. A direct old-space allocation not charged to the
  # allocated-bytes total.
  spawn cpp_violation old-space-retry-uncharged "$alloc_a" "$alloc_b" old_space_retry \
    third_party/dartino/two_space_heap.cc \
    "charge direct old-space bytes exactly once modulo 2^64" \
    $'  total_bytes_allocated_.fetch_add(size, std::memory_order_relaxed);\n  // The code that populates' \
    $'  // The code that populates' \
    "${alloc_x[@]}"
  # Its card not dirtied (the missing barrier: the object is filled
  # without write barriers, as if in new space).
  spawn cpp_violation old-space-retry-no-barrier "$alloc_a" "$alloc_b" old_space_retry \
    third_party/dartino/two_space_heap.cc \
    "mark only the successful old-space allocation's card" \
    $'  // object dirty immediately, so it is checked by the next GC.\n  GcMetadata::insert_into_remembered_set(address);\n' \
    $'  // object dirty immediately, so it is checked by the next GC.\n' \
    "${alloc_x[@]}"
  # A miss of exactly half a page not recorded as large (> for >=).
  spawn cpp_violation old-space-retry-large-boundary "$alloc_a" "$alloc_b" old_space_retry \
    third_party/dartino/two_space_heap.cc \
    "retain a large semispace miss in the release build" \
    "if (size >= MINIMUM_POST_GC_SPACE) {" "if (size > MINIMUM_POST_GC_SPACE) {" \
    "${alloc_x[@]}"

  # task-id-exhaustion. The task-id check moved after the stack allocation.
  spawn cpp_violation task-id-exhaustion-check-after-stack "$alloc_a" "$alloc_b" task_id_exhaustion heap.cc \
    "an exhausted task id must be rejected before allocation" \
    $'  if (!owner()->has_task_id()) {\n    set_last_allocation_result(ALLOCATION_HIT_LIMIT);\n    return null;\n  }\n  // First allocate the stack.\n  Stack* stack = allocate_stack(Stack::initial_length(program()));\n  if (stack == null) return null;  // Allocation failure.\n' \
    $'  // First allocate the stack.\n  Stack* stack = allocate_stack(Stack::initial_length(program()));\n  if (stack == null) return null;  // Allocation failure.\n  if (!owner()->has_task_id()) {\n    set_last_allocation_result(ALLOCATION_HIT_LIMIT);\n    return null;\n  }\n' \
    --unwind 2 "${alloc_x[@]}"

  # allocate-task. The task id consumed before the task object is
  # allocated: a failed task allocation still uses up an id.
  spawn alloc_prepared_mutant alloc_instance_inc allocate-task-id-before-task "$alloc_a" "$alloc_b" allocate_task heap.cc \
    "consume exactly one task id after both reservations succeed" \
    $'  Smi* task_id = program()->task_class_id();\n  Task* result = unvoid_cast<Task*>(allocate_instance(task_id));\n  if (result == null) return null;  // Allocation failure.\n  Task::cast(result)->_initialize(stack, Smi::from(owner()->next_task_id()));' \
    $'  Smi* id = Smi::from(owner()->next_task_id());\n  Smi* task_id = program()->task_class_id();\n  Task* result = unvoid_cast<Task*>(allocate_instance(task_id));\n  if (result == null) return null;  // Allocation failure.\n  Task::cast(result)->_initialize(stack, id);' \
    --unwind 10 "${alloc_x[@]}"

  # task-all-fields. A format-2 stack's slots filled one short.
  spawn alloc_prepared_mutant alloc_instance_inc task-all-fields-stack-fill-short "$alloc_a" "$alloc_b" allocate_task heap.cc \
    "initialize exactly the reserved format-2 stack slots" \
    "Utils::fill_words<Object*>(result->_stack_limit_addr(), length, Smi::zero());" \
    "Utils::fill_words<Object*>(result->_stack_limit_addr(), length - 1, Smi::zero());" \
    -DCXXV_SYMBOLIC_FIELDS --unwind 10 "${alloc_x[@]}"
  # The task's field count includes its header word.
  spawn alloc_prepared_mutant alloc_instance_inc task-all-fields-header-as-field "$alloc_a" "$alloc_b" allocate_task objects.h \
    "supply exactly the fresh task fields and the program's null" \
    "return (instance_size - HEADER_SIZE) / WORD_SIZE;" "return instance_size / WORD_SIZE;" \
    -DCXXV_SYMBOLIC_FIELDS --unwind 10 "${alloc_x[@]}"

  # task-retry-fields. The old space's pending-collection check dropped: a
  # failed bump goes on to the free lists although a GC is requested.
  spawn alloc_prepared_mutant alloc_instance_inc task-retry-fields-gc-pending-ignored "$alloc_a" "$alloc_b" allocate_task \
    third_party/dartino/object_memory_mark_sweep.cc \
    "task retry with pending GC must not search free lists" \
    $'  if (needs_garbage_collection()) {\n    return 0;\n  }\n\n  // Can\'t use bump allocation.' $'  // Can\'t use bump allocation.' \
    -DCXXV_SYMBOLIC_FIELDS -DCXXV_TASK_RETRY --unwind 10 "${alloc_x[@]}"

  # finalizer-queue. Removing a key's callable finalizers leaves the key's
  # finalizer flag set.
  spawn cpp_violation finalizer-queue-flag-kept "$alloc_a" "$alloc_b" finalizer_queue heap.cc \
    "removal clears only the key flag" \
    $'  unlink_callable_finalizers(key);\n  key->clear_has_active_finalizer();\n' $'  unlink_callable_finalizers(key);\n' \
    --unwind 4 "${alloc_x[@]}"
  # A weak-map callback re-registered at the end instead of the front.
  spawn cpp_violation finalizer-queue-weak-appended "$alloc_a" "$alloc_b" finalizer_queue heap.cc \
    "weak callback re-registers first" \
    $'  if (node->keep_after_callback()) {\n    registered_callback_finalizers_.prepend(node);' \
    $'  if (node->keep_after_callback()) {\n    registered_callback_finalizers_.append(node);' \
    --unwind 4 "${alloc_x[@]}"
done

for alloc_abi in LP64:64 ILP32:32; do
  MUTANT_PASS=
  alloc_a="${alloc_abi%:*}" alloc_b="${alloc_abi#*:}"

  # byte-array-neuter. The neutered array's external bytes not refunded.
  spawn alloc_prepared_mutant alloc_neuter_inc byte-array-neuter-refund-dropped "$alloc_a" "$alloc_b" byte_array_neuter objects_runtime.cc \
    "refund exactly the detached length from current external memory and preserve lifetime allocation accounting" \
    $'  process->unregister_external_allocation(bytes.length());\n' ""
  # The sender's length kept.
  spawn alloc_prepared_mutant alloc_neuter_inc byte-array-neuter-length-kept "$alloc_a" "$alloc_b" byte_array_neuter objects_runtime.cc \
    "return the original external storage intact and clear the sender's pointer and length" \
    $'  _set_external_length(0);\n  return bytes.address();' $'  return bytes.address();'

  MUTANT_PASS=slow-mutants
  # chunk-iterator. Appending leaves the anchor's back link at the old
  # tail.
  spawn cpp_violation chunk-iterator-tail-link-stale "$alloc_a" "$alloc_b" chunk_iterator linked.h \
    "append retains the head and installs the new tail" \
    $'    entry->next_ = old_next;\n    old_next->prev_ = entry;\n' $'    entry->next_ = old_next;\n'

  # finalizer-header. The flag read from the old header, not through the
  # forwarding pointer.
  spawn cpp_violation finalizer-header-forward-ignored "$alloc_a" "$alloc_b" finalizer_header objects.h \
    "reads the forwarded flag" \
    $'    const HeapObject* target = this;\n    if (has_forwarding_address()) {\n      target = forwarding_address();\n    }\n' \
    $'    const HeapObject* target = this;\n'
  # Clearing toggles the flag.
  spawn cpp_violation finalizer-header-clear-toggles "$alloc_a" "$alloc_b" finalizer_header objects.h \
    "clearing preserves all other bits" \
    "header_word &= ~(1 << HeapObject::FINALIZER_BIT_OFFSET);" "header_word ^= 1 << HeapObject::FINALIZER_BIT_OFFSET;"

  # finalizer-prepend. Removing the last node leaves the FIFO's tail at the
  # removed node.
  spawn cpp_violation finalizer-prepend-stale-tail "$alloc_a" "$alloc_b" finalizer_prepend linked.h \
    "native removal implements the proof's updates for any previous suffix" \
    $'    T* result = Super::remove_first();\n    if (this->is_empty()) tail_ = &this->anchor_;\n' \
    $'    T* result = Super::remove_first();\n'

  # free-list-region. The one-word fillers of an undersized region written
  # one word past its extent (<= for <).
  spawn cpp_violation free-list-region-filler-overrun "$alloc_a" "$alloc_b" free_list_region objects.cc \
    "leave words beyond the supplied extent intact" \
    "for (uword i = 0; i < size; i += WORD_SIZE) {" "for (uword i = 0; i <= size; i += WORD_SIZE) {" \
    --unwind 4
  # A region of exactly the minimum size not turned into a region.
  spawn cpp_violation free-list-region-minimum-excluded "$alloc_a" "$alloc_b" free_list_region objects.cc \
    "return the region pointer at the tagged start" \
    "if (size >= MINIMUM_SIZE) {" "if (size > MINIMUM_SIZE) {" \
    --unwind 4

  # initial-task-capacity. The admission of the initial task admits a task
  # class without the id field (off by one). (The sentinel forgotten in the
  # page bound is equivalent with the hosts' 32 KB pages: a task of at most
  # 1023 words and an initial stack of at most 256 slots never come near a
  # page; initial-task-capacity-freertos, 4 KB pages, has that mutant.)
  spawn cpp_violation initial-task-capacity-id-field-missing "$alloc_a" "$alloc_b" initial_task_capacity heap.cc \
    "admit exactly a task with both required fields and room for both objects and the sentinel" \
    "task_size >= Instance::allocation_size(Task::ID_INDEX + 1)" "task_size >= Instance::allocation_size(Task::ID_INDEX)"

  # promotion-header. The promotion header's card not dirtied.
  spawn cpp_violation promotion-header-not-dirtied "$alloc_a" "$alloc_b" promotion_header \
    third_party/dartino/object_memory_mark_sweep.cc \
    "record and dirty the promotion header card" \
    $'  GcMetadata::insert_into_remembered_set(location);\n\n  self->_set_header(Smi::from(PROMOTED_TRACK_CLASS_ID), PROMOTED_TRACK_TAG);' \
    $'  self->_set_header(Smi::from(PROMOTED_TRACK_CLASS_ID), PROMOTED_TRACK_TAG);'

  # task-stack-init. The task id issued after the increment.
  spawn cpp_violation task-stack-init-preincrement "$alloc_a" "$alloc_b" task_stack_init process.h \
    "assigned task id is exact as both a profiler int and a tagged integer" \
    "return static_cast<int>(next_task_id_++);" "return static_cast<int>(++next_task_id_);"
  # A new task's stack not dirtied after the code is stored in it.
  spawn cpp_violation task-stack-init-no-barrier "$alloc_a" "$alloc_b" task_stack_init objects_inline.h \
    "dirty the new stack's card after installing its object reference" \
    $'  v2_set_records(0, 0);\n  GcMetadata::insert_into_remembered_set(this);\n}' $'  v2_set_records(0, 0);\n}'

  # task-start. The target stack's reserve not required.
  spawn cpp_violation task-start-no-reserve "$alloc_a" "$alloc_b" task_start interpreter_v2.cc \
    "start exactly when the entry, caller frame and target stack are ready" \
    "length < 3 + 2 * Stack::V2_FRAME_WORDS + Stack::V2_STACK_RESERVE) {" "length < 3 + 2 * Stack::V2_FRAME_WORDS) {"
  # The started stack not dirtied.
  spawn cpp_violation task-start-no-barrier "$alloc_a" "$alloc_b" task_start interpreter_v2.cc \
    "dirty only the target card on success" \
    $'  GcMetadata::insert_into_remembered_set(to_stack);\n  return true;\n}' $'  return true;\n}'
done

MUTANT_PASS=slow-mutants
# free-list-bucket: the bucket index rests on Utils::clz, whose branch
# depends on the word width. LP64: the word narrowed to 32 bits before
# counting (a size with a zero low half then counts as zero, 64 leading
# zeros; ILP32 is equivalent). ILP32 (the 32-bit branch; LP64 never
# reaches it): the 64-bit builtin applied to a 32-bit word.
spawn cpp_violation free-list-bucket-narrowed LP64 64 free_list_bucket utils.h \
  "nonzero word has a leading set bit" \
  $'    typename std::make_unsigned<T>::type u = x;\n    if (sizeof(T) == sizeof(long long)) {\n      return __builtin_clzll(u);' \
  $'    unsigned u = x;\n    if (sizeof(T) == sizeof(long long)) {\n      return __builtin_clzll(u);' \
  --unwind 12
spawn cpp_violation free-list-bucket-wide-builtin ILP32 32 free_list_bucket utils.h \
  "nonzero word has a leading set bit" \
  "      return __builtin_clzl(u);" "      return __builtin_clzll(u);" \
  --unwind 12

# free-list-selection (ILP32; LP64 gives no verdict): the search also takes
# the head of the bucket whose regions are not all large enough.
slow free-list-selection-unsafe-bucket/ILP32 15 4200
spawn cpp_violation free-list-selection-unsafe-bucket ILP32 32 free_list_selection third_party/dartino/object_memory.h \
  "pick the newest fit in the largest fitting bucket" \
  "for (int i = NUMBER_OF_BUCKETS - 1; i >= smallest_bucket; i--) {" "for (int i = NUMBER_OF_BUCKETS - 1; i >= smallest_bucket - 1; i--) {" \
  --unwind 13

# initial-task-capacity-freertos (the FreeRTOS configuration of the same
# admission, 4 KB pages): the end sentinel forgotten in the page bound (a
# defect only the devices' page size exposes), and the id field missing.
spawn cpp_violation initial-task-capacity-freertos-no-sentinel ILP32 32 initial_task_capacity heap.cc \
  "admit exactly a task with both required fields and room for both objects and the sentinel" \
  "stack_size + task_size + SENTINEL_SIZE <= TOIT_PAGE_SIZE" "stack_size + task_size <= TOIT_PAGE_SIZE" \
  -DTOIT_FREERTOS
spawn cpp_violation initial-task-capacity-freertos-id-field-missing ILP32 32 initial_task_capacity heap.cc \
  "admit exactly a task with both required fields and room for both objects and the sentinel" \
  "task_size >= Instance::allocation_size(Task::ID_INDEX + 1)" "task_size >= Instance::allocation_size(Task::ID_INDEX)" \
  -DTOIT_FREERTOS

# freertos-chunk-admission (FreeRTOS only). The range check without its
# size bound: extent - size wraps and a chunk past the metadata range is
# admitted.
spawn alloc_prepared_mutant alloc_chunk_admission_inc freertos-chunk-admission-extent-wrap ILP32 32 freertos_chunk_admission \
  third_party/dartino/gc_metadata.h \
  "all occupied bytes lie inside the published metadata range" \
  "return size != 0 && address >= lowest && size <= extent && address - lowest <= extent - size;" \
  "return size != 0 && address >= lowest && address - lowest <= extent - size;" \
  -DTOIT_FREERTOS --unwind 51
# Out of pages, the admission returns before releasing the rejected pages
# (a leak of up to 50 reservations).
spawn alloc_prepared_mutant alloc_chunk_admission_inc freertos-chunk-admission-oom-leak ILP32 32 freertos_chunk_admission \
  third_party/dartino/object_memory.cc \
  "release all rejected pages including when the reservation limit is reached" \
  "    if (!candidate) break;" "    if (!candidate) return null;" \
  -DTOIT_FREERTOS --unwind 51
