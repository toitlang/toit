// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests the GC-and-retry protocol of the verified core's primitive ports
  (retry_rust_primitive_r in verified/core/src/rarrays.rs) at a heap quota.

An allocation of a ported primitive (byte_array_new, string_add,
  concat_strings) that does not fit gets a scavenge and a retry, a full
  collection and a retry, and a final retry without a collection, as the
  C++ primitives (v2_primitive_failed); then ALLOCATION_FAILED is thrown and
  the process goes on: the same primitives succeed for allocations that
  fit, also right after the failure, and the failure repeats.

The number of calls is not visible from Toit (the final retry can only
  succeed when another thread freed memory in the meantime). Under gdb
  (dprintf on toit_v2_try_allocate_byte_array and toit_v2_collect) one
  failing `ByteArray 300_123` at a 200 000-byte quota shows: allocate,
  collect step 1, allocate, collect step 2, allocate, allocate, collect
  step 3 (report and leave_primitive), ALLOCATION_FAILED.

Lengths of 2^30 and more never reach the core's blob length bound
  (MAX_BLOB_LENGTH, 2^62 on 64 bits, 2^30 on 32 bits): the length is an
  int32 smi, so on 32 bits it is below 2^30, and on 64 bits below 2^31.
*/

import expect show *
import system
import .sandbox

QUOTA ::= 200_000

main args:
  sandbox-test args --quotas={"heap": QUOTA} --error="DONE": | arguments/Map |
    3.repeat:
      // byte_array_new: lengths beyond the quota, up to the largest that
      // the primitive's int32 argument takes.
      expect-equals "ALLOCATION_FAILED" (catch: ByteArray QUOTA + 100_000)
      expect-equals "ALLOCATION_FAILED" (catch: ByteArray 0x3fff_ffff)
      // On 32 bits 0x7fff_ffff is no smi: OUT_OF_RANGE, as in C++
      // (ARGS(int, ...)).
      expect-equals
          system.BYTES-PER-WORD == 8 ? "ALLOCATION_FAILED" : "OUT_OF_RANGE"
          catch: ByteArray 0x7fff_ffff
      // Beyond int32 (the core's blob length bound, 2^62 on 64 bits, is
      // beyond it too, so never reached from here).
      expect-equals "OUT_OF_RANGE" (catch: ByteArray (1 << 62))
      small := ByteArray 1_000 --initial='x'
      expect-equals 1_000 small.size
      expect-equals 'x' small[999]

      // string_add: the result (250 000 bytes) never fits; the intermediate
      // results become garbage.
      s := (ByteArray 50_000 --initial='y').to-string
      expect-equals "ALLOCATION_FAILED" (catch: s + s + s + s + s)
      expect-equals 50_003 (s + "abc").size

      // concat_strings (string interpolation).
      expect-equals "ALLOCATION_FAILED" (catch: "$s$s$s$s$s")
      expect-equals "ab$(s.size)cd" "ab50000cd"
    throw "DONE"
