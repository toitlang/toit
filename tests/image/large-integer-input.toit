// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// The same large integer as the initial value of global variables and as a
// literal. On the compiler's 64-bit machine 1 << 30 is a Smi, so the
// snapshot has it several times; a 32-bit image needs a large integer for
// it. 1 << 62 is a large integer on 64-bit machines as well.

A32 := 1073741824
B32 := 1073741824
A64 := 4611686018427387904
B64 := 4611686018427387904

main:
  // Don't use 'print' as it might require a boot-process which isn't loaded when
  // just running the image.
  print_ "$A32 $B32 $(1073741824) $(A32 == 1073741824)"
  print_ "$A64 $B64 $(4611686018427387904) $(A64 == 4611686018427387904)"
  // Assigned, so the globals are not replaced by their values.
  A32 = 1
  B32 = 2
  A64 = 3
  B64 = 4
  print_ "$A32 $B32 $A64 $B64"
