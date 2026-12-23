#!/usr/bin/env bash
# Copyright (C) 2026 Toit contributors.
#
# This library is free software; you can redistribute it and/or
# modify it under the terms of the GNU Lesser General Public
# License as published by the Free Software Foundation; version
# 2.1 only.
#
# This library is distributed in the hope that it will be useful,
# but WITHOUT ANY WARRANTY; without even the implied warranty of
# MERCHANTABILITY or FITNESS FOR A PARTICULAR PURPOSE.  See the GNU
# Lesser General Public License for more details.
#
# The license can be found in the file `LICENSE` in the top level
# directory of this repository.

# Checks the pinned hot flash code of a linked firmware against
# hot_flash_functions.txt (Kconfig TOIT_PIN_HOT_FLASH_CODE; hot_flash.cmake).
# Runs after every link of a firmware that pins (this component's
# CMakeLists.txt), so that a compiler or source change that renames,
# inlines or splits a hot function is caught by the build that makes it:
#
#   1. FAILS when an entry of the list places nothing: no input section of
#      the link matches it, or only discarded ones (the function is not in
#      this firmware). Entries marked '?' may place nothing. An entry whose
#      sections an earlier entry already placed (a glob before it), or that
#      lives in IRAM, is reported, not failed. A function lives in IRAM when
#      its .text section went to .iram0.* (a linker fragment) or, without
#      such a section, when its symbol lies in an .iram0.* output section
#      (IRAM_ATTR puts it in a .iram1.N section: ESP-IDF's allocator
#      functions, HEAP_IRAM_ATTR, unless CONFIG_HEAP_PLACE_FUNCTION_INTO_FLASH).
#   2. FAILS when a Rust entry names a crate hash ("Cs<hash>_"): those
#      change between builds and toolchains. Rust functions are matched on
#      the mangled path after the crate's hash (e.g. "*9toit_spec2v25check5x_fld":
#      crate toit_spec, module v2::check, function x_fld), which is the
#      demangled path toit_spec::v2::check::x_fld without the hash; the
#      report shows demangled paths with the hashes removed.
#   3. REPORTS the functions in unpinned flash (.flash.text) that pinned
#      code calls (call0/4/8/12, and callx through an L32R literal) or
#      takes the address of, at least THRESHOLD bytes long, largest first:
#      hot code that a split or a new callee left behind in unpinned flash,
#      where every unrelated change moves it.
#   4. REPORTS the size of each hot output section (.flash.toit_hot: "hot",
#      .flash.toit_hot_gc: "gc").
#
# Usage: hot_flash_check.sh --entries FILE --map FILE --elf FILE
#            [--objdump TOOL] [--nm TOOL] [--cxxfilt TOOL] [--threshold N]
#            [--report FILE]
#        hot_flash_check.sh --self-test
# The tools default to the classic ESP32's (xtensa-esp32-elf-*). For the
# self-test, --disasm FILE, --syms FILE and --headers FILE give the outputs
# of `objdump -d`, `nm -S -n` and `objdump -h` instead of running the tools.

set -u -o pipefail

ENTRIES=""
MAP=""
ELF=""
OBJDUMP=xtensa-esp32-elf-objdump
NM=xtensa-esp32-elf-nm
CXXFILT=""
THRESHOLD=64
REPORT=""
DISASM=""
SYMS=""
HEADERS=""

