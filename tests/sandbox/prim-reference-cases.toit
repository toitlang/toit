// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

// Reference cases of the ported primitives (from the review of
// core/prim-contracts): calls them directly (`#primitive.core.…`) on
// about 1,960 inputs (boundaries of both word sizes, bases, separators,
// ranges, non-blob arguments, cut string slices, bad UTF-8 and UTF-16, NaN
// payloads, overlapping replace, ...) and prints one line per case.
// prim-reference-diff-test runs it on the C++ primitives (format 1, and
// format 2 on the checked loop) and on the Rust ports (--untrusted) and
// compares the lines. With --paced the output stays under the console
// budget of an untrusted program (system/services.toit: 16 KB, refilled at
// 4 KB/s, charged with the "[sandbox <id>] " prefix of every line): at
// most 8,000 bytes per 3.1 s.

hex x/ByteArray -> string:
  r := ""
  x.do: r += "$(%02x it)"
  return r

show x -> string:
  if x is string: return "S$((x as string).size):$(hex (x as string).to-byte-array)"
  if x is ByteArray: return "B$((x as ByteArray).size):$(hex x)"
  if x is float: return "F$((x as float).bits)"
  return "$x"

paced_ := false
printed_ := 0
out line/string:
  printed_ += line.size + 1
  if paced_ and printed_ > 8_000:
    sleep --ms=3_100
    printed_ = line.size + 1
  print line

t name/string [block]:
  r := null
  e := catch: r = block.call
  if e: out "$name => ERR $e"
  else: out "$name => $(show r)"

i64-to-s v r: #primitive.core.int64-to-string
u64-to-s v: #primitive.core.uint64-to-string
pf-to-s v r: #primitive.core.printf-style-int64-to-string
smi-to-s v: #primitive.core.smi-to-string-base-10
int-parse input from to block: #primitive.core.int-parse
crc acc width data from to table: #primitive.core.crc
to-utf16 s: #primitive.core.string-to-utf-16
from-utf16 b: #primitive.core.utf-16-to-string
convert b from to: #primitive.core.byte-array-convert-to-string
valid b from to: #primitive.core.byte-array-is-valid-string-content
slice s from to: #primitive.core.string-slice
s-at s i: #primitive.core.string-at
s-add a b: #primitive.core.string-add
concat a: #primitive.core.concat-strings
from-rune r: #primitive.core.string-from-rune
s-hash s: #primitive.core.string-hash-code
b-hash s: #primitive.core.blob-hash-code
rune-count s: #primitive.core.string-rune-count
f-sqrt x: #primitive.core.float-sqrt
f-add x y: #primitive.core.float-add
f-sub x y: #primitive.core.float-subtract
f-mod x y: #primitive.core.float-mod
f-div x y: #primitive.core.float-divide
ba-new n filler: #primitive.core.byte-array-new
ba-replace dst index src from to: #primitive.core.byte-array-replace
rd-int-be b width offset: return rd-int-be_ 0 b width offset
rd-int-be_ u b width offset: #primitive.core.read-int-big-endian
rd-uint-le b width offset: return rd-uint-le_ 0 b width offset
rd-uint-le_ u b width offset: #primitive.core.read-uint-little-endian
put-uint-be b width offset value: return put-uint-be_ 0 b width offset value
put-uint-be_ u b width offset value: #primitive.core.put-uint-big-endian
put-f32 b offset value: return put-f32_ 0 b offset value
put-f32_ u b offset value: #primitive.core.put-float-32-little-endian
s-write s dst from to dst-from: #primitive.core.string-write-to-byte-array
word-size: #primitive.core.word-size

BIG ::= 0x7fff_ffff_ffff_ffff
MIN ::= -9223372036854775807 - 1

