// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by a Zero-Clause BSD license that can
// be found in the tests/LICENSE file.

import expect show *
import rpc
import rpc.broker show RpcBroker
import .sandbox

PROCEDURE-SINK/int ::= 501

blob-hash-code_ bytes:
  #primitive.core.blob-hash-code

hash-simple-json-string_ bytes offset:
  #primitive.core.hash-simple-json-string

string-at_ s index:
  #primitive.core.string-at

float-unary-minus_ x:
  #primitive.core.float-unary-minus

float-sqrt_ x:
  #primitive.core.float-sqrt

float-ceil_ x:
  #primitive.core.float-ceil

float-floor_ x:
  #primitive.core.float-floor

float-trunc_ x:
  #primitive.core.float-trunc

number-to-float_ x:
  #primitive.core.number-to-float

raw-to-float_ raw:
  #primitive.core.raw-to-float

raw32-to-float_ raw:
  #primitive.core.raw32-to-float

float-add_ a b:
  #primitive.core.float-add

float-subtract_ a b:
  #primitive.core.float-subtract

float-multiply_ a b:
  #primitive.core.float-multiply

float-divide_ a b:
  #primitive.core.float-divide

float-mod_ a b:
  #primitive.core.float-mod

float-to-raw_ x:
  #primitive.core.float-to-raw

number-to-integer_ x:
  #primitive.core.number-to-integer

smi-add_ a b:
  #primitive.core.smi-add

large-integer-add_ a b:
  #primitive.core.large-integer-add

large-integer-multiply_ a b:
  #primitive.core.large-integer-multiply

array-new_ len filler:
  #primitive.core.array-new

array-expand_ old old-len new-len filler:
  #primitive.core.array-expand

byte-array-new_ len filler:
  #primitive.core.byte-array-new

byte-array-replace_ dst index src from to:
  #primitive.core.byte-array-replace

string-add_ a b:
  #primitive.core.string-add

string-slice_ s from to:
  #primitive.core.string-slice

concat-strings_ arr:
  #primitive.core.concat-strings

string-from-rune_ r:
  #primitive.core.string-from-rune

string-write-to-byte-array_ s dst from to index:
  #primitive.core.string-write-to-byte-array

read-uint-big-endian_ unused bytes width offset:
  #primitive.core.read-uint-big-endian

put-uint-big-endian_ unused dst width offset value:
  #primitive.core.put-uint-big-endian

put-uint-little-endian_ unused dst width offset value:
  #primitive.core.put-uint-little-endian

put-float-64-little-endian_ unused dst offset raw:
  #primitive.core.put-float-64-little-endian

put-float-32-little-endian_ unused dst offset raw:
  #primitive.core.put-float-32-little-endian

fresh-cow_ -> ByteArray:
  return #[10, 20, 30, 40, 50, 60, 70, 80]

timer-init_:
  #primitive.timer.init

gc-count_:
  #primitive.core.gc-count

word-size_:
  #primitive.core.word-size

int64-to-string_ value radix:
  #primitive.core.int64-to-string

uint64-to-string_ value:
  #primitive.core.uint64-to-string

smi-to-string-base-10_ value:
  #primitive.core.smi-to-string-base-10

printf-style-int64-to-string_ value base:
  #primitive.core.printf-style-int64-to-string

int-parse_ input from to on-error:
  #primitive.core.int-parse

crc_ sum width data from to table:
  #primitive.core.crc

byte-array-is-valid-string-content_ bytes from to:
  #primitive.core.byte-array-is-valid-string-content

byte-array-convert-to-string_ bytes from to:
  #primitive.core.byte-array-convert-to-string

string-to-utf-16_ str:
  #primitive.core.string-to-utf-16

utf-16-to-string_ bytes:
  #primitive.core.utf-16-to-string