self_test() {
  local dir status=0 here
  here="$(cd "$(dirname "${BASH_SOURCE[0]}")" && pwd)"
  dir="$(mktemp -d)"
  [ -n "${HOT_FLASH_KEEP:-}" ] && echo "self-test files: $dir" || trap 'rm -rf "$dir"' RETURN
  # A firmware with two hot sections: .flash.toit_hot (group hot) and
  # .flash.toit_hot_gc (group gc).
  cat > "$dir/entries" <<'EOF'
toit_hot hot 0 _ZN4toit3fooEv
toit_hot hot 0 _ZN4toit3barEv
toit_hot hot 0 *9toit_spec5check5x_fld
toit_hot hot 0 *9toit_spec*
toit_hot hot 0 *9toit_spec9exec_step12x_int_double
toit_hot hot 1 *9toit_spec5check9x_dropped
toit_hot_gc gc 0 iram_function
toit_hot_gc gc 0 cmpct_get_option
toit_hot_gc gc 0 iram_attr_function
EOF
  cat > "$dir/map" <<'EOF'
Discarded input sections

 .text._ZN4toit6unusedEv
                0x00000000       0x10 x.o

Linker script and memory map

.iram0.text     0x40080000     0x1000
 *(.text.iram_function)
 .text.iram_function
                0x40080000       0x20 y.o
 .iram1.5       0x40080020       0x10 h.o
.flash.toit_hot
                0x400d0020      0x200
                0x400d0020                _toit_hot_flash_start = ABSOLUTE (.)
 *(.literal._ZN4toit3fooEv .literal._ZN4toit3fooEv.* .literal._ZN4toit3fooEv$*)
 .literal._ZN4toit3fooEv
                0x400d0020        0x8 x.o
 *(.text._ZN4toit3fooEv .text._ZN4toit3fooEv.* .text._ZN4toit3fooEv$*)
 .text._ZN4toit3fooEv
                0x400d0028       0x40 x.o
 *(.text._ZN4toit3barEv .text._ZN4toit3barEv.* .text._ZN4toit3barEv$*)
 .text._ZN4toit3barEv$part$0
                0x400d0068       0x20 x.o
 *(.text.*9toit_spec5check5x_fld .text.*9toit_spec5check5x_fld.* .text.*9toit_spec5check5x_fld$*)
 .text._RNvNtCs1234abcd_9toit_spec5check5x_fld
                0x400d0088       0x30 s.o
 *(.text.*9toit_spec* .text.*9toit_spec*.* .text.*9toit_spec*$*)
 .text._RNvNtCs1234abcd_9toit_spec9exec_step12x_int_double
                0x400d00b8       0x40 s.o
 *(.text.*9toit_spec9exec_step12x_int_double .text.*9toit_spec9exec_step12x_int_double.* .text.*9toit_spec9exec_step12x_int_double$*)
 *(.text.*9toit_spec5check9x_dropped .text.*9toit_spec5check9x_dropped.* .text.*9toit_spec5check9x_dropped$*)
.flash.toit_hot_gc
                0x400d0220       0x40
 *(.text.iram_function .text.iram_function.* .text.iram_function$*)
 *(.text.cmpct_get_option .text.cmpct_get_option.* .text.cmpct_get_option$*)
 .text.cmpct_get_option
                0x400d0220       0x14 h.o
 *(.text.iram_attr_function .text.iram_attr_function.* .text.iram_attr_function$*)
.flash.text     0x400d0260    0x10000
 .text.big_unpinned
                0x400d1000      0x100 z.o
 .text.small_unpinned
                0x400d1100        0x8 z.o
EOF
  cat > "$dir/disasm" <<'EOF'
400d0028 <_ZN4toit3fooEv>:
400d0030:	0011a5        	call8	400d1000 <big_unpinned>
400d0034:	0011a5        	call8	400d1100 <small_unpinned>
400d0038:	0011a5        	call8	400d0068 <_ZN4toit3barEv$part$0>
400d0068 <_ZN4toit3barEv$part$0>:
400d006b:	fea281        	l32r	a8, 400d0020 <_toit_hot_flash_start> (400d1000 <big_unpinned>)
400d006e:	0008e0        	callx8	a8
400d0088 <_RNvNtCs1234abcd_9toit_spec5check5x_fld>:
400d0090:	0011a5        	call8	400d1000 <big_unpinned>
400d0220 <cmpct_get_option>:
400d0224:	0011a5        	call8	40080000 <iram_function>
400d0228:	0011a5        	call8	400d1000 <big_unpinned>
EOF
  cat > "$dir/syms" <<'EOF'
40080000 00000020 T iram_function
40080020 00000010 T iram_attr_function
400d0020 A _toit_hot_flash_start
400d0028 00000040 T _ZN4toit3fooEv
400d0068 00000020 t _ZN4toit3barEv$part$0
400d0088 00000030 t _RNvNtCs1234abcd_9toit_spec5check5x_fld
400d00b8 00000040 t _RNvNtCs1234abcd_9toit_spec9exec_step12x_int_double
400d00f8 A _toit_hot_flash_end
400d0220 A _toit_hot_gc_flash_start
400d0220 00000014 T cmpct_get_option
400d0234 A _toit_hot_gc_flash_end
400d1000 00000100 T big_unpinned
400d1100 00000008 T small_unpinned
400d1200 00000010 T flash_only_function
EOF
  cat > "$dir/headers" <<'EOF'
  1 .iram0.text   00001000  40080000  40080000  00001000  2**2
 17 .flash.toit_hot 00000200  400d0020  400d0020  0004d020  2**2
18 .flash.toit_hot_gc 00000040  400d0220  400d0220  0004d220  2**2
 19 .flash.text   00010000  400d0260  400d0260  00059684  2**2
EOF
  local common=(--map "$dir/map" --elf none --disasm "$dir/disasm" --syms "$dir/syms" --headers "$dir/headers" --cxxfilt cat)
  # 1. Everything places something (or is subsumed, optional, in IRAM).
  if ! "$0" --entries "$dir/entries" "${common[@]}" --report "$dir/report" > "$dir/out1" 2>&1; then
    cat "$dir/out1"; echo "FAIL: a good firmware was rejected"; status=1
  fi
  grep -q '^unpinned callee .* 256 B .*big_unpinned' "$dir/report" \
    || { cat "$dir/report"; echo "FAIL: the large unpinned callee is not reported"; status=1; }
  grep -q 'small_unpinned' "$dir/report" \
    && { echo "FAIL: a callee below the threshold is reported"; status=1; }
  grep -q 'iram_function' <(grep '^unpinned callee' "$dir/report") \
    && { echo "FAIL: an IRAM callee is reported as unpinned flash"; status=1; }
  grep -q 'x_int_double: subsumed' "$dir/report" \
    || { echo "FAIL: the subsumed entry is not reported as such"; status=1; }
  grep -q 'iram_function: in IRAM' "$dir/report" \
    || { echo "FAIL: the IRAM entry is not reported as such"; status=1; }
  # A function IRAM_ATTR put in IRAM (a .iram1.N section, only its symbol
  # shows where it is), as ESP-IDF's allocator without
  # CONFIG_HEAP_PLACE_FUNCTION_INTO_FLASH.
  grep -q 'iram_attr_function: in IRAM' "$dir/report" \
    || { cat "$dir/report"; echo "FAIL: the IRAM_ATTR entry is not reported as in IRAM"; status=1; }
  grep -q '^group hot .*size 216' "$dir/report" \
    || { cat "$dir/report"; echo "FAIL: the first section's size"; status=1; }
  grep -q '^group gc .*size 20' "$dir/report" \
    || { cat "$dir/report"; echo "FAIL: the second section's size"; status=1; }
  # big_unpinned is called from both sections (four sites, one through a literal).
  grep -q '^unpinned callee .* 4 sites .*gc,hot' "$dir/report" \
    || { grep '^unpinned' "$dir/report"; echo "FAIL: call sites or groups of the callee"; status=1; }
  # 2. An entry that matches nothing, one that matches only a discarded
  #    section, one whose function is only a symbol in unpinned flash (no
  #    section of its name), one with a crate hash: each fails.
  #    (The bad entry goes last, in the second section, with its statement in the map.)
  local bad glob reason
  for bad in "_ZN4toit7renamedEv:places nothing (none)" "_ZN4toit6unusedEv:places nothing (discarded)" \
             "flash_only_function:places nothing (symbol-only:.flash.text)" \
             "_RNvNtCs1234abcd_9toit_spec5check5x_fld:names a crate hash"; do
    glob="${bad%%:*}"; reason="${bad#*:}"
    { cat "$dir/entries"; echo "toit_hot_gc gc 0 $glob"; } > "$dir/entries-bad"
    awk -v g="$glob" '/^\.flash\.text/ { print " *(.text." g " .text." g ".* .text." g "$*)" } { print }' \
      "$dir/map" > "$dir/map-bad"
    if "$0" --entries "$dir/entries-bad" "${common[@]}" --map "$dir/map-bad" --report "$dir/report-bad" > "$dir/out2" 2>&1; then
      echo "FAIL: the check accepted the bad entry '$glob'"; status=1
    elif ! grep -q "^hot flash check: FAIL.*'$glob'" "$dir/out2" || ! grep -qF "$reason" "$dir/report-bad"; then
      cat "$dir/out2"; echo "FAIL: no failure message '$reason' for '$glob'"; status=1
    fi
  done
  # 3. The generator (hot_flash.cmake): tags, '?' entries, the optional
  #    second section, constructor literals, the override.
  if command -v cmake > /dev/null; then
    cat > "$dir/list" <<'EOF'
# test list (no directives: the format of hot_flash_functions.txt)
_ZN4toit3fooEv                      # a comment
f1:_ZN4toit7f1_onlyEv
f2:?_ZN4toit5f2optEv
f2v:*9toit_spec*
f2v:?*9toit_spec5check9x_dropped
_ZN4toit3FooC2Ev
f2:cmpct_get_option
f2g:*7toit_gc*
EOF
    local gen=(cmake -DLIST="$dir/list" -DFORMAT=2 -DSANDBOX=ON -DGC_PIN=OFF -DLD_OUT="$dir/ld" -DENTRIES_OUT="$dir/gen-entries" -P "$here/hot_flash.cmake")
    if ! "${gen[@]}" > "$dir/out3" 2>&1; then
      cat "$dir/out3"; echo "FAIL: the generator failed"; status=1
    else
      grep -q 'f1_only' "$dir/ld" && { echo "FAIL: an f1 entry in an f2 firmware"; status=1; }
      grep -q 'toit_gc' "$dir/ld" && { echo "FAIL: an f2g entry without the pin"; status=1; }
      grep -q 'toit_hot_gc' "$dir/ld" && { echo "FAIL: a section without entries is in the script"; status=1; }
      grep -qF '*(.text._ZN4toit5f2optEv ' "$dir/ld" || { cat "$dir/ld"; echo "FAIL: the '?' is part of the glob"; status=1; }
      grep -qF '.literal._ZN4toit3FooC5Ev' "$dir/ld" || { echo "FAIL: the constructor's comdat literals"; status=1; }
      grep -qx 'toit_hot hot 1 _ZN4toit5f2optEv' "$dir/gen-entries" || { cat "$dir/gen-entries"; echo "FAIL: the optional entry"; status=1; }
      grep -qx 'toit_hot hot 1 \*9toit_spec5check9x_dropped' "$dir/gen-entries" || { echo "FAIL: the optional verifier entry"; status=1; }
      grep -qx 'toit_hot hot 0 _ZN4toit3fooEv' "$dir/gen-entries" || { echo "FAIL: the comment is part of the entry"; status=1; }
      [ "$(wc -l < "$dir/gen-entries")" = 6 ] || { cat "$dir/gen-entries"; echo "FAIL: the number of entries"; status=1; }
      # The entries are in the order of the script's text statements.
      diff <(grep -o '^    \*(\.text\.[^ ]*' "$dir/ld" | sed 's/^    \*(\.text\.//') <(awk '{ print $4 }' "$dir/gen-entries") > /dev/null \
        || { echo "FAIL: the entries are not in the order of the statements"; status=1; }
      # With the collector pin: the second section, after the first.
      cmake -DLIST="$dir/list" -DFORMAT=2 -DSANDBOX=ON -DGC_PIN=ON -DLD_OUT="$dir/ld2" \
          -DENTRIES_OUT="$dir/gen-entries2" -P "$here/hot_flash.cmake" > "$dir/out4" 2>&1
      grep -qx 'toit_hot_gc gc 0 \*7toit_gc\*' "$dir/gen-entries2" || { echo "FAIL: the f2g entry with the pin"; status=1; }
      grep -q '^  \.flash\.toit_hot_gc :' "$dir/ld2" || { echo "FAIL: the second section"; status=1; }
      # Without the verifier its entries are gone; format 1 has its own.
      cmake -DLIST="$dir/list" -DFORMAT=2 -DSANDBOX=OFF -DGC_PIN=OFF -DLD_OUT="$dir/ld3" \
          -DENTRIES_OUT="$dir/gen-entries3" -P "$here/hot_flash.cmake" > "$dir/out5" 2>&1
      grep -q 'toit_spec' "$dir/ld3" && { echo "FAIL: verifier entries without the verifier"; status=1; }
      cmake -DLIST="$dir/list" -DFORMAT=1 -DSANDBOX=OFF -DGC_PIN=OFF -DLD_OUT="$dir/ld4" \
          -DENTRIES_OUT="$dir/gen-entries4" -P "$here/hot_flash.cmake" > "$dir/out6" 2>&1
      grep -q 'f1_only' "$dir/ld4" || { echo "FAIL: the f1 entry in an f1 firmware"; status=1; }
      grep -q 'cmpct_get_option' "$dir/ld4" && { echo "FAIL: an f2 entry in an f1 firmware"; status=1; }
      # The Kconfig override replaces the list of the first section.
      cmake -DLIST="$dir/list" -DFORMAT=2 -DSANDBOX=ON -DGC_PIN=OFF "-DOVERRIDE=_ZN4toit1aEv,?_ZN4toit1bEv" \
          -DLD_OUT="$dir/ld5" -DENTRIES_OUT="$dir/gen-entries5" -P "$here/hot_flash.cmake" > "$dir/out7" 2>&1
      [ "$(cat "$dir/gen-entries5")" = "$(printf 'toit_hot hot 0 _ZN4toit1aEv\ntoit_hot hot 1 _ZN4toit1bEv')" ] \
        || { cat "$dir/gen-entries5"; echo "FAIL: the override"; status=1; }
    fi
  else
    echo "note: no cmake, the generator is not tested"
  fi
  if [ $status = 0 ]; then
    echo "hot flash check self-test: passed"
  else
    echo "hot flash check self-test: FAILED"
  fi
  return $status
}

