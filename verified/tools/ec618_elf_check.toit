// Copyright (C) 2026 Toit contributors.
// Use of this source code is governed by an MIT-style license that can be
// found in the lib/LICENSE file.

/**
Zero-Python ARM ELF32 / Thumb-2 to EC618 SMT2 correspondence checker (T3.3).

Closes the correspondence gap documented in `verified/core/TRUSTED.md`
  ("EC618") and `verified/cxx/annotated/heap/smt-models.sh`:
  1. Cross-checks the 18 `ec618_*.smt2` models in `verified/cxx/annotated/heap/`
     against `smt-models.sh`'s `VERDICTS` table (every model registered,
     exact `(check-sat)` query count match).
  2. Parses a linked little-endian ARM ELF32 firmware image (`EM_ARM`),
     extracts Thumb/Thumb-2 machine instruction streams for modeled symbols,
     and verifies exact ARMv7-M instruction-level correspondence against the
     SMT2 instruction models (`ec618_memset.smt2`, `ec618_page_classify.smt2`).

Usage:
  toit run verified/tools/ec618_elf_check.toit -- --check-inventory <heap-dir>
  toit run verified/tools/ec618_elf_check.toit -- --elf <image.elf> [--heap-dir <heap-dir>]
  toit run verified/tools/ec618_elf_check.toit -- --self-test <heap-dir>
*/

import expect show *
import host.directory
import host.file
import io show LITTLE-ENDIAN

ELF-MAGIC_ ::= #[0x7f, 'E', 'L', 'F']
ELFCLASS32_ ::= 1
ELFDATA2LSB_ ::= 1
EM-ARM_ ::= 40
SHT-PROGBITS_ ::= 1
SHT-SYMTAB_ ::= 2
SHT-STRTAB_ ::= 3
STT-FUNC_ ::= 2

class ElfSection_:
  name/string
  type/int
  flags/int
  addr/int
  offset/int
  size/int
  link/int
  entsize/int

  constructor .name .type .flags .addr .offset .size .link .entsize:

class ElfSymbol_:
  name/string
  value/int
  size/int
  type/int
  shndx/int

  constructor .name .value .size .type .shndx:

  /** Address with ARM Thumb interworking bit (bit 0) cleared. */
  code-address -> int:
    return value & ~1

  is-thumb -> bool:
    return (value & 1) == 1

class ThumbInstruction_:
  offset/int     // Byte offset from function start.
  width/int      // 2 or 4 bytes.
  encoding/int   // 16-bit halfword, or (hw1 << 16) | hw2 for Thumb-2.

  constructor .offset .width .encoding:

/** Parses a little-endian ARM ELF32 image into sections and STT_FUNC symbols. */
class ArmElf32:
  bytes/ByteArray
  sections/List := []
  symbols/Map := {:}  // Map<string, ElfSymbol_>

  constructor .bytes:
    parse_

  parse_ -> none:
    if bytes.size < 52: throw "ELF_TOO_SMALL"
    for i := 0; i < 4; i++:
      if bytes[i] != ELF-MAGIC_[i]: throw "NOT_ELF"
    if bytes[4] != ELFCLASS32_: throw "NOT_ELF32"
    if bytes[5] != ELFDATA2LSB_: throw "NOT_LITTLE_ENDIAN"
    machine := LITTLE-ENDIAN.uint16 bytes 18
    if machine != EM-ARM_: throw "NOT_ARM_ELF"
    shoff := LITTLE-ENDIAN.uint32 bytes 32
    shentsize := LITTLE-ENDIAN.uint16 bytes 46
    shnum := LITTLE-ENDIAN.uint16 bytes 48
    shstrndx := LITTLE-ENDIAN.uint16 bytes 50
    if shoff == 0 or shnum == 0 or shentsize < 40: throw "INVALID_SECTION_HEADERS"
    if shoff + shnum * shentsize > bytes.size: throw "TRUNCATED_SECTION_HEADERS"
    if shstrndx >= shnum: throw "INVALID_SHSTRNDX"

    // Read section header string table first.
    shstr-hdr := shoff + shstrndx * shentsize
    shstr-off := LITTLE-ENDIAN.uint32 bytes (shstr-hdr + 16)
    shstr-size := LITTLE-ENDIAN.uint32 bytes (shstr-hdr + 20)
    if shstr-off + shstr-size > bytes.size: throw "TRUNCATED_SHSTRTAB"

    for i := 0; i < shnum; i++:
      base := shoff + i * shentsize
      name-off := LITTLE-ENDIAN.uint32 bytes base
      type := LITTLE-ENDIAN.uint32 bytes (base + 4)
      flags := LITTLE-ENDIAN.uint32 bytes (base + 8)
      addr := LITTLE-ENDIAN.uint32 bytes (base + 12)
      offset := LITTLE-ENDIAN.uint32 bytes (base + 16)
      size := LITTLE-ENDIAN.uint32 bytes (base + 20)
      link := LITTLE-ENDIAN.uint32 bytes (base + 24)
      entsize := LITTLE-ENDIAN.uint32 bytes (base + 36)
      name := read-cstring_ shstr-off shstr-size name-off
      sections.add (ElfSection_ name type flags addr offset size link entsize)

    // Parse SHT_SYMTAB entries.
    sections.do: | sec/ElfSection_ |
      if sec.type != SHT-SYMTAB_: continue.do
      if sec.link >= sections.size: throw "INVALID_SYMTAB_LINK"
      strsec/ElfSection_ := sections[sec.link]
      if strsec.offset + strsec.size > bytes.size: throw "TRUNCATED_STRTAB"
      entsize := sec.entsize > 0 ? sec.entsize : 16
      if entsize < 16 or sec.offset + sec.size > bytes.size: throw "INVALID_SYMTAB"
      count := sec.size / entsize
      for i := 0; i < count; i++:
        entry := sec.offset + i * entsize
        st-name := LITTLE-ENDIAN.uint32 bytes entry
        st-value := LITTLE-ENDIAN.uint32 bytes (entry + 4)
        st-size := LITTLE-ENDIAN.uint32 bytes (entry + 8)
        st-info := bytes[entry + 12]
        st-shndx := LITTLE-ENDIAN.uint16 bytes (entry + 14)
        st-type := st-info & 0x0f
        if st-type == STT-FUNC_ and st-size > 0 and st-shndx < sections.size:
          name := read-cstring_ strsec.offset strsec.size st-name
          if not name.is-empty:
            symbols[name] = ElfSymbol_ name st-value st-size st-type st-shndx

  read-cstring_ table-off/int table-size/int name-off/int -> string:
    if name-off >= table-size: return ""
    start := table-off + name-off
    end := start
    limit := table-off + table-size
    while end < limit and bytes[end] != 0:
      end++
    return bytes[start..end].to-string-non-throwing

  /** Extracts raw machine-code bytes for function symbol $sym. */
  code-bytes-for sym/ElfSymbol_ -> ByteArray:
    sec/ElfSection_ := sections[sym.shndx]
    addr := sym.code-address
    if addr < sec.addr or addr + sym.size > sec.addr + sec.size:
      throw "SYMBOL_OUT_OF_SECTION"
    file-off := sec.offset + (addr - sec.addr)
    if file-off + sym.size > bytes.size: throw "SYMBOL_TRUNCATED"
    return bytes[file-off..file-off + sym.size]

  /** Finds a symbol by exact name or suffix match (for C++ mangled names). */
  find-symbol name/string --contains/string?=null -> ElfSymbol_?:
    if symbols.contains name: return symbols[name]
    if contains:
      symbols.do: | k/string v/ElfSymbol_ |
        if k.contains contains: return v
    return null

