// Copyright (C) 2026 Toit contributors.
//
// MUST FAIL (run.sh: `external-string-unwritten`): a string over a block
// nothing has written. Verified before the contract asked for written
// bytes (the review of core/string-content).

#include <stdlib.h>
#include <string.h>
#include <external_blocks.h>

String *unwritten_string(ObjectHeap *heap)
//@ requires [_]object_heap(heap, ?p) &*& [?f]process(p, ?prog, ?ids) &*& heap(?objs, ?H);
/*@ ensures [f]process(p, prog, ids) &*& (result == 0 ? heap(objs, H) :
      heap(cons(result, objs), ?H2) &*& has_tag(H2, result, STRING_TAG) == true); @*/
{
  void *memory = malloc(5000);
  if (memory == 0) return 0;
  //@ close msg_block(memory, 4999, true);
  String *result = ObjectHeap_allocate_external_string(heap, 4999, (uint8 *)memory, true);
  //@ open allocated(objs, H, p, result, _, _);
  if (result == 0) {
    //@ msg_block_open(memory);
    free(memory);
    return 0;
  }
  //@ leak lends_block(result, memory, _, _);  // The VM finalizer owns the block.
  return result;
}
