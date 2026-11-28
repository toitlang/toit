; Copyright (C) 2026 Toit contributors.
;
; rust#278, LLVM half (llvm/llvm-project#228365): the reproduction of the
; fix's commit message (toitlang/llvm-project 3a914c7e). A 6-byte byval
; object in a stack position misaligns the next stack argument (the stock
; llc stores %y at SP + 6).

declare i32 @take_after6(i32, i32, i32, i32, i32, ptr byval([6 x i8]) align 2, i16 zeroext)

define internal i32 @caller_after6(ptr %p, i16 %y) {
  %r = call i32 @take_after6(i32 0, i32 0, i32 0, i32 0, i32 0, ptr byval([6 x i8]) align 2 %p, i16 zeroext %y)
  ret i32 %r
}