while [ $# -gt 0 ]; do
  case "$1" in
    --entries) shift; ENTRIES="$1" ;;
    --map) shift; MAP="$1" ;;
    --elf) shift; ELF="$1" ;;
    --objdump) shift; OBJDUMP="$1" ;;
    --nm) shift; NM="$1" ;;
    --cxxfilt) shift; CXXFILT="$1" ;;
    --threshold) shift; THRESHOLD="$1" ;;
    --report) shift; REPORT="$1" ;;
    --disasm) shift; DISASM="$1" ;;
    --syms) shift; SYMS="$1" ;;
    --headers) shift; HEADERS="$1" ;;
    --self-test) self_test; exit $? ;;
    -h|--help) sed -n '/^# Checks the pinned/,/^# of `objdump/p' "$0" | sed 's/^# \{0,1\}//'; exit 0 ;;
    *) echo "hot_flash_check.sh: unknown argument $1" >&2; exit 2 ;;
  esac
  shift
done
if [ -z "$ENTRIES" ] || [ -z "$MAP" ] || [ -z "$ELF" ]; then
  echo "hot_flash_check.sh: --entries, --map and --elf are required" >&2
  exit 2
fi
if [ -z "$CXXFILT" ]; then
  case "$OBJDUMP" in
    *objdump) CXXFILT="${OBJDUMP%objdump}c++filt" ;;
    *) CXXFILT=c++filt ;;
  esac
  command -v "$CXXFILT" > /dev/null 2>&1 || CXXFILT=cat
