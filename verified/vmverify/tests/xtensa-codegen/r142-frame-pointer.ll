; Copyright (C) 2026 Toit contributors.
;
; llvm#142 (esp-rs/rust#286): the reproduction of the fix's commit message
; (toitlang/llvm-project 450eac2e): a function with a frame pointer calls
; one with stack arguments. r142-stock.dis is what the stock llc makes of
; it.

declare i32 @take9(i32, i32, i32, i32, i32, i32, i32, i32, i32)

define i32 @outer_fp(i32 %a) "frame-pointer"="all" {
  %r = call i32 @take9(i32 %a, i32 2, i32 3, i32 4, i32 5, i32 6, i32 7, i32 8, i32 9)
  ret i32 %r
}
