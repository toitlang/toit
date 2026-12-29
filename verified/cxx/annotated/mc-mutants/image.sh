# Copyright (C) 2026 Toit contributors.
#
# The mutants of the image area's model-checker families (sourced by run.sh
# at the end of its first phase; every helper of run.sh is defined): the
# program image's backing memory and protection (image-backing*), the
# snapshot reader's bounds and layout (snapshot-*), the install-time and
# launch-time checks of an image (install-image-classes, v2-table-bounds,
# program-*, prepare-process-v2, spawn-method-views, stack-records), the
# small native helpers next to them (blit-pixel, error-roots-cpp, smi-cpp,
# visitor-dispatch), and the configurations and property groups the
# primitive and core-entry families' mutants of run.sh did not cover yet.
# Each mutant is a cpp_violation (or a wrapper of one): a minimal defect of
# src/ that must violate exactly the named property; its options are the
# family job's own (run.sh --list), the variant's flags included.

# image_flags ABI: the variant flags cpp_equivalence appends for ABI (in
# IMAGE_FLAGS): ILP32-4k the devices' pages, ILP32-abi the devices' ABI,
# ILP32-esp32 the ESP32 configuration; none for LP64 and ILP32.
image_flags() {
  IMAGE_FLAGS=()
  case "$1" in
    ILP32-4k) IMAGE_FLAGS=(-DTOIT_HOST_SMALL_PAGES) ;;
    ILP32-abi) IMAGE_FLAGS=("${DEVICE_ABI_FLAGS[@]}") ;;
    ILP32-esp32) IMAGE_FLAGS=("${ESP32_CONFIG[@]}") ;;
  esac
}
# image_bits ABI: the word width of ABI.
image_bits() { [ "$1" = LP64 ] && echo 64 || echo 32; }

# --- image-backing, image-backing-debug (../harness/image_backing.cc) ---
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  # The extent not rounded up to the alignment: the final partial page that
  # mprotect rounds the end up to is no longer part of the allocation.
  spawn cpp_violation image-backing-unrounded-extent "$abi" "$bits" image_backing os.cc \
    "reserve all trailing page padding" \
    "size_t extent = (size_in_bytes + mask) & ~mask;" "size_t extent = size_in_bytes;"
  # The alignment offset computed from the address instead of its negation:
  # the published address is not aligned. The program image's backing is
  # such an allocation too (aligned to at least a page), and ESBMC reports
  # the consequence there: mprotect on an unaligned address, whose page
  # rounding covers memory outside the grant (2026-12-03: at both widths;
  # the plain allocation's "return the first aligned address in the backing
  # allocation" is the other path's violation of the same defect).
  spawn cpp_violation image-backing-offset-sign "$abi" "$bits" image_backing os.cc \
    "every OS page covered by mprotect lies inside the malloc grant" \
    "size_t offset = -reinterpret_cast<uword>(raw) & mask;" "size_t offset = reinterpret_cast<uword>(raw) & mask;"
  # The protectable image aligned to the smaller of the requested alignment
  # and the OS page: on a host with pages larger than TOIT_PAGE_SIZE,
  # mprotect covers memory outside the malloc grant.
  spawn cpp_violation image-backing-page-alignment-min "$abi" "$bits" image_backing os_posix.cc \
    "every OS page covered by mprotect lies inside the malloc grant" \
    "return Utils::max(alignment, system_page_size);" "return Utils::min(alignment, system_page_size);"
  # The destructor gives the memory back read-only (write permission not
  # restored before the free).
  spawn cpp_violation image-backing-no-write-restore "$abi" "$bits" image_backing os_posix.cc \
    "publish read-only then restore write permission before release" \
    "int status = mprotect(address(), byte_size(), PROT_READ | PROT_WRITE);" "int status = mprotect(address(), byte_size(), PROT_READ);"
  # Debug build: the poison written from the raw allocation instead of the
  # aligned image.
  spawn cpp_violation image-backing-debug-poison-raw "$abi" "$bits" image_backing os.cc \
    "poison only the logical image before freeing its backing" \
    "memset(address(), 0xde, size_in_bytes);" "memset(raw, 0xde, size_in_bytes);" -DCXXV_IMAGE_DEBUG
  # Debug build: the 0xcd fill covers the rounded extent only, not the
  # alignment slack of the reservation.
  spawn cpp_violation image-backing-debug-fill-extent "$abi" "$bits" image_backing os.cc \
    "initialize only a successful complete backing allocation" \
    "memset(raw, 0xcd, reserved);" "memset(raw, 0xcd, extent);" -DCXXV_IMAGE_DEBUG
done

# --- snapshot-bytecode-slice (../harness/snapshot_bytecode_slice.cc) ---
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  # The byte list's length checked against the input with the four length
  # bytes counted as still remaining: a list reaching past the snapshot is
  # copied.
  spawn cpp_violation snapshot-bytecode-slice-length-overrun "$abi" "$bits" snapshot_bytecode_slice snapshot.cc \
    "only a complete in-bounds table is published" \
    $'  if (length < 0 || length > remaining()) {\n    fail("invalid list length");\n    return List<uint8>();' \
    $'  if (length < 0 || length > remaining() + 4) {\n    fail("invalid list length");\n    return List<uint8>();' \
    --unwind 5
  # The input position not advanced past the copied bytes.
  spawn cpp_violation snapshot-bytecode-slice-no-advance "$abi" "$bits" snapshot_bytecode_slice snapshot.cc \
    "the returned table and consumed input have exactly the declared extent" \
    $'  memcpy(data, &buffer_[pos_], length);\n  pos_ += length;\n' $'  memcpy(data, &buffer_[pos_], length);\n' \
    --unwind 5
done