main args:
  paced_ = args.contains "--paced"
  values := [0, 1, -1, 35, -35, 0x3fff_ffff, 0x4000_0000, -1073741825, 0x3fff_ffff_ffff_ffff, BIG, MIN, "x", null]
  bases := [-1, 0, 1, 2, 8, 10, 16, 36, 37, 0x7fff_ffff, 0x8000_0000, 1 << 40, "x", null]
  values.do: | v |
    bases.do: | b |
      t "i64-to-s $v $b": i64-to-s v b
      t "pf-to-s $v $b": pf-to-s v b
    t "u64-to-s $v": u64-to-s v
    t "smi-to-s $v": smi-to-s v

  inputs := ["123", "-0", "-", "0", "1_2", "_1", "1_", "1__2", "-_1", "-1_", "--1", "+1", " 1", "1 ",
             "999999999999999999", "9999999999999999999", "-99999999999999999", "-999999999999999999",
             "999_999_999_999_99", "12a", "", "٣"]
  inputs.do: | s |
    t "int-parse '$s' full": int-parse s 0 s.size 0
  t "int-parse bytes": int-parse #[0x31, 0x32] 0 2 0
  t "int-parse from=to": int-parse "123" 1 1 0
  t "int-parse from>to": int-parse "123" 2 1 0
  t "int-parse to>len": int-parse "123" 0 4 0
  t "int-parse from<0": int-parse "123" -1 2 0
  t "int-parse from str": int-parse "123" "x" 2 0
  t "int-parse to str": int-parse "123" 0 "x" 0
  t "int-parse from large": int-parse "123" (1 << 40) 2 0
  t "int-parse from 2^62": int-parse "123" (1 << 62) 2 0
  t "int-parse block str": int-parse "123" 0 2 "x"
  t "int-parse block large": int-parse "123" 0 2 (1 << 40)
  t "int-parse block str range bad": int-parse "123" 5 2 "x"
  t "int-parse smi input": int-parse 5 0 1 0
  t "int-parse smi input from str": int-parse 5 "x" 1 0
  t "int-parse null input range bad": int-parse null 5 1 0
  t "int-parse list input": int-parse [1] 0 1 0
  t "int-parse 19 bytes bad": int-parse "1234567890123456789" 0 19 0
  t "int-parse 19 bytes x": int-parse "x234567890123456789" 0 19 0
  t "int-parse middle": int-parse "ab-12cd" 2 5 0

  tbl := ByteArray 256: it
  ltbl := List 256: it * 0x1_0000_0001
  t "crc smi data": crc 0 8 5 0 0 tbl
  t "crc smi data from=to=0 null table": crc 0 8 5 0 0 null
  t "crc from=to=-5": crc 7 8 "abc" -5 -5 null
  t "crc width 7": crc 7 7 "abc" 0 1 tbl
  t "crc width 7 from=to": crc 7 7 "abc" 1 1 tbl
  t "crc width 65": crc 7 65 "abc" 0 1 tbl
  t "crc width 0": crc 0x1234 0 "abc" 0 3 tbl
  t "crc width 8": crc 0x12 8 "abc" 0 3 tbl
  t "crc width 64": crc -1 64 "abc" 0 3 ltbl
  t "crc width 0 list": crc -1 0 "abc" 0 3 ltbl
  t "crc width 33": crc 0x1_2345_6789 33 "abc" 0 3 ltbl
  t "crc table smi": crc 0 8 "abc" 0 3 5
  t "crc table short": crc 0 8 "abc" 0 3 #[1, 2]
  t "crc table short list": crc 0 8 "abc" 0 3 [1, 2]
  t "crc table list non-int": crc 0 8 "abc" 0 3 (List 256: "x")
  t "crc oob": crc 0 8 "abc" 0 4 tbl
  t "crc from>to": crc 0 8 "abc" 2 1 tbl
  t "crc acc str": crc "x" 8 "abc" 0 3 tbl
  t "crc width str": crc 0 "x" "abc" 0 3 tbl
  t "crc from str": crc 0 8 "abc" "x" 3 tbl
  t "crc width 7 from str": crc 0 7 "abc" "x" 3 tbl
  t "crc smi data width 7": crc 0 7 5 0 1 tbl
  t "crc acc min": crc MIN 0 "abc" 0 3 tbl

  strs := ["", "a", "aé€😀", "\u{10ffff}", "\u{ffff}", "\u{d7ff}\u{e000}"]
  strs.do: | s |
    t "to-utf16 '$s'": to-utf16 s
    t "s-hash '$s'": s-hash s
    t "b-hash '$s'": b-hash s
    t "rune-count '$s'": rune-count s
  t "to-utf16 bytes": to-utf16 #[0x41]
  t "to-utf16 smi": to-utf16 5
  emoji := "😀"
  t "to-utf16 byte slice cut end": to-utf16 (bs emoji 0 3)
  t "to-utf16 byte slice cut start": to-utf16 (bs emoji 1 4)
  t "rune-count cut": rune-count (bs emoji 1 4)
  t "b-hash cut": b-hash (bs emoji 1 4)
  t "s-at cut 0": s-at (bs emoji 1 4) 0
  t "s-at cut end": s-at (bs emoji 0 3) 0
  t "s-add byteslice": s-add (bs emoji 0 3) "a"
  t "concat byteslice": concat [(bs emoji 0 3), "a"]

  u16s := [#[], #[0x41, 0], #[0x41], #[0x00, 0xd8], #[0x00, 0xdc], #[0x00, 0xd8, 0x00, 0xdc], #[0x00, 0xdc, 0x00, 0xd8],
           #[0xff, 0xdb, 0xff, 0xdf], #[0x00, 0xd8, 0x41, 0x00], #[0xff, 0xff], #[0x00, 0x08]]
  u16s.do: | b |
    t "from-utf16 $(hex b)": from-utf16 b
  t "from-utf16 str": from-utf16 "AB"
  t "from-utf16 smi": from-utf16 5

  bad := [#[0xc0, 0x80], #[0xed, 0xa0, 0x80], #[0xf4, 0x90, 0x80, 0x80], #[0xf5, 0x80, 0x80, 0x80], #[0x80],
          #[0xe2, 0x82], #[0xf0, 0x9f, 0x98, 0x80], #[0xef, 0xbf, 0xbf], #[0xc2, 0x41], #[0xe0, 0x80, 0x80], #[0xff]]
  bad.do: | b |
    t "convert $(hex b)": convert b 0 b.size
    t "valid $(hex b)": valid b 0 b.size
  t "convert oob": convert #[0x41] 0 2
  t "convert from>to": convert #[0x41] 1 0
  t "convert str": convert "abc" 1 2
  t "convert smi": convert 5 0 0
  t "valid smi": valid 5 0 0
  t "convert from str": convert #[0x41] "x" 1
  t "convert from large": convert #[0x41] (1 << 40) 1
  t "convert byte slice": convert (bs emoji 0 3) 0 3

  s := "aé€😀b"
  for i := -1; i <= s.size + 1; i++:
    t "s-at $i": s-at s i
    for j := i; j <= s.size + 1; j++:
      t "slice $i $j": slice s i j
  t "slice str from": slice s "x" 2
  t "slice from large": slice s (1 << 62) 2
  t "slice bytes": slice #[1, 2] 0 1
  t "slice byte slice": slice (bs s 0 3) 0 1
  t "s-add smi": s-add "a" 5
  t "s-add smi first": s-add 5 "a"
  t "concat": concat ["a", "é", s]
  t "concat smi": concat ["a", 5]
  t "concat not array": concat "a"
  [-1, 0, 0x7f, 0x80, 0x7ff, 0x800, 0xd7ff, 0xd800, 0xdfff, 0xe000, 0xffff, 0x10000, 0x10ffff, 0x110000, 0x7fff_ffff, 0x8000_0000, 1 << 40, "x"].do: | r |
    t "from-rune $r": from-rune r

  // floats
  fs := [0.0, -0.0, 1.0, -1.0, 2.0, 1e308, float.NAN, float.INFINITY, -float.INFINITY, 5e-324, 3.0, 0.1]
  fs.do: | x |
    t "f-sqrt $x": f-sqrt x
    fs.do: | y |
      t "f-add $x $y": f-add x y
      t "f-sub $x $y": f-sub x y
      t "f-mod $x $y": f-mod x y
      t "f-div $x $y": f-div x y
  t "f-sqrt int": f-sqrt 4
  t "f-add int": f-add 1.0 1
  t "f-add nan payloads": f-add (float.from-bits 0x7ff8_0000_0000_0001) (float.from-bits 0x7ff8_0000_0000_0002)
  t "f-add nan payloads swap": f-add (float.from-bits 0x7ff8_0000_0000_0002) (float.from-bits 0x7ff8_0000_0000_0001)
  t "f-add snan": f-add (float.from-bits 0x7ff0_0000_0000_0001) 1.0

  // byte arrays
  [-1, 0, 1, 0x3fff_ffff + 1, "x"].do: | n |
    [0, 255, 256, -1, 0x7fff_ffff, 1 << 40, "x"].do: | f |
      if n is int and n is not string and (n as int) > 0 and (n as int) < 100:
        t "ba-new $n $f": ba-new n f
      else if n is not int or (n as int) <= 0:
        t "ba-new $n $f": ba-new n f
  [1, 2, 3, 4, 5, 7, 8, 9, 0, -1].do: | w |
    b := #[0x80, 0x81, 0x82, 0x83, 0x84, 0x85, 0x86, 0x87, 0x88]
    [-1, 0, 1, 2].do: | off |
      t "rd-int-be $w $off": rd-int-be b w off
      t "rd-uint-le $w $off": rd-uint-le b w off
      [0, -1, 255, 256, 0x1_0000_0000, MIN, BIG].do: | v |
        d := ByteArray 9
        t "put-uint-be $w $off $v": (put-uint-be d w off v) or d
        out "  d=$(hex d)"
  [0.1, 1e300, -1e300, float.NAN, (float.from-bits 0x7ff0_0000_0000_0001), 1.0000000596046448, 3.4028235677973366e38, 5e-324].do: | v |
    d := ByteArray 5
    t "put-f32 $v": (put-f32 d 1 v) or d
    out "  d=$(hex d)"
  dst := #[0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
  t "ba-replace overlap fwd": (ba-replace dst 2 dst 0 6) or dst
  out "  dst=$(hex dst)"
  dst = #[0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
  t "ba-replace overlap back": (ba-replace dst 0 dst 2 8) or dst
  out "  dst=$(hex dst)"
  dst = #[0, 1, 2, 3, 4, 5, 6, 7, 8, 9]
  t "ba-replace oob": ba-replace dst 8 #[1, 2, 3] 0 3
  t "ba-replace from>to": ba-replace dst 0 #[1, 2, 3] 2 1
  t "ba-replace str src": (ba-replace dst 0 "abc" 1 3) or dst
  t "ba-replace smi src": ba-replace dst 0 5 0 0
  t "ba-replace const dst": ba-replace #[1, 2] 0 #[3] 0 1
  t "word-size": word-size
  out "done"

bs s from to:
  return StringByteSlice_ s from to