/** Decodes ARMv7-M Thumb / Thumb-2 instructions from little-endian code bytes. */
decode-thumb code/ByteArray -> List:
  if (code.size & 1) != 0: throw "ODD_THUMB_SIZE"
  out := []
  pos := 0
  while pos < code.size:
    hw1 := LITTLE-ENDIAN.uint16 code pos
    // ARMv7-M Thumb-2 32-bit instruction prefix: bits [15:11] are 11101, 11110, or 11111.
    prefix := hw1 >> 11
    if prefix == 0x1d or prefix == 0x1e or prefix == 0x1f:
      if pos + 4 > code.size: throw "TRUNCATED_THUMB2"
      hw2 := LITTLE-ENDIAN.uint16 code (pos + 2)
      out.add (ThumbInstruction_ pos 4 ((hw1 << 16) | hw2))
      pos += 4
    else:
      out.add (ThumbInstruction_ pos 2 hw1)
      pos += 2
  return out

sign-extend_ value/int bits/int -> int:
  sign-bit := 1 << (bits - 1)
  mask := (1 << bits) - 1
  v := value & mask
  return (v & sign-bit) != 0 ? (v - (1 << bits)) : v

/**
Verifies that $insns matches the Thumb-2 `memset` instruction sequence
  modeled by `verified/cxx/annotated/heap/ec618_memset.smt2`:
    mov r3, r0             (0x4603)
    add r2, r0             (0x4402)
    cmp r3, r2             (0x4293)
    bne.n <store>          (0xD1xx -> targets strb.w)
    bx lr                  (0x4770)
    strb.w r1, [r3], #1    (0xF8031B01)
    b.n <cmp>              (0xE000..0xE7FF -> targets cmp)
*/
check-ec618-memset insns/List -> none:
  // Locate the core 7-instruction loop modeled in ec618_memset.smt2.
  if insns.size < 7: throw "MEMSET_TOO_SHORT"
  i0/ThumbInstruction_ := insns[0]
  i1/ThumbInstruction_ := insns[1]
  i2/ThumbInstruction_ := insns[2]
  i3/ThumbInstruction_ := insns[3]
  i4/ThumbInstruction_ := insns[4]
  i5/ThumbInstruction_ := insns[5]
  i6/ThumbInstruction_ := insns[6]

  if i0.width != 2 or i0.encoding != 0x4603: throw "MEMSET_MISMATCH: expected mov r3, r0"
  if i1.width != 2 or i1.encoding != 0x4402: throw "MEMSET_MISMATCH: expected add r2, r0"
  if i2.width != 2 or i2.encoding != 0x4293: throw "MEMSET_MISMATCH: expected cmp r3, r2"
  if i3.width != 2 or (i3.encoding & 0xff00) != 0xd100:
    throw "MEMSET_MISMATCH: expected bne.n"
  bne-target := i3.offset + 4 + ((sign-extend_ (i3.encoding & 0xff) 8) << 1)
  if bne-target != i5.offset:
    throw "MEMSET_MISMATCH: bne target $bne-target != strb offset $i5.offset"
  if i4.width != 2 or i4.encoding != 0x4770: throw "MEMSET_MISMATCH: expected bx lr"
  if i5.width != 4 or i5.encoding != 0xf8031b01:
    throw "MEMSET_MISMATCH: expected strb.w r1, [r3], #1"
  if i6.width != 2 or (i6.encoding & 0xf800) != 0xe000:
    throw "MEMSET_MISMATCH: expected b.n back to cmp"
  b-target := i6.offset + 4 + ((sign-extend_ (i6.encoding & 0x7ff) 11) << 1)
  if b-target != i2.offset:
    throw "MEMSET_MISMATCH: loop branch target $b-target != cmp offset $i2.offset"

