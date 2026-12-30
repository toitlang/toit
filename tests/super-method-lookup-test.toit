// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

/**
Tests that virtual calls only find the methods that a class has.

The methods of the A classes are only called with super. They use free slots in
  the dispatch table, and must not end up in the ones where a virtual call looks
  for the method of a class that doesn't have it. The many classes with few
  methods leave such slots open.
*/

import expect show *

class A0:
  m0 -> string: return "A0"
class A0-0 extends A0:
  m0 -> string: return super + "-0"
class A1:
  m1 -> string: return "A1"
class A1-0 extends A1:
  m1 -> string: return super + "-0"
class A2:
  m2 -> string: return "A2"
class A2-0 extends A2:
  m2 -> string: return super + "-0"
class A2-1 extends A2:
  m2 -> string: return super + "-1"
class A3:
  m3 -> string: return "A3"
class A3-0 extends A3:
  m3 -> string: return super + "-0"
class A3-1 extends A3:
  m3 -> string: return super + "-1"
class A4:
  m4 -> string: return "A4"
class A4-0 extends A4:
  m4 -> string: return super + "-0"
class A5:
  m5 -> string: return "A5"
class A5-0 extends A5:
  m5 -> string: return super + "-0"
class A5-1 extends A5:
  m5 -> string: return super + "-1"
class A6:
  m6 -> string: return "A6"
class A6-0 extends A6:
  m6 -> string: return super + "-0"
class A6-1 extends A6:
  m6 -> string: return super + "-1"
class A7:
  m7 -> string: return "A7"
class A7-0 extends A7:
  m7 -> string: return super + "-0"
class A8:
  m8 -> string: return "A8"
class A8-0 extends A8:
  m8 -> string: return super + "-0"
class A8-1 extends A8:
  m8 -> string: return super + "-1"
class A9:
  m9 -> string: return "A9"
class A9-0 extends A9:
  m9 -> string: return super + "-0"
class A9-1 extends A9:
  m9 -> string: return super + "-1"
class A10:
  m10 -> string: return "A10"
class A10-0 extends A10:
  m10 -> string: return super + "-0"
class A10-1 extends A10:
  m10 -> string: return super + "-1"
class A11:
  m11 -> string: return "A11"
class A11-0 extends A11:
  m11 -> string: return super + "-0"
class A12:
  m12 -> string: return "A12"
class A12-0 extends A12:
  m12 -> string: return super + "-0"
class A12-1 extends A12:
  m12 -> string: return super + "-1"
class A13:
  m13 -> string: return "A13"
class A13-0 extends A13:
  m13 -> string: return super + "-0"
class A13-1 extends A13:
  m13 -> string: return super + "-1"
class A14:
  m14 -> string: return "A14"
class A14-0 extends A14:
  m14 -> string: return super + "-0"
class A15:
  m15 -> string: return "A15"
class A15-0 extends A15:
  m15 -> string: return super + "-0"
class F0:
  m10 -> string: return "F0"
  m15 -> string: return "F0"
class F1:
  m2 -> string: return "F1"
  m14 -> string: return "F1"
class F2:
  m5 -> string: return "F2"
  m12 -> string: return "F2"
  m15 -> string: return "F2"
class F3:
  m0 -> string: return "F3"
class F4:
class F5:
  m3 -> string: return "F5"
  m8 -> string: return "F5"
  m9 -> string: return "F5"
  m13 -> string: return "F5"
class F6:
  m12 -> string: return "F6"
  m15 -> string: return "F6"
class F7:
  m10 -> string: return "F7"
  m11 -> string: return "F7"
  m14 -> string: return "F7"
class F8:
  m4 -> string: return "F8"
  m5 -> string: return "F8"
  m6 -> string: return "F8"
  m11 -> string: return "F8"
  m13 -> string: return "F8"
class F9:
  m1 -> string: return "F9"
  m2 -> string: return "F9"
  m12 -> string: return "F9"
class F10:
  m4 -> string: return "F10"
  m5 -> string: return "F10"
  m8 -> string: return "F10"
class F11:
  m8 -> string: return "F11"
  m14 -> string: return "F11"
  m15 -> string: return "F11"
class F12:
  m2 -> string: return "F12"
  m6 -> string: return "F12"
  m9 -> string: return "F12"
class F13:
  m3 -> string: return "F13"
  m5 -> string: return "F13"
  m10 -> string: return "F13"
class F14:
  m1 -> string: return "F14"
  m2 -> string: return "F14"
  m7 -> string: return "F14"
  m12 -> string: return "F14"
  m13 -> string: return "F14"
class F15:
  m0 -> string: return "F15"
  m2 -> string: return "F15"
  m3 -> string: return "F15"
  m8 -> string: return "F15"
  m15 -> string: return "F15"
