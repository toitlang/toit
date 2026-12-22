// Copyright (C) 2026 Toit contributors.
//
// MUST FAIL (run.sh: `external-string-beyond-block`): a string of 4999
// bytes over a block of 10. Verified before the contract related the length
// to the block (the review of core/string-content).

#include <stdlib.h>
#include <string.h>
#include <external_blocks.h>

String *length_beyond_block(ObjectHeap *heap)
//@ requires [_]object_heap(heap, ?p) &*& [?f]process(p, ?prog, ?ids) &*& heap(?objs, ?H);
/*@ ensures [f]process(p, prog, ids) &*& (result == 0 ? heap(objs, H) :
      heap(cons(result, objs), ?H2) &*& has_tag(H2, result, STRING_TAG) == true); @*/
{
  void *memory = malloc(10);
  if (memory == 0) return 0;
  memset(memory, 'a', 10);
  //@ chars_to_uchars(memory);
  //@ close chars_((char *)memory + 10, 0, nil);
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