// Regression test for the T2.1 106/106 verified Rust primitive pivot:
// - blob_hash_code and hash_simple_json_string complete in Rust on neutered
//   byte arrays, slices of neutered byte arrays, and resource proxies;
// - string_at completes in Rust without C++ fallback;
// - CowByteArray_ literal unsharing and MutableBlob writers complete in Rust
//   with card-marked unsharing and program-heap preservation;
// - all allocating core primitives (boxed doubles, boxed large ints, arrays,
//   byte arrays, and strings) retry NeedsGc via retry_rust_primitive_r ->
//   toit_v2_collect without falling back to C++ primitives.
main args:
  sandbox-test args --error="DONE": | arguments/Map |
    // 1. Neutered external ByteArray + resource proxy on blob_hash_code,
    //    hash_simple_json_string, and MutableBlob writers.
    broker := RpcBroker
    broker.install
    broker.register-procedure PROCEDURE-SINK:: | _ | null
    neutered := ByteArray 100_000
    rpc.invoke Process.current.id PROCEDURE-SINK neutered
    expect-equals 0 neutered.size
    expect-equals (blob-hash-code_ #[]) (blob-hash-code_ neutered)
    expect-equals 0 (blob-hash-code_ neutered)
    empty-slice := neutered[0..0]
    expect-equals 0 (blob-hash-code_ empty-slice)
    expect-equals -1 (hash-simple-json-string_ neutered 0)
    expect-equals -1 (hash-simple-json-string_ neutered 5)
    expect-equals -1 (hash-simple-json-string_ empty-slice 0)
    expect-throw "INVALID_ARGUMENT": hash-simple-json-string_ neutered -1
    expect-throw "WRONG_OBJECT_TYPE": hash-simple-json-string_ neutered "bad"
    // Zero-length replace into neutered byte array succeeds; non-zero throws OUT_OF_BOUNDS.
    byte-array-replace_ neutered 0 #[1, 2] 0 0
    expect-throw "OUT_OF_BOUNDS": byte-array-replace_ neutered 0 #[1] 0 1

    proxy := timer-init_
    expect-throw "WRONG_BYTES_TYPE": blob-hash-code_ proxy
    expect-throw "WRONG_BYTES_TYPE": hash-simple-json-string_ proxy 0
    expect-throw "WRONG_OBJECT_TYPE": byte-array-replace_ proxy 0 #[1] 0 1

    // 2. string_at on valid multi-byte UTF-8 and interior continuation bytes.
    euro := "a€b"  // 'a' (0), E2 82 AC (1..3), 'b' (4)
    expect-equals 'a' (string-at_ euro 0)
    expect-equals '€' (string-at_ euro 1)
    expect-null (string-at_ euro 2)
    expect-null (string-at_ euro 3)
    expect-equals 'b' (string-at_ euro 4)
    expect-throw "OUT_OF_BOUNDS": string-at_ euro 5

    // 3. CowByteArray_ unsharing across all 6 MutableBlob writers without
    //    mutating the shared program-heap backing.
    cow1 := fresh-cow_
    byte-array-replace_ cow1 1 #[99, 98] 0 2
    expect-equals #[10, 99, 98, 40, 50, 60, 70, 80] cow1
    expect-equals #[10, 20, 30, 40, 50, 60, 70, 80] fresh-cow_

    cow2 := fresh-cow_
    string-write-to-byte-array_ "Hi" cow2 0 2 0
    expect-equals 'H' cow2[0]
    expect-equals 'i' cow2[1]
    expect-equals 30 cow2[2]
    expect-equals 10 fresh-cow_[0]

    cow3 := fresh-cow_
    put-uint-big-endian_ null cow3 2 0 0x1234
    put-uint-little-endian_ null cow3 2 2 0x5678
    expect-equals 0x12 cow3[0]
    expect-equals 0x34 cow3[1]
    expect-equals 0x78 cow3[2]
    expect-equals 0x56 cow3[3]
    expect-equals 10 fresh-cow_[0]

    cow4 := fresh-cow_
    put-float-64-little-endian_ null cow4 0 1.5
    expect-equals 0xf8 cow4[6]
    expect-equals 0x3f cow4[7]
    expect-equals 0x3ff8_0000_0000_0000 (read-uint-big-endian_ null #[0x3f, 0xf8, 0, 0, 0, 0, 0, 0] 8 0)
    put-float-32-little-endian_ null cow4 0 1.5
    expect-equals 0x00 cow4[0]
    expect-equals 0x00 cow4[1]
    expect-equals 0xc0 cow4[2]
    expect-equals 0x3f cow4[3]
    expect-equals 10 fresh-cow_[0]

    // 4. Direct primitive calls for all allocating core primitive families
    //    (doubles, large ints, arrays, byte arrays, strings, CowByteArray_)
    //    across repeated GCs (forcing PrimOutcome::NeedsGc ->
    //    retry_rust_primitive_r -> toit_v2_collect).
    gc-before := gc-count_
    ring := Array_ 64
    acc := 1.25
    // Exceeds MAX_SMI ((1 << 62) - 1 on 64-bit, (1 << 30) - 1 on 32-bit), so
    // both operands are boxed LargeIntegers on 64-bit and 32-bit alike.
    big-base := (1 << 62) + 7
    big-other := (1 << 62) + 3
    2000.repeat: | i |
      ring[i & 63] = byte-array-new_ 256 (i & 0xff)
      arr := array-new_ 4 i
      arr2 := array-expand_ arr 4 8 "x"
      expect-equals 8 arr2.size
      expect-equals i arr2[0]
      expect-equals "x" arr2[7]

      s1 := string-add_ "ab" "cd"
      s2 := string-slice_ s1 1 3
      s3 := string-from-rune_ '€'
      parts := array-new_ 2 s2
      parts[1] = s3
      s4 := concat-strings_ parts
      expect-equals "bc€" s4

      big-a := big-base + i
      big1 := large-integer-add_ big-a big-other
      big2 := large-integer-multiply_ big-a big-other
      expect-equals (big-a + big-other) big1
      expect-equals (big-a * big-other) big2
      expect-equals 0x3ff8_0000_0000_0000 (float-to-raw_ 1.5)
      expect-equals 5_000_000_000_000_000_000 (number-to-integer_ 5e18)

      cow := fresh-cow_
      byte-array-replace_ cow 0 #[77] 0 1
      expect-equals 77 cow[0]

      a := number-to-float_ (i + 1)
      b := float-sqrt_ a
      c := float-add_ acc b
      d := float-subtract_ c 0.5
      e := float-multiply_ d 1.0001
      f := float-divide_ e 1.0001
      g := float-mod_ f 100.0
      h := float-unary-minus_ (float-unary-minus_ g)
      expect-equals (h.ceil) (float-ceil_ h)
      expect-equals (h.floor) (float-floor_ h)
      expect-equals (h.to-int.to-float) (float-trunc_ h)
      expect-equals 1.5 (raw-to-float_ 0x3ff8_0000_0000_0000)
      expect-equals 1.5 (raw32-to-float_ 0x3fc0_0000)
      acc = h
    expect (gc-count_ > gc-before)
    expect (acc > 0.0)

    // 5. T2.2b 11 newly ported pure/allocating core primitives (117/117 total):
    //    word_size, int64_to_string, uint64_to_string, smi_to_string_base_10,
    //    printf_style_int64_to_string, int_parse, crc (ByteArray & List tables),
    //    byte_array_is_valid_string_content, byte_array_convert_to_string,
    //    string_to_utf_16, and utf_16_to_string (including edge cases + GC retry).
    ws := word-size_
    expect (ws == 4 or ws == 8)

    expect-equals "0" (smi-to-string-base-10_ 0)
    expect-equals "-42" (smi-to-string-base-10_ -42)
    expect-equals "123456" (smi-to-string-base-10_ 123456)
    expect-equals "-9223372036854775808" (int64-to-string_ int.MIN 10)
    expect-equals "9223372036854775807" (int64-to-string_ int.MAX 10)
    expect-equals "-ff" (int64-to-string_ -255 16)
    expect-equals "101010" (int64-to-string_ 42 2)
    expect-equals "z" (int64-to-string_ 35 36)
    expect-equals "18446744073709551615" (uint64-to-string_ -1)
    expect-equals "ff" (printf-style-int64-to-string_ 255 16)
    expect-equals "ffffffffffffffff" (printf-style-int64-to-string_ -1 16)
    expect-equals "101010" (printf-style-int64-to-string_ 42 2)
    expect-equals "52" (printf-style-int64-to-string_ 42 8)
    expect-throw "OUT_OF_RANGE": int64-to-string_ 1 1
    expect-throw "OUT_OF_RANGE": int64-to-string_ 1 37

    expect-equals 0 (int-parse_ "0" 0 1 0)
    expect-equals -42 (int-parse_ "xx-42yy" 2 5 0)
    expect-equals -42 (int-parse_ #['-', '4', '2'] 0 3 0)
    expect-equals 123456789012345678 (int-parse_ "123456789012345678" 0 18 0)
    expect-equals int.MIN (int.parse "-9223372036854775808")
    expect-equals int.MAX (int.parse "9223372036854775807")
    expect-equals 255 (int.parse "ff" --radix=16)
    expect-equals -999 (int.parse "9223372036854775808" --if-error=: -999)
    expect-equals -999 (int.parse "" --if-error=: -999)
    expect-equals -999 (int.parse "12g" --if-error=: -999)
    expect-throw "OUT_OF_RANGE": int-parse_ "123" 0 4 0

    // CRC with both ByteArray (8-bit table) and List (16-bit table)
    crc8-table := ByteArray 256: | idx |
      c := idx
      8.repeat:
        c = ((c & 0x80) != 0) ? (((c << 1) ^ 0x07) & 0xff) : ((c << 1) & 0xff)
      c
    expect-equals 0xf4 (crc_ 0 8 "123456789" 0 9 crc8-table)
    crc16-table := List 256: | idx |
      c := idx << 8
      8.repeat:
        c = ((c & 0x8000) != 0) ? (((c << 1) ^ 0x1021) & 0xffff) : ((c << 1) & 0xffff)
      c
    expect-equals 0x29b1 (crc_ 0xffff 16 "123456789" 0 9 crc16-table)
    expect-throw "INVALID_ARGUMENT": crc_ 0 8 "abc" 0 3 #[1, 2]

    // UTF-8 validation and byte-array -> string conversion
    valid-utf8 := #[0x61, 0xe2, 0x82, 0xac, 0xf0, 0x9f, 0x98, 0x80]  // "a€😀"
    invalid-utf8 := #[0x61, 0xff, 0x62]
    expect (byte-array-is-valid-string-content_ valid-utf8 0 valid-utf8.size)
    expect-not (byte-array-is-valid-string-content_ invalid-utf8 0 invalid-utf8.size)
    expect-equals "a€😀" (byte-array-convert-to-string_ valid-utf8 0 valid-utf8.size)
    // Invalid UTF-8 rejects with ILLEGAL_UTF_8
    expect-throw "ILLEGAL_UTF_8": byte-array-convert-to-string_ invalid-utf8 0 invalid-utf8.size

    // UTF-16 roundtrip (BMP + non-BMP surrogate pair) + unpaired surrogate handling
    u16 := string-to-utf-16_ "a€😀"
    expect-equals 8 u16.size
    expect-equals #[0x61, 0x00, 0xac, 0x20, 0x3d, 0xd8, 0x00, 0xde] u16
    expect-equals "a€😀" (utf-16-to-string_ u16)
    // Odd-length UTF-16 fails with INVALID_ARGUMENT
    expect-throw "INVALID_ARGUMENT": utf-16-to-string_ #[0x61]
    // Unpaired high surrogate -> replacement U+FFFD
    expect-equals "\ufffda" (utf-16-to-string_ #[0x00, 0xd8, 0x61, 0x00])

    // Force GC retry inside the newly ported allocating Rust primitives
    gc-before-t22b := gc-count_
    2000.repeat: | i |
      s-int := int64-to-string_ (big-base + i) 16
      s-uint := uint64-to-string_ (big-base + i)
      s-pf := printf-style-int64-to-string_ (big-base + i) 16
      s-conv := byte-array-convert-to-string_ valid-utf8 0 valid-utf8.size
      b-u16 := string-to-utf-16_ s-conv
      s-rt := utf-16-to-string_ b-u16
      expect-equals "a€😀" s-rt
      expect (s-int.size > 0 and s-uint.size > 0 and s-pf.size > 0)
    expect (gc-count_ > gc-before-t22b)
    throw "DONE"
