// Copyright (C) 2026 Toit contributors.
//
// The C library's malloc: the contract of VeriFast's malloc.h, and that the
// block is named by its address (by_address, objects.render): the pointer is
// what its address converts back to. The heap keeps a block's address in a
// word of the external object and converts it back to reach the bytes
// (String::as_external, the finalizer). An assumption about the C library
// and the compiler (README, "What a message holds"), here once for the message
// encoder, the C API sender and the allocators; free is VeriFast's.
#ifndef TOIT_C_MALLOC_H
#define TOIT_C_MALLOC_H

#include <stdlib.h>
#include "objects.gen.h"

#define malloc malloc_by_address
void *malloc(size_t size);
//@ requires true;
/*@ ensures result == 0 ? emp :
      chars_(result, size, _) &*& malloc_block(result, size) &*& object_pointer_within_limits(result, size) == true &*&
      by_address(result) == true; @*/
//@ terminates;

#endif