class F16:
  m2 -> string: return "F16"
  m5 -> string: return "F16"
  m8 -> string: return "F16"
  m10 -> string: return "F16"
  m14 -> string: return "F16"
class F17:
  m1 -> string: return "F17"
  m4 -> string: return "F17"
  m7 -> string: return "F17"
  m8 -> string: return "F17"
  m9 -> string: return "F17"
  m14 -> string: return "F17"
class F18:
  m1 -> string: return "F18"
  m6 -> string: return "F18"
  m10 -> string: return "F18"
class F19:
  m0 -> string: return "F19"
  m8 -> string: return "F19"
  m10 -> string: return "F19"
  m11 -> string: return "F19"
  m14 -> string: return "F19"
class F20:
  m2 -> string: return "F20"
  m5 -> string: return "F20"
  m8 -> string: return "F20"
  m10 -> string: return "F20"
  m13 -> string: return "F20"
class F21:
  m8 -> string: return "F21"
  m9 -> string: return "F21"
class F22:
  m2 -> string: return "F22"
  m9 -> string: return "F22"
  m12 -> string: return "F22"
  m15 -> string: return "F22"
class F23:
  m5 -> string: return "F23"
  m6 -> string: return "F23"
  m11 -> string: return "F23"
  m12 -> string: return "F23"
  m14 -> string: return "F23"
class F24:
  m0 -> string: return "F24"
  m4 -> string: return "F24"
  m5 -> string: return "F24"
  m6 -> string: return "F24"
  m10 -> string: return "F24"
  m13 -> string: return "F24"
class F25:
  m2 -> string: return "F25"
  m5 -> string: return "F25"
  m10 -> string: return "F25"
class F26:
  m2 -> string: return "F26"
  m3 -> string: return "F26"
  m4 -> string: return "F26"
  m6 -> string: return "F26"
class F27:
  m5 -> string: return "F27"
  m8 -> string: return "F27"
  m9 -> string: return "F27"
  m11 -> string: return "F27"
class F28:
  m2 -> string: return "F28"
  m3 -> string: return "F28"
  m5 -> string: return "F28"
  m11 -> string: return "F28"
class F29:
  m1 -> string: return "F29"
  m5 -> string: return "F29"
  m12 -> string: return "F29"
  m15 -> string: return "F29"
class F30:
  m0 -> string: return "F30"
  m2 -> string: return "F30"
  m7 -> string: return "F30"
  m8 -> string: return "F30"
  m9 -> string: return "F30"
  m10 -> string: return "F30"
  m11 -> string: return "F30"
  m14 -> string: return "F30"
class F31:
  m3 -> string: return "F31"
  m7 -> string: return "F31"
  m12 -> string: return "F31"
class F32:
  m2 -> string: return "F32"
  m6 -> string: return "F32"
  m13 -> string: return "F32"
  m15 -> string: return "F32"
class F33:
  m1 -> string: return "F33"
  m2 -> string: return "F33"
  m12 -> string: return "F33"
class F34:
  m13 -> string: return "F34"
class F35:
  m5 -> string: return "F35"
  m10 -> string: return "F35"
  m13 -> string: return "F35"
  m15 -> string: return "F35"
class F36:
  m5 -> string: return "F36"
  m8 -> string: return "F36"
  m11 -> string: return "F36"
  m14 -> string: return "F36"
class F37:
  m2 -> string: return "F37"
  m11 -> string: return "F37"
  m14 -> string: return "F37"
class F38:
  m1 -> string: return "F38"
  m3 -> string: return "F38"
  m9 -> string: return "F38"
  m11 -> string: return "F38"
  m14 -> string: return "F38"
class F39:
  m1 -> string: return "F39"
  m3 -> string: return "F39"
  m9 -> string: return "F39"
  m15 -> string: return "F39"
class F40:
  m3 -> string: return "F40"
  m6 -> string: return "F40"
  m8 -> string: return "F40"
  m13 -> string: return "F40"
  m14 -> string: return "F40"
class F41:
  m0 -> string: return "F41"
  m11 -> string: return "F41"
  m14 -> string: return "F41"
  m15 -> string: return "F41"
class F42:
  m2 -> string: return "F42"
  m11 -> string: return "F42"
class F43:
  m1 -> string: return "F43"
  m2 -> string: return "F43"
  m4 -> string: return "F43"
  m5 -> string: return "F43"
class F44:
  m1 -> string: return "F44"
  m2 -> string: return "F44"
  m12 -> string: return "F44"
  m14 -> string: return "F44"