# --- snapshot-image-layout (../harness/snapshot_image_layout.cc) ---
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  # The external cursor advanced by the unrounded byte size: the next table
  # starts unaligned, inside the previous table's word.
  spawn cpp_violation snapshot-image-layout-unrounded-top "$abi" "$bits" snapshot_image_layout snapshot.cc \
    "each successful slice starts after earlier tables and ends before program blocks" \
    "external_top_ = Utils::address_at(external_top_, rounded);" "external_top_ = Utils::address_at(external_top_, byte_size);"
  # One of the four header counts not checked for a negative value (the
  # byte count): a layout of a negative count is published.
  spawn cpp_violation snapshot-image-layout-negative-bytes "$abi" "$bits" snapshot_image_layout snapshot.cc \
    "reject negative counts without publishing a layout" \
    "external_int32_count() < 0 || external_byte_count() < 0) return false;" "external_int32_count() < 0) return false;"
done

# --- install-image-classes (../harness/install_image_checks.cc) ---
# The family's property is ESBMC's pointer check of every read of the
# class bits: a negative id not rejected (the lower bound dropped), so the
# check reads before the table. (An id equal to the table's length
# accepted, the off-by-one at the upper bound, is refuted too, but after
# 193 s CPU at ILP32 and no verdict in 600 s at LP64, 2026-12-03.) Both
# are slow-tier jobs: Boolector, the family's solver, spends the time in
# the decision procedure (ILP32: 175 of 179 s; the family's own job, which
# holds, takes 10 to 20 s).
slow install-image-classes-negative-id/ILP32 3 1800
slow install-image-classes-negative-id/LP64 3 7800
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  spawn cpp_violation install-image-classes-negative-id "$abi" "$bits" install_image_checks verifier_v2.cc \
    "dereference failure: Access to object out of bounds" \
    "if (id < 0 || id >= program->class_bits.length()) return" "if (id >= program->class_bits.length()) return" \
    --boolector
done

# --- v2-table-bounds (../harness/v2_table_bounds.cc) ---
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  # The next method's entry equal to the current one accepted (< for <=).
  spawn cpp_violation v2-table-bounds-next-at-entry "$abi" "$bits" v2_table_bounds v2_method_table.cc \
    "reject nonincreasing or oversized entry" \
    "if (next <= entry || next > length) return V2_NEXT_BAD_ENTRY;" "if (next < entry || next > length) return V2_NEXT_BAD_ENTRY;"
  # An entry at the expected header position (no header bytes) accepted.
  spawn cpp_violation v2-table-bounds-entry-at-header "$abi" "$bits" v2_table_bounds v2_method_table.cc \
    "entry must be inside the image after its header" \
    "if (entry <= expected || entry >= length) return V2_HEADER_BAD_ENTRY;" "if (entry < expected || entry >= length) return V2_HEADER_BAD_ENTRY;"
  # A method count of exactly 2^24 (one more than a record's 24-bit entry
  # field allows) accepted.
  spawn cpp_violation v2-table-bounds-count-limit "$abi" "$bits" v2_table_bounds v2_method_table.cc \
    "report the invalid stored count" \
    "table->count >= 0x1000000) return V2LiteralStatus::BAD_COUNT;" "table->count > 0x1000000) return V2LiteralStatus::BAD_COUNT;"
done

# --- program-heap-native (../harness/program_heap.cc) ---
for abi in LP64 ILP32 ILP32-abi; do
  bits=$(image_bits "$abi")
  image_flags "$abi"
  # The program-heap test without its lower bound: an address below the
  # image counts as inside when the unsigned difference wraps into the size.
  spawn cpp_violation program-heap-native-no-lower-bound "$abi" "$bits" program_heap process.h \
    "membership in the mathematical half-open interval" \
    "return address >= start && address - start < program_heap_size_;" "return address - start < program_heap_size_;" \
    "${IMAGE_FLAGS[@]}"
  # The flash header's byte size truncated to the 16-bit field's type.
  spawn cpp_violation program-heap-native-size-narrowed "$abi" "$bits" program_heap flash_allocation.h \
    "the packed flash header supplies the byte extent" \
    "word size() const { return size_in_pages_ << FLASH_PAGE_SIZE_LOG2; }" \
    "word size() const { return static_cast<uint16>(size_in_pages_ << FLASH_PAGE_SIZE_LOG2); }" \
    "${IMAGE_FLAGS[@]}"
done

# --- program-class-ids-native (../harness/program_class_ids.cc) ---
# Two builtin class ids swapped in the list (list and list slice): the
# native getters follow, the indices the VeriFast model and the loader's
# check state do not.
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  spawn cpp_violation program-class-ids-native-swapped "$abi" "$bits" program_class_ids program.h \
    "list_class_id model slot" \
    $'  ID(list_class_id)               \\\n  ID(list_slice_class_id)         \\\n' \
    $'  ID(list_slice_class_id)         \\\n  ID(list_class_id)               \\\n'
done

# --- prepare-process-v2 (../harness/prepare_process_v2.cc) ---
for abi in LP64 ILP32 ILP32-abi; do
  bits=$(image_bits "$abi")
  image_flags "$abi"
  # The stack's card not marked after the task reference is stored in it
  # (the write barrier dropped).
  spawn cpp_violation prepare-process-v2-no-card "$abi" "$bits" prepare_process_v2 interpreter_v2.cc \
    "mark the stack card after installing the task reference" \
    $'  stack->v2_set_bci(bci);\n  GcMetadata::insert_into_remembered_set(stack);\n}\n\n// A new task\'s first transfer' \
    $'  stack->v2_set_bci(bci);\n}\n\n// A new task\'s first transfer' \
    "${IMAGE_FLAGS[@]}"
  # The object stack's top set one past the task slot (off by one).
  spawn cpp_violation prepare-process-v2-top-off-by-one "$abi" "$bits" prepare_process_v2 interpreter_v2.cc \
    "start with one active object slot" \
    $'  stack->v2_word_at_put(length - 1, reinterpret_cast<uword>(task));\n  stack->v2_set_top(length - 1);' \
    $'  stack->v2_word_at_put(length - 1, reinterpret_cast<uword>(task));\n  stack->v2_set_top(length);' \
    "${IMAGE_FLAGS[@]}"