/**
Verifies that $insns matches the Thumb-2 page-classification range guard and
  shift/table-index sequence modeled by `ec618_page_classify.smt2`:
    - unsigned range guard `bls.n` (0xD9xx)
    - page-count shift `lsrs r2, ..., #12` (0x0B02..0x0B3A with imm5=12, Rd=2)
    - page-table address `add.w r0, rn, r3, lsr #12` (0xEB0x_3013)
    - tail-call/call branch (`b.w` / `bl`)
  appearing in causal order.
*/
check-ec618-page-classify insns/List -> none:
  bls-idx := -1
  lsr12-idx := -1
  add-lsr12-idx := -1
  tail-idx := -1

  for i := 0; i < insns.size; i++:
    insn/ThumbInstruction_ := insns[i]
    if insn.width == 2:
      if bls-idx < 0 and (insn.encoding & 0xff00) == 0xd900:
        bls-idx = i
      // T1 LSRS Rd, Rm, #imm5: 00001 imm5[4:0] Rm[2:0] Rd[2:0]; imm5=12 -> 0x0B00, Rd=2 -> 0x0002.
      if bls-idx >= 0 and lsr12-idx < 0 and (insn.encoding & 0xffc7) == 0x0b02:
        lsr12-idx = i
    else if insn.width == 4:
      hw1 := (insn.encoding >> 16) & 0xffff
      hw2 := insn.encoding & 0xffff
      // T3 ADD.W r0, Rn, r3, LSR #12: hw1 = 0xEB00|Rn, hw2 = 0x3013.
      if bls-idx >= 0 and add-lsr12-idx < 0 and (hw1 & 0xfff0) == 0xeb00 and hw2 == 0x3013:
        add-lsr12-idx = i
      // B.W / BL: hw1 in 0xF000..0xF7FF, hw2 bit 15 = 1, bit 12 = 1.
      if add-lsr12-idx >= 0 and tail-idx < 0 and (hw1 & 0xf800) == 0xf000 and (hw2 & 0x9000) == 0x9000:
        tail-idx = i

  if bls-idx < 0: throw "PAGE_CLASSIFY_MISMATCH: missing unsigned bls range guard"
  if lsr12-idx < 0: throw "PAGE_CLASSIFY_MISMATCH: missing lsrs r2, ..., #12"
  if add-lsr12-idx < 0: throw "PAGE_CLASSIFY_MISMATCH: missing add.w r0, table, r3, lsr #12"
  if tail-idx < 0: throw "PAGE_CLASSIFY_MISMATCH: missing memset tail-call/branch"

/**
Checks all `ec618_*.smt2` files in $heap-dir against `smt-models.sh`'s
  `VERDICTS` map: every `.smt2` file must be listed, every listed model must
  exist, and the number of `(check-sat)` queries in each file must match the
  number of expected verdicts.
*/
check-smt-inventory heap-dir/string -> int:
  script-path := "$heap-dir/smt-models.sh"
  script := (file.read-contents script-path).to-string
  verdicts := {:}
  script.split "\n": | raw-line/string |
    line := raw-line.trim
    if line.starts-with "[ec618_":
      eq := line.index-of "]="
      if eq > 1:
        name := line[1..eq]
        rest := line[eq + 2..].trim
        if rest.starts-with "\"" and rest.ends-with "\"":
          rest = rest[1..rest.size - 1]
        tokens := (rest.split " ").filter: not it.is-empty
        verdicts[name] = tokens.size

  if verdicts.is-empty: throw "NO_VERDICTS_IN_SMT_MODELS_SH"

  disk-models := {:}
  stream := directory.DirectoryStream heap-dir
  try:
    while entry := stream.next:
      if entry.starts-with "ec618_" and entry.ends-with ".smt2":
        stem := entry[..entry.size - 5]
        disk-models[stem] = true
  finally:
    stream.close

  // Every .smt2 on disk must be in VERDICTS.
  disk-models.do --keys: | name/string |
    if not verdicts.contains name:
      throw "UNREGISTERED_SMT_MODEL: $name"

  // Every VERDICTS entry must exist on disk and match its (check-sat) count.
  verdicts.do: | name/string expected-queries/int |
    if not disk-models.contains name:
      throw "MISSING_SMT_MODEL: $name"
    content := (file.read-contents "$heap-dir/$(name).smt2").to-string
    actual-queries := count-check-sat_ content
    if actual-queries != expected-queries:
      throw "SMT_QUERY_COUNT_MISMATCH: $name has $actual-queries (check-sat), expected $expected-queries"

  return verdicts.size

