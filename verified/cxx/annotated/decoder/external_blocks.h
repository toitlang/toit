// Copyright (C) 2026 Toit contributors.
//
// Strings and byte arrays over a malloced block the caller hands over
// (ObjectHeap::allocate_external_string and allocate_external_byte_array
// with dispose): the assumed contracts the message decoder is proved
// against, and the block's ownership afterwards. What they ask of the
// block is tested by the negative tests next to this file
// (negative_unwritten_string.c, negative_length_beyond_block.c, ...).

#ifndef TOIT_VF_EXTERNAL_BLOCKS_H
#define TOIT_VF_EXTERNAL_BLOCKS_H

#include "../model/message_format.h"

/*@
// The block p (of content length l, a string's if str), lent to the
// external string or byte array o: its VM finalizer frees it (the GC's
// side, trusted), unless the finalizer bit is cleared, which gives the
// block back (HeapObject::clear_has_active_finalizer).
predicate finalized(void *o, void *p, int l, bool str;);

// THE GC'S SIDE (trusted, like the allocator): an object whose VM
// finalizer is active owns its block; dropping the right to take it back
// (the decoded objects of a successful decode, now reachable) leaves it to
// the finalizer.
lemma void gc_owns(void *o, void *p);
  requires finalized(o, p, ?l, ?str);
  ensures true;
@*/

// src/heap.h, ASSUMED (src/heap.cc is not rendered): an external string or byte array over a block of a message
// (IPC only), with a VM finalizer (dispose), which takes the block; or
// null and the block stays with the caller. The block has the object's
// length, all of it written, and a string's one byte more, written too (the
// function reads memory[length] and may write the terminator there): the
// caller must prove it (msg_block, ../model/message_format.h). The object
// joins the heap with exactly that length, over bytes it owns.
String *ObjectHeap_allocate_external_string(ObjectHeap *self, word length, uint8 *memory, bool dispose);
/*@ requires [_]object_heap(self, ?p) &*& [?f]process(p, ?prog, ?ids) &*& heap(?objs, ?H) &*& msg_block(memory, length, true) &*&
             dispose == true &*& 0 <= length &*& length < MESSAGING_ENCODING_MAX_SIZE; @*/
/*@ ensures [f]process(p, prog, ids) &*& allocated(objs, H, p, result, ?objs2, ?H2) &*&
            (result == 0 ? msg_block(memory, length, true) :
               has_tag(H2, result, STRING_TAG) == true &*& blob_len(H2, result) == length &*& finalized(result, memory, length, true)); @*/
ByteArray *ObjectHeap_allocate_external_byte_array(ObjectHeap *self, word length, uint8 *memory, bool dispose, bool clear_content);
/*@ requires [_]object_heap(self, ?p) &*& [?f]process(p, ?prog, ?ids) &*& heap(?objs, ?H) &*& msg_block(memory, length, false) &*&
             dispose == true &*& clear_content == false &*& 0 <= length &*& length < MESSAGING_ENCODING_MAX_SIZE; @*/
/*@ ensures [f]process(p, prog, ids) &*& allocated(objs, H, p, result, ?objs2, ?H2) &*&
            (result == 0 ? msg_block(memory, length, false) :
               has_tag(H2, result, BYTE_ARRAY_TAG) == true &*& blob_len(H2, result) == length &*& finalized(result, memory, length, false)); @*/

#endif