done

# --- spawn-method-views (../harness/spawn_method_views.cc) ---
# The header pointer of a method confused with its body's first bytecode.
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  spawn cpp_violation spawn-method-views-body-bcp "$abi" "$bits" spawn_method_views objects.h \
    "copying a spawn method preserves the header pointer and validity" \
    "uint8* header_bcp() const { return bytes_; }" "uint8* header_bcp() const { return bytes_ + HEADER_SIZE; }"
done

# --- stack-records (../harness/stack_records.cc) ---
# v2_set_records stores the bci in the frame-top word (a copy-paste slip):
# the two record words no longer give back what was set.
for abi in LP64 ILP32 ILP32-4k; do
  bits=$(image_bits "$abi")
  image_flags "$abi"
  spawn cpp_violation stack-records-bci-in-frame-word "$abi" "$bits" stack_records objects.h \
    "recover the complete format-2 record state from its two header words" \
    $'    _word_at_put(TRY_TOP_OFFSET, frame_top);\n    _word_at_put(PENDING_STACK_CHECK_METHOD_OFFSET, bci);' \
    $'    _word_at_put(TRY_TOP_OFFSET, frame_top);\n    _word_at_put(TRY_TOP_OFFSET, bci);' \
    "${IMAGE_FLAGS[@]}"
done

# --- blit-pixel (../harness/blit_pixel.cc) ---
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  # ADD adds the operand's low byte only, not the masked 16-bit value it
  # saturates.
  spawn cpp_violation blit-pixel-add-low-byte "$abi" "$bits" blit_pixel primitive_bitmap.cc \
    "destination low byte" \
    $'    uint32_t value = dest[dest_index];\n    value += looked_up;' $'    uint32_t value = dest[dest_index];\n    value += low_byte;'
  # ADD_16_LE drops the write of the high byte.
  spawn cpp_violation blit-pixel-16le-no-high-write "$abi" "$bits" blit_pixel primitive_bitmap.cc \
    "destination high byte" \
    $'    dest[dest_index] = value % 256;\n    dest[dest_index + 1] = value / 256;' $'    dest[dest_index] = value % 256;'
done

# --- error-roots-cpp (../harness/error_roots.cc) ---
# Object::unmark drops the heap tag: a marked heap error unmarks to the
# untagged address. (An immediate's root index shifted by the tag value
# instead of its width violates either of the two immediate properties,
# the one ESBMC picks differing between LP64 and ILP32, 2026-12-03.)
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  spawn cpp_violation error-roots-cpp-unmark-untagged "$abi" "$bits" error_roots objects.h \
    "unmark preserves the heap address" \
    "  HeapObject* result = reinterpret_cast<HeapObject*>(address + Object::HEAP_TAG);" \
    "  HeapObject* result = reinterpret_cast<HeapObject*>(address);"
done

# --- smi-cpp (../harness/smi.cc) ---
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  # Smi::is_valid excludes the largest smi (off by one).
  spawn cpp_violation smi-cpp-max-excluded "$abi" "$bits" smi objects.h \
    "Smi::is_valid covers the native tagged range" \
    "return (value >= MIN_SMI_VALUE) && (value <= MAX_SMI_VALUE);" "return (value >= MIN_SMI_VALUE) && (value < MAX_SMI_VALUE);"
  # Smi::value(Smi*) shifts the tagged word unsigned: negative smis decode
  # as large positive values.
  spawn cpp_violation smi-cpp-logical-shift "$abi" "$bits" smi objects.h \
    "Smi::value(Smi*) implements its contract" \
    "return reinterpret_cast<word>(smi) >> SMI_TAG_SIZE;" "return reinterpret_cast<uword>(smi) >> SMI_TAG_SIZE;"
done

# --- visitor-dispatch (../harness/visitor_dispatch.cc) ---
# A missing break: a stack also reaches visit_string.
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  spawn cpp_violation visitor-dispatch-stack-fallthrough "$abi" "$bits" visitor_dispatch visitor.cc \
    "dispatch an immediate or heap object to its matching visitor exactly once" \
    $'      visit_stack(Stack::cast(heap_object));\n      break;\n' $'      visit_stack(Stack::cast(heap_object));\n'
done

# ===== The primitive jobs' property groups and configurations =====

# --- timer-init (../harness/timer_init.cc): LP64 ILP32 ILP32-abi ---
for abi in LP64 ILP32 ILP32-abi; do
  bits=$(image_bits "$abi")
  image_flags "$abi"
  # The main group: the permanent-group quota checked before the proxy is
  # allocated (the order the harness's quota stub states).
  spawn cpp_violation timer-init-quota-before-proxy "$abi" "$bits" timer_init resources/timer.cc \
    "check the caller's quota after proxy allocation" \
    $'  ByteArray* proxy = process->object_heap()->allocate_proxy();\n  if (proxy == null) FAIL(ALLOCATION_FAILED);\n\n  // The group lives until the process exits, so a sandboxed program calling\n  // this in a loop would take VM memory without bound.\n  if (!process->may_add_permanent_resource_group()) FAIL(QUOTA_EXCEEDED);\n' \
    $'  // The group lives until the process exits, so a sandboxed program calling\n  // this in a loop would take VM memory without bound.\n  if (!process->may_add_permanent_resource_group()) FAIL(QUOTA_EXCEEDED);\n  ByteArray* proxy = process->object_heap()->allocate_proxy();\n  if (proxy == null) FAIL(ALLOCATION_FAILED);\n\n' \
    "${IMAGE_FLAGS[@]}"
  # run.sh's timer-init-oom-gives-back (oom_clean; LP64 there) at the
  # family's other configurations.
  [ "$abi" = LP64 ] && continue
  spawn cpp_violation timer-init-oom-gives-back "$abi" "$bits" timer_init resources/timer.cc \
    "oom_clean: the caller process and the timer source are unchanged" \
    "  if (!resource_group) FAIL(MALLOC_FAILED);" $'  if (!resource_group) {\n    process->remove_timer();\n    FAIL(MALLOC_FAILED);\n  }' \
    "${IMAGE_FLAGS[@]}"
