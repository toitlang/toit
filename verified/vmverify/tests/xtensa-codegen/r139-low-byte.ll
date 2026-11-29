; Copyright (C) 2026 Toit contributors.
;
; llvm#139 (esp-rs/rust#283): the reproduction of the fix's commit message
; (toitlang/llvm-project 7c1e0670). The stock llc narrows the literal load
; of @g's address and returns @g's first byte (`l32r a8, .LCPI0_0;
; l8ui a2, a8, 0`). Unoptimized form: a ptrtoint instruction of a global.

@g = external global [8 x i8]

define i32 @low_byte() {
  %p = ptrtoint ptr @g to i32
  %r = and i32 %p, 255
  ret i32 %r
}
