; Copyright (C) 2026 Toit contributors.
;
; llvm#142: the other way to an unreserved call frame, a variable-size
; alloca (the fix's commit message: "the function has a frame pointer or a
; variable-sized object").

declare i32 @take9(i32, i32, i32, i32, i32, i32, i32, i32, i32)
declare void @use(ptr)

define internal i32 @outer_vla(i32 %n) {
  %buf = alloca i8, i32 %n, align 4
  call void @use(ptr %buf)
  %r = call i32 @take9(i32 %n, i32 2, i32 3, i32 4, i32 5, i32 6, i32 7, i32 8, i32 9)
  ret i32 %r
}