done

# --- timer-create (../harness/timer_create.cc): LP64 ILP32 ILP32-abi ---
for abi in LP64 ILP32 ILP32-abi; do
  bits=$(image_bits "$abi")
  image_flags "$abi"
  # The main group: the timer quota slot taken before the proxy is
  # allocated.
  spawn cpp_violation timer-create-quota-before-proxy "$abi" "$bits" timer_create resources/timer.cc \
    "allocate the proxy before reserving quota" \
    $'  ByteArray* timer_proxy = process->object_heap()->allocate_proxy();\n  if (timer_proxy == null) FAIL(ALLOCATION_FAILED);\n\n  // Enforce the timer quota of the process\' policy.\n  if (!process->try_add_timer()) FAIL(QUOTA_EXCEEDED);\n' \
    $'  // Enforce the timer quota of the process\' policy.\n  if (!process->try_add_timer()) FAIL(QUOTA_EXCEEDED);\n  ByteArray* timer_proxy = process->object_heap()->allocate_proxy();\n  if (timer_proxy == null) FAIL(ALLOCATION_FAILED);\n\n' \
    "${IMAGE_FLAGS[@]}"
  # The read-only clause: create closes its argument before the type check,
  # an internal byte array (which a program image can hold) included.
  spawn cpp_violation timer-create-ro-clears-arg "$abi" "$bits" timer_create resources/timer.cc \
    "ro_kept: an argument that can be a program-heap object is unchanged" \
    $'PRIMITIVE(create) {\n' \
    $'PRIMITIVE(create) {\n  if (is_byte_array(__args[0]) && !ByteArray::cast(__args[0])->has_external_address()) ByteArray::cast(__args[0])->clear_external_address();\n' \
    "${IMAGE_FLAGS[@]}"
  # run.sh's timer-create-oom-keeps-slot (LP64 there) at ILP32, ILP32-abi.
  [ "$abi" = LP64 ] && continue
  spawn cpp_violation timer-create-oom-keeps-slot "$abi" "$bits" timer_create resources/timer.cc \
    "oom_clean: the caller process is unchanged" \
    $'    process->remove_timer();\n    FAIL(MALLOC_FAILED);' "    FAIL(MALLOC_FAILED);" \
    "${IMAGE_FLAGS[@]}"
done

# --- timer-delete (../harness/timer_delete.cc): LP64 (slow) ILP32 ILP32-abi ---
# The harness's null object is the extern word or a heap reference (since
# this branch: with the word only, the family's not_oom property held
# vacuously, ESBMC giving the word as an invalid object, never a heap
# reference). These mutants run with -DCXXV_HEAP_NULL (always the heap
# reference), so that a trace with the word, which may violate another
# property first, is not the one ESBMC reports.
# LP64: the family's job is a slow-tier one (5.4 GB, 590 s CPU); its
# mutants too (2026-12-03, CPU and peak virtual size: not-oom 585 s, 5.5 GB;
# ro-kept 490 to 840 s, 10.9 GB; refund-first 341 s, 5.4 GB; no-close, 32 s and
# 2.4 GB, is a fast-tier job). A first main mutant, the quota slot not
# given back (remove_timer dropped), was reported as a violation of
# "unregister once on success only" on a WRONG_OBJECT_TYPE path at every
# width once the null object was a heap reference (a trace that shows the
# primitive's result as an invalid object: ESBMC's, not the code's, as far
# as we can tell; the family's job holds); it is replaced by the two below.
slow timer-delete-refund-first/LP64 9 1800
slow not-oom-timer-delete/LP64 9 2400
slow ro-kept-timer-delete/LP64 17 3400
for abi in LP64 ILP32 ILP32-abi; do
  bits=$(image_bits "$abi")
  image_flags "$abi"
  # The main group: the quota slot given back before the timer is
  # unregistered.
  spawn cpp_violation timer-delete-refund-first "$abi" "$bits" timer_delete resources/timer.cc \
    "unregister before changing the quota or closing the proxy" \
    $'  resource_group->unregister_resource(timer);\n  process->remove_timer();\n' $'  process->remove_timer();\n  resource_group->unregister_resource(timer);\n' \
    "${IMAGE_FLAGS[@]}" -DCXXV_HEAP_NULL
  # The main group: the proxy not closed after a successful delete.
  spawn cpp_violation timer-delete-no-close "$abi" "$bits" timer_delete resources/timer.cc \
    "close only a successfully deleted timer" \
    $'  process->remove_timer();\n\n  timer_proxy->clear_external_address();\n' $'  process->remove_timer();\n\n' \
    "${IMAGE_FLAGS[@]}" -DCXXV_HEAP_NULL
  # run.sh's not-oom-timer-delete (the group check failing with
  # MALLOC_FAILED) and ro-kept-timer-delete (ILP32 there) at LP64 and
  # ILP32-abi.
  [ "$abi" = ILP32 ] && continue
  spawn cpp_violation not-oom-timer-delete "$abi" "$bits" timer_delete resources/timer.cc \
    "not_oom: the result is no out-of-memory error" \
    "  if (timer->resource_group() != resource_group) FAIL(WRONG_OBJECT_TYPE);" \
    "  if (timer->resource_group() != resource_group) FAIL(MALLOC_FAILED);" \
    "${IMAGE_FLAGS[@]}" -DCXXV_HEAP_NULL
  spawn cpp_violation ro-kept-timer-delete "$abi" "$bits" timer_delete resources/timer.cc \
    "ro_kept: an argument that can be a program-heap object is unchanged" \
    $'PRIMITIVE(delete) {\n' \
    $'PRIMITIVE(delete) {\n  if (is_byte_array(__args[0]) && !ByteArray::cast(__args[0])->has_external_address()) ByteArray::cast(__args[0])->clear_external_address();\n' \
    "${IMAGE_FLAGS[@]}" -DCXXV_HEAP_NULL
