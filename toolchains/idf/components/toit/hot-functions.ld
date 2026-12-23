/*
Functions and tables that the VM uses all the time.

The linker puts them, in this order, at the start of their output sections
  (see --section-ordering-file in the documentation of GNU ld). Everything else
  follows as before.

The ESP32 runs code from flash through a small cache: 32 KB per core, where
  every address has only two possible places. Constants and the bytecodes of
  the programs go through the same cache. If three pieces that a loop needs
  are a multiple of 16 KB apart, then they evict each other again and again,
  and each miss costs about 4 us. Without this file it is up to the linker, and
  thus changes with every unrelated modification, whether that happens.

The functions of this file fit (almost) into 16 KB, so they can't evict each
  other. The order matters as well: the tables below share their places in the
  cache with the start of the code, since both sections start at a similar
  offset. That's why the code starts with functions that are rarely needed
  together with the interpreter's tables, and ends with the ones that are only
  used by the mark-sweep collector.

An entry that doesn't match anything is ignored: a renamed function gets
  slower again, but nothing breaks.
*/

.flash.text : {

  /* Messages between processes. */
  *(.literal._ZN4toit14MessageEncoder1?encode_a* .text._ZN4toit14MessageEncoder1?encode_a*)
  *(.literal._ZN4toit14MessageEncoder11encode_list* .text._ZN4toit14MessageEncoder11encode_list*)
  *(.literal._ZN4toit14MessageEncoder1?write_cardinal* .text._ZN4toit14MessageEncoder1?write_cardinal*)
  *(.literal._ZN4toit14MessageEncoder1?write_uint8* .text._ZN4toit14MessageEncoder1?write_uint8*)
  *(.literal._ZN4toit14MessageDecoder1?decode_a* .text._ZN4toit14MessageDecoder1?decode_a*)
  *(.literal._ZN4toit14MessageDecoder1?decode_smi* .text._ZN4toit14MessageDecoder1?decode_smi*)
  *(.literal._ZN4toit14MessageDecoder1?read_cardinal* .text._ZN4toit14MessageDecoder1?read_cardinal*)
  *(.literal._ZN4toit14MessageDecoder1?read_uint8* .text._ZN4toit14MessageDecoder1?read_uint8*)

  /* Garbage collection: once per collection. */
  *(.literal._ZN4toit10GcMetadata16set_up_singleton* .text._ZN4toit10GcMetadata16set_up_singleton*)
  *(.literal._ZN4toit12ObjectMemory6set_up* .text._ZN4toit12ObjectMemory6set_up*)
  *(.literal._ZN4toit9Scheduler2gc* .text._ZN4toit9Scheduler2gc*)
  *(.literal._ZN4toit11Interpreter2gc* .text._ZN4toit11Interpreter2gc*)
  *(.literal._ZN4toit10ObjectHeap*external_allocation* .text._ZN4toit10ObjectHeap*external_allocation*)
  *(.literal._ZN4toit10ObjectHeap13iterate_roots* .text._ZN4toit10ObjectHeap13iterate_roots*)
  *(.literal._ZN4toit10ObjectHeap*process_* .text._ZN4toit10ObjectHeap*process_*)
  *(.literal._ZN4toit10ObjectHeap16add_vm_finalizer* .text._ZN4toit10ObjectHeap16add_vm_finalizer*)
  *(.literal._ZN4toit17ToitFinalizerNode15weak_processing* .text._ZN4toit17ToitFinalizerNode15weak_processing*)
  *(.literal._ZN4toit15VmFinalizerNode15weak_processing* .text._ZN4toit15VmFinalizerNode15weak_processing*)
  *(.literal._ZN4toit17ToitFinalizerNode8roots_do* .text._ZN4toit17ToitFinalizerNode8roots_do*)

  /* The linker collects the literals of the functions at the start of a block.
     An assignment ends the block. Without it, the literals of all the other
     functions would end up here. */
  . = ALIGN(4);

  /* Allocation, task switches, and the primitives for them. */
  *libtoit_vm.a:mutex.cc.obj(.literal .literal.* .text .text.*)
  *libtoit_vm.a:objects_runtime.cc.obj(.literal .literal.* .text .text.*)
  *(.literal._ZN4toit11Interpreter10load_stack* .text._ZN4toit11Interpreter10load_stack*)
  *(.literal._ZN4toit11Interpreter11store_stack* .text._ZN4toit11Interpreter11store_stack*)
  *(.literal._ZN4toit11Interpreter7fast_at* .text._ZN4toit11Interpreter7fast_at*)
  *(.literal._ZN4toit11Interpreter9fast_size* .text._ZN4toit11Interpreter9fast_size*)
  *(.literal._ZN4toit7Process19allocate_byte_array* .text._ZN4toit7Process19allocate_byte_array*)
  *(.literal._ZN4toit7Process12peek_message* .text._ZN4toit7Process12peek_message*)
  *(.literal._ZN4toit17AllocationManager5alloc* .text._ZN4toit17AllocationManager5alloc*)
  *(.literal._ZN4toit9Primitive14allocate_array* .text._ZN4toit9Primitive14allocate_array*)
  *(.literal._ZN4toit9Primitive17unmark_from_error* .text._ZN4toit9Primitive17unmark_from_error*)
  *(.literal._ZN4toit*primitive_task_transfer* .text._ZN4toit*primitive_task_transfer*)
  *(.literal._ZN4toit*primitive_task_has_messages* .text._ZN4toit*primitive_task_has_messages*)
  *(.literal._ZN4toit*primitive_array_new* .text._ZN4toit*primitive_array_new*)
  *(.literal._ZN4toit*primitive_byte_array_new* .text._ZN4toit*primitive_byte_array_new*)

  /* Memory and locks of the operating system. */
  *(.literal._ZN4toit2OS*_pages* .text._ZN4toit2OS*_pages*)
  *(.literal._ZN4toit2OS*heap_tag* .text._ZN4toit2OS*heap_tag*)
  *(.literal._ZN4toit2OS29toit_heap_caps_flags_for_heap* .text._ZN4toit2OS29toit_heap_caps_flags_for_heap*)
  *(.literal._ZN4toit6Thread7current* .text._ZN4toit6Thread7current*)
  *(.literal._Znw* .text._Znw*)
  *(.literal._Zdl* .text._Zdl*)
  *(.literal.heap_caps_get_free_size .text.heap_caps_get_free_size)
  *(.literal.heap_caps_match .text.heap_caps_match)
  *(.literal.heap_caps_?et_option .text.heap_caps_?et_option)
  *(.literal.cmpct_get_info_impl .text.cmpct_get_info_impl)
  *(.literal.cmpct_?et_option .text.cmpct_?et_option)
  *(.literal.xQueueGenericSend .text.xQueueGenericSend)
  *(.literal.xQueueSemaphoreTake .text.xQueueSemaphoreTake)
  *(.literal.xTaskGetCurrentTaskHandle .text.xTaskGetCurrentTaskHandle)
  *(.literal.*vTask*ThreadLocalStoragePointer .text.*vTask*ThreadLocalStoragePointer)
  *(.literal.pvTaskIncrementMutexHeldCount .text.pvTaskIncrementMutexHeldCount)
  *(.literal.xTaskPriorityDisinherit .text.xTaskPriorityDisinherit)

  /* Garbage collection: once per object. */
  *(.literal._ZN4toit5Utils8popcount* .text._ZN4toit5Utils8popcount*)
  *libtoit_vm.a:gc_metadata.cc.obj(.literal .literal.* .text .text.*)
  *libtoit_vm.a:object_memory.cc.obj(.literal .literal.* .text .text.*)
  *libtoit_vm.a:object_memory_copying.cc.obj(.literal .literal.* .text .text.*)
  *libtoit_vm.a:two_space_heap.cc.obj(.literal .literal.* .text .text.*)
  *libtoit_vm.a:objects.cc.obj(.literal .literal.* .text .text.*)

  /* Allocation in the heap of a process. */
  *(.literal._ZN4toit10ObjectHeap14allocate_array* .text._ZN4toit10ObjectHeap14allocate_array*)
  *(.literal._ZN4toit10ObjectHeap17allocate_instance* .text._ZN4toit10ObjectHeap17allocate_instance*)
  *(.literal._ZN4toit10ObjectHeap*allocate_*byte_array* .text._ZN4toit10ObjectHeap*allocate_*byte_array*)
  *(.literal._ZN4toit10ObjectHeap2gc* .text._ZN4toit10ObjectHeap2gc*)
  *(.literal._ZN4toit12RootCallback* .text._ZN4toit12RootCallback*)
  *(.literal._ZNK4toit12TwoSpaceHeap* .text._ZNK4toit12TwoSpaceHeap*)
  *(.literal._ZN4toit9ByteArray6_clear* .text._ZN4toit9ByteArray6_clear*)

  /* Only used when collecting the old generation. */
  *libtoit_vm.a:object_memory_mark_sweep.cc.obj(.literal .literal.* .text .text.*)
  . = ALIGN(4);
}
.flash.rodata : {
  *(.rodata._ZZN4toit11Interpreter3runEvE14dispatch_table)
  *(.rodata._ZN4toit5Utils14popcount_tableE)
  *(.rodata._ZN4toit9Primitive17primitive_counts_E)
  *(.rodata._ZNK4toit10HeapObject4size*)
  *(.rodata._ZTVN4toit*Visitor?)
  *(.rodata._ZTVN4toit*Space?)
  *(.rodata._ZTVN4toit*FinalizerNodeE)
  *(.rodata._ZTVN4toit14MallocedBufferE)
  *(.rodata._ZN4toitL20core_primitive_tableE)
}