fi
[ -n "$REPORT" ] || REPORT=/dev/null

WORK="$(mktemp -d)"
trap 'rm -rf "$WORK"' EXIT

# The hot output sections, from the entry list.
HOT_SECTIONS=$(awk '{ print ".flash." $1 }' "$ENTRIES" | awk '!seen[$0]++')

if [ -n "$HEADERS" ]; then cp "$HEADERS" "$WORK/headers"; else "$OBJDUMP" -h "$ELF" > "$WORK/headers" || exit 2; fi
if [ -n "$SYMS" ]; then cp "$SYMS" "$WORK/syms"; else "$NM" -S -n "$ELF" > "$WORK/syms" || exit 2; fi
if [ -n "$DISASM" ]; then
  cp "$DISASM" "$WORK/disasm"
else
  args=()
  for s in $HOT_SECTIONS; do args+=(-j "$s"); done
  "$OBJDUMP" -d "${args[@]}" "$ELF" > "$WORK/disasm" || exit 2
fi

# Entries against the map: what each entry placed, and where unplaced
# entries' sections went.
awk -v entries="$ENTRIES" -v hot="$(echo $HOT_SECTIONS)" '
  function glob_re(g,   r, i, c) {
    r = ""
    for (i = 1; i <= length(g); i++) {
      c = substr(g, i, 1)
      if (c == "*") r = r ".*"
      else if (c == "?") r = r "."
      else if (index(".$^+()|{}[]\\/", c)) r = r "\\" c
      else r = r c
    }
    return "^\\.text\\." r "([.$].*)?$"
  }
  function hex(s,   n, i, c) {
    sub(/^0x/, "", s); n = 0; s = tolower(s)
    for (i = 1; i <= length(s); i++) { c = index("0123456789abcdef", substr(s, i, 1)); n = n * 16 + c - 1 }
    return n
  }
  BEGIN {
    n = 0
    while ((getline line < entries) > 0) {
      split(line, f, " "); n++
      esec[n] = f[1]; egrp[n] = f[2]; eopt[n] = f[3]; eglob[n] = f[4]; ere[n] = glob_re(f[4])
    }
    split(hot, hs, " "); for (i in hs) ishot[hs[i]] = 1
    part = "discarded"; stmt = 0
  }
  /^Discarded input sections/ { part = "discarded"; next }
  /^Linker script and memory map/ { part = "map"; outsec = ""; next }
  part == "map" && /^\.[^ ]/ { outsec = $1; next }
  part == "map" && ishot[outsec] && /^ \*\(\.text\./ {
    stmt++
    g = $1; sub(/^\*\(\.text\./, "", g)
    if (stmt > n || g != eglob[stmt]) { print "MISMATCH " stmt " " g " " eglob[stmt]; exit }
    next
  }
  /^ \.text\./ {
    name = $1
    if (NF >= 3) { size = hex($3) } else { getline; size = hex($2) }
    m++; sname[m] = name; ssize[m] = size
    sout[m] = (part == "discarded") ? "(discarded)" : outsec
    if (part == "map" && ishot[outsec] && stmt > 0 && size > 0) { placed[stmt] += size; nplaced[stmt]++ }
    next
  }
  END {
    if (stmt != n) print "MISMATCH statements " stmt " entries " n
    for (k = 1; k <= n; k++) {
      if (placed[k] > 0) { print "OK", k, esec[k], egrp[k], placed[k], nplaced[k], eglob[k]; continue }
      where = ""
      for (j = 1; j <= m; j++) if (sname[j] ~ ere[k] && ssize[j] > 0) {
        w = sout[j]
        if (ishot[w]) w = "subsumed"
        else if (w ~ /^\.iram0/) w = "iram"
        else if (w == "(discarded)") w = "discarded"
        else w = "elsewhere:" w
        if (index(" " where " ", " " w " ") == 0) where = where " " w
      }
      sub(/^ /, "", where)
      if (where == "") where = "none"
      print "UNPLACED", k, esec[k], egrp[k], eopt[k], where, eglob[k]
    }
  }' "$MAP" > "$WORK/placed"

# Entries that place nothing and have no section of their name anywhere:
# where their function symbols are. A symbol in an .iram0.* output section
# is a function IRAM_ATTR put in IRAM (a .iram1.N input section, not
# .text.NAME): "iram", reported, not failed. A symbol elsewhere still
# fails ("symbol-only:SECTION": not placed by the list).
awk -v headers="$WORK/headers" -v syms="$WORK/syms" '
  function glob_re(g,   r, i, c) {
    r = ""
    for (i = 1; i <= length(g); i++) {
      c = substr(g, i, 1)
      if (c == "*") r = r ".*"
      else if (c == "?") r = r "."
      else if (index(".$^+()|{}[]\\/", c)) r = r "\\" c
      else r = r c
    }
    return "^" r "([.$].*)?$"
  }
  function hex(s,   n, i, c) {
    sub(/^0x/, "", s); n = 0; s = tolower(s)
    for (i = 1; i <= length(s); i++) { c = index("0123456789abcdef", substr(s, i, 1)); n = n * 16 + c - 1 }
    return n
  }
  BEGIN {
    while ((getline line < headers) > 0) {
      if (split(line, f, " ") >= 4 && f[1] ~ /^[0-9]+$/ && f[2] ~ /^\./) {
        nh++; hname[nh] = f[2]; hstart[nh] = hex(f[4]); hend[nh] = hstart[nh] + hex(f[3])
      }
    }
    while ((getline line < syms) > 0) {
      if (split(line, f, " ") == 4 && f[3] ~ /^[tTwW]$/) { ns++; saddr[ns] = hex(f[1]); sname[ns] = f[4] }
    }
  }
  $1 == "UNPLACED" && $6 == "none" {
    re = glob_re($7); where = ""
    for (i = 1; i <= ns; i++) {
      if (sname[i] !~ re) continue
      sec = "?"
      for (j = 1; j <= nh; j++) if (saddr[i] >= hstart[j] && saddr[i] < hend[j]) { sec = hname[j]; break }
      w = (sec ~ /^\.iram0/) ? "iram" : "symbol-only:" sec
      if (index("," where ",", "," w ",") == 0) where = where (where == "" ? "" : ",") w
    }
    if (where != "") $6 = where
  }
  { print }' "$WORK/placed" > "$WORK/placed2" && mv "$WORK/placed2" "$WORK/placed"

fail=0
: > "$WORK/report"
if grep -q '^MISMATCH' "$WORK/placed"; then
  echo "hot flash check: FAIL: the map's statements do not follow the entry list ($(grep -m1 '^MISMATCH' "$WORK/placed"))"
  exit 1
fi
while read -r _ k sec grp opt where glob; do
  case "$where" in
    subsumed) echo "note: entry $k ($grp) $glob: subsumed (an earlier entry placed its sections)" >> "$WORK/report" ;;
    iram) echo "note: entry $k ($grp) $glob: in IRAM (not pinned in flash)" >> "$WORK/report" ;;
    *subsumed*|*iram*) echo "note: entry $k ($grp) $glob: $where" >> "$WORK/report" ;;
    *)
      if [ "$opt" = 1 ]; then
        echo "note: entry $k ($grp) $glob: places nothing (optional, '?'; $where)" >> "$WORK/report"
      else
        echo "error: entry $k ($grp) $glob: places nothing ($where)" >> "$WORK/report"
        echo "hot flash check: FAIL: hot_flash_functions.txt entry $k (group $grp) '$glob' places nothing in this firmware ($where): renamed, inlined or removed? Fix the list (or mark the entry '?' if it legitimately exists only in some firmware)."
        fail=1
      fi ;;
  esac