done

# --- task-new (../harness/task_new.cc): LP64 ILP32 ILP32-abi, -DRAW ---
for abi in LP64 ILP32 ILP32-abi; do
  bits=$(image_bits "$abi")
  image_flags "$abi"
  # The main group: a new format-2 task's stack not remembered after the
  # code is stored in it (the write barrier dropped).
  spawn cpp_violation task-new-no-card "$abi" "$bits" task_new objects_inline.h \
    "return an unstarted format-2 task with the original code and no frames" \
    $'  v2_set_records(0, 0);\n  GcMetadata::insert_into_remembered_set(this);\n}' $'  v2_set_records(0, 0);\n}' \
    -DRAW "${IMAGE_FLAGS[@]}"
  # run.sh's task-new-oom-installs and ro-kept-task-new (LP64 there) at
  # ILP32 and ILP32-abi.
  [ "$abi" = LP64 ] && continue
  spawn cpp_violation task-new-oom-installs "$abi" "$bits" task_new primitive_core.cc \
    "oom_clean: the caller process is unchanged" \
    "  if (task == null) FAIL(ALLOCATION_FAILED);" \
    "  if (task == null) { process->object_heap()->set_task(task); FAIL(ALLOCATION_FAILED); }" -DRAW "${IMAGE_FLAGS[@]}"
  spawn cpp_violation ro-kept-task-new "$abi" "$bits" task_new primitive_core.cc \
    "ro_kept: the code argument is unchanged" \
    "  if (task == null) FAIL(ALLOCATION_FAILED);" \
    $'  if (task == null) FAIL(ALLOCATION_FAILED);\n  code->set_has_active_finalizer();' -DRAW "${IMAGE_FLAGS[@]}"
  # The card clause (CONTRACTS.toml [prim_cards]): the code stored into the
  # running task's last field, without a card (ILP32).
  [ "$abi" = ILP32 ] && spawn cpp_violation card-task-new-running-store "$abi" "$bits" task_new primitive_core.cc \
    "card: the running task and the code keep their words (the new task and stack need no mark)" \
    $'    task->stack()->v2_initialize_new_task(code);\n    return task;' \
    $'    task->stack()->v2_initialize_new_task(code);\n    reinterpret_cast<uword*>(reinterpret_cast<uword>(process->object_heap()->task()) - 1)[2] = reinterpret_cast<uword>(code);\n    return task;' \
    -DRAW "${IMAGE_FLAGS[@]}"
done

# --- task-transfer (../harness/task_transfer.cc): LP64 ILP32 ILP32-abi
# (all slow-tier jobs), -DRAW ---
for abi in LP64 ILP32 ILP32-abi; do
  bits=$(image_bits "$abi")
  image_flags "$abi"
  # The main group: the legacy transfer detaches the outgoing task's stack
  # whether or not it was asked to.
  spawn cpp_violation task-transfer-always-detach "$abi" "$bits" task_transfer primitive_core.cc \
    "detach only the outgoing task and only on request" \
    "    if (detach_stack) from->detach_stack();" "    from->detach_stack();" \
    -DRAW "${IMAGE_FLAGS[@]}"
  # The read-only clause: the task argument marked with a finalizer before
  # it is type-checked (the false object, a program-heap root, passed as a
  # task would be written).
  spawn cpp_violation task-transfer-ro-marks-arg "$abi" "$bits" task_transfer primitive_core.cc \
    "ro_kept: the program-heap roots are unchanged" \
    $'PRIMITIVE(task_transfer) {\n' \
    $'PRIMITIVE(task_transfer) {\n  if (is_heap_object(__args[0])) HeapObject::cast(__args[0])->set_has_active_finalizer();\n' \
    -DRAW "${IMAGE_FLAGS[@]}"
  # The card clause (CONTRACTS.toml [prim_cards]): the started stack's
  # barrier taken out (its frames are written, its card stays as it was).
  spawn cpp_violation card-task-transfer-no-start-barrier "$abi" "$bits" task_transfer interpreter_v2.cc \
    "card: a stack whose words changed is carded" \
    $'  GcMetadata::insert_into_remembered_set(to_stack);\n  return true;' $'  return true;' \
    -DRAW "${IMAGE_FLAGS[@]}"
  # run.sh's not-oom-task-transfer (ILP32 there) at LP64 and ILP32-abi.
  [ "$abi" = ILP32 ] && continue
  spawn cpp_violation not-oom-task-transfer "$abi" "$bits" task_transfer primitive_core.cc \
    "not_oom: the result is no out-of-memory error (an immediate other error or the marked task)" \
    "    if (!to->has_stack()) FAIL(ERROR);" "    if (!to->has_stack()) FAIL(CROSS_PROCESS_GC);" -DRAW "${IMAGE_FLAGS[@]}"
done