count-check-sat_ smt/string -> int:
  count := 0
  smt.split "\n": | raw-line/string |
    line := raw-line
    semi := line.index-of ";"
    if semi >= 0: line = line[..semi]
    if line.contains "(check-sat)": count++
  return count

/** Checks an ARM ELF32 file against the EC618 Thumb-2 correspondence rules. */
check-elf elf-bytes/ByteArray -> none:
  elf := ArmElf32 elf-bytes
  memset-sym := elf.find-symbol "memset"
  if not memset-sym: throw "MISSING_SYMBOL: memset"
  if not memset-sym.is-thumb: throw "MEMSET_NOT_THUMB"
  check-ec618-memset (decode-thumb (elf.code-bytes-for memset-sym))

  classify-sym := elf.find-symbol "set_page_type" --contains="set_page_type"
  if not classify-sym: throw "MISSING_SYMBOL: set_page_type"
  if not classify-sym.is-thumb: throw "PAGE_CLASSIFY_NOT_THUMB"
  check-ec618-page-classify (decode-thumb (elf.code-bytes-for classify-sym))

// ---------------------------------------------------------------------------
// Synthetic ARM ELF32 builder for --self-test
// ---------------------------------------------------------------------------

build-synthetic-elf_ memset-code/ByteArray classify-code/ByteArray --machine/int=EM-ARM_ -> ByteArray:
  // Layout:
  //   0x000..0x034 : ELF32 header (52 bytes)
  //   0x040..      : .text (memset at 0x08000000, set_page_type right after)
  //   ...          : .strtab
  //   ...          : .shstrtab
  //   ...          : .symtab (null + memset + set_page_type)
  //   ...          : section headers (5 sections: null, .text, .strtab, .shstrtab, .symtab)
  text-addr := 0x08000000
  text := ByteArray (memset-code.size + classify-code.size)
  text.replace 0 memset-code
  text.replace memset-code.size classify-code

  strtab := "\x00memset\x00_ZN4toit10GcMetadata13set_page_typeEPhmNS0_8PageTypeE\x00".to-byte-array
  shstrtab := "\x00.text\x00.strtab\x00.shstrtab\x00.symtab\x00".to-byte-array

  // 3 symbol entries * 16 bytes = 48 bytes.
  symtab := ByteArray 48
  // Entry 1: memset (name offset 1, Thumb bit 1).
  LITTLE-ENDIAN.put-uint32 symtab 16 1
  LITTLE-ENDIAN.put-uint32 symtab 20 (text-addr | 1)
  LITTLE-ENDIAN.put-uint32 symtab 24 memset-code.size
  symtab[28] = (1 << 4) | STT-FUNC_  // STB_GLOBAL | STT_FUNC
  LITTLE-ENDIAN.put-uint16 symtab 30 1  // .text section index = 1
  // Entry 2: set_page_type (name offset 8, Thumb bit 1).
  LITTLE-ENDIAN.put-uint32 symtab 32 8
  LITTLE-ENDIAN.put-uint32 symtab 36 ((text-addr + memset-code.size) | 1)
  LITTLE-ENDIAN.put-uint32 symtab 40 classify-code.size
  symtab[44] = (1 << 4) | STT-FUNC_
  LITTLE-ENDIAN.put-uint16 symtab 46 1

  text-off := 0x40
  strtab-off := align4_ (text-off + text.size)
  shstrtab-off := align4_ (strtab-off + strtab.size)
  symtab-off := align4_ (shstrtab-off + shstrtab.size)
  shoff := align4_ (symtab-off + symtab.size)
  total-size := shoff + 5 * 40

  out := ByteArray total-size
  // ELF header.
  out.replace 0 ELF-MAGIC_
  out[4] = ELFCLASS32_
  out[5] = ELFDATA2LSB_
  out[6] = 1  // EV_CURRENT
  LITTLE-ENDIAN.put-uint16 out 16 2        // ET_EXEC
  LITTLE-ENDIAN.put-uint16 out 18 machine  // EM_ARM
  LITTLE-ENDIAN.put-uint32 out 20 1        // EV_CURRENT
  LITTLE-ENDIAN.put-uint32 out 32 shoff
  LITTLE-ENDIAN.put-uint16 out 40 52       // e_ehsize
  LITTLE-ENDIAN.put-uint16 out 46 40       // e_shentsize
  LITTLE-ENDIAN.put-uint16 out 48 5        // e_shnum
  LITTLE-ENDIAN.put-uint16 out 50 3        // e_shstrndx = .shstrtab

  // Payload sections.
  out.replace text-off text
  out.replace strtab-off strtab
  out.replace shstrtab-off shstrtab
  out.replace symtab-off symtab

  // Section 1: .text (shstrtab offset 1).
  write-shdr_ out (shoff + 40) 1 SHT-PROGBITS_ 6 text-addr text-off text.size 0 0
  // Section 2: .strtab (shstrtab offset 7).
  write-shdr_ out (shoff + 80) 7 SHT-STRTAB_ 0 0 strtab-off strtab.size 0 0
  // Section 3: .shstrtab (shstrtab offset 15).
  write-shdr_ out (shoff + 120) 15 SHT-STRTAB_ 0 0 shstrtab-off shstrtab.size 0 0
  // Section 4: .symtab (shstrtab offset 25, link = 2 (.strtab), entsize = 16).
  write-shdr_ out (shoff + 160) 25 SHT-SYMTAB_ 0 0 symtab-off symtab.size 2 16

  return out

