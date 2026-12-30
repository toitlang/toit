// Copyright (C) 2026 Toit contributors.
//
// The block of an external string given back (external_blocks.h,
// block_given_back), as the receive path does it after a failed decode: the
// object is taken out of the heap, its finalizer bit is clear, and its
// content's bytes and what was lent are the message's block, which free
// takes. The variants must fail (run.sh):
//   -D HEAP     (block-given-back-in-heap) the object put back into the heap
//               after it. Until 2026-12-23 the contract of
//               HeapObject::clear_has_active_finalizer gave the block and
//               left the object, with its bytes, in the heap: `false`
//               followed (the review of core/alloc-union);
//   -D TWICE    (block-given-back-twice) the object's bytes after it;
//   -D ACTIVE   (block-given-back-active) the finalizer bit not known to be
//               clear: the GC may free the block;
//   -D VACUOUS  (block-given-back-live) `false` after it.

#include <string.h>
#include <external_blocks.h>

/*@
// The definition of lends_block (abstract in external_blocks.h) and the
// proof of block_given_back against it: here only, so no other proof can
// open the predicate and take the block without the finalizer bit clear.
predicate lends_block(void *o, void *p, int l, bool str;) =
  p != 0 &*& malloc_block(p, ?n) &*& 0 <= l &*& block_bytes(l, str) <= n &*& by_address(p) == true &*&
  chars_((char *)p + block_bytes(l, str), n - block_bytes(l, str), _);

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

predicate lent_string(void *o, uint8 *p, list<void *> objs, fixpoint(void *, oinfo) H) =
  heap(objs, H) &*& mem(o, objs) == true &*& ro_obj(o) == false &*& has_tag(H, o, STRING_TAG) == true &*&
  is_external(H, o) == true &*& blob_base(H, o) == p &*& lends_block(o, p, blob_len(H, o), true);

// What is left of the object: all but its content's bytes.
predicate emptied(void *o, uint8 *p, int l) =
  half_word((uint8 *)raw(o) + LAYOUT_STRING_HASH_CODE_BYTE, _) &*&
  half_word((uint8 *)raw(o) + LAYOUT_STRING_INTERNAL_LENGTH_BYTE, String_SENTINEL) &*&
  uintptr(raw(o) + LAYOUT_STRING_EXTERNAL_LENGTH_WORD, l) &*& uintptr(raw(o) + LAYOUT_STRING_EXTERNAL_ADDRESS_WORD, (uword)p);

lemma void taken_out(void *o)
  requires lent_string(o, ?p, ?objs, ?H);
  ensures heap_rest(objs, H, o) &*& header(o, o_hw(H(o))) &*& emptied(o, p, blob_len(H, o)) &*& lends_block(o, p, blob_len(H, o), true) &*&
          uchars(p, blob_len(H, o), _) &*& u_character(p + blob_len(H, o), 0) &*& obj_facts(objs, H, o) == true &*& mem(o, objs) == true;
{
  open lent_string(o, p, objs, H);
  string_open(o);
  open string_body(o, _, _);
  assert uintptr(raw(o) + LAYOUT_STRING_EXTERNAL_ADDRESS_WORD, ?ea);
  open external_bytes(ea, blob_len(H, o));
  close emptied(o, p, blob_len(H, o));
}
@*/

#ifdef ACTIVE
void given_back(HeapObject *o, uint8 *p)
//@ requires lent_string(o, p, ?objs, ?H);
//@ ensures true;
{
  //@ taken_out(o);
  //@ block_given_back(o, p, blob_len(H, o), true);
  //@ msg_block_open(p);
  free(p);
  //@ leak heap_rest(objs, H, o) &*& header(o, _) &*& emptied(o, p, _);
}
#else
#ifdef HEAP
void given_back(HeapObject *o, uint8 *p)
//@ requires lent_string(o, p, ?objs, ?H) &*& (smi_val(o_hw(H(o))) & 16) == 0;
//@ ensures heap(objs, H);
{
  //@ taken_out(o);
  //@ int l = blob_len(H, o);
  //@ block_given_back(o, p, l, true);
  //@ msg_block_open(p);
  free(p);
  //@ open emptied(o, p, l);
  //@ close external_bytes((uword)p, l);
  //@ leak header(o, _) &*& heap_rest(objs, H, o);
}
#else
#ifdef TWICE
void given_back(HeapObject *o, uint8 *p)
//@ requires lent_string(o, p, ?objs, ?H) &*& (smi_val(o_hw(H(o))) & 16) == 0;
//@ ensures msg_block(p, blob_len(H, o), true) &*& u_character(p + blob_len(H, o), _);
{
  //@ taken_out(o);
  //@ block_given_back(o, p, blob_len(H, o), true);
  //@ leak heap_rest(objs, H, o) &*& header(o, _) &*& emptied(o, p, _);
}
#else
#ifdef VACUOUS
void given_back(HeapObject *o, uint8 *p)
//@ requires lent_string(o, p, ?objs, ?H) &*& (smi_val(o_hw(H(o))) & 16) == 0;
//@ ensures false;
{
  //@ taken_out(o);
  //@ block_given_back(o, p, blob_len(H, o), true);
  //@ msg_block_open(p);
  free(p);
  //@ leak heap_rest(objs, H, o) &*& header(o, _) &*& emptied(o, p, _);
}
#else
void given_back(HeapObject *o, uint8 *p)
//@ requires lent_string(o, p, ?objs, ?H) &*& (smi_val(o_hw(H(o))) & 16) == 0;
//@ ensures true;
{
  //@ taken_out(o);
  //@ block_given_back(o, p, blob_len(H, o), true);
  //@ msg_block_open(p);
  free(p);
  //@ leak heap_rest(objs, H, o) &*& header(o, _) &*& emptied(o, p, _);
}
#endif
#endif
#endif
#endif