# --- encode-error-body (../harness/encode_error.cc): LP64 ILP32 ILP32-abi,
# -DRAW --memory-leak-check; and encode-error-body-device-buffer/ILP32-abi ---
for abi in LP64 ILP32 ILP32-abi; do
  bits=$(image_bits "$abi")
  image_flags "$abi"
  # The main group: the overflow check moved before the reload of the
  # interpreter's stack, so an encoding that overflows returns with the
  # task's stack not reloaded.
  spawn cpp_violation encode-error-body-no-reload-on-overflow "$abi" "$bits" encode_error primitive_core.cc \
    "exact result and call sequence on all four outcomes" \
    $'  process->scheduler_thread()->interpreter()->load_stack();\n  if (!success) FAIL(OUT_OF_BOUNDS);\n  ByteArray* result = process->allocate_byte_array(buffer.size());' \
    $'  if (!success) FAIL(OUT_OF_BOUNDS);\n  process->scheduler_thread()->interpreter()->load_stack();\n  ByteArray* result = process->allocate_byte_array(buffer.size());' \
    -DRAW --memory-leak-check "${IMAGE_FLAGS[@]}"
  # The read-only clause has no mutant with the family's own options: the
  # arguments are arbitrary words or the program-heap object, so a write
  # through an argument (run.sh's ro-kept-encode-error, the message marked
  # with a finalizer) is reported as a dereference of an invalid pointer
  # (2026-12-03, every configuration); run.sh's mutant makes the message the
  # program-heap object with -DCXXV_RO_MUTANT.
  # The card clause (CONTRACTS.toml [prim_cards]): a reference stored into
  # the current task's stack field, without a card, on success (ILP32).
  [ "$abi" = ILP32 ] && spawn cpp_violation card-encode-error-task-store "$abi" "$bits" encode_error primitive_core.cc \
    "card: the arguments, the current task and its stack keep their words" \
    $'  memcpy(bytes.address(), buffer.content(), buffer.size());\n  return result;\n}\n\nPRIMITIVE(rebuild_hash_index)' \
    $'  memcpy(bytes.address(), buffer.content(), buffer.size());\n  reinterpret_cast<uword*>(reinterpret_cast<uword>(process->task()) - 1)[1] = reinterpret_cast<uword>(message);\n  return result;\n}\n\nPRIMITIVE(rebuild_hash_index)' \
    -DRAW --memory-leak-check "${IMAGE_FLAGS[@]}"
  # run.sh's encode-error-oom-switches (LP64 there) at ILP32, ILP32-abi.
  [ "$abi" = LP64 ] && continue
  spawn cpp_violation encode-error-oom-switches "$abi" "$bits" encode_error primitive_core.cc \
    "oom_clean: the caller process is unchanged" \
    "  bool success = encoder.encode_error(type, message, process->task()->stack());
  process->scheduler_thread()->interpreter()->load_stack();
  if (!success) FAIL(OUT_OF_BOUNDS);
  ByteArray* result = process->allocate_byte_array(buffer.size());
  if (result == null) FAIL(ALLOCATION_FAILED);" \
    "  bool success = encoder.encode_error(type, message, process->task()->stack());
  process->scheduler_thread()->interpreter()->load_stack();
  if (!success) FAIL(OUT_OF_BOUNDS);
  ByteArray* result = process->allocate_byte_array(buffer.size());
  if (result == null) { process->object_heap()->set_task(process->task()); FAIL(ALLOCATION_FAILED); }" \
    -DRAW --memory-leak-check "${IMAGE_FLAGS[@]}"
done
# The device-buffer variant (the devices' 2 KB buffer in the hosts' branch,
# run.sh's cpp_variant encode-error-body-device-buffer) with the main
# group's defect: one substitution over the buffer's definition and the
# body.
spawn cpp_violation encode-error-body-device-buffer-no-reload ILP32-abi 32 encode_error primitive_core.cc \
  "exact result and call sequence on all four outcomes" \
  $'#define STACK_ENCODING_BUFFER_SIZE (16*1024)\n#endif\n\nPRIMITIVE(encode_error) {\n  ARGS(Object, type, Object, message);\n  MallocedBuffer buffer(STACK_ENCODING_BUFFER_SIZE);\n  if (!buffer.has_content()) FAIL(MALLOC_FAILED);\n  ProgramOrientedEncoder encoder(process->program(), &buffer);\n  process->scheduler_thread()->interpreter()->store_stack();\n  bool success = encoder.encode_error(type, message, process->task()->stack());\n  process->scheduler_thread()->interpreter()->load_stack();\n  if (!success) FAIL(OUT_OF_BOUNDS);\n' \
  $'#define STACK_ENCODING_BUFFER_SIZE (2*1024)\n#endif\n\nPRIMITIVE(encode_error) {\n  ARGS(Object, type, Object, message);\n  MallocedBuffer buffer(STACK_ENCODING_BUFFER_SIZE);\n  if (!buffer.has_content()) FAIL(MALLOC_FAILED);\n  ProgramOrientedEncoder encoder(process->program(), &buffer);\n  process->scheduler_thread()->interpreter()->store_stack();\n  bool success = encoder.encode_error(type, message, process->task()->stack());\n  if (!success) FAIL(OUT_OF_BOUNDS);\n  process->scheduler_thread()->interpreter()->load_stack();\n' \
  -DRAW --memory-leak-check "${DEVICE_ABI_FLAGS[@]}"

# --- event-read-state (../harness/event_read_state.cc): LP64 ILP32 ---
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  # The main group: read_state returns the state without clearing it.
  spawn cpp_violation event-read-state-no-clear "$abi" "$bits" event_read_state resource.cc \
    "clear the resource before releasing its event source mutex" \
    $'  uint32_t state = r->state();\n  r->set_state(0);\n  return state;' $'  uint32_t state = r->state();\n  return state;'
  # run.sh's ro-kept-events-read-state and not-oom-events-read-state (LP64
  # there) at ILP32.
  [ "$abi" = LP64 ] && continue
  spawn cpp_violation ro-kept-events-read-state "$abi" "$bits" event_read_state primitive_events.cc \
    "ro_kept: an argument that can be a program-heap object is unchanged" \
    $'PRIMITIVE(read_state) {\n' \
    $'PRIMITIVE(read_state) {\n  if (is_byte_array(__args[0]) && !ByteArray::cast(__args[0])->has_external_address()) ByteArray::cast(__args[0])->clear_external_address();\n'
  spawn cpp_violation not-oom-events-read-state "$abi" "$bits" event_read_state primitive_events.cc \
    "not_oom: the result is no out-of-memory error" \
    $'  if (source == null) FAIL(WRONG_OBJECT_TYPE);\n  return Smi::from(source->read_state(resource));' \
    $'  if (source == null) FAIL(MALLOC_FAILED);\n  return Smi::from(source->read_state(resource));'