class F45:
  m2 -> string: return "F45"
  m7 -> string: return "F45"
  m12 -> string: return "F45"
  m15 -> string: return "F45"
class F46:
  m1 -> string: return "F46"
  m7 -> string: return "F46"
  m10 -> string: return "F46"
  m11 -> string: return "F46"
  m13 -> string: return "F46"
class F47:
  m4 -> string: return "F47"
  m6 -> string: return "F47"
  m11 -> string: return "F47"
class F48:
  m0 -> string: return "F48"
  m4 -> string: return "F48"
  m6 -> string: return "F48"
  m13 -> string: return "F48"
class F49:
  m0 -> string: return "F49"
class F50:
  m4 -> string: return "F50"
  m5 -> string: return "F50"
  m12 -> string: return "F50"
  m13 -> string: return "F50"
class F51:
  m3 -> string: return "F51"
  m8 -> string: return "F51"
  m12 -> string: return "F51"
class F52:
  m1 -> string: return "F52"
  m4 -> string: return "F52"
class F53:
  m2 -> string: return "F53"
  m3 -> string: return "F53"
  m5 -> string: return "F53"
  m14 -> string: return "F53"
class F54:
  m2 -> string: return "F54"
  m5 -> string: return "F54"
  m10 -> string: return "F54"
  m11 -> string: return "F54"
class F55:
  m3 -> string: return "F55"
  m6 -> string: return "F55"
  m13 -> string: return "F55"
class F56:
  m2 -> string: return "F56"
  m3 -> string: return "F56"
  m4 -> string: return "F56"
  m5 -> string: return "F56"
  m8 -> string: return "F56"
class F57:
  m2 -> string: return "F57"
  m6 -> string: return "F57"
  m9 -> string: return "F57"
  m13 -> string: return "F57"
  m14 -> string: return "F57"
class F58:
  m7 -> string: return "F58"
  m15 -> string: return "F58"
class F59:
  m9 -> string: return "F59"
  m12 -> string: return "F59"
  m15 -> string: return "F59"
