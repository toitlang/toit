// Copyright (C) 2026 Toit contributors.
//
// A proof outside given_back.c cannot take a lent block back without the
// finalizer bit clear (external_blocks.h: lends_block is abstract there).
// Both variants must fail (run.sh):
//   (default)  (lent-block-opened) the receive path's way back with the bit
//              not known to be clear, opening lends_block instead of calling
//              block_given_back, and freeing the block: the GC may free it
//              too. Verified while lends_block was a definition in
//              external_blocks.h (mutant m4 of the review of
//              integrate/round-5);
//   -D AUTO    (lent-block-auto-opened) the C library's block taken out of
//              lends_block with no `open` at all: VeriFast opened the
//              precise predicate by itself while it was a definition.

#include <string.h>
#include <external_blocks.h>

#ifdef AUTO
void taken(void *o, uint8 *p)
//@ requires lends_block(o, p, ?l, false);
//@ ensures malloc_block(p, ?n) &*& chars_((char *)p + l, n - l, _);
{
}
#else
void given_back(HeapObject *o, uint8 *p)
//@ requires lends_block(o, p, ?l, true) &*& uchars(p, l, _) &*& u_character(p + l, _);
//@ ensures true;
{
  //@ open lends_block(o, p, l, true);
  //@ u_character_limits((uint8 *)p + l);
  //@ close uchars((uint8 *)p + l + 1, 0, nil);
  //@ close uchars((uint8 *)p + l, 1, _);
  //@ uchars_join(p);
  //@ close msg_block(p, l, true);
  //@ msg_block_open(p);
  free(p);
}
#endif