done

# --- process-send-body (../harness/process_send.cc): LP64 ILP32 ILP32-abi
# ILP32-esp32; the inputs extracted from the (mutated) sources by run.sh's
# process_send_model ---
# image_process_send NAME ABI FILE PROPERTY FROM TO: a mutant of the family.
image_process_send() {
  local name="$1" abi="$2" file="$3" property="$4" from="$5" to="$6" bits
  bits=$(image_bits "$abi")
  image_flags "$abi"
  local inc="$ACXX_WORK/$name-$(abi_tag "$abi" "$bits")"
  [[ -n "$filter" && "$name/$abi" != *"$filter"* ]] && return 0
  rm -rf "$inc"
  MUTANT_PREPARE="process_send_model {SRC} $inc" cpp_violation "$name" "$abi" "$bits" process_send "$file" \
    "$property" "$from" "$to" "-I$inc" --unwindsetname "$PROCESS_SEND_UNWIND" "${IMAGE_FLAGS[@]}"
}
for abi in LP64 ILP32 ILP32-esp32; do
  # The main group: a restricted sender's message published without its
  # mailbox limits.
  spawn image_process_send process-send-body-unrestricted "$abi" primitive_core.cc \
    "propagate both mailbox limits for restricted senders" \
    $'  if (policy->restricts_messaging()) {\n    message->set_restricted(quotas.max_mailbox_messages, quotas.max_mailbox_bytes);\n  }\n' ""
  [ "$abi" = LP64 ] && continue
  # run.sh's read-only mutants (LP64 there) at ILP32 and ILP32-esp32.
  spawn image_process_send ro-kept-process-send "$abi" primitive_core.cc \
    "ro_kept: the pid and type arguments are unchanged" \
    $'PRIMITIVE(process_send) {\n' $'PRIMITIVE(process_send) {\n  if (is_heap_object(__args[0])) HeapObject::cast(__args[0])->set_has_active_finalizer();\n'
  spawn image_process_send ro-bytes-process-send "$abi" primitive_core.cc \
    "ro_kept: the pid and type arguments are unchanged" \
    $'PRIMITIVE(process_send) {\n' $'PRIMITIVE(process_send) {\n  if (is_byte_array(__args[0]) && !ByteArray::cast(__args[0])->has_external_address()) { ByteArray::Bytes bytes(ByteArray::cast(__args[0])); if (bytes.length() > 0) bytes.address()[0] ^= 1; }\n'
done
# run.sh's process-send-oom-publishes (LP64, ILP32-esp32 there) at ILP32.
spawn image_process_send process-send-oom-publishes ILP32 primitive_core.cc \
  "oom_clean: no message published or delivered, no byte array neutered" \
  "  if (message == null) FAIL(MALLOC_FAILED);" "  if (message == null) { encoder.take_buffer(); FAIL(MALLOC_FAILED); }"

# --- monitor-notifier-oom (../harness/monitor_notifier_oom.cc): LP64
# ILP32, --unwind 3 --memory-leak-check; the input extracted by run.sh's
# monitor_notifier_oom_inc (its third argument: the deletes it expects) ---
# image_monitor NAME ABI DELETES PROPERTY FROM TO: a mutant of the family.
image_monitor() {
  local name="$1" abi="$2" deletes="$3" property="$4" from="$5" to="$6" bits
  bits=$(image_bits "$abi")
  local inc="$ACXX_WORK/$name-$bits"
  [[ -n "$filter" && "$name/$abi" != *"$filter"* ]] && return 0
  rm -rf "$inc"
  MUTANT_PREPARE_PLAIN="monitor_notifier_oom_inc {SRC} $inc" MUTANT_PREPARE="monitor_notifier_oom_inc {SRC} $inc $deletes" \
    cpp_violation "$name" "$abi" "$bits" monitor_notifier_oom resource.cc \
    "$property" "$from" "$to" "-I$inc" --unwind 3 --memory-leak-check
}
for abi in LP64 ILP32; do
  # The oom_clean group with the family's options (run.sh's
  # monitor-notifier-oom-keeps runs without --memory-leak-check): the
  # notifier the failed message allocation leaves registered (its deletion
  # dropped).
  spawn image_monitor monitor-notifier-oom-keeps-notifier "$abi" 1 \
    "oom_clean: the caller's notifiers and mailbox are unchanged" \
    $'    if (message == null) {\n      delete notifier;\n      return false;\n    }' $'    if (message == null) {\n      return false;\n    }'
  # The main group: the failed message allocation's path also calls
  # delete_resource_monitor, which takes the source's mutex again while
  # registration holds it (a self-deadlock on the devices' mutex). (The
  # notification sent before the notifier is published verifies here: the
  # harness has only the out-of-memory paths, with no pending state, so
  # nothing is sent; the successful registration is
  # event-monitor-lifetime's.)
  spawn image_monitor monitor-notifier-oom-nested-lock "$abi" 2 \
    "serialize monitor registration" \
    $'    if (message == null) {\n      delete notifier;\n      return false;\n    }' \
    $'    if (message == null) {\n      delete_resource_monitor(r);\n      delete notifier;\n      return false;\n    }'
done

# ===== The other families' missing configurations and groups =====