main:
  check A0-0 "A0-0 - - - - - - - - - - - - - - -"
  check A1-0 "- A1-0 - - - - - - - - - - - - - -"
  check A2-0 "- - A2-0 - - - - - - - - - - - - -"
  check A2-1 "- - A2-1 - - - - - - - - - - - - -"
  check A3-0 "- - - A3-0 - - - - - - - - - - - -"
  check A3-1 "- - - A3-1 - - - - - - - - - - - -"
  check A4-0 "- - - - A4-0 - - - - - - - - - - -"
  check A5-0 "- - - - - A5-0 - - - - - - - - - -"
  check A5-1 "- - - - - A5-1 - - - - - - - - - -"
  check A6-0 "- - - - - - A6-0 - - - - - - - - -"
  check A6-1 "- - - - - - A6-1 - - - - - - - - -"
  check A7-0 "- - - - - - - A7-0 - - - - - - - -"
  check A8-0 "- - - - - - - - A8-0 - - - - - - -"
  check A8-1 "- - - - - - - - A8-1 - - - - - - -"
  check A9-0 "- - - - - - - - - A9-0 - - - - - -"
  check A9-1 "- - - - - - - - - A9-1 - - - - - -"
  check A10-0 "- - - - - - - - - - A10-0 - - - - -"
  check A10-1 "- - - - - - - - - - A10-1 - - - - -"
  check A11-0 "- - - - - - - - - - - A11-0 - - - -"
  check A12-0 "- - - - - - - - - - - - A12-0 - - -"
  check A12-1 "- - - - - - - - - - - - A12-1 - - -"
  check A13-0 "- - - - - - - - - - - - - A13-0 - -"
  check A13-1 "- - - - - - - - - - - - - A13-1 - -"
  check A14-0 "- - - - - - - - - - - - - - A14-0 -"
  check A15-0 "- - - - - - - - - - - - - - - A15-0"
  check F0 "- - - - - - - - - - F0 - - - - F0"
  check F1 "- - F1 - - - - - - - - - - - F1 -"
  check F2 "- - - - - F2 - - - - - - F2 - - F2"
  check F3 "F3 - - - - - - - - - - - - - - -"
  check F4 "- - - - - - - - - - - - - - - -"
  check F5 "- - - F5 - - - - F5 F5 - - - F5 - -"
  check F6 "- - - - - - - - - - - - F6 - - F6"
  check F7 "- - - - - - - - - - F7 F7 - - F7 -"
  check F8 "- - - - F8 F8 F8 - - - - F8 - F8 - -"
  check F9 "- F9 F9 - - - - - - - - - F9 - - -"
  check F10 "- - - - F10 F10 - - F10 - - - - - - -"
  check F11 "- - - - - - - - F11 - - - - - F11 F11"
  check F12 "- - F12 - - - F12 - - F12 - - - - - -"
  check F13 "- - - F13 - F13 - - - - F13 - - - - -"
  check F14 "- F14 F14 - - - - F14 - - - - F14 F14 - -"
  check F15 "F15 - F15 F15 - - - - F15 - - - - - - F15"
  check F16 "- - F16 - - F16 - - F16 - F16 - - - F16 -"
  check F17 "- F17 - - F17 - - F17 F17 F17 - - - - F17 -"
  check F18 "- F18 - - - - F18 - - - F18 - - - - -"
  check F19 "F19 - - - - - - - F19 - F19 F19 - - F19 -"
  check F20 "- - F20 - - F20 - - F20 - F20 - - F20 - -"
  check F21 "- - - - - - - - F21 F21 - - - - - -"
  check F22 "- - F22 - - - - - - F22 - - F22 - - F22"
  check F23 "- - - - - F23 F23 - - - - F23 F23 - F23 -"
  check F24 "F24 - - - F24 F24 F24 - - - F24 - - F24 - -"
  check F25 "- - F25 - - F25 - - - - F25 - - - - -"
  check F26 "- - F26 F26 F26 - F26 - - - - - - - - -"
  check F27 "- - - - - F27 - - F27 F27 - F27 - - - -"
  check F28 "- - F28 F28 - F28 - - - - - F28 - - - -"
  check F29 "- F29 - - - F29 - - - - - - F29 - - F29"
  check F30 "F30 - F30 - - - - F30 F30 F30 F30 F30 - - F30 -"
  check F31 "- - - F31 - - - F31 - - - - F31 - - -"
  check F32 "- - F32 - - - F32 - - - - - - F32 - F32"
  check F33 "- F33 F33 - - - - - - - - - F33 - - -"
  check F34 "- - - - - - - - - - - - - F34 - -"
  check F35 "- - - - - F35 - - - - F35 - - F35 - F35"
  check F36 "- - - - - F36 - - F36 - - F36 - - F36 -"
  check F37 "- - F37 - - - - - - - - F37 - - F37 -"
  check F38 "- F38 - F38 - - - - - F38 - F38 - - F38 -"
  check F39 "- F39 - F39 - - - - - F39 - - - - - F39"
  check F40 "- - - F40 - - F40 - F40 - - - - F40 F40 -"
  check F41 "F41 - - - - - - - - - - F41 - - F41 F41"
  check F42 "- - F42 - - - - - - - - F42 - - - -"
  check F43 "- F43 F43 - F43 F43 - - - - - - - - - -"
  check F44 "- F44 F44 - - - - - - - - - F44 - F44 -"
  check F45 "- - F45 - - - - F45 - - - - F45 - - F45"
  check F46 "- F46 - - - - - F46 - - F46 F46 - F46 - -"
  check F47 "- - - - F47 - F47 - - - - F47 - - - -"
  check F48 "F48 - - - F48 - F48 - - - - - - F48 - -"
  check F49 "F49 - - - - - - - - - - - - - - -"
  check F50 "- - - - F50 F50 - - - - - - F50 F50 - -"
  check F51 "- - - F51 - - - - F51 - - - F51 - - -"
  check F52 "- F52 - - F52 - - - - - - - - - - -"
  check F53 "- - F53 F53 - F53 - - - - - - - - F53 -"
  check F54 "- - F54 - - F54 - - - - F54 F54 - - - -"
  check F55 "- - - F55 - - F55 - - - - - - F55 - -"
  check F56 "- - F56 F56 F56 F56 - - F56 - - - - - - -"
  check F57 "- - F57 - - - F57 - - F57 - - - F57 F57 -"
  check F58 "- - - - - - - F58 - - - - - - - F58"
  check F59 "- - - - - - - - - F59 - - F59 - - F59"

check object/any expected/string -> none:
  results := [
    call-or-dash (: object.m0),
    call-or-dash (: object.m1),
    call-or-dash (: object.m2),
    call-or-dash (: object.m3),
    call-or-dash (: object.m4),
    call-or-dash (: object.m5),
    call-or-dash (: object.m6),
    call-or-dash (: object.m7),
    call-or-dash (: object.m8),
    call-or-dash (: object.m9),
    call-or-dash (: object.m10),
    call-or-dash (: object.m11),
    call-or-dash (: object.m12),
    call-or-dash (: object.m13),
    call-or-dash (: object.m14),
    call-or-dash (: object.m15),
  ]
  expect-equals expected (results.join " ")

call-or-dash [block] -> string:
  catch --unwind=(: it != "LOOKUP_FAILED"): return block.call
  return "-"
