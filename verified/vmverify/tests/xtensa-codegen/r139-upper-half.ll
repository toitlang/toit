; Copyright (C) 2026 Toit contributors.
;
; llvm#139: the upper half of a global's address (a case of the fix's
; commit message), in the form optimized IR has it: the address as a
; ptrtoint constant expression folded into the instruction that takes the
; part. The stock llc loads 16 bits of memory at @g + 2 instead.

@g = external global [8 x i8]

define i32 @upper_half() {
  %r = lshr i32 ptrtoint (ptr @g to i32), 16
  ret i32 %r
}