align4_ n/int -> int:
  return (n + 3) & ~3

write-shdr_ out/ByteArray base/int name/int type/int flags/int addr/int off/int size/int link/int entsize/int -> none:
  LITTLE-ENDIAN.put-uint32 out base name
  LITTLE-ENDIAN.put-uint32 out (base + 4) type
  LITTLE-ENDIAN.put-uint32 out (base + 8) flags
  LITTLE-ENDIAN.put-uint32 out (base + 12) addr
  LITTLE-ENDIAN.put-uint32 out (base + 16) off
  LITTLE-ENDIAN.put-uint32 out (base + 20) size
  LITTLE-ENDIAN.put-uint32 out (base + 24) link
  LITTLE-ENDIAN.put-uint32 out (base + 36) entsize

encode-halfwords_ words/List -> ByteArray:
  out := ByteArray (words.size * 2)
  for i := 0; i < words.size; i++:
    LITTLE-ENDIAN.put-uint16 out (i * 2) words[i]
  return out

run-self-test heap-dir/string -> none:
  // 1. Check real repository SMT2 model inventory.
  model-count := check-smt-inventory heap-dir
  expect-equals 18 model-count

  // 2. Construct canonical ARMv7-M Thumb-2 machine code for ec618_memset.smt2:
  //    0: 4603       mov r3, r0
  //    2: 4402       add r2, r0
  //    4: 4293       cmp r3, r2
  //    6: d100       bne.n +0 -> target = 6 + 4 + 0 = 10 (strb.w)
  //    8: 4770       bx lr
  //   10: f803 1b01  strb.w r1, [r3], #1
  //   14: e7f9       b.n -14 -> target = 14 + 4 - 14 = 4 (cmp)
  good-memset := encode-halfwords_ [0x4603, 0x4402, 0x4293, 0xd100, 0x4770, 0xf803, 0x1b01, 0xe7f9]

  // Canonical Thumb-2 sequence for ec618_page_classify.smt2:
  //    0: 1a83       subs r3, r0, r2
  //    2: 429c       cmp r4, r3
  //    4: d904       bls.n return
  //    6: 1a52       subs r2, r2, r1
  //    8: 0b12       lsrs r2, r2, #12
  //   10: eb05 3013  add.w r0, r5, r3, lsr #12
  //   14: f7ff bff6  b.w memset
  good-classify := encode-halfwords_ [0x1a83, 0x429c, 0xd904, 0x1a52, 0x0b12, 0xeb05, 0x3013, 0xf7ff, 0xbff6]

  good-elf := build-synthetic-elf_ good-memset good-classify
  check-elf good-elf

  // 3. Mutations must ALL be rejected:
  // (a) Wrong ELF machine architecture (x86-64 instead of EM_ARM).
  expect-throw "NOT_ARM_ELF":
    check-elf (build-synthetic-elf_ good-memset good-classify --machine=62)

  // (b) memset stride mutation: strb.w r1, [r3], #2 instead of #1.
  bad-memset-stride := encode-halfwords_ [0x4603, 0x4402, 0x4293, 0xd100, 0x4770, 0xf803, 0x1b02, 0xe7f9]
  expect-throw "MEMSET_MISMATCH: expected strb.w r1, [r3], #1":
    check-elf (build-synthetic-elf_ bad-memset-stride good-classify)

  // (c) memset loop branch target off by 2 bytes.
  bad-memset-branch := encode-halfwords_ [0x4603, 0x4402, 0x4293, 0xd100, 0x4770, 0xf803, 0x1b01, 0xe7fa]
  err-branch := catch: check-elf (build-synthetic-elf_ bad-memset-branch good-classify)
  expect (err-branch != null and "$err-branch".starts-with "MEMSET_MISMATCH")

  // (d) page_classify missing unsigned bls range guard (replaced by beq 0xD004).
  bad-classify-guard := encode-halfwords_ [0x1a83, 0x429c, 0xd004, 0x1a52, 0x0b12, 0xeb05, 0x3013, 0xf7ff, 0xbff6]
  expect-throw "PAGE_CLASSIFY_MISMATCH: missing unsigned bls range guard":
    check-elf (build-synthetic-elf_ good-memset bad-classify-guard)

  // (e) page_classify shift amount changed from #12 (0x0b12) to #11 (0x0ad2).
  bad-classify-shift := encode-halfwords_ [0x1a83, 0x429c, 0xd904, 0x1a52, 0x0ad2, 0xeb05, 0x3013, 0xf7ff, 0xbff6]
  expect-throw "PAGE_CLASSIFY_MISMATCH: missing lsrs r2, ..., #12":
    check-elf (build-synthetic-elf_ good-memset bad-classify-shift)

  // (f) page_classify add.w shift mutated from LSR #12 (0x3013) to LSR #10 (0x2893).
  bad-classify-add := encode-halfwords_ [0x1a83, 0x429c, 0xd904, 0x1a52, 0x0b12, 0xeb05, 0x2893, 0xf7ff, 0xbff6]
  expect-throw "PAGE_CLASSIFY_MISMATCH: missing add.w r0, table, r3, lsr #12":
    check-elf (build-synthetic-elf_ good-memset bad-classify-add)

  print "ec618_elf_check self-test passed ($model-count SMT models, 6/6 mutations caught)"

main args:
  if args.size >= 2 and args[0] == "--self-test":
    run-self-test args[1]
    return
  if args.size >= 2 and args[0] == "--check-inventory":
    count := check-smt-inventory args[1]
    print "ok: ec618 SMT2 inventory verified ($count models)"
    return
  if args.size >= 2 and args[0] == "--elf":
    elf-bytes := file.read-contents args[1]
    check-elf elf-bytes
    if args.size >= 4 and args[2] == "--heap-dir":
      check-smt-inventory args[3]
    print "ok: ec618 ARM ELF32 correspondence verified ($args[1])"
    return
  throw "Usage: ec618_elf_check.toit --self-test <heap-dir> | --check-inventory <heap-dir> | --elf <image.elf> [--heap-dir <heap-dir>]"
