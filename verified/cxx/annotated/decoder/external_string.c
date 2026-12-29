// Copyright (C) 2026 Toit contributors.
//
// What external_blocks.h asks for can be given: a written block of the
// string's length and its terminator (run.sh: `external-string`). The
// negative tests next to it differ from it in one thing each.

#include <stdlib.h>
#include <string.h>
#include <external_blocks.h>

String *external_string(ObjectHeap *heap)
//@ requires [_]object_heap(heap, ?p) &*& [?f]process(p, ?prog, ?ids) &*& heap(?objs, ?H);
/*@ ensures [f]process(p, prog, ids) &*& (result == 0 ? heap(objs, H) :
      heap(cons(result, objs), ?H2) &*& has_tag(H2, result, STRING_TAG) == true); @*/
{
  void *memory = malloc(5000);
  if (memory == 0) return 0;
  memset(memory, 'a', 5000);
  //@ chars_to_uchars(memory);
  //@ close chars_((char *)memory + 5000, 0, nil);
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
