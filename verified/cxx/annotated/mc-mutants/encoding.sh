# Copyright (C) 2026 Toit contributors.
#
# The mutants of the encoding area's model-checker families (sourced by
# run.sh at the end of its first phase; every helper of run.sh is defined):
# the trace encoder's read-only modes (encode-trace-*,
# ../harness/encode_trace_readonly.cc: one family per -DCXXV_TRACE_<MODE>),
# the trace encoder's writers and visitor (encoder-*), and the IPC wire
# format's encoder and decoder (ipc-*). Each mutant is a cpp_violation (or a
# wrapper of one): a minimal defect of src/ that must violate exactly the
# named property; its options are the family job's own (run.sh --list), the
# variant's flags included.

# encoding_flags ABI: the variant flags cpp_equivalence appends for ABI (in
# ENCODING_FLAGS): ILP32-abi the devices' ABI, ILP32-esp32 the ESP32
# configuration; none for LP64 and ILP32.
encoding_flags() {
  ENCODING_FLAGS=()
  case "$1" in
    ILP32-abi) ENCODING_FLAGS=("${DEVICE_ABI_FLAGS[@]}") ;;
    ILP32-esp32) ENCODING_FLAGS=("${ESP32_CONFIG[@]}") ;;
  esac
}
# encoding_bits ABI: the word width of ABI.
encoding_bits() { [ "$1" = LP64 ] && echo 64 || echo 32; }

