; Copyright (C) 2026 Toit contributors.
;
; Clean code for the self-test of ../xtensa_codegen_check.sh, in the shapes
; the library's LTO module has them (2026-11-28, classic ESP32, opt s): FFI
; declarations of at most six words, stack objects aligned to at most 16,
; a global's whole address in a phi and in an add, an extern "C"
; definition, no frame pointers.

@anon.0 = private constant [4 x i8] c"toit"
@table = internal global [16 x i32] zeroinitializer, align 16

declare dso_local noundef i32 @toit_v2_allocate_double(ptr noundef, i64 noundef) unnamed_addr #0
declare dso_local noundef i32 @toit_v2_primitive(ptr noundef, i32 noundef, i32 noundef, i32 noundef, i32 noundef, ptr noundef) unnamed_addr #0
declare dso_local noundef i32 @toit_v2_allocate_exception(ptr noundef, i32 noundef, i32 noundef, ptr noundef, i32 noundef) unnamed_addr #0

define dso_local i32 @toit_vmverify_probe(ptr %p, i32 %n, i1 %c) unnamed_addr #0 {
  %slot = alloca [4 x i8], align 4
  %wide = alloca [16 x i8], align 16
  br i1 %c, label %a, label %b
a:
  br label %b
b:
  %addr = phi i32 [ ptrtoint (ptr @anon.0 to i32), %a ], [ %n, %0 ]
  %elem = add i32 ptrtoint (ptr @table to i32), %addr
  %r = call i32 @toit_v2_primitive(ptr %p, i32 %elem, i32 1, i32 2, i32 3, ptr %slot)
  ret i32 %r
}

attributes #0 = { mustprogress nounwind optsize "no-builtins" "target-cpu"="esp32" }