done < <(grep '^UNPLACED' "$WORK/placed")
while read -r k sec grp opt glob; do
  echo "hot flash check: FAIL: hot_flash_functions.txt entry $k '$glob' names a Rust crate hash; match the path after the hash instead (e.g. '*9toit_spec...')."
  echo "error: entry $k ($grp) $glob: names a crate hash" >> "$WORK/report"
  fail=1
done < <(grep -E 'Cs[0-9A-Za-z]+_[0-9]' "$ENTRIES" | while read -r s g o glob; do
           k=$(grep -nxF -- "$s $g $o $glob" "$ENTRIES" | head -1 | cut -d: -f1); echo "$k $s $g $o $glob"; done)

# The hot output sections ("groups" of the report): start, end, size. The
# first section (.flash.toit_hot) is "hot", the collector's (.flash.toit_hot_gc) "gc".
awk '
  function hex(s,   n, i, c) {
    n = 0; s = tolower(s)
    for (i = 1; i <= length(s); i++) { c = index("0123456789abcdef", substr(s, i, 1)); n = n * 16 + c - 1 }
    return n
  }
  $NF ~ /^_toit_hot(_gc)?_flash_(start|end)$/ { a[$NF] = hex($1) }
  END {
    split("hot gc", names, " ")
    for (i = 1; i <= 2; i++) {
      p = (names[i] == "hot") ? "_toit_hot_flash_" : "_toit_hot_gc_flash_"
      if ((p "start") in a)
        printf "group %s start 0x%08x end 0x%08x size %d\n", names[i], a[p "start"], a[p "end"], a[p "end"] - a[p "start"]
    }
  }' "$WORK/syms" > "$WORK/groups"
