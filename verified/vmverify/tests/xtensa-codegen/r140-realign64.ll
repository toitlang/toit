; Copyright (C) 2026 Toit contributors.
;
; llvm#140 (esp-rs/rust#284): the reproduction of the fix's commit message
; (toitlang/llvm-project ffd977c2): a stack object aligned to 64 bytes.
; r140-stock.dis is what the stock llc makes of it.

declare void @use(ptr)

define void @realign64() {
  %buf = alloca [64 x i8], align 64
  call void @use(ptr %buf)
  ret void
}
