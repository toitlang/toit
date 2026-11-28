; Copyright (C) 2026 Toit contributors.
;
; llvm#139: a compare of the top byte of a global's address (the third case
; of the fix's commit message). The stock llc narrows it to `l8ui a8, a8, 3`
; on the literal's address: it compares @g's fourth byte instead
; (2026-11-28). The second function is the conservative part of the rule: a
; compare of the whole address against a constant, which the stock llc
; happens to compile correctly (two l32r), is refused too, because whether
; DAGCombine narrows a compare depends on its form.

@g = external global [8 x i8]

define i1 @top_byte_is_7() {
  %s = lshr i32 ptrtoint (ptr @g to i32), 24
  %r = icmp eq i32 %s, 7
  ret i1 %r
}

define i1 @below_16m() {
  %r = icmp ult i32 ptrtoint (ptr @g to i32), 16777216
  ret i1 %r
}
