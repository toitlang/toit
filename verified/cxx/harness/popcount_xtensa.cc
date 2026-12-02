// Copyright (C) 2026 Toit contributors.
//
// This library is free software; you can redistribute it and/or
// modify it under the terms of the GNU Lesser General Public
// License as published by the Free Software Foundation; version
// 2.1 only.
//
// This library is distributed in the hope that it will be useful,
// but WITHOUT ANY WARRANTY; without even the implied warranty of
// MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
// Lesser General Public License for more details.
//
// The license can be found in the file `LICENSE` in the top level
// directory of this repository.

// Utils::popcount as the Xtensa devices compile it (src/utils.h, under
// __XTENSA__: a loop over the bytes with the table Utils::popcount_table of
// src/utils.cc; the hosts and RISC-V use the compiler's builtins). The
// collector counts the live words of a card with it (GcMetadata's
// destination addresses, the sweep's used bytes), and the primitive
// popcount and the blob bit count return it. The device text was not
// checked by any job before (branch audit/device-config-coverage: the
// model-checker jobs compile the hosts' branch). Checked here: for every
// value of each type the VM instantiates it with (uword and uint32 on the
// devices, int64 for the primitive, uint64), the table loop returns the
// number of set bits (of the value's unsigned
// conversion), and it reads the table within its 256 entries.
//
// run.sh extracts the table (its row macros and its definition) from
// src/utils.cc into popcount_table.inc; src/utils.h is included with
// __XTENSA__ defined, and only it (its own includes, top.h and os.h, come
// first without it).

#include "prelude.h"
#include "os.h"
#define __XTENSA__ 1
#include "utils.h"
#undef __XTENSA__

namespace toit {
#include "popcount_table.inc"
}

using namespace toit;

// The definition: the number of set bits of the value's `bytes` low bytes,
// each byte's bits tested one at a time (written byte by byte, so that the
// solver compares the table with the bits of each byte; the sum over the
// bytes is the sum over the bits).
static int set_bits(uint64 value, unsigned bytes) {
  int count = 0;
  for (unsigned i = 0; i < bytes; i++) {
    unsigned byte = static_cast<unsigned>(value >> (8 * i)) & 0xff;
    for (unsigned j = 0; j < 8; j++) count += static_cast<int>((byte >> j) & 1);
  }
  return count;
}

int main() {
  static_assert(WORD_BIT_SIZE == CXXV_WORD_BITS, "target word width");
  uint32 a = nondet_uint();
  uword b = static_cast<uword>(nondet_ulong());
  int64 c = nondet_int64();
  uint64 d = static_cast<uint64>(nondet_int64());
  // One assertion: a wrong table entry violates it whichever type the
  // counterexample uses.
  CXXV_ASSERT(Utils::popcount(a) == set_bits(a, sizeof(a)) && Utils::popcount(b) == set_bits(b, sizeof(b)) &&
              Utils::popcount(c) == set_bits(static_cast<uint64>(c), sizeof(c)) &&
              Utils::popcount(d) == set_bits(d, sizeof(d)),
              "count the set bits of each type the VM instantiates it with");
}