# --- core-entry, core-entry-checked (../harness/core_entry.cc): the device
# variants ILP32-4k and ILP32-abi of run.sh's mutants (LP64, ILP32 there) ---
for abi in ILP32-4k ILP32-abi; do
  image_flags "$abi"
  spawn cpp_violation core-entry-stale-epoch "$abi" 32 core_entry interpreter_v2.cc \
    "the core observes this process's epoch and allocation window in place" \
    "context.epoch = process_->object_heap()->v2_epoch_address();" \
    "static uword stale_epoch; stale_epoch = *process_->object_heap()->v2_epoch_address(); context.epoch = &stale_epoch;" \
    --unwind 3 "${IMAGE_FLAGS[@]}"
  spawn cpp_violation core-entry-trusted-table "$abi" 32 core_entry interpreter_v2.cc \
    "untrusted execution uses only the admitted verified or checked loop" \
    "bool accepted = table->runs_verified(untrusted);" "bool accepted = table->runs_verified(false);" \
    --unwind 3 "${IMAGE_FLAGS[@]}"
  spawn cpp_violation core-entry-no-exit-barrier "$abi" 32 core_entry interpreter_v2.cc \
    "remember the stack of the task running when the core returns" \
    "  GcMetadata::insert_into_remembered_set(process_->task()->stack());
  Object** watermark" "  Object** watermark" \
    --unwind 3 "${IMAGE_FLAGS[@]}"
  spawn cpp_violation core-entry-checked-trusted-table "$abi" 32 core_entry interpreter_v2.cc \
    "untrusted execution uses only the admitted verified or checked loop" \
    "bool accepted = table->runs_verified(untrusted);" "bool accepted = table->runs_verified(false);" \
    --unwind 3 -DTOIT_VERIFIED_CORE_CHECKED_LOOP "${IMAGE_FLAGS[@]}"
done

# --- fresh-stack (../harness/fresh_stack.cc): run.sh's fresh-stack-old-tag
# at the device variant ILP32-4k ---
spawn cpp_violation fresh-stack-old-tag ILP32-4k 32 fresh_stack program.h \
  "initialize all slots on every successful format-2 reservation" \
  "bytecodes.data()[2] == 'C' && bytecodes.data()[3] == '3';" "bytecodes.data()[2] == 'C' && bytecodes.data()[3] == '2';" \
  --unwind 10 -DTOIT_HOST_SMALL_PAGES

# --- gc-process-epoch (../harness/gc_process_epoch.cc): run.sh's
# gc-process-epoch-no-tick (ILP32-esp32 there; heap.h's epoch is the same
# code in every configuration) at LP64, ILP32, ILP32-4k ---
for abi in LP64 ILP32 ILP32-4k; do
  bits=$(image_bits "$abi")
  image_flags "$abi"
  spawn cpp_violation gc-process-epoch-no-tick "$abi" "$bits" gc_process_epoch heap.h \
    "publish epoch and retry state before releasing the lock" \
    "void advance_v2_epoch() { v2_epoch_ = v2_epoch_ + 1; }" "void advance_v2_epoch() { }" "${IMAGE_FLAGS[@]}"
done

# --- double-to-int64 (../harness/double_to_int64.cc): LP64 ILP32 ---
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  # P2: the output cleared on failure.
  spawn cpp_violation double-to-int64-fail-clears "$abi" "$bits" double_to_int64 primitive_core.cc \
    "P2: no write on failure" \
    "  if (!(value >= (double) INT64_MIN && value < (double) INT64_MAX)) return false;" \
    "  if (!(value >= (double) INT64_MIN && value < (double) INT64_MAX)) { *out = 0; return false; }"
  # P3: the range's lower end excluded (-2^63 fails).
  spawn cpp_violation double-to-int64-min-excluded "$abi" "$bits" double_to_int64 primitive_core.cc \
    "P3: succeeds exactly in [-2^63, 2^63)" \
    "  if (!(value >= (double) INT64_MIN && value < (double) INT64_MAX)) return false;" \
    "  if (!(value > (double) INT64_MIN && value < (double) INT64_MAX)) return false;"
done
# run.sh's double-to-int64-range (P1, the cast's overflow; LP64 there) at ILP32.
spawn cpp_violation double-to-int64-range ILP32 32 double_to_int64 primitive_core.cc \
  "floating-point conversion out of range of signedbv on typecast" \
  "value < (double) INT64_MAX))" "value <= (double) INT64_MAX))"

# --- smi-product (../harness/smi_product.cc): LP64 ILP32 (the P4 group is
# compiled only with CXXV_SMI_PRODUCT_EXACT, which no job sets) ---
for abi in LP64 ILP32; do
  bits=$(image_bits "$abi")
  # P2: the product written before the overflow verdict is looked at.
  spawn cpp_violation smi-product-write-before-check "$abi" "$bits" smi_product primitive_core.cc \
    "P2: no write on failure" \
    $'  if (__builtin_mul_overflow(receiver, tagged_other, &result)) return false;\n  *product = reinterpret_cast<Smi*>(result);' \
    $'  bool overflow = __builtin_mul_overflow(receiver, tagged_other, &result);\n  *product = reinterpret_cast<Smi*>(result);\n  if (overflow) return false;'
  # The main group: is_smi tests the two-bit error tag's mask.
  spawn cpp_violation smi-product-smi-mask "$abi" "$bits" smi_product objects.h \
    "the argument is a smi" \
    "  return (reinterpret_cast<uword>(o) & Object::SMI_TAG_MASK) == Object::SMI_TAG;" \
    "  return (reinterpret_cast<uword>(o) & 3) == Object::SMI_TAG;"
done
# run.sh's smi-product-tag (P3; LP64 there) at ILP32.
spawn cpp_violation smi-product-tag ILP32 32 smi_product primitive_core.cc \
  "P3: the result is tagged as a smi" \
  "*product = reinterpret_cast<Smi*>(result);" "*product = reinterpret_cast<Smi*>(result | 1);"
