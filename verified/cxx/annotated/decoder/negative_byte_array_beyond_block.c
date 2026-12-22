// Copyright (C) 2026 Toit contributors.
//
// MUST FAIL (run.sh: `external-byte-array-beyond-block`): a byte array one
// byte longer than its block.

#include <stdlib.h>
#include <string.h>
#include <external_blocks.h>

ByteArray *byte_array_beyond_block(ObjectHeap *heap)
//@ requires [_]object_heap(heap, ?p) &*& [?f]process(p, ?prog, ?ids) &*& heap(?objs, ?H);
/*@ ensures [f]process(p, prog, ids) &*& (result == 0 ? heap(objs, H) :
      heap(cons(result, objs), ?H2) &*& has_tag(H2, result, BYTE_ARRAY_TAG) == true); @*/
{
  void *memory = malloc(5000);
  if (memory == 0) return 0;
  memset(memory, 'a', 5000);
  //@ chars_to_uchars(memory);
  //@ close chars_((char *)memory + 5000, 0, nil);
  //@ close msg_block(memory, 5001, false);
  ByteArray *result = ObjectHeap_allocate_external_byte_array(heap, 5001, (uint8 *)memory, true, false);
  //@ open allocated(objs, H, p, result, _, _);
  if (result == 0) {
    //@ msg_block_open(memory);
    free(memory);
    return 0;
  }
  //@ leak lends_block(result, memory, _, _);  // The VM finalizer owns the block.
  return result;
}
