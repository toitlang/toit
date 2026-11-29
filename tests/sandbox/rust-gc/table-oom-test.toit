// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
The proved in-place collector's tables (TOIT_SANDBOX_RUST_GC,
  src/sandbox_gc.cc) can't be had: the collection is skipped, the heap is
  unchanged and the sandbox's allocation fails with OUT_OF_MEMORY; the VM
  goes on: the trusted driver and sibling keep running. As no collection
  can run, the sandbox can't even report the exception it caught (that
  allocates too): it ends with the uncaught OUT_OF_MEMORY (exit value 1)
  instead of the attack's usual exit value.

Run with TOIT_SANDBOX_GC=rust-inplace and TOIT_SANDBOX_GC_TABLE_FAIL=1
  (every growth of the tables fails; tests/sandbox/CMakeLists.txt sets
  both). The sandbox allocates garbage only: with working collections it
  would never run out of memory.
*/

import ..sandbox

main args:
  sandbox-test args --quotas={"heap": 65536} --error="OUT_OF_MEMORY" --exit=1: | arguments/Map |
    100_000.repeat:
      bytes := ByteArray 200
      bytes[0] = it & 0xff
