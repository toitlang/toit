// Copyright (C) 2026 Toit contributors.
//
// Strings and byte arrays over a malloced block the caller hands over
// (ObjectHeap::allocate_external_string and allocate_external_byte_array
// with dispose): the assumed contracts the message decoder is proved
// against, and the block's ownership afterwards. What they ask of the
// block is tested by the negative tests next to this file
// (negative_unwritten_string.c, negative_length_beyond_block.c, ...); the
// way back after a failed decode by given_back.c.

#ifndef TOIT_VF_EXTERNAL_BLOCKS_H
#define TOIT_VF_EXTERNAL_BLOCKS_H

#include "../model/c_malloc.h"
#include "../model/message_format.h"

/*@
// What of the block p (of content length l, a string's if str) is lent to the
// external string or byte array o: the C library's block and its bytes past
// the content (the content's bytes, and a string's terminator, are the
// object's, in the heap: its VM finalizer joins the two and frees the block;
// the GC's side, trusted), unless the object's finalizer bit is clear.
predicate lends_block(void *o, void *p, int l, bool str;) =
  malloc_block(p, ?n) &*& 0 <= l &*& block_bytes(l, str) <= n &*& by_address(p) == true &*&
  chars_((char *)p + block_bytes(l, str), n - block_bytes(l, str), _);
predicate finalized(void *o, void *p) = lends_block(o, p, _, _);

// The block of an object whose finalizer bit is clear, with the content's
// bytes (the object's: the caller must have taken it out of the heap), is a
// malloced block of a message again. The bit is what the GC's side goes by:
// neither the VM finalizer nor the dying heap frees the memory of an object
// whose bit is clear (src/heap_roots.cc VmFinalizerNode; trusted).
lemma void block_given_back(void *o, void *p, int l, bool str)
  requires lends_block(o, p, l, str) &*& [?f]header(o, ?hw) &*& (smi_val(hw) & 16) == 0 &*&
           uchars(p, l, _) &*& (str ? u_character((uint8 *)p + l, _) : true);
  ensures [f]header(o, hw) &*& msg_block(p, l, str);
{
  open lends_block(o, p, l, str);
  if (str) {
    u_character_limits((uint8 *)p + l);
    close uchars((uint8 *)p + l + 1, 0, nil);
    close uchars((uint8 *)p + l, 1, _);
    uchars_join(p);
  }
  close msg_block(p, l, str);
}

@*/

// src/heap.h, ASSUMED (src/heap.cc is not rendered on this line): an
// external string or byte array over a block of a message (IPC only), with a
// VM finalizer (dispose), which takes the block; or null and the block stays
// with the caller. The block has the object's length, all of it written, and
// a string's one byte more, written too (the function reads memory[length]
// and may write the terminator there): the caller must prove it (msg_block,
// ../model/message_format.h). The object joins the heap with exactly that
// length, external, over exactly that block (its address word is `memory`,
// a byte array's tag RawByteTag), and owns the content's bytes; lends_block
// keeps the rest of the block. By reading of the bodies in src/heap.cc
// (the finalizer node first, so a failure returns before the heap is
// written), ByteArray::_initialize_external_memory and
// String::_set_external_address (src/objects.h).
String *ObjectHeap_allocate_external_string(ObjectHeap *self, word length, uint8 *memory, bool dispose);
/*@ requires [_]object_heap(self, ?p) &*& [?f]process(p, ?prog, ?ids) &*& heap(?objs, ?H) &*& msg_block(memory, length, true) &*&
             dispose == true &*& 0 <= length &*& length < MESSAGING_ENCODING_MAX_SIZE; @*/
/*@ ensures [f]process(p, prog, ids) &*& allocated(objs, H, p, result, ?objs2, ?H2) &*&
            (result == 0 ? msg_block(memory, length, true) :
               has_tag(H2, result, STRING_TAG) == true &*& blob_len(H2, result) == length &*&
               is_external(H2, result) == true &*& blob_base(H2, result) == memory &*& lends_block(result, memory, length, true)); @*/
ByteArray *ObjectHeap_allocate_external_byte_array(ObjectHeap *self, word length, uint8 *memory, bool dispose, bool clear_content);
/*@ requires [_]object_heap(self, ?p) &*& [?f]process(p, ?prog, ?ids) &*& heap(?objs, ?H) &*& msg_block(memory, length, false) &*&
             dispose == true &*& clear_content == false &*& 0 <= length &*& length < MESSAGING_ENCODING_MAX_SIZE; @*/
/*@ ensures [f]process(p, prog, ids) &*& allocated(objs, H, p, result, ?objs2, ?H2) &*&
            (result == 0 ? msg_block(memory, length, false) :
               has_tag(H2, result, BYTE_ARRAY_TAG) == true &*& blob_len(H2, result) == length &*&
               is_external(H2, result) == true &*& blob_base(H2, result) == memory &*& (memory == 0 ? length == 0 : blob_ok(H2, result, STRINGS_OR_BYTE_ARRAYS) == true) &*& lends_block(result, memory, length, false)); @*/

#endif