# The inputs that run.sh's wrappers (encoder_handoff, ipc_byte_array_visit,
# ipc_scalar_leaf) extract from src/, here from a mutant's copy SRC into INC
# (MUTANT_PREPARE): the same awk programs.
encoding_neuter_inc() {
  local src="$1" inc="$2"
  mkdir -p "$inc" || return 1
  awk '/^uint8\* ByteArray::neuter\(/ { active=1; found++ }
       active { print }
       active && /^}$/ { active=0 }
       END { if (found != 1 || active) exit 1 }' "$src/objects_runtime.cc" > "$inc/byte_array_neuter.inc"
}
encoding_handoff_inc() {
  local src="$1" inc="$2"
  encoding_neuter_inc "$src" "$inc" || return 1
  awk '/^uint8\* MessageEncoder::take_buffer\(/ { taking=1 }
       taking && /array->clear_has_active_finalizer\(\);/ { sub(/array->clear_has_active_finalizer\(\);/, "observe_finalizer_clear(array);"); calls++ }
       taking && /^}$/ { taking=0 }
       { print }
       END { if (calls != 1) exit 1 }' "$src/messaging.cc" > "$inc/encoder_tables.inc"
}
encoding_byte_array_visit_inc() {
  local src="$1" inc="$2"
  mkdir -p "$inc" || return 1
  awk '/^bool MessageEncoder::encode_(copy|byte_array)\(/ { active=1 }
       active && /write_uint8\(/ { sub(/write_uint8\(/, "visit_tag(this, "); tags++ }
       active && /write_cardinal\(/ { sub(/write_cardinal\(/, "visit_cardinal(this, "); lengths++ }
       active && /write_bytes\(/ { sub(/write_bytes\(/, "visit_bytes(this, "); contents++ }
       active && /write_block\(/ { sub(/write_block\(/, "visit_block(this, "); blocks++ }
       active && /data = malloc\(/ { sub(/malloc\(/, "allocate_copy("); allocations++ }
       active && /memcpy\(/ { sub(/memcpy\(/, "copy_payload("); copies++ }
       active && /^}$/ { active=0 }
       { print }
       END { if (allocations != 1 || copies != 1 || tags != 1 || lengths != 1 || contents != 1 || blocks != 2) exit 1 }' "$src/messaging.cc" > "$inc/ipc_byte_array_visit.inc"
}
encoding_scalar_leaf_inc() {
  local src="$1" inc="$2"
  mkdir -p "$inc" || return 1
  awk '/^bool MessageEncoder::encode_(array|list_slice|list|map|byte_array|copy)\(/ { print; print "  CXXV_ASSERT(false, \"scalar encoding never enters a compound value\"); return false;"; enc++; next }
       /^Object\* MessageDecoder::decode_(array|map|string|byte_array)\(/ { print; print "  CXXV_ASSERT(false, \"scalar decoding never enters a compound value\"); return nullptr;"; dec++; next }
       { print }
       END { if (enc != 6 || dec != 4) exit 1 }' "$src/messaging.cc" > "$inc/ipc_scalar_messaging.inc"
}
# encoding_prepared_mutant PREPARE JOB ABI BITS HARNESS FILE PROPERTY FROM TO
# [OPTIONS...]: a cpp_violation whose prepared inputs (PREPARE SRC INC, one of
# the functions above) come from the mutated sources; -I of them first, as
# the family's wrapper passes it.
encoding_prepared_mutant() {
  local prepare="$1" job="$2" abi="$3" bits="$4" harness="$5" file="$6" property="$7" from="$8" to="$9"
  shift 9
  # Only a selected job touches its inputs (another run of this checkout,
  # of another filter or tier, may be using them).
  mc_select "$job/$abi" || return 0
  local inc="$ACXX_WORK/$job-$(abi_tag "$abi" "$bits")-inputs"
  rm -rf "$inc"
  MUTANT_PREPARE="$prepare {SRC} $inc" cpp_violation "$job" "$abi" "$bits" "$harness" "$file" \
    "$property" "$from" "$to" "-I$inc" "$@"
}

# --- encode-trace-* (../harness/encode_trace_readonly.cc) ---
# Every mode's group trace_readonly: a store into an object or the program
# that the trace encoder must only read, in the function that mode runs
# (the recursion is a stub elsewhere). The modes with unprefixed assertions
# (ACCEPT, TASK, ERROR_BODY: group main) get a mutant of those too. The
# 40-frame trace cap of the ESP32 configuration (src/encoder.cc) is no part
# of the read-only property (a cap of any value writes only the buffer): its
# mutant is encoder-frames-freertos's.
fast_cap encode-trace-format1-records-count/LP64 7
fast_cap encode-trace-stack-cuts-records/LP64 7
fast_cap encode-trace-format1-walk-bound/LP64 7
for abi in LP64 ILP32; do
  bits=$(encoding_bits "$abi")
  # ACCEPT: the dispatch clears an instance's finalizer bit (a header store)
  # as it hands it on.
  spawn cpp_violation encode-trace-accept-clears-finalizer "$abi" "$bits" encode_trace_readonly visitor.cc \
    "trace_readonly: accept's dispatch writes no object" \
    "      visit_instance(Instance::cast(heap_object));" \
    $'      heap_object->clear_has_active_finalizer();\n      visit_instance(Instance::cast(heap_object));' \
    -DCXXV_TRACE_ACCEPT
  # ACCEPT, group main: the break after the array case lost (an array is
  # visited as an array and as a byte array).
  spawn cpp_violation encode-trace-accept-falls-through "$abi" "$bits" encode_trace_readonly visitor.cc \
    "one visit per accepted object" \
    $'      visit_array(Array::cast(heap_object));\n      break;' \
    "      visit_array(Array::cast(heap_object));" \
    -DCXXV_TRACE_ACCEPT
done
for abi in LP64 ILP32 ILP32-esp32; do
  bits=$(encoding_bits "$abi")
  encoding_flags "$abi"
  # SCALAR: visit_double canonicalizes a negative zero in the boxed double
  # itself (x + 0.0 stored back) instead of in the value it writes.
  spawn cpp_violation encode-trace-scalar-canonicalizes-double "$abi" "$bits" encode_trace_readonly encoder_visitor.h \
    "trace_readonly: a boxed number is unchanged" \
    "    encoder_->write_double(d->value());" \
    $'    d->_set_value(d->value() + 0.0);\n    encoder_->write_double(d->value());' \
    -DCXXV_TRACE_SCALAR --unwind 9 "${ENCODING_FLAGS[@]}"
  # STRING: visit_string truncates the string itself to the printed prefix
  # (its length field) instead of only marking the cut in the encoding.
  spawn cpp_violation encode-trace-string-truncates-string "$abi" "$bits" encode_trace_readonly encoder_visitor.h \
    "trace_readonly: the string and its content are unchanged" \
    $'    if (truncated) {\n      encoder_->write_byte(\'.\');' \
    $'    if (truncated) {\n      string->_set_length(printed);\n      encoder_->write_byte(\'.\');' \
    -DCXXV_TRACE_STRING --unwind 257 "${ENCODING_FLAGS[@]}"
  # BYTE_ARRAY: write_byte_array drops an external proxy's native pointer
  # (the IPC encoder's neutering, confused with the trace's encoding).
  spawn cpp_violation encode-trace-byte-array-clears-proxy "$abi" "$bits" encode_trace_readonly encoder.cc \
    "trace_readonly: the byte array and its content are unchanged" \
    $'    write_byte_array_header(0);\n    return;' \
    $'    array->clear_external_address();\n    write_byte_array_header(0);\n    return;' \
    -DCXXV_TRACE_BYTE_ARRAY --unwind 41 "${ENCODING_FLAGS[@]}"
  # ARRAY: visit_elements clears each element slot after encoding it.
  spawn cpp_violation encode-trace-array-clears-slot "$abi" "$bits" encode_trace_readonly encoder_visitor.h \
    "trace_readonly: the array and the instance are unchanged" \
    "      sub.accept(backing_array->at(i));" \
    $'      sub.accept(backing_array->at(i));\n      backing_array->at_put(i, Smi::zero());' \
    -DCXXV_TRACE_ARRAY --unwind 11 "${ENCODING_FLAGS[@]}"
  # TASK: visit_task detaches the task's stack before encoding the task.
  spawn cpp_violation encode-trace-task-detaches-stack "$abi" "$bits" encode_trace_readonly encoder_visitor.h \
    "trace_readonly: the array and the instance are unchanged" \
    "    visit_instance(value);" \
    $'    value->detach_stack();\n    visit_instance(value);' \
    -DCXXV_TRACE_TASK --unwind 9 "${ENCODING_FLAGS[@]}"
  # TASK, group main: visit_task encodes the task's stack field instead of
  # the task.
  spawn cpp_violation encode-trace-task-visits-stack "$abi" "$bits" encode_trace_readonly encoder_visitor.h \
    "visit_task visits one instance" \
    "    visit_instance(value);" "    accept(value->stack());" \
    -DCXXV_TRACE_TASK --unwind 9 "${ENCODING_FLAGS[@]}"
  # STACK: visit_stack cuts the stack's frame records (its frame top) after
  # the walk, a reset meant for the walker.
  spawn cpp_violation encode-trace-stack-cuts-records "$abi" "$bits" encode_trace_readonly encoder.cc \
    "trace_readonly: the stack is unchanged" \
    "  stack->frames_do(encoder_->program(), &doit);" \
    $'  stack->frames_do(encoder_->program(), &doit);\n  stack->v2_set_frame_top(0);' \
    -DCXXV_TRACE_STACK --unwind 9 --unwindsetname N@toit@S@Stack@v2_frames_do:0:4 "${ENCODING_FLAGS[@]}"
  # FRAME_STEP: V2FrameWalker::next stores the top frame's advanced bci
  # back into the stack instead of keeping it local.
  spawn cpp_violation encode-trace-frame-step-stores-bci "$abi" "$bits" encode_trace_readonly objects.cc \
    "trace_readonly: every stack word is unchanged" \
    "        bci += V2_OPCODE_LENGTHS[program->bytecodes[bci]];" \
    $'        bci += V2_OPCODE_LENGTHS[program->bytecodes[bci]];\n        stack_->v2_set_bci(bci);' \
    -DCXXV_TRACE_FRAME_STEP --unwind 9 "${ENCODING_FLAGS[@]}"
  # FORMAT1: the format-1 walk records the frame count it found in the
  # stack's try-top field (a store into the stack, after the walk; a store
  # into its top field inside the walk moves the slots it reads, and the
  # pointer check fires first).
  spawn cpp_violation encode-trace-format1-records-count "$abi" "$bits" encode_trace_readonly objects.cc \
    "trace_readonly: the stack is unchanged" \
    $'    last_return_bcp = return_bcp;\n  }\n  return frame_no;\n}' \
    $'    last_return_bcp = return_bcp;\n  }\n  _set_try_top(frame_no);\n  return frame_no;\n}' \
    -DCXXV_TRACE_FORMAT1 --unwind 9 "${ENCODING_FLAGS[@]}"
  # The bounds of the model's reads (the harness's pointer checks: every
  # read stays inside the harness object it reads). BYTE_ARRAY: the
  # encoded prefix one byte longer than the 40 bytes the model stores.
  spawn cpp_violation encode-trace-byte-array-prefix-bound "$abi" "$bits" encode_trace_readonly encoder.cc \
    "dereference failure: array bounds violated" \
    "  const word limit = Utils::min(bytes.length(), word{40});" \
    "  const word limit = Utils::min(bytes.length(), word{41});" \
    -DCXXV_TRACE_BYTE_ARRAY --unwind 41 "${ENCODING_FLAGS[@]}"
  # FRAME_STEP: the top frame's opcode read at bci == the bytecodes'
  # length (the bound off by one).
  spawn cpp_violation encode-trace-frame-step-bytecode-bound "$abi" "$bits" encode_trace_readonly objects.cc \
    "dereference failure: array bounds violated: heap object" \
    "if (0 <= bci && bci < program->bytecodes.length() &&" \
    "if (0 <= bci && bci <= program->bytecodes.length() &&" \
    -DCXXV_TRACE_FRAME_STEP --unwind 9 "${ENCODING_FLAGS[@]}"
  # FORMAT1: the walk's loop one slot longer: a frame marker in the last
  # slot reads its return bcp past the stack's end.
  spawn cpp_violation encode-trace-format1-walk-bound "$abi" "$bits" encode_trace_readonly objects.cc \
    "dereference failure: array bounds violated" \
    "  for (word index = 0; index < stack_length - 1; index++) {" \
    "  for (word index = 0; index < stack_length; index++) {" \
    -DCXXV_TRACE_FORMAT1 --unwind 9 "${ENCODING_FLAGS[@]}"
  # ERROR_BODY: the constructor NUL-terminates the snapshot UUID in place
  # (its last byte), treating it as a C string.
  spawn cpp_violation encode-trace-error-body-terminates-uuid "$abi" "$bits" encode_trace_readonly encoder.cc \
    "trace_readonly: the program (its roots and snapshot UUID) is unchanged" \
    "  const uint8* snapshot_uuid = program->snapshot_uuid();" \
    $'  uint8* snapshot_uuid = program->snapshot_uuid_;\n  snapshot_uuid[UUID_SIZE - 1] = 0;' \
    -DCXXV_TRACE_ERROR_BODY --unwind 17 "${ENCODING_FLAGS[@]}"
  # ERROR_BODY, group main: encode_error leaves out the stack.
  spawn cpp_violation encode-trace-error-body-drops-stack "$abi" "$bits" encode_trace_readonly encoder.cc \
    "encode_error accepts its type, message and stack" \
    $'  visitor.accept(message);\n  visitor.accept(stack);' "  visitor.accept(message);" \
    -DCXXV_TRACE_ERROR_BODY --unwind 17 "${ENCODING_FLAGS[@]}"
done

# --- encoder-frames, encoder-frames-freertos (../harness/encoder_frames.cc) ---
# The bottom region's boundary off by one: one frame fewer from the bottom
# of the stack.
for abi in LP64 ILP32; do
  bits=$(encoding_bits "$abi")
  spawn cpp_violation encoder-frames-bottom-boundary "$abi" "$bits" encoder_frames encoder.cc \
    "callback preserves prefix count" \
    "    return (index < boundary_1) || (number_of_frames_ - index) <= boundary_2;" \
    "    return (index < boundary_1) || (number_of_frames_ - index) < boundary_2;" \
    --unwind 9
done
# The devices' cap (TOIT_FREERTOS: 40 frames, about 629 bytes of trace)
# replaced by the hosts' 100: a device-only defect.
spawn cpp_violation encoder-frames-freertos-host-cap ILP32 32 encoder_frames encoder.cc \
  "announced count equals selected frames at end of traversal" \
  "#define MAX_NUMBER_OF_STACK_FRAMES  40" "#define MAX_NUMBER_OF_STACK_FRAMES  100" \
  --unwind 9 -DCXXV_FREERTOS_TRACE

# --- encoder-buffer (../harness/encoder_buffer.cc) ---
for abi in LP64 ILP32; do
  bits=$(encoding_bits "$abi")
  # take_content keeps the length of the storage it hands away (a full
  # buffer is no longer flagged).
  spawn cpp_violation encoder-buffer-take-keeps-length "$abi" "$bits" encoder_buffer encoder.h \
    "transfer storage and preserve size" \
    $'    buffer_ = null;\n    length_ = 0;\n    return result;' $'    buffer_ = null;\n    return result;' \
    --memory-leak-check
  # The overflow test off by one: a buffer exactly full is not flagged,
  # first of all the empty buffer of a failed allocation (pos_ and length_
  # both 0), which then reads as a successful encoding.
  spawn cpp_violation encoder-buffer-overflow-boundary "$abi" "$bits" encoder_buffer encoder.h \
    "initial state reflects allocation" \
    "    return pos_ >= length_;" "    return pos_ > length_;" \
    --memory-leak-check
done

# --- encoder-byte-array (../harness/encoder_byte_array.cc) ---
# The proxy test without its external-address condition: an in-heap byte
# array whose content happens to look like a non-raw tag is encoded empty.
for abi in LP64 ILP32; do
  bits=$(encoding_bits "$abi")
  spawn cpp_violation encoder-byte-array-proxy-test "$abi" "$bits" encoder_byte_array encoder.cc \
    "encoded size equals header plus capped length" \
    "  if (array->has_external_address() && array->external_tag() != RawByteTag) {" \
    "  if (array->external_tag() != RawByteTag) {" \
    --unwind 41
done

# --- encoder-numbers (../harness/encoder_numbers.cc) ---
for abi in LP64 ILP32; do
  bits=$(encoding_bits "$abi")
  # INT32_MIN admitted to the four-byte form (the wire format keeps it in
  # the eight-byte form).
  spawn cpp_violation encoder-numbers-int32-min "$abi" "$bits" encoder_numbers encoder.cc \
    "wire tag and encoded length" \
    "const int64 MY_INT32_MIN = -2147483647;" "const int64 MY_INT32_MIN = -2147483647 - 1;" \
    --unwind 9 --fp2bv
  # put_uint16 writes its bytes little-endian.
  spawn cpp_violation encoder-numbers-uint16-order "$abi" "$bits" encoder_numbers encoder.h \
    "each payload byte is in big-endian order" \
    $'    put_uint8((uint8) (value >> 8));\n    put_uint8((uint8) value);' \
    $'    put_uint8((uint8) value);\n    put_uint8((uint8) (value >> 8));' \
    --unwind 9 --fp2bv
done

# --- encoder-collections (../harness/encoder_collections.cc) ---
for abi in LP64 ILP32 ILP32-abi; do
  bits=$(encoding_bits "$abi")
  encoding_flags "$abi"
  # is_valid_list without its lower bound: a list with a negative size
  # field is encoded as a list.
  spawn cpp_violation encoder-collections-list-negative-size "$abi" "$bits" encoder_collections encoder_visitor.h \
    "list requires an array and a tagged size within the backing length" \
    "    return 0 <= value && value <= Array::cast(backing)->length();" \
    "    return value <= Array::cast(backing)->length();" \
    --unwind 11 "${ENCODING_FLAGS[@]}"
  # The nesting limit off by one: a collection at level 16 is entered.
  spawn cpp_violation encoder-collections-nesting-limit "$abi" "$bits" encoder_collections encoder_visitor.h \
    "skip exactly full buffers and depth-limited collections" \
    "    if (level_ >= MAX_NESTING_LEVEL) {" "    if (level_ > MAX_NESTING_LEVEL) {" \
    --unwind 11 "${ENCODING_FLAGS[@]}"
  # The collection at the depth limit written as null, as this line did
  # before upstream's form (#3374): not an opaque instance.
  spawn cpp_violation encoder-collections-limit-null "$abi" "$bits" encoder_collections encoder_visitor.h \
    "skip output on overflow and encode an opaque instance at the depth limit" \
    "      write_opaque(collection);" "      encoder_->write_byte('Z');" \
    --unwind 11 "${ENCODING_FLAGS[@]}"
done

# --- encoder-scalar (../harness/encoder_scalar.cc) ---
for abi in LP64 ILP32 ILP32-abi; do
  bits=$(encoding_bits "$abi")
  encoding_flags "$abi"
  # The break after the double case lost: a double is also written as a
  # large integer.
  spawn cpp_violation encoder-scalar-double-falls-through "$abi" "$bits" encoder_scalar visitor.cc \
    "dispatch each scalar to its writer once with the exact value or marker" \
    $'      visit_double(Double::cast(heap_object));\n      break;' \
    "      visit_double(Double::cast(heap_object));" \
    --fp2bv --unwind 9 "${ENCODING_FLAGS[@]}"
  # An oddball dispatched as an instance.
  spawn cpp_violation encoder-scalar-oddball-as-instance "$abi" "$bits" encoder_scalar visitor.cc \
    "scalar never enters a compound-object visitor" \
    "      visit_oddball(HeapObject::cast(heap_object));" \
    "      visit_instance(Instance::cast(heap_object));" \
    --fp2bv --unwind 9 "${ENCODING_FLAGS[@]}"
  # visit_oddball's third comparison copied from the second: false reaches
  # UNREACHABLE.
  spawn cpp_violation encoder-scalar-false-unreachable "$abi" "$bits" encoder_scalar encoder_visitor.h \
    "a valid scalar never reaches VM failure" \
    "    else if (oddball == program->false_object()) encoder_->write_byte('F');" \
    "    else if (oddball == program->true_object()) encoder_->write_byte('F');" \
    --fp2bv --unwind 9 "${ENCODING_FLAGS[@]}"
done

# --- ipc-array-fields (../harness/ipc_array_fields.cc) ---
for abi in LP64 ILP32; do
  bits=$(encoding_bits "$abi")
  # read_block's bound off by one: a block beyond the table is read (its
  # pointer and length from the bytes after the table).
  spawn cpp_violation ipc-array-fields-block-beyond-table "$abi" "$bits" ipc_array_fields messaging.cc \
    "refuse a block beyond the table" \
    "  if (blocks_read_ >= block_count_) return false;" "  if (blocks_read_ > block_count_) return false;" \
    --unwind 9 --unwindsetname N@toit@S@MessageEncoder@write_cardinal:0:5,N@toit@S@MessageDecoder@read_cardinal_64:0:5
  # finish's room check off by one: a message that fills its room exactly
  # is refused.
  spawn cpp_violation ipc-array-fields-finish-room "$abi" "$bits" ipc_array_fields messaging.cc \
    "the message fits its measured size and fills its table" \
    "  if (buffer_ == null || cursor_ > capacity_ || blocks_ != table_size_) return false;" \
    "  if (buffer_ == null || cursor_ >= capacity_ || blocks_ != table_size_) return false;" \
    --unwind 9 --unwindsetname N@toit@S@MessageEncoder@write_cardinal:0:5,N@toit@S@MessageDecoder@read_cardinal_64:0:5
done

# --- ipc-cardinal-wire (../harness/ipc_cardinal.cc) ---
for abi in LP64:10 ILP32:5; do
  a="${abi%:*}" unwind="${abi#*:}"
  bits=$(encoding_bits "$a")
  # read_cardinal_64 advances by eight bits per digit (the wire's digits
  # carry seven).
  spawn cpp_violation ipc-cardinal-wire-decode-shift "$a" "$bits" ipc_cardinal messaging.cc \
    "read the original word and stop at the end of its field" \
    $'    shift += 7;\n    byte = read_uint8();' $'    shift += 8;\n    byte = read_uint8();' \
    --unwind "$unwind"
  # write_cardinal's loop bound off by one: a remainder of exactly 128 is
  # written as one byte with its continuation bit set.
  spawn cpp_violation ipc-cardinal-wire-encode-boundary "$a" "$bits" ipc_cardinal messaging.cc \
    "read the original word and stop at the end of its field" \
    "  while (value >= 128) {" "  while (value > 128) {" \
    --unwind "$unwind"
done

# --- ipc-smi, ipc-fixed-scalar (../harness/ipc_smi.cc, ipc_fixed_scalar.cc) ---
for abi in LP64 ILP32; do
  bits=$(encoding_bits "$abi")
  # The disposal's loop over the table off by one: a message without blocks
  # frees the word after its header as a block.
  spawn encoding_prepared_mutant encoding_scalar_leaf_inc ipc-smi-dispose-beyond-table "$abi" "$bits" ipc_smi messaging.cc \
    "integer leaves release only their message, once" \
    $'  for (uint32 i = 0; i < count; i++) {\n    free(blocks[i]);' \
    $'  for (uint32 i = 0; i <= count; i++) {\n    free(blocks[i]);' \
    --unwind 2 --unwindsetname "__memcpy_impl:0:9,N@toit@S@MessageEncoder@write_cardinal:0:10,N@toit@S@MessageDecoder@read_cardinal_64:0:10"
  # encode_smi's sign test off by one: zero goes with the negative tag.
  spawn encoding_prepared_mutant encoding_scalar_leaf_inc ipc-smi-zero-sign "$abi" "$bits" ipc_smi messaging.cc \
    "wire tag identifies sign" \
    $'  if (value >= 0) {\n    write_uint8(TAG_POSITIVE_SMI);' \
    $'  if (value > 0) {\n    write_uint8(TAG_POSITIVE_SMI);' \
    --unwind 2 --unwindsetname "__memcpy_impl:0:9,N@toit@S@MessageEncoder@write_cardinal:0:10,N@toit@S@MessageDecoder@read_cardinal_64:0:10"
  # The disposal's loop off by one (as above), for a fixed scalar.
  spawn encoding_prepared_mutant encoding_scalar_leaf_inc ipc-fixed-scalar-dispose-beyond-table "$abi" "$bits" ipc_fixed_scalar messaging.cc \
    "a fixed scalar's disposal frees only its message, once" \
    $'  for (uint32 i = 0; i < count; i++) {\n    free(blocks[i]);' \
    $'  for (uint32 i = 0; i <= count; i++) {\n    free(blocks[i]);' \
    --unwind 2 --unwindsetname "__memcpy_impl:0:9,N@toit@S@MessageEncoder@write_cardinal:0:2,N@toit@S@MessageDecoder@read_cardinal_64:0:2"
  # write_uint64 writes four bytes (the wrong width): the eight-byte
  # payload of a double or a large integer is cut. (read_uint64's bound off
  # by one, next < size_, is killed too, but by a different assertion per
  # word width and path: no single property.)
  spawn encoding_prepared_mutant encoding_scalar_leaf_inc ipc-fixed-scalar-payload-width "$abi" "$bits" ipc_fixed_scalar messaging.cc \
    "sizing charges exactly the wire extent" \
    "  write_bytes(&value, sizeof(uint64));" "  write_bytes(&value, sizeof(uint32));" \
    --unwind 2 --unwindsetname "__memcpy_impl:0:9,N@toit@S@MessageEncoder@write_cardinal:0:2,N@toit@S@MessageDecoder@read_cardinal_64:0:2"
done

# --- ipc-transferred-array (../harness/ipc_transferred_array.cc) ---
for abi in LP64 ILP32; do
  bits=$(encoding_bits "$abi")
  # The size limit checked on the out-of-line bytes alone, without the
  # envelope's encoding.
  spawn encoding_prepared_mutant encoding_neuter_inc ipc-transferred-array-limit-without-envelope "$abi" "$bits" ipc_transferred_array messaging.h \
    "include the envelope bytes in the IPC size limit" \
    "    if (total_size() > MESSAGING_ENCODING_MAX_SIZE) too_large_ = true;" \
    "    if (external_bytes_ > MESSAGING_ENCODING_MAX_SIZE) too_large_ = true;" \
    "${ipc_array_bounds[@]}"
  # take_buffer leaves the neutered array's finalizer active.
  spawn encoding_prepared_mutant encoding_neuter_inc ipc-transferred-array-keeps-finalizer "$abi" "$bits" ipc_transferred_array messaging.cc \
    "move the external block from the sender into the message" \
    "    array->clear_has_active_finalizer();" "" \
    "${ipc_array_bounds[@]}"
done

# --- encoder-handoff (../harness/encoder_handoff.cc) ---
fast_cap encoder-handoff-last-copy-leaked/LP64 12
fast_cap encoder-handoff-clear-before-neuter/LP64 12
for abi in LP64 ILP32; do
  bits=$(encoding_bits "$abi")
  # The destructor's loop over the copies off by one: an aborted encoding
  # leaks its last copy. (take_buffer's disarming loop starting at the
  # second copy is killed too, but by "disarm buffer and copied-block
  # ownership ..." or "abort frees owned storage ..." depending on the
  # witness ESBMC picks: no single property.)
  spawn encoding_prepared_mutant encoding_handoff_inc encoder-handoff-last-copy-leaked "$abi" "$bits" encoder_handoff messaging.cc \
    "abort frees owned storage, while publication leaves it with the message" \
    $'  for (unsigned i = 0; i < copied_count_; i++) {\n    free(copied_[i]);' \
    $'  for (unsigned i = 0; i + 1 < copied_count_; i++) {\n    free(copied_[i]);' \
    --unwind 10
  # The finalizer cleared before the array is detached (the two statements
  # swapped).
  spawn encoding_prepared_mutant encoding_handoff_inc encoder-handoff-clear-before-neuter "$abi" "$bits" encoder_handoff messaging.cc \
    "clear the finalizer of the array just detached" \
    $'    array->neuter(process_);\n\n    // Optimization: Eagerly remove any disposing finalizer, so the garbage\n    // collector does not have to deal with disposing a neutered byte array.\n    array->clear_has_active_finalizer();' \
    $'    array->clear_has_active_finalizer();\n\n    // Optimization: Eagerly remove any disposing finalizer, so the garbage\n    // collector does not have to deal with disposing a neutered byte array.\n    array->neuter(process_);' \
    --unwind 10
done

# --- ipc-byte-array-visit (../harness/ipc_byte_array_visit.cc) ---
# LP64: 692 s of CPU time (2026-12-23), above the fast tier's 600 s.
slow ipc-byte-array-visit-misses-last-transfer/LP64 20 2400
# The repeated-reference search skips the last transfer: a second
# reference to the array transferred last is transferred again (two decoded
# arrays would own the same allocation).
for abi in LP64 ILP32; do
  bits=$(encoding_bits "$abi")
  spawn encoding_prepared_mutant encoding_byte_array_visit_inc ipc-byte-array-visit-misses-last-transfer "$abi" "$bits" ipc_byte_array_visit messaging.cc \
    "classify each reference and allocate only for an admitted out-of-line duplicate" \
    $'  for (unsigned i = 0; i < transferred_count_; i++) {\n    if (transferred_[i] == object) return encode_copy(object, TAG_BYTE_ARRAY);' \
    $'  for (unsigned i = 0; i + 1 < transferred_count_; i++) {\n    if (transferred_[i] == object) return encode_copy(object, TAG_BYTE_ARRAY);' \
    --unwind 9
done