cat "$WORK/groups" >> "$WORK/report"

# Unpinned callees: targets of calls and of L32R literals in the hot code
# that lie in .flash.text.
read -r text_lo text_hi < <(awk '
  function hex(s,   n, i, c) { n = 0; s = tolower(s); for (i = 1; i <= length(s); i++) { c = index("0123456789abcdef", substr(s, i, 1)); n = n * 16 + c - 1 } return n }
  $2 == ".flash.text" { printf "%d %d\n", hex($4), hex($4) + hex($3) }' "$WORK/headers")
if [ -z "${text_lo:-}" ]; then
  echo "hot flash check: no .flash.text in the section headers" >&2
  exit 2
fi
awk -v lo="$text_lo" -v hi="$text_hi" -v groups="$WORK/groups" -v syms="$WORK/syms" -v threshold="$THRESHOLD" '
  function hex(s,   n, i, c) {
    n = 0; s = tolower(s)
    for (i = 1; i <= length(s); i++) { c = index("0123456789abcdef", substr(s, i, 1)); n = n * 16 + c - 1 }
    return n
  }
  BEGIN {
    while ((getline line < groups) > 0) { split(line, f, " "); ng++; gname[ng] = f[2]; gs[ng] = hex(substr(f[4], 3)); ge[ng] = hex(substr(f[6], 3)) }
    while ((getline line < syms) > 0) {
      split(line, f, " ")
      if (f[3] ~ /^[tTwW]$/ && f[4] != "") { a = hex(f[1]); fsize[a] = hex(f[2]); fname[a] = f[4] }
    }
  }
  function group_of(addr,   i) { for (i = 1; i <= ng; i++) if (addr >= gs[i] && addr < ge[i]) return gname[i]; return "?" }
  function note(site, target,   g, t) {
    t = hex(target)
    if (t < lo || t >= hi || !(t in fname)) return
    g = group_of(hex(site))
    sites[t]++
    if (index("," grp[t] ",", "," g ",") == 0) grp[t] = (grp[t] == "" ? g : grp[t] "," g)
  }
  /^[0-9a-f]+:\t/ {
    site = $1; sub(/:$/, "", site)
    if (match($0, /\tcall(0|4|8|12)\t[0-9a-f]+ /)) {
      s = substr($0, RSTART, RLENGTH); sub(/^\tcall[0-9]+\t/, "", s); sub(/ $/, "", s); note(site, s)
    } else if (match($0, /\tl32r\t[^(]*\([0-9a-f]+ /)) {
      s = substr($0, RSTART, RLENGTH); sub(/.*\(/, "", s); sub(/ $/, "", s); note(site, s)
    }
  }
  END {
    for (t in sites) if (fsize[t] >= threshold) {
      gl = grp[t]; n = split(gl, parts, ","); for (i = 1; i <= n; i++) for (j = i + 1; j <= n; j++) if (parts[j] < parts[i]) { x = parts[i]; parts[i] = parts[j]; parts[j] = x }
      gl = parts[1]; for (i = 2; i <= n; i++) gl = gl "," parts[i]
      printf "%d %s %d %s %s\n", fsize[t], sprintf("0x%08x", t), sites[t], gl, fname[t]
    }
  }' "$WORK/disasm" | sort -k1,1nr -k5 > "$WORK/callees"
callee_count=$(wc -l < "$WORK/callees")
while read -r size addr nsites gl name; do
  pretty=$(printf '%s\n' "$name" | "$CXXFILT" | sed -E 's/\[[0-9a-f]{16}\]//g')
  printf 'unpinned callee %s %d B %d sites groups %s %s\n' "$addr" "$size" "$nsites" "$gl" "$pretty" >> "$WORK/report"
done < "$WORK/callees"

grep -c '^OK' "$WORK/placed" > "$WORK/okcount"
{
  echo "# hot flash check (hot_flash_check.sh): $(cat "$WORK/okcount") entries placed code; unpinned callees >= $THRESHOLD B: $callee_count"
  cat "$WORK/report"
  echo "# entries: index section group bytes sections glob"
  grep '^OK' "$WORK/placed" | sed 's/^OK/placed/'
} > "$REPORT"

echo "hot flash check: $(cat "$WORK/okcount") entries placed code, $(grep -c '^note' "$WORK/report") notes, $callee_count unpinned callees >= $THRESHOLD B$( [ "$REPORT" != /dev/null ] && echo " (report: $REPORT)")"
sed -n 's/^group /hot flash group /p' "$WORK/report"
head -5 < <(grep '^unpinned callee' "$WORK/report") | sed 's/^/hot flash /'
if [ $fail != 0 ]; then
  grep '^error' "$WORK/report" | sed 's/^/hot flash check: /'
  exit 1
fi
exit 0
