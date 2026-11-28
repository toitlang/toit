; Copyright (C) 2026 Toit contributors.
;
; rust#278, Rust half (toitlang/rust 44c26a58): a u16 in a stack position
; of an `extern "C"` call. The esp-rs rustc passes it as `i16` and LLVM
; stores it with s16i, leaving the upper half of the word GCC reads
; undefined (`0x6161beef` for `0x0000beef` under QEMU,
; docs/xtensa-rust-toolchain.md).

declare void @c_take7(i32, i32, i32, i32, i32, i32, i16 zeroext)

define internal void @rust_caller(i16 %v) {
  call void @c_take7(i32 1, i32 2, i32 3, i32 4, i32 5, i32 6, i16 zeroext %v)
  ret void
}
